defmodule ServiceRadar.Gnmi.GnmiControlPlaneDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.CredentialSecretBuilder
  alias ServiceRadar.Credentials.CredentialUsage
  alias ServiceRadar.Credentials.CredentialUsage.Result
  alias ServiceRadar.Credentials.NativeDescriptors
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Gnmi.CapabilitiesProbe
  alias ServiceRadar.Gnmi.DesiredStateCompiler
  alias ServiceRadar.Gnmi.GnmiProfile
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.Inventory.Device

  @moduletag :integration

  @admin %{
    id: "gnmi-control-plane-admin",
    role: :admin,
    permissions: [
      "settings.networks.manage",
      "settings.credentials.manage",
      "devices.view"
    ]
  }

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  test "credential usage and deletion guards block deleting secret or rule bound to GnmiProfile" do
    {:ok, descriptor} = NativeDescriptors.fetch("gnmi")

    {:ok, secret_attrs} =
      CredentialSecretBuilder.build(
        descriptor,
        "username_password",
        %{
          "username" => "gnmi-ro",
          "password" => "synthetic-secret-#{System.unique_integer([:positive])}",
          "verify_tls" => "true"
        },
        %{name: "gnmi-guard-secret-#{System.unique_integer([:positive])}"}
      )

    secret = NetworkCredentialSecret.create_secret!(secret_attrs, actor: @admin)

    rule =
      NetworkCredentialRule.create_rule!(
        %{
          name: "gnmi-guard-rule-#{System.unique_integer([:positive])}",
          provider: "gnmi",
          auth_method: "username_password",
          purpose: "gnmi_subscribe",
          target_query: "in:devices",
          scope_type: :pool,
          scope_value: "pool-guard-01",
          secret_id: secret.id
        },
        actor: @admin
      )

    profile =
      GnmiProfile.create_profile!(
        %{
          name: "gnmi-guard-profile-#{System.unique_integer([:positive])}",
          preset: :spectrum_x_roce,
          target_query: "in:devices",
          pool_id: "pool-guard-01",
          credential_secret_id: secret.id,
          credential_rule_id: rule.id
        },
        actor: @admin
      )

    assert length(profile.subscriptions) == 5
    assert Enum.any?(profile.metric_mappings, &(&1["metric_name"] == "gnmi.qos.pfc_rx"))

    assert {:ok, %Result{consumers: consumers}} =
             CredentialUsage.for_secret(secret.id, actor: @admin)

    assert Enum.any?(consumers, &(&1.kind == :gnmi_profile and &1.id == to_string(profile.id)))

    assert {:error, err} =
             secret
             |> Ash.Changeset.for_destroy(:destroy_permanently, %{confirm_secret_id: secret.id})
             |> Ash.destroy(actor: @admin)

    assert Exception.message(err) =~ "credential_in_use"

    disabled_rule =
      rule
      |> Ash.Changeset.for_update(:disable, %{}, actor: @admin)
      |> Ash.update!(actor: @admin)

    assert {:error, rule_err} = NetworkCredentialRule.destroy_rule(disabled_rule, actor: @admin)
    assert Exception.message(rule_err) =~ "credential_rule_in_use"
  end

  test "reconcile compiles targets and preserves cached capabilities across grant reuse and renewal" do
    unique = System.unique_integer([:positive])

    device_uid =
      "sr:00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(unique), 12, "0")}"

    sys_actor = SystemActor.system(:gnmi_test)

    Device
    |> Ash.Changeset.for_create(
      :create,
      %{
        uid: device_uid,
        ip: "192.0.2.77",
        hostname: "synthetic-gnmi-#{unique}.example.com",
        is_available: true
      },
      actor: sys_actor
    )
    |> Ash.create!(actor: sys_actor)

    {:ok, descriptor} = NativeDescriptors.fetch("gnmi")

    {:ok, secret_attrs} =
      CredentialSecretBuilder.build(
        descriptor,
        "username_password",
        %{"username" => "gnmi-ro", "password" => "synthetic-pw-#{unique}"},
        %{name: "gnmi-reconcile-secret-#{unique}"}
      )

    secret = NetworkCredentialSecret.create_secret!(secret_attrs, actor: @admin)

    profile =
      GnmiProfile.create_profile!(
        %{
          name: "gnmi-reconcile-profile-#{unique}",
          preset: :standard_interface,
          target_query: "in:devices hostname:synthetic-gnmi-#{unique}.example.com",
          pool_id: "pool-reconcile-#{unique}",
          port: 6030,
          credential_secret_id: secret.id
        },
        actor: @admin
      )

    test_pid = self()
    t0 = ~U[2026-12-29 05:00:00Z]

    kv_put = fn key, json ->
      send(test_pid, {:kv_put, key, Jason.decode!(json)})
      :ok
    end

    assert {:ok, summary} =
             DesiredStateCompiler.reconcile(
               actor: sys_actor,
               now: t0,
               grant_ttl_seconds: 600,
               profiles: [profile],
               kv_ensure: fn -> :ok end,
               kv_put: kv_put,
               kv_keys: fn -> {:ok, []} end,
               kv_delete: fn _ -> :ok end
             )

    assert summary.published == 1
    assert summary.failed == 0

    {:ok, assignment} =
      GnmiTargetAssignment.get_by_pool_device("pool-reconcile-#{unique}", device_uid,
        actor: @admin
      )

    assert assignment.endpoint == "192.0.2.77:6030"
    assert assignment.sync_status == :pending
    first_grant_id = assignment.credential_grant_id

    reply = %{
      "supported" => true,
      "has_proto" => true,
      "openconfig_interfaces_supported" => true,
      "supported_models" => [%{"name" => "openconfig-interfaces", "version" => "3.0.0"}],
      "gnmi_version" => "0.10.0",
      "latency_ms" => 18
    }

    assert {:ok, %{supported: true}} =
             CapabilitiesProbe.probe(
               %{pool_id: profile.pool_id, device_uid: device_uid, endpoint: assignment.endpoint},
               actor: @admin,
               request: fn _, _, _ -> {:ok, %{body: Jason.encode!(reply)}} end,
               publish_ocsf: fn _, _ -> flunk("the collector already published this scan") end
             )

    # Within > 50% TTL remaining, grant is reused rather than re-minted
    assert {:ok, _} =
             DesiredStateCompiler.reconcile(
               actor: sys_actor,
               now: DateTime.shift(t0, second: 100),
               grant_ttl_seconds: 600,
               profiles: [profile],
               kv_ensure: fn -> :ok end,
               kv_put: kv_put,
               kv_keys: fn -> {:ok, []} end,
               kv_delete: fn _ -> :ok end
             )

    {:ok, assignment_reused} =
      GnmiTargetAssignment.get_by_pool_device("pool-reconcile-#{unique}", device_uid,
        actor: @admin
      )

    assert assignment_reused.credential_grant_id == first_grant_id

    # Within <= 50% TTL remaining, grant is proactively renewed
    assert {:ok, _} =
             DesiredStateCompiler.reconcile(
               actor: sys_actor,
               now: DateTime.shift(t0, second: 350),
               grant_ttl_seconds: 600,
               profiles: [profile],
               kv_ensure: fn -> :ok end,
               kv_put: kv_put,
               kv_keys: fn -> {:ok, []} end,
               kv_delete: fn _ -> :ok end
             )

    {:ok, assignment_renewed} =
      GnmiTargetAssignment.get_by_pool_device("pool-reconcile-#{unique}", device_uid,
        actor: @admin
      )

    assert assignment_renewed.credential_grant_id != first_grant_id
    assert Map.take(assignment_renewed.capabilities_cache, Map.keys(reply)) == reply

    {:ok, renewed_grant} =
      CredentialBrokerGrant.get_by_id(assignment_renewed.credential_grant_id, actor: sys_actor)

    assert renewed_grant.consumer_kind == :gnmi
  end
end
