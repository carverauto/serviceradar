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
  alias ServiceRadar.Gnmi.SyncStatusProjector
  alias ServiceRadar.Ingestion.TelemetryFields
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
        Map.new([{"username", "gnmi-ro"}, {"password", "test-fixture-#{unique}"}]),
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

  test "SyncStatusProjector and DesiredStateCompiler enforce atomic DB guards for sync, idempotent gaps, retirement, and profile/partition changes" do
    unique = System.unique_integer([:positive])

    device_uid =
      "sr:00000000-0000-4000-8000-#{String.pad_leading(Integer.to_string(unique), 12, "0")}"

    pool_id = "pool-projector-#{unique}"
    sys_actor = SystemActor.system(:gnmi_test)

    Device
    |> Ash.Changeset.for_create(
      :create,
      %{
        uid: device_uid,
        ip: "192.0.2.88",
        hostname: "synthetic-proj-#{unique}.example.com",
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
        %{name: "gnmi-proj-secret-#{unique}"}
      )

    secret = NetworkCredentialSecret.create_secret!(secret_attrs, actor: @admin)

    profile_a =
      GnmiProfile.create_profile!(
        %{
          name: "gnmi-proj-profile-a-#{unique}",
          preset: :standard_interface,
          target_query: "in:devices hostname:synthetic-proj-#{unique}.example.com",
          pool_id: pool_id,
          partition_id: "default",
          port: 6030,
          credential_secret_id: secret.id
        },
        actor: @admin
      )

    profile_b =
      GnmiProfile.create_profile!(
        %{
          name: "gnmi-proj-profile-b-#{unique}",
          preset: :spectrum_x_roce,
          target_query: "in:devices hostname:synthetic-proj-#{unique}.example.com",
          pool_id: pool_id,
          partition_id: "default",
          port: 6030,
          credential_secret_id: secret.id
        },
        actor: @admin
      )

    # Missing assignment returns :not_found
    t_compile = ~U[2026-12-29 05:00:00.123456Z]
    t_same_ms = ~U[2026-12-29 05:00:00.123000Z]

    sync_payload =
      TelemetryFields.encode!(%{
        "class_uid" => 1008,
        "activity_id" => 1,
        "status_id" => 1,
        "time" => DateTime.to_unix(t_same_ms, :millisecond),
        "device" => %{"uid" => device_uid},
        "unmapped" => %{"pool_id" => pool_id, "reason" => "synchronized", "dropped_points" => 0}
      })

    assert {:ok, :not_found} = SyncStatusProjector.project_payload(sync_payload, actor: sys_actor)

    # Reconcile inserts assignment BEFORE kv_put runs
    assert {:ok, %{published: 1, failed: 0}} =
             DesiredStateCompiler.reconcile(
               actor: sys_actor,
               now: t_compile,
               profiles: [profile_a],
               kv_ensure: fn -> :ok end,
               kv_put: fn key, _json ->
                 if String.contains?(key, ".target.") do
                   assert {:ok, %{sync_status: :pending}} =
                            GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid,
                              actor: sys_actor
                            )
                 end

                 :ok
               end,
               kv_keys: fn -> {:ok, []} end,
               kv_delete: fn _ -> :ok end
             )

    # Same-millisecond sync transitions :pending -> :synced
    assert {:ok, :updated} = SyncStatusProjector.project_payload(sync_payload, actor: sys_actor)
    assert {:ok, :stale} = SyncStatusProjector.project_payload(sync_payload, actor: sys_actor)

    {:ok, synced_row} =
      GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)

    assert synced_row.sync_status == :synced
    assert synced_row.last_puback_at == t_same_ms
    assert synced_row.last_update_at == t_same_ms

    # Unchanged reconcile preserves :synced and last_update_at
    assert {:ok, %{published: 1}} =
             DesiredStateCompiler.reconcile(
               actor: sys_actor,
               now: ~U[2026-12-29 05:01:00.000000Z],
               profiles: [profile_a],
               kv_ensure: fn -> :ok end,
               kv_put: fn _, _ -> :ok end,
               kv_keys: fn -> {:ok, []} end,
               kv_delete: fn _ -> :ok end
             )

    {:ok, preserved} = GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)
    assert preserved.sync_status == :synced
    assert preserved.last_update_at == t_same_ms

    # Gap increments gap_count once; redelivery of same event is idempotent and preserves error/status
    t_gap = ~U[2026-12-29 05:02:00.000000Z]

    gap_payload =
      TelemetryFields.encode!(%{
        "class_uid" => 1008,
        "activity_id" => 2,
        "status_id" => 2,
        "time" => DateTime.to_unix(t_gap, :millisecond),
        "device" => %{"uid" => device_uid},
        "unmapped" => %{
          "pool_id" => pool_id,
          "reason" => "sample exceeds batch limit",
          "dropped_points" => 4
        }
      })

    assert {:ok, :updated} = SyncStatusProjector.project_payload(gap_payload, actor: sys_actor)
    assert {:ok, :stale} = SyncStatusProjector.project_payload(gap_payload, actor: sys_actor)

    {:ok, after_gap} = GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)
    assert after_gap.sync_status == :synced
    assert after_gap.gap_count == 1
    assert is_nil(after_gap.redacted_error)

    # Failure transitions to :failed with reason-only redacted_error and does not increment gap_count
    t_fail = ~U[2026-12-29 05:03:00.000000Z]

    fail_payload =
      Jason.encode!(%{
        "class_uid" => 1008,
        "activity_id" => 2,
        "status_id" => 2,
        "message" => "must not leak into redacted_error",
        "time" => DateTime.to_unix(t_fail, :millisecond),
        "device" => %{"uid" => device_uid},
        "unmapped" => %{
          "pool_id" => pool_id,
          "reason" => "credential_expired_or_revoked",
          "dropped_points" => 0
        }
      })

    assert {:ok, :updated} = SyncStatusProjector.project_payload(fail_payload, actor: sys_actor)

    {:ok, after_fail} =
      GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)

    assert after_fail.sync_status == :failed
    assert after_fail.redacted_error == "credential_expired_or_revoked"
    assert after_fail.gap_count == 1

    # Re-sync then switch winning profile (same revision 1, same endpoint) -> resets to :pending
    t_resync = ~U[2026-12-29 05:04:00.000000Z]

    resync_payload =
      Jason.encode!(%{
        "class_uid" => 1008,
        "activity_id" => 1,
        "status_id" => 1,
        "time" => DateTime.to_unix(t_resync, :millisecond),
        "device" => %{"uid" => device_uid},
        "unmapped" => %{"pool_id" => pool_id, "reason" => "synchronized"}
      })

    assert {:ok, :updated} = SyncStatusProjector.project_payload(resync_payload, actor: sys_actor)

    assert {:ok, %{published: 1}} =
             DesiredStateCompiler.reconcile(
               actor: sys_actor,
               now: ~U[2026-12-29 05:05:00.000000Z],
               profiles: [profile_b],
               kv_ensure: fn -> :ok end,
               kv_put: fn _, _ -> :ok end,
               kv_keys: fn -> {:ok, []} end,
               kv_delete: fn _ -> :ok end
             )

    {:ok, after_profile_swap} =
      GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)

    assert after_profile_swap.profile_id == profile_b.id
    assert after_profile_swap.sync_status == :pending

    # Retire assignment -> late newer lifecycle events cannot revive it
    assert {:ok, %{retired: 1}} =
             DesiredStateCompiler.reconcile(
               actor: sys_actor,
               now: ~U[2026-12-29 05:06:00.000000Z],
               profiles: [],
               kv_ensure: fn -> :ok end,
               kv_put: fn _, _ -> :ok end,
               kv_keys: fn -> {:ok, []} end,
               kv_delete: fn _ -> :ok end
             )

    late_sync_payload =
      Jason.encode!(%{
        "class_uid" => 1008,
        "activity_id" => 1,
        "status_id" => 1,
        "time" => DateTime.to_unix(~U[2026-12-29 05:07:00.000000Z], :millisecond),
        "device" => %{"uid" => device_uid},
        "unmapped" => %{"pool_id" => pool_id, "reason" => "synchronized"}
      })

    assert {:ok, :stale} =
             SyncStatusProjector.project_payload(late_sync_payload, actor: sys_actor)

    {:ok, retired_row} =
      GnmiTargetAssignment.get_by_pool_device(pool_id, device_uid, actor: @admin)

    assert retired_row.sync_status == :disabled
  end
end
