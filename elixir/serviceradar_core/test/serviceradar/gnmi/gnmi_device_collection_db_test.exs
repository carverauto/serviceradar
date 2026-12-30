defmodule ServiceRadar.Gnmi.GnmiDeviceCollectionDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialSecretBuilder
  alias ServiceRadar.Credentials.CredentialUsage
  alias ServiceRadar.Credentials.CredentialUsage.Result
  alias ServiceRadar.Credentials.NativeDescriptors
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Gnmi.DesiredStateBucket
  alias ServiceRadar.Gnmi.DesiredStateCompiler
  alias ServiceRadar.Gnmi.GnmiDeviceOverride
  alias ServiceRadar.Gnmi.GnmiProfile
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration

  @admin %{
    id: "gnmi-device-override-admin",
    role: :admin,
    permissions: [
      "settings.networks.manage",
      "settings.credentials.manage",
      "devices.view",
      "devices.update"
    ]
  }

  @viewer %{
    id: "gnmi-device-override-viewer",
    role: :viewer,
    permissions: ["devices.view"]
  }

  @unprivileged %{
    id: "gnmi-device-override-none",
    role: :viewer,
    permissions: []
  }

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  defp gnmi_secret_and_rule(suffix) do
    {:ok, descriptor} = NativeDescriptors.fetch("gnmi")
    ephemeral_secret = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    {:ok, secret_attrs} =
      CredentialSecretBuilder.build(
        descriptor,
        "username_password",
        %{
          "username" => "telemetry-ro",
          "password" => ephemeral_secret,
          "verify_tls" => "true"
        },
        %{name: "gnmi-override-secret-#{suffix}"}
      )

    secret = NetworkCredentialSecret.create_secret!(secret_attrs, actor: @admin)

    rule =
      NetworkCredentialRule.create_rule!(
        %{
          name: "gnmi-override-rule-#{suffix}",
          provider: "gnmi",
          auth_method: "username_password",
          purpose: "gnmi_subscribe",
          target_query: "in:devices",
          scope_type: :pool,
          scope_value: "pool-core-#{suffix}",
          secret_id: secret.id
        },
        actor: @admin
      )

    {secret, rule}
  end

  defp synthetic_device(suffix, ip \\ "192.0.2.10") do
    device_uid =
      "sr:00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(suffix), 12, "0")}"

    sys_actor = SystemActor.system(:gnmi_device_collection_test)

    Device
    |> Ash.Changeset.for_create(
      :create,
      %{
        uid: device_uid,
        ip: ip,
        hostname: "switch-core-#{suffix}.example.com",
        is_available: true
      },
      actor: sys_actor
    )
    |> Ash.create!(actor: sys_actor)

    device_uid
  end

  test "GnmiDeviceOverride enforces real read policy, bumps revision, reports CredentialUsage, and blocks secret/rule deletion" do
    unique = System.unique_integer([:positive])
    device_uid = synthetic_device(unique)
    {secret, rule} = gnmi_secret_and_rule(unique)

    override =
      GnmiDeviceOverride.create_override!(
        %{
          device_uid: device_uid,
          mode: :standalone,
          pool_id: "pool-core-#{unique}",
          port: 6030,
          credential_secret_id: secret.id,
          credential_rule_id: rule.id
        },
        actor: @admin,
        context: %{skip_desired_state_sync: true}
      )

    assert override.revision == 1

    # Real read authorization checks (filter policy)
    assert {:ok, %GnmiDeviceOverride{id: id}} =
             GnmiDeviceOverride.get_by_device_uid(device_uid, actor: @viewer)

    assert id == override.id

    assert {:ok, []} =
             GnmiDeviceOverride
             |> Ash.Query.for_read(:read, %{}, actor: @unprivileged)
             |> Ash.Query.filter(id == ^override.id)
             |> Ash.read(actor: @unprivileged)

    updated =
      GnmiDeviceOverride.update_override!(override, %{sample_interval_seconds: 5},
        actor: @admin,
        context: %{skip_desired_state_sync: true}
      )

    assert updated.revision == 2
    assert updated.sample_interval_seconds == 5

    assert {:ok, %Result{consumers: consumers}} =
             CredentialUsage.for_secret(secret.id, actor: @admin)

    assert Enum.any?(
             consumers,
             &(&1.kind == :gnmi_device_override and &1.id == to_string(override.id) and
                 &1.label == "#{device_uid} (device override)")
           )

    assert {:error, secret_err} =
             secret
             |> Ash.Changeset.for_destroy(:destroy_permanently, %{confirm_secret_id: secret.id})
             |> Ash.destroy(actor: @admin)

    assert Exception.message(secret_err) =~ "credential_in_use"

    disabled_rule =
      rule
      |> Ash.Changeset.for_update(:disable, %{}, actor: @admin)
      |> Ash.update!(actor: @admin)

    assert {:error, rule_err} = NetworkCredentialRule.destroy_rule(disabled_rule, actor: @admin)
    assert Exception.message(rule_err) =~ "credential_rule_in_use"
  end

  test "standalone assignment check constraint, reconcile_device lifecycle, and interface metric_source" do
    unique = System.unique_integer([:positive])
    device_uid = synthetic_device(unique, "192.0.2.20")
    {secret, _rule} = gnmi_secret_and_rule(unique)
    pool_id = "pool-core-#{unique}"
    sys_actor = SystemActor.system(:gnmi_device_collection_test)
    t0 = ~U[2026-12-30 09:00:00.000000Z]

    # DB check constraint rejects row with both profile_id and override_id NULL
    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        """
        INSERT INTO platform.gnmi_target_assignments
          (id, profile_id, override_id, device_uid, pool_id, partition_id, endpoint, connection_mode, block_id, revision, enabled, sync_status)
        VALUES
          (uuid_generate_v7(), NULL, NULL, $1, $2, 'default', '192.0.2.20:6030', 'dial_in', 0, 1, true, 'pending')
        """,
        [device_uid, pool_id]
      )
    end

    # InterfaceSettings accepts metric_source: :gnmi
    settings =
      InterfaceSettings.upsert!(
        device_uid,
        "gnmi:Ethernet1/1",
        %{
          metric_source: :gnmi,
          metrics_enabled: true,
          metrics_selected: ["in_octets", "out_octets", "oper_status"]
        },
        actor: @admin,
        context: %{metric_source: :gnmi}
      )

    assert settings.metric_source == :gnmi

    override =
      GnmiDeviceOverride.create_override!(
        %{
          device_uid: device_uid,
          mode: :standalone,
          pool_id: pool_id,
          port: 6030,
          interface_scope_mode: :selected,
          credential_secret_id: secret.id
        },
        actor: @admin,
        context: %{skip_desired_state_sync: true}
      )

    test_pid = self()

    assert {:ok, %{status: :published, pool_id: ^pool_id, revision: 1}} =
             DesiredStateCompiler.reconcile_device(device_uid,
               actor: sys_actor,
               now: t0,
               profiles: [],
               kv_ensure: fn -> :ok end,
               kv_put: fn key, json ->
                 send(test_pid, {:kv_put, key, Jason.decode!(json)})
                 :ok
               end,
               kv_delete: fn key ->
                 send(test_pid, {:kv_delete, key})
                 :ok
               end
             )

    expected_key = DesiredStateBucket.target_key(pool_id, device_uid)
    assert_received {:kv_put, ^expected_key, payload}
    assert payload["profile"]["profile_id"] == "override:#{override.id}"

    paths = Enum.map(payload["profile"]["subscriptions"], & &1["path"])
    assert "/interfaces/interface[name=Ethernet1/1]/state/counters" in paths
    assert "/interfaces/interface[name=Ethernet1/1]/state/oper-status" in paths

    {:ok, assignment} =
      GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)

    assert is_nil(assignment.profile_id)
    assert assignment.override_id == override.id

    # Deleting standalone override cleans up standalone assignment without check-constraint error
    assert :ok =
             GnmiDeviceOverride.delete_override(override,
               actor: @admin,
               context: %{skip_desired_state_sync: true}
             )

    assert {:ok, nil} =
             GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid,
               actor: @admin,
               not_found_error?: false
             )

    # Profile-backed override pause and revert
    profile =
      GnmiProfile.create_profile!(
        %{
          name: "gnmi-layered-profile-#{unique}",
          preset: :standard_interface,
          target_query: "in:devices hostname:switch-core-#{unique}.example.com",
          pool_id: pool_id,
          port: 6030,
          credential_secret_id: secret.id
        },
        actor: @admin
      )

    assert {:ok, %{status: :published, pool_id: ^pool_id}} =
             DesiredStateCompiler.reconcile_device(device_uid,
               actor: sys_actor,
               now: t0,
               profiles: [profile],
               kv_ensure: fn -> :ok end,
               kv_put: fn _, _ -> :ok end,
               kv_delete: fn _ -> :ok end
             )

    paused_override =
      GnmiDeviceOverride.create_override!(
        %{
          device_uid: device_uid,
          mode: :override,
          enabled: false
        },
        actor: @admin,
        context: %{skip_desired_state_sync: true}
      )

    assert {:ok, %{status: :paused, retired_pools: [^pool_id]}} =
             DesiredStateCompiler.reconcile_device(device_uid,
               actor: sys_actor,
               now: DateTime.shift(t0, second: 10),
               profiles: [profile],
               kv_ensure: fn -> :ok end,
               kv_put: fn _, _ -> :ok end,
               kv_delete: fn key ->
                 send(test_pid, {:kv_delete, key})
                 :ok
               end
             )

    assert_received {:kv_delete, ^expected_key}

    {:ok, paused_row} =
      GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)

    assert paused_row.enabled == false
    assert paused_row.sync_status == :disabled

    assert :ok =
             GnmiDeviceOverride.delete_override(paused_override,
               actor: @admin,
               context: %{skip_desired_state_sync: true}
             )

    assert {:ok, %{status: :published, pool_id: ^pool_id}} =
             DesiredStateCompiler.reconcile_device(device_uid,
               actor: sys_actor,
               now: DateTime.shift(t0, second: 20),
               profiles: [profile],
               kv_ensure: fn -> :ok end,
               kv_put: fn _, _ -> :ok end,
               kv_delete: fn _ -> :ok end
             )

    {:ok, reverted_row} =
      GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)

    assert reverted_row.profile_id == profile.id
    assert is_nil(reverted_row.override_id)
    assert reverted_row.enabled == true
  end
end
