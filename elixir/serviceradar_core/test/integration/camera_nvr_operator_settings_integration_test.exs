defmodule ServiceRadar.Camera.NVROperatorSettingsIntegrationTest do
  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog
  import ServiceRadar.Test.CameraAccessFixtures, only: [cache_actor!: 1]

  alias Ash.Page.Keyset
  alias Ecto.Adapters.SQL
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadar.Camera.ArchiveCredentialResolver
  alias ServiceRadar.Camera.ArchiveDestinations
  alias ServiceRadar.Camera.ArchiveRetention
  alias ServiceRadar.Camera.ArchiveStorageReport
  alias ServiceRadar.Camera.ArchiveTotals
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.CloudArchiveCredentials
  alias ServiceRadar.Camera.NVRArchiveReceipt
  alias ServiceRadar.Camera.NVRStorageSettings
  alias ServiceRadar.Camera.RecorderClaim
  alias ServiceRadar.Camera.RecorderOwnership
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.Camera.RecordingControl
  alias ServiceRadar.Camera.RecordingDisposition
  alias ServiceRadar.Camera.RecordingGap
  alias ServiceRadar.Camera.RecordingHealth
  alias ServiceRadar.Camera.RecordingHold
  alias ServiceRadar.Camera.RecordingHolds
  alias ServiceRadar.Camera.RecordingOperation
  alias ServiceRadar.Camera.RetentionCalculator
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.CredentialRotation
  alias ServiceRadar.Credentials.CredentialSecretBuilder
  alias ServiceRadar.Credentials.CredentialUsage
  alias ServiceRadar.Credentials.CredentialUsage.Consumer
  alias ServiceRadar.Credentials.NativeDescriptors
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Observability.TripwireHealth
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.AuditHistory
  alias ServiceRadar.Storage.StorageEntitlement
  alias ServiceRadar.Storage.StorageEntitlements
  alias ServiceRadar.Storage.StorageUsageReports
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures

  require Ash.Query

  @moduletag :integration

  @storage_id_primary "00000000-0000-4000-8000-000000000011"
  @storage_id_secondary "00000000-0000-4000-8000-000000000022"

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  test "ArchiveDestinations registers monotonic operator:<name> v2 generations while keeping v1 bindings valid" do
    system_opts = [actor: SystemActor.system(:nvr_operator_settings_test)]

    # Existing schema_version 1 destination registration continues to work.
    v1_input = Fixtures.archive_destination("cloud-#{Ecto.UUID.generate()}")
    assert {:ok, v1_binding} = ArchiveBinding.register(v1_input, system_opts)
    assert v1_binding.schema_version == 1
    assert v1_binding.namespace == "recordings/v1"
    assert v1_binding.capability_state == :unqualified

    admin = %{
      id: "admin-destinations",
      role: :admin,
      permissions: MapSet.new(["settings.recording.view", "settings.recording.manage"])
    }

    slug = "primary-#{System.unique_integer([:positive])}"

    assert {:ok, gen1} =
             ArchiveDestinations.register_operator(
               %{
                 name: slug,
                 endpoint: "https://objects.example.com",
                 region: "example-1",
                 bucket: "example-archive",
                 namespace: "nvr/archive-v2"
               },
               actor: admin
             )

    assert gen1.schema_version == 2
    assert gen1.provisioning_ref == "operator:#{slug}"
    assert gen1.generation == 1
    assert gen1.namespace == "nvr/archive-v2"
    assert gen1.capability_state == :unqualified

    assert {:ok, gen2} =
             ArchiveDestinations.register_operator(
               %{
                 name: slug,
                 endpoint: "https://objects.example.com",
                 region: "example-1",
                 bucket: "example-archive-next",
                 namespace: "nvr/archive-v2"
               },
               actor: admin
             )

    assert gen2.provisioning_ref == "operator:#{slug}"
    assert gen2.generation == 2
    refute gen2.destination_sha256 == gen1.destination_sha256

    assert {:ok, listed} = ArchiveDestinations.list_bindings(actor: admin)
    listed_ids = MapSet.new(listed, & &1.id)
    assert MapSet.member?(listed_ids, gen1.id)
    assert MapSet.member?(listed_ids, gen2.id)
    assert MapSet.member?(listed_ids, v1_binding.id)
  end

  test "RecordingArchiveSettings enforces split permissions, PaperTrail audit, and secret deletion guard" do
    admin = %{
      id: "admin-archive-settings",
      role: :admin,
      permissions:
        MapSet.new([
          "settings.recording.view",
          "settings.recording.manage",
          "settings.credentials.manage",
          "settings.audit.view"
        ])
    }

    recording_only = %{
      id: "operator-recording-only",
      role: :operator,
      permissions: MapSet.new(["settings.recording.view", "settings.recording.manage"])
    }

    # Code defaults apply before any singleton row exists (normal local-only state).
    assert {:ok, initial} = RecordingArchiveSettings.get_settings(actor: recording_only)
    assert initial.id == "deployment"
    assert initial.archive_enabled == false
    assert is_nil(initial.active_archive_binding_id)

    assert {:ok, initial_overview} = RecordingArchiveSettings.get_overview(actor: recording_only)
    assert initial_overview.storage_mode == :local_only
    assert initial_overview.archive_ready? == false
    assert is_nil(initial_overview.unavailable_reason)

    slug = "settings-#{System.unique_integer([:positive])}"

    {:ok, binding} =
      ArchiveDestinations.register_operator(
        %{
          name: slug,
          endpoint: "https://objects.example.com",
          region: "example-1",
          bucket: "example-archive",
          namespace: "recordings/v1"
        },
        actor: admin
      )

    writer = create_s3_secret("Writer S3")
    reader = create_s3_secret("Reader S3")
    non_s3 = create_non_s3_secret("Non-S3 Token")

    # Split-permission user cannot set writer_credential_secret_id.
    assert {:error, split_err} =
             RecordingArchiveSettings.save_settings(
               %{writer_credential_secret_id: writer.id},
               actor: recording_only
             )

    assert Exception.message(split_err) =~ "settings.credentials.manage"

    # Admin cannot select a non-s3_compatible credential.
    assert {:error, bad_provider_err} =
             RecordingArchiveSettings.save_settings(
               %{writer_credential_secret_id: non_s3.id},
               actor: admin
             )

    assert Exception.message(bad_provider_err) =~ "s3_compatible"

    # Admin saves active destination + writer/reader credentials.
    assert {:ok, saved} =
             RecordingArchiveSettings.save_settings(
               %{
                 active_archive_binding_id: binding.id,
                 writer_credential_secret_id: writer.id,
                 reader_credential_secret_id: reader.id,
                 archive_enabled: false
               },
               actor: admin
             )

    assert saved.id == "deployment"
    assert saved.active_archive_binding_id == binding.id
    assert saved.writer_credential_secret_id == writer.id
    assert saved.reader_credential_secret_id == reader.id

    # Split-permission user CAN toggle archive_enabled without changing credentials
    # and can read redacted credential names via get_overview/1.
    assert {:ok, toggled} =
             RecordingArchiveSettings.save_settings(
               %{archive_enabled: true},
               actor: recording_only
             )

    assert toggled.archive_enabled == true

    assert {:ok, overview} = RecordingArchiveSettings.get_overview(actor: recording_only)
    assert overview.storage_mode == :local_and_archive
    assert overview.archive_ready? == true
    assert overview.writer_credential.name == writer.name
    assert overview.reader_credential.name == reader.name

    # AuditHistory includes RecordingArchiveSettings PaperTrail versions with actor attribution.
    entries =
      AuditHistory.list_recent(
        actor: admin,
        resource_types: [RecordingArchiveSettings],
        limit: 10
      )

    assert length(entries) >= 2
    assert Enum.all?(entries, &(&1.resource == RecordingArchiveSettings))

    # CredentialUsage reports both slots and GuardCredentialDestroy refuses deletion.
    assert {:ok, writer_usage} = CredentialUsage.for_secret(writer.id, actor: admin)

    assert writer_usage.consumers == [
             %Consumer{
               kind: :recording_archive_settings,
               id: "deployment",
               label: "Camera archive (writer)",
               slot: :writer
             }
           ]

    assert {:error, delete_err} =
             writer
             |> Ash.Changeset.for_destroy(:destroy_permanently, %{confirm_secret_id: writer.id})
             |> Ash.destroy(actor: admin)

    assert Exception.message(delete_err) =~ "credential_in_use"
  end

  test "NVRArchiveReceipt is append-only, idempotent, refuses conflicts, and restricts FK deletion" do
    system = SystemActor.system(:nvr_receipt_test)
    viewer = %{id: "viewer-1", role: :admin, permissions: MapSet.new(["settings.recording.view"])}

    {:ok, binding} =
      ArchiveDestinations.register_operator(
        %{
          name: "receipts-#{System.unique_integer([:positive])}",
          endpoint: "https://objects.example.com",
          region: "example-1",
          bucket: "example-archive",
          namespace: "recordings/v1"
        },
        actor: system
      )

    block_key = String.duplicate("e", 64)

    receipt_bytes =
      Jason.encode!(%{
        "storage_id" => @storage_id_primary,
        "block_key" => block_key,
        "destination_sha256" => binding.destination_sha256,
        "verified_at_ms" => 1_763_200_010_000,
        "objects" => [
          %{
            "name" => "init.mp4",
            "key" => "recordings/v1/#{@storage_id_primary}/#{block_key}/init.mp4",
            "length" => 2048,
            "sha256" => String.duplicate("1", 64),
            "etag" => "\"etag-1\""
          }
        ]
      })

    assert {:ok, first} = NVRArchiveReceipt.record(binding.id, receipt_bytes, actor: system)
    assert first.storage_id == @storage_id_primary
    assert first.block_key == block_key
    assert first.archive_binding_id == binding.id
    assert first.destination_sha256 == binding.destination_sha256
    assert is_nil(first.recording_block_id)

    # Identical bytes return the existing row idempotently.
    assert {:ok, retry} = NVRArchiveReceipt.record(binding.id, receipt_bytes, actor: system)
    assert retry.id == first.id
    assert retry.recorded_at == first.recorded_at

    # Differing bytes for the same (storage_id, block_key, archive_binding_id) are refused and logged.
    conflicting_bytes =
      Jason.encode!(%{
        "storage_id" => @storage_id_primary,
        "block_key" => block_key,
        "destination_sha256" => binding.destination_sha256,
        "verified_at_ms" => 1_763_200_099_000,
        "objects" => [
          %{
            "name" => "init.mp4",
            "key" => "recordings/v1/#{@storage_id_primary}/#{block_key}/init.mp4",
            "length" => 4096,
            "sha256" => String.duplicate("2", 64),
            "etag" => "\"etag-2\""
          }
        ]
      })

    log =
      capture_log(fn ->
        assert {:error, err} =
                 NVRArchiveReceipt.record(binding.id, conflicting_bytes, actor: system)

        assert Exception.message(err) =~ "conflicts"
      end)

    assert log =~ "NVR archive receipt conflict"

    # Retained row is untouched and readable under settings.recording.view.
    assert {:ok, [retained]} = Ash.read(NVRArchiveReceipt, actor: viewer)
    assert retained.id == first.id
    assert retained.receipt_bytes == receipt_bytes

    # Receipt version 2 persists per-object version_id (both string and nil) cleanly under
    # camera_nvr_archive_receipts_bounds without stripping version_id.
    v2_block_key = String.duplicate("f", 64)

    v2_receipt_bytes =
      Jason.encode!(%{
        "version" => 2,
        "storage_id" => @storage_id_primary,
        "block_key" => v2_block_key,
        "destination_sha256" => binding.destination_sha256,
        "verified_at_ms" => 1_763_200_020_000,
        "objects" => [
          %{
            "name" => "init.mp4",
            "key" => "recordings/v1/#{@storage_id_primary}/#{v2_block_key}/init.mp4",
            "length" => 2048,
            "sha256" => String.duplicate("3", 64),
            "etag" => "\"etag-v2-init\"",
            "version_id" => "synth-ver-0001"
          },
          %{
            "name" => "media.m4s",
            "key" => "recordings/v1/#{@storage_id_primary}/#{v2_block_key}/media.m4s",
            "length" => 8192,
            "sha256" => String.duplicate("4", 64),
            "etag" => "\"etag-v2-media\"",
            "version_id" => nil
          }
        ]
      })

    assert {:ok, v2_recorded} =
             NVRArchiveReceipt.record(binding.id, v2_receipt_bytes, actor: system)

    assert {:ok, [v2_reloaded]} =
             NVRArchiveReceipt
             |> Ash.Query.filter(id == ^v2_recorded.id)
             |> Ash.read(actor: viewer)

    assert [v2_init, v2_media] = v2_reloaded.objects
    assert v2_init["version_id"] == "synth-ver-0001"
    assert Map.fetch(v2_media, "version_id") == {:ok, nil}

    # Resource exposes no update or destroy actions.
    action_types =
      NVRArchiveReceipt
      |> Ash.Resource.Info.actions()
      |> Enum.map(& &1.type)
      |> Enum.uniq()
      |> Enum.sort()

    assert action_types == [:create, :read]

    # Database restrictive FK prevents deleting a referenced ArchiveBinding.
    assert_raise Postgrex.Error, fn ->
      SQL.query!(
        Repo,
        "DELETE FROM platform.camera_archive_bindings WHERE id = $1",
        [Ecto.UUID.dump!(binding.id)]
      )
    end
  end

  test "RecordingOperation allows one terminal transition and marks expired running rows outcome_unknown" do
    system = SystemActor.system(:nvr_operation_test)

    viewer = %{
      id: "viewer-op",
      role: :admin,
      permissions: MapSet.new(["settings.recording.view"])
    }

    now = DateTime.utc_now()

    assert {:ok, expired_running} =
             RecordingOperation.start(
               %{
                 kind: :capture,
                 actor_id: "admin-1",
                 member_name: "serviceradar-nvr-0",
                 storage_id: @storage_id_primary,
                 started_at: DateTime.shift(now, minute: -1),
                 deadline_at: DateTime.shift(now, second: -5)
               },
               actor: system
             )

    assert {:ok, loaded_expired} = RecordingOperation.get_by_id(expired_running.id, actor: viewer)
    assert loaded_expired.state == :running
    assert loaded_expired.effective_state == :outcome_unknown

    assert {:ok, active_op} =
             RecordingOperation.start(
               %{
                 kind: :destination_test,
                 actor_id: "admin-1",
                 member_name: "serviceradar-nvr-0",
                 started_at: now,
                 deadline_at: DateTime.shift(now, minute: 1)
               },
               actor: system
             )

    assert {:ok, loaded_active} = RecordingOperation.get_by_id(active_op.id, actor: viewer)
    assert loaded_active.effective_state == :running

    # First terminal transition succeeds.
    assert {:ok, completed} =
             RecordingOperation.complete(
               active_op,
               %{state: :succeeded, result_summary: %{"stage" => "readback_verified"}},
               actor: system
             )

    assert completed.state == :succeeded
    assert completed.finished_at

    # Second terminal transition is refused.
    assert {:error, _} =
             RecordingOperation.complete(
               completed,
               %{state: :failed, error_class: "late_overwrite"},
               actor: system
             )
  end

  test "RecordingBlocks.operator_page/3 returns newest-first keyset pages of 25 with projected fields only" do
    ctx = create_camera_with_blocks(28)

    viewer = %{
      id: "viewer-blocks",
      role: :admin,
      permissions: MapSet.new(["settings.recording.view"])
    }

    assert {:ok, %Keyset{} = page1} =
             RecordingBlocks.operator_page(ctx.source.id, [], actor: viewer)

    assert length(page1.results) == 25
    assert page1.more? == true

    first_row = hd(page1.results)
    assert is_binary(first_row.block_key)
    assert first_row.state == :open_local
    assert match?(%Ash.NotLoaded{}, first_row.descriptor)
    assert match?(%Ash.NotLoaded{}, first_row.upload_token)

    after_cursor = List.last(page1.results).__metadata__.keyset

    assert {:ok, %Keyset{} = page2} =
             RecordingBlocks.operator_page(ctx.source.id, after_cursor, actor: viewer)

    assert length(page2.results) == 3
    assert page2.more? == false

    all_ids = Enum.map(page1.results ++ page2.results, & &1.id)
    assert length(Enum.uniq(all_ids)) == 28

    # Optional storage_ids filter and scope.permissions propagation work without explicit actor:.
    scoped_viewer = %{
      user: %{id: "viewer-scoped", role: :operator},
      permissions: MapSet.new(["settings.recording.view"])
    }

    assert {:ok, %Keyset{} = filtered} =
             RecordingBlocks.operator_page(
               ctx.source.id,
               [storage_ids: [@storage_id_secondary]],
               scope: scoped_viewer
             )

    assert length(filtered.results) == 3
    assert Enum.all?(filtered.results, &(&1.storage_id == @storage_id_secondary))
  end

  test "E1 retention settings persist confirmations, enforce SQL check & FK constraints, and compute live usage_summary/1" do
    system = SystemActor.system(:nvr_retention_integration_test)

    admin = %{
      id: "admin-retention-db",
      role: :admin,
      permissions:
        MapSet.new([
          "settings.recording.view",
          "settings.recording.manage",
          "settings.credentials.manage"
        ])
    }

    recording_only = %{
      id: "operator-retention-db",
      role: :operator,
      permissions: MapSet.new(["settings.recording.view", "settings.recording.manage"])
    }

    slug = "ret-db-#{System.unique_integer([:positive])}"

    {:ok, binding} =
      ArchiveDestinations.register_operator(
        %{
          name: slug,
          endpoint: "https://objects.example.com",
          region: "example-1",
          bucket: "example-archive",
          namespace: "recordings/v1"
        },
        actor: admin
      )

    writer = create_s3_secret("Retention Writer S3")
    retention = create_s3_secret("Retention Delete S3")

    # Split-permission operator cannot set retention_credential_secret_id.
    assert {:error, split_err} =
             RecordingArchiveSettings.save_settings(
               %{retention_credential_secret_id: retention.id},
               actor: recording_only
             )

    assert Exception.message(split_err) =~ "settings.credentials.manage"

    t_confirm = ~U[2026-11-16 14:00:00.123456Z]

    # Save full E1 settings including shorter archive retention than max_local_age (advisory warning, accepted)
    assert {:ok, saved} =
             RecordingArchiveSettings.save_settings(
               %{
                 active_archive_binding_id: binding.id,
                 writer_credential_secret_id: writer.id,
                 retention_credential_secret_id: retention.id,
                 archive_enabled: true,
                 local_high_water_percent: 88,
                 local_low_water_percent: 75,
                 max_local_age_mode: :limited,
                 max_local_age_seconds: 172_800,
                 local_window_alert_mode: :disabled,
                 local_window_alert_seconds: nil,
                 local_only_full_policy: :overwrite_oldest,
                 local_only_target_mode: :none,
                 local_only_retention_target_seconds: nil,
                 local_only_max_age_mode: :limited,
                 local_only_max_age_seconds: 604_800,
                 archive_retention_mode: :limited,
                 archive_retention_days: 1,
                 object_budget_mode: :limited,
                 object_budget_bytes: 10_737_418_240,
                 object_high_water_percent: 92,
                 object_low_water_percent: 82,
                 object_capacity_policy: :reap_oldest
               },
               actor: admin,
               now: t_confirm
             )

    assert saved.retention_credential_secret_id == retention.id
    assert saved.local_only_full_policy == :overwrite_oldest
    assert saved.local_only_full_policy_confirmed_by_id == "admin-retention-db"
    assert saved.local_only_full_policy_confirmed_at == t_confirm
    assert saved.object_capacity_policy == :reap_oldest
    assert saved.object_capacity_policy_confirmed_by_id == "admin-retention-db"
    assert saved.object_capacity_policy_confirmed_at == t_confirm
    assert RecordingArchiveSettings.shorter_archive_than_local?(saved) == true

    # Updating unrelated fields preserves existing confirmation actor & timestamp.
    assert {:ok, preserved} =
             RecordingArchiveSettings.save_settings(
               %{local_high_water_percent: 90},
               actor: recording_only,
               now: DateTime.shift(t_confirm, minute: 5)
             )

    assert preserved.local_only_full_policy_confirmed_by_id == "admin-retention-db"
    assert preserved.local_only_full_policy_confirmed_at == t_confirm
    assert preserved.object_capacity_policy_confirmed_by_id == "admin-retention-db"
    assert preserved.object_capacity_policy_confirmed_at == t_confirm

    # CredentialUsage + GuardCredentialDestroy + Postgres restrictive FK protect retention secret.
    assert {:ok, ret_usage} = CredentialUsage.for_secret(retention.id, actor: admin)

    assert ret_usage.consumers == [
             %Consumer{
               kind: :recording_archive_settings,
               id: "deployment",
               label: "Camera archive (retention)",
               slot: :retention
             }
           ]

    assert {:error, guard_err} =
             retention
             |> Ash.Changeset.for_destroy(:destroy_permanently, %{confirm_secret_id: retention.id})
             |> Ash.destroy(actor: admin)

    assert Exception.message(guard_err) =~ "credential_in_use"

    assert_constraint_violation(
      "camera_archive_settings_retention_secret_fkey",
      "DELETE FROM platform.network_credential_secrets WHERE id = $1",
      [Ecto.UUID.dump!(retention.id)]
    )

    # Verify every SQL CHECK constraint rejects invalid mode+value, watermark, and confirmation states.
    for {constraint_name, set_sql} <- [
          {"camera_archive_settings_local_watermarks",
           "local_high_water_percent = 85, local_low_water_percent = 81"},
          {"camera_archive_settings_max_local_age",
           "max_local_age_mode = 'unlimited', max_local_age_seconds = 86400"},
          {"camera_archive_settings_max_local_age",
           "max_local_age_mode = 'limited', max_local_age_seconds = NULL"},
          {"camera_archive_settings_local_window_alert",
           "local_window_alert_mode = 'enabled', local_window_alert_seconds = NULL"},
          {"camera_archive_settings_local_only_full_policy",
           "local_only_full_policy = 'overwrite_oldest', local_only_full_policy_confirmed_by_id = NULL"},
          {"camera_archive_settings_local_only_full_policy",
           "local_only_full_policy = NULL, local_only_full_policy_confirmed_by_id = 'dangling-actor'"},
          {"camera_archive_settings_local_only_target",
           "local_only_target_mode = 'target', local_only_retention_target_seconds = NULL"},
          {"camera_archive_settings_local_only_max_age",
           "local_only_max_age_mode = 'unlimited', local_only_max_age_seconds = 3600"},
          {"camera_archive_settings_local_only_max_age",
           "local_only_max_age_mode = 'limited', local_only_max_age_seconds = NULL"},
          {"camera_archive_settings_archive_retention",
           "archive_retention_mode = 'unlimited', archive_retention_days = 30"},
          {"camera_archive_settings_archive_retention",
           "archive_retention_mode = 'limited', archive_retention_days = NULL"},
          {"camera_archive_settings_object_budget",
           "object_budget_mode = 'limited', object_budget_bytes = 1024"},
          {"camera_archive_settings_object_watermarks",
           "object_high_water_percent = 96, object_low_water_percent = 80"},
          {"camera_archive_settings_object_capacity_policy",
           "object_budget_mode = 'limited', object_capacity_policy = NULL, object_capacity_policy_confirmed_by_id = NULL, object_capacity_policy_confirmed_at = NULL"}
        ] do
      assert_constraint_violation(
        constraint_name,
        "UPDATE platform.camera_recording_archive_settings SET #{set_sql} WHERE id = 'deployment'",
        []
      )
    end

    # Insert real NVRArchiveReceipt and RecordingBlock rows and verify usage_summary/1 end-to-end.
    _ctx = create_camera_with_blocks(6)
    now_ms = DateTime.to_unix(DateTime.utc_now(), :millisecond)

    for {idx, len_a, len_b, age_ms} <- [
          {1, 1_048_576, 4_194_304, 3_600_000},
          {2, 524_288, 2_097_152, 172_800_000}
        ] do
      bkey =
        :sha256
        |> :crypto.hash("ret-summary-#{slug}-#{idx}")
        |> Base.encode16(case: :lower)

      bytes =
        Jason.encode!(%{
          "version" => 2,
          "storage_id" => @storage_id_primary,
          "block_key" => bkey,
          "destination_sha256" => binding.destination_sha256,
          "verified_at_ms" => now_ms - age_ms,
          "objects" => [
            %{
              "name" => "init.mp4",
              "key" => "recordings/v1/#{@storage_id_primary}/#{bkey}/init.mp4",
              "length" => len_a,
              "sha256" => String.duplicate("a", 64),
              "etag" => "\"etag-a-#{idx}\""
            },
            %{
              "name" => "media.m4s",
              "key" => "recordings/v1/#{@storage_id_primary}/#{bkey}/media.m4s",
              "length" => len_b,
              "sha256" => String.duplicate("b", 64),
              "etag" => "\"etag-b-#{idx}\""
            }
          ]
        })

      assert {:ok, _} = NVRArchiveReceipt.record(binding.id, bytes, actor: system)
    end

    # No catalog entry describes these receipts, so the daily recount finds them.
    assert {:ok, [%{bytes: 7_864_320}]} = ArchiveTotals.recount_uncataloged()

    assert {:ok, summary} = RetentionCalculator.usage_summary(actor: recording_only)
    assert summary.archive.archive_used_bytes == 7_864_320
    assert summary.archive.archived_block_count == 2
    assert summary.archive.archived_object_count == 4
    assert summary.object_retention_enforced? == true
    assert summary.shorter_archive_than_local? == true
    assert summary.object_projection.object_budget_mode == :limited
    assert summary.archive.same_bucket_binding_count == 1
    assert summary.archive.other_buckets_used_bytes == 0

    # C3a + B.3: Register a second binding on the SAME {endpoint, bucket} (new prefix) and a
    # third binding on a DIFFERENT bucket, activate the second same-bucket binding, and verify:
    # 1. freeze_and_catalog/6 assigns archive_state = :pending with active_archive_binding_id
    #    for local_and_archive policies, and :not_required for local_only policies (PD8);
    # 2. usage_summary/1 sums retained bytes across BOTH same-bucket bindings, queued uploads apart, and
    #    reports the different bucket separately in other_buckets / other_buckets_used_bytes.
    {:ok, same_bucket_v2} =
      ArchiveDestinations.register_operator(
        %{
          name: "#{slug}-v2",
          endpoint: "https://objects.example.com",
          region: "example-1",
          bucket: "example-archive",
          namespace: "recordings/v2"
        },
        actor: admin
      )

    {:ok, other_bucket_binding} =
      ArchiveDestinations.register_operator(
        %{
          name: "#{slug}-other",
          endpoint: "https://objects.example.com",
          region: "example-1",
          bucket: "example-other-bucket",
          namespace: "recordings/v1"
        },
        actor: admin
      )

    other_bkey =
      :sha256
      |> :crypto.hash("ret-other-bucket-#{slug}")
      |> Base.encode16(case: :lower)

    other_receipt_bytes =
      Jason.encode!(%{
        "version" => 2,
        "storage_id" => @storage_id_primary,
        "block_key" => other_bkey,
        "destination_sha256" => other_bucket_binding.destination_sha256,
        "verified_at_ms" => now_ms - 600_000,
        "objects" => [
          %{
            "name" => "media.m4s",
            "key" => "recordings/v1/#{@storage_id_primary}/#{other_bkey}/media.m4s",
            "length" => 3_145_728,
            "sha256" => String.duplicate("c", 64),
            "etag" => "\"etag-other-1\""
          }
        ]
      })

    assert {:ok, _} =
             NVRArchiveReceipt.record(other_bucket_binding.id, other_receipt_bytes, actor: system)

    assert {:ok, _} =
             RecordingArchiveSettings.save_settings(
               %{active_archive_binding_id: same_bucket_v2.id, archive_enabled: true},
               actor: admin
             )

    gate_dir =
      Path.join(System.tmp_dir!(), "nvr-ret-cat-#{System.unique_integer([:positive])}")

    File.mkdir_p!(gate_dir)
    on_exit(fn -> File.rm_rf!(gate_dir) end)
    _recovery = Fixtures.recording_recovery_gate(gate_dir)

    live_ctx = Fixtures.context()
    {:ok, live_relay} = Fixtures.open(live_ctx)
    {:ok, live_relay} = Fixtures.activate(live_ctx, live_relay)
    live_owner = Fixtures.owner(live_ctx)

    clock = %{
      "clock_epoch" => "invented-ret-clock",
      "timebase" => 90_000,
      "dts_source" => "pts_no_reordering",
      "utc_mapping" => "unknown"
    }

    {:ok, live_claim} =
      RecorderOwnership.acquire(
        live_owner,
        Ecto.UUID.generate(),
        live_relay.media_ingest_id,
        @storage_id_primary,
        30_000,
        live_ctx.opts
      )

    {:ok, b_archived} =
      RecorderOwnership.reserve_block(live_owner, live_claim, clock, live_ctx.opts)

    {:ok, b_local_only} =
      RecorderOwnership.reserve_block(live_owner, live_claim, clock, live_ctx.opts)

    t_recv = DateTime.shift(DateTime.utc_now(), minute: -2)

    assert {:ok, %RecordingCatalogEntry{} = cat_pending} =
             RecordingBlocks.freeze_and_catalog(
               live_owner,
               live_claim,
               b_archived,
               Fixtures.recording_descriptor(b_archived),
               %{first_unit_pts: 0, first_unit_received_at: t_recv},
               live_ctx.opts
             )

    assert cat_pending.archive_state == :pending
    assert cat_pending.archive_binding_id == same_bucket_v2.id

    assert {:ok, %RecordingCatalogEntry{} = cat_local_only} =
             RecordingBlocks.freeze_and_catalog(
               live_owner,
               live_claim,
               b_local_only,
               Fixtures.recording_descriptor(b_local_only),
               %{
                 first_unit_pts: 90_000,
                 first_unit_received_at: DateTime.shift(t_recv, second: 1),
                 policy_storage: :local_only
               },
               live_ctx.opts
             )

    assert cat_local_only.archive_state == :not_required
    assert is_nil(cat_local_only.archive_binding_id)

    assert {:ok, [%{bytes: 3_145_728}]} = ArchiveTotals.recount_uncataloged()
    assert {:ok, multi_summary} = RetentionCalculator.usage_summary(actor: recording_only)
    assert multi_summary.archive.same_bucket_binding_count == 2
    assert multi_summary.archive.uploads_in_flight_bytes == 3
    # Old generation same-bucket receipts; the new generation's pending upload is reported apart
    assert multi_summary.archive.archive_used_bytes == 7_864_320
    assert multi_summary.archive.other_buckets_count == 1
    assert multi_summary.archive.other_buckets_used_bytes == 3_145_728

    assert [%{bucket: "example-other-bucket", used_bytes: 3_145_728}] =
             multi_summary.archive.other_buckets

    # Clearing local_only_full_policy clears confirmation actor and timestamp cleanly.
    assert {:ok, cleared} =
             RecordingArchiveSettings.save_settings(
               %{local_only_full_policy: nil},
               actor: admin
             )

    assert is_nil(cleared.local_only_full_policy)
    assert is_nil(cleared.local_only_full_policy_confirmed_by_id)
    assert is_nil(cleared.local_only_full_policy_confirmed_at)
  end

  test "C.2 & C.19: RecordingHold writes AshPaperTrail AuditHistory versions and populates real held/non-reapable bytes in RetentionCalculator.usage_summary/1" do
    gate_dir =
      Path.join(System.tmp_dir!(), "nvr-holds-cat-#{System.unique_integer([:positive])}")

    File.mkdir_p!(gate_dir)
    on_exit(fn -> File.rm_rf!(gate_dir) end)
    _recovery = Fixtures.recording_recovery_gate(gate_dir)

    system_opts = [actor: SystemActor.system(:nvr_holds_usage_test)]
    ctx = Fixtures.context()
    {:ok, relay} = Fixtures.open(ctx)
    {:ok, relay} = Fixtures.activate(ctx, relay)
    owner = Fixtures.owner(ctx)

    {:ok, claim} =
      RecorderOwnership.acquire(
        owner,
        Ecto.UUID.generate(),
        relay.media_ingest_id,
        @storage_id_primary,
        30_000,
        system_opts
      )

    clock = %{
      "clock_epoch" => "holds-usage-clock",
      "timebase" => 90_000,
      "dts_source" => "pts_no_reordering",
      "utc_mapping" => "unknown"
    }

    admin = %{
      id: "admin-holds-audit",
      role: :admin,
      permissions:
        MapSet.new([
          "devices.view",
          "devices.cameras.recordings.view",
          "devices.cameras.recordings.hold",
          "settings.recording.view",
          "settings.recording.manage",
          "settings.recording.operate",
          "settings.audit.view"
        ])
    }

    cache_actor!(admin)

    slug = "holds-bucket-#{System.unique_integer([:positive])}"

    assert {:ok, binding} =
             ArchiveDestinations.register_operator(
               %{
                 name: slug,
                 endpoint: "https://objects.example.com",
                 region: "example-1",
                 bucket: "holds-summary-#{slug}",
                 namespace: "nvr/v1"
               },
               actor: admin
             )

    assert {:ok, _} =
             RecordingArchiveSettings.save_settings(
               %{
                 active_archive_binding_id: binding.id,
                 archive_enabled: true,
                 local_only_full_policy: :overwrite_oldest
               },
               actor: admin
             )

    now = ~U[2026-11-16 17:00:00.000000Z]
    t1 = DateTime.shift(now, minute: -10)
    t2 = DateTime.shift(now, minute: -5)

    # Block A: archive-verified (pins :archive -> 4_200_000 object bytes; local media_bytes NOT local-pinned!)
    assert {:ok, block_a} = RecorderOwnership.reserve_block(owner, claim, clock, system_opts)
    desc_a = recording_descriptor_with_length(block_a, 4_000_000)

    assert {:ok, entry_a} =
             RecordingBlocks.freeze_and_catalog(
               owner,
               claim,
               block_a,
               desc_a,
               %{
                 first_unit_pts: 0,
                 first_unit_received_at: t1,
                 policy_storage: :local_and_archive
               },
               system_opts
             )

    receipt_json =
      Jason.encode!(%{
        "version" => 2,
        "storage_id" => @storage_id_primary,
        "block_key" => block_a.block_key,
        "destination_sha256" => binding.destination_sha256,
        "verified_at_ms" => DateTime.to_unix(now, :millisecond),
        "objects" => [
          %{
            "name" => "media.m4s",
            "key" => "nvr/v1/#{@storage_id_primary}/#{block_a.block_key}/media.m4s",
            "length" => 4_200_000,
            "sha256" => String.duplicate("1", 64),
            "etag" => "\"etag-hold-a\""
          }
        ]
      })

    assert {:ok, receipt_a} =
             NVRArchiveReceipt.record(binding.id, receipt_json,
               actor: SystemActor.system(:nvr_holds_usage_test),
               authorize?: true
             )

    assert {:ok, %{entry: entry_a_ver}} =
             RecordingHolds.mark_archive_verified_and_move_pin(
               entry_a.id,
               %{
                 archive_binding_id: binding.id,
                 nvr_archive_receipt_id: receipt_a.id,
                 archived_at: receipt_a.verified_at
               },
               actor: admin
             )

    assert entry_a_ver.archive_state == :verified

    # Block B: local-only (pins :local -> 2_500_000 media_bytes under overwrite_oldest -> P4!)
    assert {:ok, block_b} = RecorderOwnership.reserve_block(owner, claim, clock, system_opts)
    desc_b = recording_descriptor_with_length(block_b, 2_500_000)

    assert {:ok, entry_b} =
             RecordingBlocks.freeze_and_catalog(
               owner,
               claim,
               block_b,
               desc_b,
               %{
                 first_unit_pts: 900_000,
                 first_unit_received_at: t2,
                 policy_storage: :local_only
               },
               system_opts
             )

    assert entry_b.archive_state == :not_required

    # Place hold covering both Block A and Block B:
    assert {:ok, hold} =
             RecordingHolds.place_hold(
               %{
                 camera_source_id: ctx.source.id,
                 start_us: DateTime.to_unix(t1, :microsecond) - 1_000_000,
                 end_us: DateTime.to_unix(t2, :microsecond) + 5_000_000,
                 kind: :investigation,
                 reason: "preserve real CNPG camera footage"
               },
               actor: admin,
               now: now
             )

    assert {:ok, summary} = RetentionCalculator.usage_summary(actor: admin, now: now)
    assert summary.holds.active_hold_count >= 1
    assert summary.archive.held_archive_bytes == 4_200_000
    assert summary.object_projection.non_reapable_bytes >= 4_200_000
    assert summary.local_blocks.held_local_pinned_bytes >= 2_500_000
    assert summary.local_projection.pinned_bytes >= 2_500_000

    assert {:ok, report} = ArchiveStorageReport.load(actor: admin, now: now)
    assert report.stored_bytes == 4_200_000
    assert report.pinned_bytes == 4_200_000
    assert DateTime.compare(report.oldest_recorded_at, t1) == :eq

    assert List.last(report.days) == %{
             date: ~D[2026-11-16],
             added_bytes: 4_200_000,
             removed_bytes: 0
           }

    # Release hold and verify AuditHistory surfaces both create (:accept) and update (:release) versions!
    assert {:ok, _released} =
             RecordingHolds.release_hold(
               hold.id,
               %{release_reason: "audit verified"},
               actor: admin,
               now: DateTime.shift(now, second: 30)
             )

    # No camera records here, so only footage kept without a time limit stays.
    credential_admin =
      Map.update!(admin, :permissions, &MapSet.put(&1, "settings.credentials.manage"))

    delete_credential = create_s3_secret("Storage Report Delete S3")

    for {mode, days, expected} <- [{:limited, 30, 0}, {:unlimited, nil, 4_200_000}] do
      assert {:ok, _} =
               RecordingArchiveSettings.save_settings(
                 %{
                   retention_credential_secret_id: delete_credential.id,
                   archive_retention_mode: mode,
                   archive_retention_days: days
                 },
                 actor: credential_admin
               )

      assert {:ok, report} = ArchiveStorageReport.load(actor: admin, now: now)
      assert report.pinned_bytes == 0
      assert report.expected_bytes == expected
      assert report.object_retention_enforced?
    end

    delete_credential
    |> Ash.Changeset.for_update(:disable_rotation, %{}, system_opts)
    |> Ash.update!(system_opts)

    assert {:ok, report} = ArchiveStorageReport.load(actor: admin, now: now)
    refute report.object_retention_enforced?

    audit_entries =
      AuditHistory.list_recent(
        actor: admin,
        resource_types: [RecordingHold],
        limit: 10
      )

    hold_versions =
      Enum.filter(audit_entries, &(to_string(&1.version.version_source_id) == hold.id))

    assert length(hold_versions) == 2
    assert Enum.map(hold_versions, & &1.version.version_action_type) == [:update, :create]
  end

  test "A.2.1: CameraRecordingPolicy enforces CRUD, atomic policy_revision, relay_eligible profile validation, SQL CHECK/FK constraints, what_if_preview/2, and PaperTrail AuditHistory" do
    Fixtures.preserve_recording_control()
    gate_dir = Path.join(System.tmp_dir!(), "nvr-policy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(gate_dir)
    on_exit(fn -> File.rm_rf!(gate_dir) end)
    Fixtures.recording_recovery_gate(gate_dir)

    ctx = Fixtures.context()
    other_ctx = Fixtures.context()

    {:ok, sub_profile} =
      StreamProfile.create_profile(
        %{
          camera_source_id: ctx.source.id,
          profile_name: "sub-low",
          relay_eligible: true,
          metadata: %{"observed_bitrate_bps" => 512_000}
        },
        ctx.opts
      )

    {:ok, ineligible_profile} =
      StreamProfile.create_profile(
        %{
          camera_source_id: ctx.source.id,
          profile_name: "snapshot-only",
          relay_eligible: false
        },
        ctx.opts
      )

    admin = %{
      id: "admin-policy-test",
      role: :admin,
      permissions:
        MapSet.new([
          "settings.recording.view",
          "settings.recording.manage",
          "settings.audit.view"
        ])
    }

    viewer = %{
      id: "viewer-policy-test",
      role: :viewer,
      permissions: MapSet.new(["settings.recording.view"])
    }

    # Viewer cannot save policies
    assert {:error, %Ash.Error.Forbidden{}} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: sub_profile.id,
                 mode: :off
               },
               actor: viewer
             )

    # Non-relay-eligible and wrong-camera profiles rejected
    assert {:error, ineligible_err} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ineligible_profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-0"
               },
               actor: admin
             )

    assert Exception.message(ineligible_err) =~ "relay-eligible"

    assert {:error, wrong_cam_err} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: other_ctx.profile.id,
                 mode: :off
               },
               actor: admin
             )

    assert Exception.message(wrong_cam_err) =~ "does not belong"

    # Create continuous policy -> policy_revision == 1
    assert {:ok, created} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: sub_profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-0",
                 storage: :local_and_archive,
                 archive_retention_override_mode: :limited,
                 archive_retention_days_override: 14
               },
               actor: admin
             )

    assert created.policy_revision == 1
    assert created.mode == :continuous
    assert created.nvr_member == "nvr-0"
    assert created.archive_retention_override_mode == :limited
    assert created.archive_retention_days_override == 14

    # Subsequent saves atomically increment policy_revision (1 -> 2 -> 3) as A3 assignment transitions
    assert {:ok, rev2} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: sub_profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-1",
                 storage: :local_and_archive,
                 archive_retention_override_mode: :unlimited
               },
               actor: admin
             )

    assert rev2.id == created.id
    assert rev2.policy_revision == 2
    assert rev2.nvr_member == "nvr-1"
    assert rev2.archive_retention_override_mode == :unlimited
    assert is_nil(rev2.archive_retention_days_override)

    assert {:ok, rev3} =
             CameraRecordingPolicies.save_policy(
               %{
                 id: created.id,
                 mode: :off,
                 nvr_member: nil,
                 archive_retention_override_mode: :inherit
               },
               actor: admin
             )

    assert rev3.policy_revision == 3
    assert rev3.mode == :off
    assert is_nil(rev3.nvr_member)

    # Re-enable continuous for RetentionCalculator + what_if_preview check
    assert {:ok, active_pol} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: sub_profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-0",
                 storage: :local_and_archive,
                 archive_retention_override_mode: :limited,
                 archive_retention_days_override: 10
               },
               actor: admin
             )

    assert active_pol.policy_revision == 4

    assert {:ok, listed} = CameraRecordingPolicies.list_policies(actor: viewer)
    assert Enum.any?(listed, &(&1.id == active_pol.id and &1.policy_revision == 4))

    assert {:ok, preview} =
             CameraRecordingPolicies.what_if_preview(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-0",
                 storage: :local_and_archive,
                 nominal_bitrate_bps: 4_000_000
               },
               actor: viewer,
               local_budget_bytes: 20_000_000_000
             )

    assert preview.projected_sessions >= 2
    assert preview.projected_blocks_per_day > 3_400

    # Restrictive FK prevents deleting referenced camera_stream_profiles
    assert_constraint_violation(
      "camera_recording_policies_stream_profile_fkey",
      "DELETE FROM platform.camera_stream_profiles WHERE id = $1",
      [Ecto.UUID.dump!(sub_profile.id)]
    )

    # SQL CHECK constraints enforce mode+nvr_member and override_mode+days pairs directly
    assert_constraint_violation(
      "camera_recording_policies_mode_member",
      "UPDATE platform.camera_recording_policies SET mode = 'continuous', nvr_member = NULL WHERE id = $1",
      [Ecto.UUID.dump!(active_pol.id)]
    )

    assert_constraint_violation(
      "camera_recording_policies_archive_override",
      "UPDATE platform.camera_recording_policies SET archive_retention_override_mode = 'inherit', archive_retention_days_override = 10 WHERE id = $1",
      [Ecto.UUID.dump!(active_pol.id)]
    )

    # AuditHistory surfaces PaperTrail versions for CameraRecordingPolicy
    pol_audit =
      AuditHistory.list_recent(
        actor: admin,
        resource_types: [CameraRecordingPolicy],
        limit: 20
      )

    matching_versions =
      Enum.filter(pol_audit, &(to_string(&1.version.version_source_id) == active_pol.id))

    assert length(matching_versions) >= 2
  end

  test "C.13 & E.3: NVRStorageSettings enforces pinned-bytes + 32 MiB floor, SQL CHECK constraints, revision ordering, and RecordingHealth.summary/1 aggregates live CNPG state" do
    Fixtures.preserve_recording_control()

    gate_dir =
      Path.join(System.tmp_dir!(), "nvr-storage-health-#{System.unique_integer([:positive])}")

    File.mkdir_p!(gate_dir)
    on_exit(fn -> File.rm_rf!(gate_dir) end)
    Fixtures.recording_recovery_gate(gate_dir)

    system = SystemActor.system(:nvr_storage_health_test)
    system_opts = [actor: system]
    storage_id = Ecto.UUID.generate()

    on_exit(fn ->
      sid_bin = Ecto.UUID.dump!(storage_id)

      Repo.query!(
        "DELETE FROM platform.camera_nvr_storage_settings_versions WHERE version_source_id = $1",
        [sid_bin]
      )

      Repo.query!("DELETE FROM platform.camera_nvr_storage_settings WHERE storage_id = $1", [
        sid_bin
      ])
    end)

    admin = %{
      id: "admin-storage-health",
      role: :admin,
      permissions:
        MapSet.new([
          "settings.recording.view",
          "settings.recording.manage",
          "settings.recording.operate",
          "devices.cameras.recordings.hold",
          "settings.audit.view"
        ])
    }

    ctx = Fixtures.context()
    {:ok, session} = Fixtures.open(ctx)
    {:ok, session} = Fixtures.activate(ctx, session, "media-storage-health")
    owner = Fixtures.owner(ctx)

    {:ok, claim} =
      RecorderOwnership.acquire(
        owner,
        Ecto.UUID.generate(),
        session.media_ingest_id,
        storage_id,
        30_000,
        system_opts
      )

    clock = %{
      "clock_epoch" => "storage-health-clock",
      "timebase" => 90_000,
      "dts_source" => "pts_no_reordering",
      "utc_mapping" => "unknown"
    }

    {:ok, binding} =
      ArchiveDestinations.register_operator(
        %{
          name: "health-dest-#{System.unique_integer([:positive])}",
          endpoint: "https://objects.example.com",
          region: "example-1",
          bucket: "example-health-bucket",
          namespace: "nvr/v1"
        },
        actor: admin
      )

    assert {:ok, _} =
             RecordingArchiveSettings.save_settings(
               %{
                 active_archive_binding_id: binding.id,
                 archive_enabled: true,
                 local_only_full_policy: :overwrite_oldest
               },
               actor: admin
             )

    now = DateTime.utc_now()
    t1 = DateTime.shift(now, minute: -20)

    # Seal unarchived pending block (10 MiB = 10_485_760 bytes in P1!)
    assert {:ok, block_pending} =
             RecorderOwnership.reserve_block(owner, claim, clock, system_opts)

    desc_pending = recording_descriptor_with_length(block_pending, 10_485_760)

    assert {:ok, pending_entry} =
             RecordingBlocks.freeze_and_catalog(
               owner,
               claim,
               block_pending,
               desc_pending,
               %{
                 first_unit_pts: 0,
                 first_unit_received_at: t1,
                 policy_storage: :local_and_archive
               },
               system_opts
             )

    assert pending_entry.archive_state == :pending

    # Floor = 10 MiB (pinned P1) + 32 MiB (two 16 MiB reservations) = 42 MiB (44_040_192 bytes)
    pinned = NVRStorageSettings.pinned_bytes_for_storage(storage_id)
    assert pinned.total_pinned_bytes == 10_485_760
    assert pinned.min_budget_bytes == 10_485_760 + 33_554_432

    # Saving custom budget below 42 MiB is refused!
    assert {:error, floor_err} =
             NVRStorageSettings.save_storage_settings(
               storage_id,
               %{budget_mode: :custom, budget_bytes: 40_000_000},
               actor: admin
             )

    assert Exception.message(floor_err) =~ "pinned_bytes=10485760"

    # Save valid custom budget & reserve -> revision == 1, sync_state == :pending
    assert {:ok, s_rev1} =
             NVRStorageSettings.save_storage_settings(
               storage_id,
               %{
                 budget_mode: :custom,
                 budget_bytes: 500_000_000,
                 reserve_mode: :custom,
                 reserve_bytes: 100_000_000
               },
               actor: admin
             )

    assert s_rev1.revision == 1
    assert s_rev1.sync_state == :pending
    assert is_nil(s_rev1.applied_revision)

    # System marks revision 1 applied; operator then updates budget -> revision == 2, applied_revision stays 1!
    assert {:ok, s_applied} =
             s_rev1
             |> Ash.Changeset.for_update(:record_applied, %{
               applied_revision: 1,
               applied_at: now
             })
             |> Ash.update(system_opts)

    assert s_applied.sync_state == :applied
    assert s_applied.applied_revision == 1

    assert {:ok, s_rev2} =
             NVRStorageSettings.save_storage_settings(
               storage_id,
               %{budget_mode: :custom, budget_bytes: 600_000_000, reserve_mode: :install_default},
               actor: admin
             )

    assert s_rev2.revision == 2
    assert s_rev2.sync_state == :pending
    assert s_rev2.applied_revision == 1
    assert is_nil(s_rev2.reserve_bytes)

    # SQL CHECK constraints enforce custom/install_default pairs and reserve >= 64 MiB
    assert_constraint_violation(
      "camera_nvr_storage_settings_budget_pair",
      "UPDATE platform.camera_nvr_storage_settings SET budget_mode = 'install_default', budget_bytes = 100000000 WHERE storage_id = $1",
      [Ecto.UUID.dump!(storage_id)]
    )

    assert_constraint_violation(
      "camera_nvr_storage_settings_reserve_pair",
      "UPDATE platform.camera_nvr_storage_settings SET reserve_mode = 'custom', reserve_bytes = 1024 WHERE storage_id = $1",
      [Ecto.UUID.dump!(storage_id)]
    )

    # AuditHistory surfaces NVRStorageSettings versions
    storage_audit =
      AuditHistory.list_recent(
        actor: admin,
        resource_types: [NVRStorageSettings],
        limit: 10
      )

    assert Enum.count(storage_audit, &(to_string(&1.version.version_source_id) == storage_id)) >=
             2

    # Record a 24h open RecordingGap, a failed RecordingDisposition, a continuous policy, and a TripwireHealth alert!
    now_us = DateTime.to_unix(now, :microsecond)

    assert {:ok, _gap} =
             RecordingGap.record(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 storage_id: storage_id,
                 start_us: now_us - 60_000_000,
                 time_basis: :received,
                 reason: :nvr_refused,
                 detail_class: "nvr_spool_budget_exhausted"
               },
               system_opts
             )

    op_id = Ecto.UUID.generate()
    on_exit(fn -> Fixtures.cleanup_dispositions_by_operation(op_id) end)

    assert {:ok, _disp} =
             RecordingDisposition
             |> Ash.Changeset.for_create(
               :record,
               %{
                 operation_id: op_id,
                 catalog_entry_id: pending_entry.id,
                 storage_id: storage_id,
                 block_key: pending_entry.block_key,
                 copy: :archive,
                 reason: :object_retention,
                 step: :failed,
                 error_class: "provider_timeout",
                 actor_id: "system",
                 effective_settings: %{"archive_retention_days" => 30},
                 hold_check_result: %{"held" => false}
               },
               system_opts
             )
             |> Ash.create(system_opts)

    assert {:ok, _pol} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-health-0",
                 storage: :local_and_archive
               },
               actor: admin
             )

    check_name = "nvr.#{storage_id}.archive_backlog_age"
    busy_check = "nvr.#{storage_id}.example_busy_check"
    :ok = TripwireHealth.record(check_name, false, %{"severity" => "warning"})

    on_exit(fn ->
      Repo.query!(
        "DELETE FROM platform.health_events WHERE entity_type = 'core' AND entity_id = ANY($1)",
        [[check_name, busy_check]]
      )
    end)

    # An active warning stays listed however often another check changes later.
    Repo.query!(
      """
      INSERT INTO platform.health_events (entity_type, entity_id, old_state, new_state, recorded_at)
      SELECT 'core', $1, 'healthy', 'healthy', now() AT TIME ZONE 'UTC'
      FROM generate_series(1, 600)
      """,
      [busy_check]
    )

    assert {:ok, health} =
             RecordingHealth.summary(
               actor: admin,
               now: now,
               member_by_storage_id: %{storage_id => "nvr-health-0"}
             )

    assert health.archive_backlog.unarchived_count >= 1
    assert health.archive_backlog.pending_count >= 1
    assert health.archive_backlog.unarchived_bytes >= 10_485_760
    assert health.gaps_24h.open_gaps_count >= 1
    assert health.gaps_24h.by_reason.nvr_refused >= 1
    assert health.retention_and_dispositions.failed_dispositions_24h >= 1

    member_summary = Map.fetch!(health.storage_by_id, storage_id)
    assert member_summary.desired_settings.revision == 2
    assert member_summary.desired_settings.applied_revision == 1
    assert member_summary.pinned_bytes == 10_485_760
    assert member_summary.assigned_continuous_cameras == 1

    assert Enum.any?(health.alerts, &(&1.check_id == check_name))

    # Auto-clears once recorded healthy!
    :ok = TripwireHealth.record(check_name, true, %{})

    assert {:ok, cleared_health} =
             RecordingHealth.summary(
               actor: admin,
               now: now,
               member_by_storage_id: %{storage_id => "nvr-health-0"}
             )

    refute Enum.any?(cleared_health.alerts, &(&1.check_id == check_name))
  end

  test "F.3, F.4, F.5 & F.11: StorageEntitlement enforces revision ordering, idempotent replay, PaperTrail AuditHistory, hosted pre-entitlement hold, plan bounds, and pending application" do
    prev_hosted = Application.get_env(:serviceradar_core, :hosted_runtime_contract_version)

    on_exit(fn ->
      if is_nil(prev_hosted) do
        Application.delete_env(:serviceradar_core, :hosted_runtime_contract_version)
      else
        Application.put_env(:serviceradar_core, :hosted_runtime_contract_version, prev_hosted)
      end
    end)

    system_actor = SystemActor.system(:storage_entitlement_db_test)
    deployment_ref = Ecto.UUID.generate()
    installation = %{deployment_ref: deployment_ref, generation: 1}

    admin = %{
      id: "admin-entitlement-db",
      role: :admin,
      permissions:
        MapSet.new([
          "settings.recording.view",
          "settings.recording.manage",
          "settings.recording.operate",
          "settings.credentials.manage",
          "settings.audit.view"
        ])
    }

    # 1. Self-hosted install: unaffected by entitlements; apply_document refused; 400-day retention allowed
    Application.delete_env(:serviceradar_core, :hosted_runtime_contract_version)
    assert StorageEntitlements.hosted_install?() == false

    assert {:error, :self_hosted_install} =
             StorageEntitlements.apply_document(
               installation,
               build_entitlement_doc(deployment_ref, 1),
               actor: system_actor
             )

    assert {:ok, stored_400} =
             RecordingArchiveSettings.save_settings(
               %{archive_retention_mode: :limited, archive_retention_days: 400},
               actor: admin
             )

    assert stored_400.archive_retention_days == 400

    # 2. Switch to hosted install BEFORE first entitlement: archive jobs are held!
    Application.put_env(:serviceradar_core, :hosted_runtime_contract_version, "1")
    assert StorageEntitlements.hosted_install?() == true

    assert {true, :waiting_for_entitlement} = StorageEntitlements.archive_uploads_held?()
    assert {:ok, unconfigured} = StorageEntitlements.status(installation, actor: system_actor)
    assert unconfigured["status"] == "unconfigured"
    assert unconfigured["waiting_for_entitlement"] == true
    assert unconfigured["archive_jobs_held"] == true

    assert {:ok, waiting_overview} = RecordingArchiveSettings.get_overview(actor: admin)
    assert waiting_overview.waiting_for_entitlement? == true
    assert waiting_overview.archive_jobs_held? == true

    # 3. Wrong deployment_ref and unknown fields are refused
    assert {:error, :entitlement_deployment_mismatch} =
             StorageEntitlements.apply_document(
               installation,
               build_entitlement_doc(Ecto.UUID.generate(), 7),
               actor: system_actor
             )

    assert {:error, :invalid_storage_entitlement} =
             StorageEntitlements.apply_document(
               installation,
               Map.put(build_entitlement_doc(deployment_ref, 7), "unknown_field", 123),
               actor: system_actor
             )

    # 4. Apply revision 7 (max_days = 365, max_recording_cameras = 1, allocation = 500 GB)
    doc_rev7 =
      build_entitlement_doc(deployment_ref, 7, %{
        "allocation_bytes" => 500_000_000_000,
        "retention" => %{"max_days" => 365, "default_days" => 30},
        "limits" => %{"max_recording_cameras" => 1}
      })

    assert {:ok, applied7} =
             StorageEntitlements.apply_document(installation, doc_rev7, actor: system_actor)

    assert applied7["status"] == "applied"
    assert applied7["applied_revision"] == 7
    assert applied7["waiting_for_entitlement"] == false
    assert applied7["archive_jobs_held"] == false
    assert {false, nil} = StorageEntitlements.archive_uploads_held?()

    # PaperTrail AuditHistory recorded exactly 1 version for revision 7
    versions_after_7 =
      AuditHistory.list_recent(
        actor: admin,
        resource_types: [StorageEntitlement],
        limit: 10
      )

    assert length(versions_after_7) == 1

    # Exact replay of revision 7 succeeds idempotently with ZERO new PaperTrail versions!
    assert {:ok, replayed7} =
             StorageEntitlements.apply_document(installation, doc_rev7, actor: system_actor)

    assert replayed7["document_sha256"] == applied7["document_sha256"]

    assert length(
             AuditHistory.list_recent(
               actor: admin,
               resource_types: [StorageEntitlement],
               limit: 10
             )
           ) == 1

    # Conflicting document under revision 7, stale revision 6, and stale generation are refused
    conflicting_rev7 =
      build_entitlement_doc(deployment_ref, 7, %{
        "allocation_bytes" => 600_000_000_000
      })

    assert {:error, :entitlement_revision_conflict} =
             StorageEntitlements.apply_document(installation, conflicting_rev7,
               actor: system_actor
             )

    assert {:error, :entitlement_revision_stale} =
             StorageEntitlements.apply_document(
               installation,
               build_entitlement_doc(deployment_ref, 6),
               actor: system_actor
             )

    # 5. Stored 400-day retention is kept while effective is 365 (plan maximum)
    assert {:ok, bounded_overview} = RecordingArchiveSettings.get_overview(actor: admin)
    assert bounded_overview.settings.archive_retention_days == 400
    assert bounded_overview.effective_archive_retention.configured_days == 400
    assert bounded_overview.effective_archive_retention.effective_days == 365

    assert bounded_overview.effective_archive_retention.summary_label ==
             "configured 400 days, effective 365 days (plan maximum)"

    assert bounded_overview.reaper_enabled? == true
    assert bounded_overview.capacity_policy_source == "entitlement:7"

    # Saving > 365 days, :unlimited, or object budget/policy is refused with "limited by your plan"
    assert {:error, err_over} =
             RecordingArchiveSettings.save_settings(
               %{archive_retention_mode: :limited, archive_retention_days: 366},
               actor: admin
             )

    assert Exception.message(err_over) =~ "limited by your plan"

    assert {:error, err_unlim} =
             RecordingArchiveSettings.save_settings(
               %{archive_retention_mode: :unlimited, archive_retention_days: nil},
               actor: admin
             )

    assert Exception.message(err_unlim) =~ "limited by your plan"

    assert {:error, err_budget} =
             RecordingArchiveSettings.save_settings(
               %{
                 object_budget_mode: :limited,
                 object_budget_bytes: 200_000_000_000,
                 object_capacity_policy: :stop_archiving
               },
               actor: admin
             )

    assert Exception.message(err_budget) =~ "limited by your plan"

    # Watermarks remain editable on a hosted install!
    assert {:ok, edited_watermarks} =
             RecordingArchiveSettings.save_settings(
               %{object_high_water_percent: 88, object_low_water_percent: 78},
               actor: admin
             )

    assert edited_watermarks.object_high_water_percent == 88
    assert edited_watermarks.archive_retention_days == 400

    # Camera limit (max_recording_cameras == 1): 1st continuous camera succeeds, 2nd is refused
    ctx1 = Fixtures.context()
    ctx2 = Fixtures.context()

    assert {:ok, _pol1} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx1.source.id,
                 stream_profile_id: ctx1.profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-ent-0"
               },
               actor: admin
             )

    assert {:error, err_cam_limit} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx2.source.id,
                 stream_profile_id: ctx2.profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-ent-0"
               },
               actor: admin
             )

    assert Exception.message(err_cam_limit) =~ "limited by your plan"

    # 6. Pending allocation decrease (revision 8) before vs after effective_at, then cancelled by revision 9
    t_now = DateTime.utc_now()
    t_eff = DateTime.shift(t_now, day: 1)

    doc_rev8 =
      build_entitlement_doc(deployment_ref, 8, %{
        "allocation_bytes" => 500_000_000_000,
        "retention" => %{"max_days" => 365, "default_days" => 30},
        "limits" => %{"max_recording_cameras" => 2},
        "pending" => %{
          "effective_at" => DateTime.to_iso8601(t_eff),
          "allocation_bytes" => 250_000_000_000,
          "retention" => %{"max_days" => 90}
        }
      })

    assert {:ok, _} =
             StorageEntitlements.apply_document(installation, doc_rev8,
               actor: system_actor,
               now: t_now
             )

    before_eff = StorageEntitlements.effective_state(now: DateTime.shift(t_eff, second: -10))
    assert before_eff.recordings.allocation_bytes == 500_000_000_000
    assert before_eff.recordings.retention_max_days == 365
    assert is_map(before_eff.pending)
    assert is_map(before_eff.pending_projection)

    at_eff = StorageEntitlements.effective_state(now: t_eff)
    assert at_eff.recordings.allocation_bytes == 250_000_000_000
    assert at_eff.recordings.retention_max_days == 90
    assert at_eff.recordings.pending_applied? == true
    assert is_nil(at_eff.pending)

    # Revision 9 without pending cancels the pending block
    doc_rev9 = build_entitlement_doc(deployment_ref, 9, %{"allocation_bytes" => 500_000_000_000})

    assert {:ok, applied9} =
             StorageEntitlements.apply_document(installation, doc_rev9,
               actor: system_actor,
               now: t_now
             )

    assert is_nil(get_in(applied9, ["consumers", "recordings", "pending"]))

    # SQL CHECK constraints on storage_entitlements reject non-singleton ID and invalid overage
    assert_constraint_violation(
      "storage_entitlements_singleton",
      "UPDATE platform.storage_entitlements SET id = 'other' WHERE id = 'deployment'",
      []
    )

    assert_constraint_violation(
      "storage_entitlements_valid",
      "UPDATE platform.storage_entitlements SET recordings_overage_mode = 'metered', recordings_overage_cap_bytes = NULL WHERE id = 'deployment'",
      []
    )
  end

  test "F.6, F.7, F.8, F.9 & F.11: CloudArchiveCredentials custody & rotation drain, C3a entitlement reaper under suspension, closed-day usage report replay, and held-object manifest" do
    prev_hosted = Application.get_env(:serviceradar_core, :hosted_runtime_contract_version)
    Application.put_env(:serviceradar_core, :hosted_runtime_contract_version, "1")

    on_exit(fn ->
      if is_nil(prev_hosted) do
        Application.delete_env(:serviceradar_core, :hosted_runtime_contract_version)
      else
        Application.put_env(:serviceradar_core, :hosted_runtime_contract_version, prev_hosted)
      end
    end)

    system_actor = SystemActor.system(:cloud_archive_db_test)
    deployment_ref = Ecto.UUID.generate()
    installation = %{deployment_ref: deployment_ref, generation: 1}
    now = ~U[2026-11-17 14:00:00.000000Z]
    yesterday = ~D[2026-11-16]
    yesterday_ts = ~U[2026-11-16 12:00:00.000000Z]

    admin = %{
      id: "admin-cloud-creds-db",
      role: :admin,
      permissions:
        MapSet.new([
          "devices.view",
          "settings.recording.view",
          "settings.recording.manage",
          "settings.recording.operate",
          "settings.credentials.manage",
          "devices.cameras.recordings.view",
          "devices.cameras.recordings.hold"
        ])
    }

    cache_actor!(admin)

    # Register Cloud-managed ArchiveBinding (non-"operator:" provisioning_ref)
    cloud_dest = Fixtures.archive_destination("cloud-recordings-#{Ecto.UUID.generate()}")
    assert {:ok, cloud_binding} = ArchiveBinding.register(cloud_dest, actor: system_actor)

    # 1. Deliver writer credential generation 1 (never echoes secret material!)
    ak_g1 = String.duplicate("a", 20)
    sk_g1 = String.duplicate("s", 40)

    assert {:ok, delivered_g1} =
             CloudArchiveCredentials.deliver(
               installation,
               "writer",
               %{
                 "deployment_ref" => deployment_ref,
                 "credential_generation" => 1,
                 "access_key_id" => ak_g1,
                 "secret_access_key" => sk_g1
               },
               actor: system_actor,
               now: now
             )

    encoded_g1 = Jason.encode!(delivered_g1)
    refute encoded_g1 =~ ak_g1
    refute encoded_g1 =~ sk_g1
    assert delivered_g1["credential_generation"] == 1
    assert delivered_g1["slot_bound"] == true
    assert delivered_g1["draining_generations"] == []

    # Enable archiving with the Cloud binding
    assert {:ok, _} =
             RecordingArchiveSettings.save_settings(
               %{active_archive_binding_id: cloud_binding.id, archive_enabled: true},
               actor: system_actor
             )

    {:ok, secret_g1} = NetworkCredentialSecret.get_by_id(delivered_g1["secret_id"], actor: admin)
    assert secret_g1.managed_by == :control_plane
    assert secret_g1.credential_generation == 1

    # CredentialUsage reports "Managed by ServiceRadar Cloud"
    assert {:ok, usage_g1} = CredentialUsage.for_secret(secret_g1.id, actor: admin, now: now)
    assert usage_g1.managed_by == :control_plane
    assert usage_g1.management_label == "Managed by ServiceRadar Cloud"

    assert Enum.any?(
             usage_g1.consumers,
             &(&1.kind == :serviceradar_cloud and &1.label == "Managed by ServiceRadar Cloud")
           )

    # Tenant operator cannot edit, rotate, disable, delete, or clear/replace Cloud-managed credential or binding!
    assert {:error, edit_err} =
             secret_g1
             |> Ash.Changeset.for_update(:edit_details, %{name: "Tampered"}, actor: admin)
             |> Ash.update(actor: admin)

    assert Exception.message(edit_err) =~ "Managed by ServiceRadar Cloud"

    assert {:error, :credential_rotation_not_allowed} =
             CredentialRotation.rotate(
               secret_g1,
               %{
                 "access_key_id" => String.duplicate("b", 20),
                 "secret_access_key" => String.duplicate("t", 40)
               },
               admin,
               dependencies: %{
                 authorize: fn _, _ -> {:ok, %{user: admin, permissions: admin.permissions}} end
               }
             )

    assert {:error, disable_err} =
             secret_g1
             |> Ash.Changeset.for_update(:disable_rotation, %{}, actor: system_actor)
             |> Ash.update(actor: system_actor)

    assert Exception.message(disable_err) =~ "Managed by ServiceRadar Cloud"

    assert {:error, destroy_err} =
             secret_g1
             |> Ash.Changeset.for_destroy(
               :destroy_permanently,
               %{confirm_secret_id: secret_g1.id},
               actor: admin
             )
             |> Ash.destroy(actor: admin)

    assert Exception.message(destroy_err) =~ "Managed by ServiceRadar Cloud"

    assert {:error, slot_clear_err} =
             RecordingArchiveSettings.save_settings(
               %{writer_credential_secret_id: nil},
               actor: admin
             )

    assert Exception.message(slot_clear_err) =~ "Managed by ServiceRadar Cloud"

    assert {:error, binding_clear_err} =
             RecordingArchiveSettings.save_settings(
               %{active_archive_binding_id: nil, archive_enabled: false},
               actor: admin
             )

    assert Exception.message(binding_clear_err) =~ "Managed by ServiceRadar Cloud"

    # SQL CHECK constraint on network_credential_secrets rejects invalid managed_by or generation <= 0
    assert_constraint_violation(
      "network_credential_secrets_managed_by_valid",
      "UPDATE platform.network_credential_secrets SET credential_generation = 0 WHERE id = $1",
      [Ecto.UUID.dump!(secret_g1.id)]
    )

    # 2. Issue an active in-flight CredentialBrokerGrant on gen 1, then rotate to gen 2!
    assert {:ok, in_flight_grant} =
             ArchiveCredentialResolver.issue_or_reuse_grant(
               cloud_binding,
               :writer,
               secret_g1.id,
               actor: system_actor,
               now: now,
               ttl_seconds: 600
             )

    ak_g2 = String.duplicate("c", 20)
    sk_g2 = String.duplicate("u", 40)

    assert {:ok, delivered_g2} =
             CloudArchiveCredentials.deliver(
               installation,
               :writer,
               %{
                 "deployment_ref" => deployment_ref,
                 "credential_generation" => 2,
                 "access_key_id" => ak_g2,
                 "secret_access_key" => sk_g2
               },
               actor: system_actor,
               now: now,
               destination_tester: fn ctx ->
                 {:ok,
                  %{
                    "status" => "passed",
                    "members" => ["nvr-0"],
                    "detail" => "gen=#{ctx.credential_generation}"
                  }}
               end
             )

    assert delivered_g2["credential_generation"] == 2
    assert delivered_g2["slot_bound"] == true
    assert delivered_g2["draining_generations"] == [1]
    assert delivered_g2["destination_test"]["status"] == "passed"
    refute Jason.encode!(delivered_g2) =~ sk_g2

    # Previous generation 1 remains usable via its in-flight grant!
    assert {:ok, resolved_g1} =
             ArchiveCredentialResolver.resolve_runtime_credential(
               cloud_binding,
               :writer,
               in_flight_grant,
               actor: system_actor,
               now: DateTime.shift(now, second: 30)
             )

    assert resolved_g1["generation"] == 1
    assert resolved_g1["secret_access_key"] == sk_g1

    # Once the in-flight grant finishes (consumed), status drains gen 1 to :disabled!
    assert {:ok, _consumed} = CredentialBrokerGrant.consume(in_flight_grant, actor: system_actor)

    assert {:ok, status_after_drain} =
             CloudArchiveCredentials.status(installation, :writer, actor: system_actor, now: now)

    assert status_after_drain["credential_generation"] == 2
    assert status_after_drain["draining_generations"] == []

    {:ok, drained_g1} = NetworkCredentialSecret.get_by_id(secret_g1.id, actor: admin)
    assert drained_g1.rotation_state == :disabled

    # 3. Seal 2 verified archive blocks on yesterday's closed UTC day (1 unheld + 1 held),
    #    suspend recording via RecordingControl.stop, and verify C3a reaping + holds + closed-day usage + manifest!
    gate_dir =
      Path.join(System.tmp_dir!(), "nvr-entitlement-reap-#{System.unique_integer([:positive])}")

    File.mkdir_p!(gate_dir)
    on_exit(fn -> File.rm_rf!(gate_dir) end)
    _recovery = Fixtures.recording_recovery_gate(gate_dir)

    ctx = Fixtures.context()
    {:ok, session} = Fixtures.open(ctx)
    {:ok, session} = Fixtures.activate(ctx, session, "media-entitlement-reap")
    owner = Fixtures.owner(ctx)
    storage_id = Ecto.UUID.generate()

    clock = %{
      "clock_epoch" => "entitlement-reap-clock",
      "timebase" => 90_000,
      "dts_source" => "pts_no_reordering",
      "utc_mapping" => "unknown"
    }

    {:ok, claim} =
      RecorderOwnership.acquire(
        owner,
        Ecto.UUID.generate(),
        session.media_ingest_id,
        storage_id,
        30_000,
        actor: system_actor
      )

    assert {:ok, _pol} =
             CameraRecordingPolicies.save_policy(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 mode: :continuous,
                 nvr_member: "nvr-reap-0",
                 storage: :local_and_archive
               },
               actor: admin,
               bypass_entitlement_bounds: true
             )

    # Block 1: older unheld block (6,000,000 bytes across 3 receipt objects)
    {:ok, b1} = RecorderOwnership.reserve_block(owner, claim, clock, actor: system_actor)

    {:ok, e1} =
      RecordingBlocks.freeze_and_catalog(
        owner,
        claim,
        b1,
        recording_descriptor_with_length(b1, 5_990_000),
        %{
          first_unit_pts: 0,
          first_unit_received_at: ~U[2026-11-16 10:00:00.000000Z],
          policy_storage: :local_and_archive
        },
        actor: system_actor
      )

    r1 =
      record_verified_receipt!(
        cloud_binding,
        storage_id,
        b1,
        "b1",
        [1_000_000, 4_990_000, 10_000],
        yesterday_ts,
        system_actor
      )

    {:ok, %{entry: e1_ver}} =
      RecordingHolds.mark_archive_verified_and_move_pin(
        e1.id,
        %{
          nvr_archive_receipt_id: r1.id,
          archive_binding_id: cloud_binding.id,
          archived_at: ~U[2026-11-16 10:05:00.000000Z]
        },
        actor: system_actor,
        now: ~U[2026-11-16 10:05:00.000000Z]
      )

    # Block 2: newer HELD block (6,000,000 bytes across 3 receipt objects)
    {:ok, b2} = RecorderOwnership.reserve_block(owner, claim, clock, actor: system_actor)

    {:ok, e2} =
      RecordingBlocks.freeze_and_catalog(
        owner,
        claim,
        b2,
        recording_descriptor_with_length(b2, 5_990_000),
        %{
          first_unit_pts: 9_000_000,
          first_unit_received_at: ~U[2026-11-16 11:00:00.000000Z],
          policy_storage: :local_and_archive
        },
        actor: system_actor
      )

    r2 =
      record_verified_receipt!(
        cloud_binding,
        storage_id,
        b2,
        "b2",
        [1_000_000, 4_990_000, 10_000],
        yesterday_ts,
        system_actor
      )

    {:ok, %{entry: e2_ver}} =
      RecordingHolds.mark_archive_verified_and_move_pin(
        e2.id,
        %{
          nvr_archive_receipt_id: r2.id,
          archive_binding_id: cloud_binding.id,
          archived_at: ~U[2026-11-16 11:05:00.000000Z]
        },
        actor: system_actor,
        now: ~U[2026-11-16 11:05:00.000000Z]
      )

    assert {:ok, hold} =
             RecordingHolds.place_hold(
               %{
                 camera_source_id: ctx.source.id,
                 stream_profile_id: ctx.profile.id,
                 start_us: e2_ver.timeline_start_us,
                 end_us: e2_ver.timeline_end_us,
                 kind: :investigation,
                 reason: "Preserve incident window"
               },
               actor: admin,
               now: ~U[2026-11-16 11:30:00.000000Z]
             )

    # Apply entitlement rev 12: allocation = 10_000_000 bytes (high water 90% = 9MB, low water 80% = 8MB).
    # Current usage = 12_000_000 bytes (> 9MB high water) -> C3a reaper must reap oldest unheld (e1_ver = 6MB)
    # down to 6MB (<= 8MB low water), leaving local copy of e1_ver present and keeping held e2_ver!
    doc_rev12 =
      build_entitlement_doc(deployment_ref, 12, %{
        "allocation_bytes" => 10_000_000,
        "capacity_policy" => "reap_oldest"
      })

    assert {:ok, _} =
             StorageEntitlements.apply_document(installation, doc_rev12,
               actor: system_actor,
               now: now
             )

    # Query closed UTC day (2026-11-16) BEFORE today's reaping — persists report_revision == 1
    assert {:ok, usage_call_1} =
             StorageUsageReports.query_closed_days(
               %{"from" => Date.to_iso8601(yesterday)},
               actor: system_actor,
               now: now
             )

    assert [
             %{
               "date" => "2026-11-16",
               "report_revision" => 1,
               "consumers" => %{"recordings" => day_rec_1}
             }
           ] =
             usage_call_1["days"]

    assert day_rec_1["retained_bytes_end"] >= 12_000_000
    assert day_rec_1["held_bytes"] >= 6_000_000
    assert day_rec_1["object_count"] >= 6
    refute Jason.encode!(usage_call_1) =~ to_string(ctx.source.display_name || "camera")
    refute Jason.encode!(usage_call_1) =~ to_string(ctx.source.id)

    # Enforce durable recording stop (suspension, F.9)!
    assert {:ok, %{"stop_enforced" => true}} =
             RecordingControl.stop(
               installation,
               %{"contract_version" => 1, "revision" => "1", "admission" => "stopped"},
               actor: system_actor
             )

    assert {true, :recording_suspended} = StorageEntitlements.archive_uploads_held?()

    # Under suspension the space limit still applies: the oldest unheld copy goes,
    # its local copy stays, and the held copy stays.
    {:ok, settings} = RecordingArchiveSettings.get_settings(actor: system_actor)
    entitlement = StorageEntitlements.effective_state(now: now)

    assert {:ok, [overwritable]} =
             ArchiveCapacity.overwritable_entries(settings, entitlement, [], 500)

    assert overwritable.id == e1_ver.id

    assert %{settings_revision: "entitlement:12"} =
             budget = ArchiveCapacity.budget(settings, entitlement)

    {:ok, begun} =
      ArchiveRetention.begin(
        overwritable,
        %{reason: :object_capacity, settings_revision: budget.settings_revision},
        now
      )

    {:ok, _} = ArchiveRetention.complete(begun.entry, begun.disposition, now)

    reloaded_e1 = Ash.get!(RecordingCatalogEntry, e1_ver.id, actor: system_actor)
    assert reloaded_e1.archive_state == :deleted
    assert reloaded_e1.archive_deleted_reason == :object_capacity
    assert reloaded_e1.local_state == :present

    reloaded_e2 = Ash.get!(RecordingCatalogEntry, e2_ver.id, actor: system_actor)
    assert reloaded_e2.archive_state == :verified

    reloaded_hold = Ash.get!(RecordingHold, hold.id, actor: system_actor)
    assert reloaded_hold.state == :accepted

    # Requesting the SAME closed UTC day again returns the EXACT same report_revision == 1 and figures!
    assert {:ok, usage_call_2} =
             StorageUsageReports.query_closed_days(
               %{"from" => Date.to_iso8601(yesterday)},
               actor: system_actor,
               now: now
             )

    assert usage_call_2["days"] == usage_call_1["days"]

    # Explicit recomputation increments report_revision to 2!
    assert {:ok, recomputed_day} =
             StorageUsageReports.recompute_closed_day(yesterday, actor: system_actor, now: now)

    assert recomputed_day["report_revision"] == 2

    # Current-day gauges return finite numbers for /metrics
    assert {:ok, gauges} = StorageUsageReports.current_gauges(now: now)
    assert is_integer(gauges.used_bytes) and gauges.used_bytes >= 6_000_000
    assert gauges.hard_limit_bytes == 10_000_000
    assert is_float(gauges.cutoff_days)
    assert gauges.held_bytes >= 6_000_000

    # Held-object manifest returns held archive object keys, sizes/lengths, and SHA-256 digests!
    assert {:ok, manifest} =
             RecordingHolds.held_objects_manifest(%{"limit" => 10}, actor: system_actor)

    matching_hold_entry = Enum.find(manifest["holds"], &(&1["hold_id"] == hold.id))
    assert matching_hold_entry

    assert [%{"block_key" => block_key_out, "objects" => manifest_objs}] =
             matching_hold_entry["blocks"]

    assert block_key_out == b2.block_key
    assert length(manifest_objs) == 3
    assert Enum.map(manifest_objs, & &1["length"]) == [1_000_000, 4_990_000, 10_000]
    assert Enum.map(manifest_objs, & &1["size"]) == [1_000_000, 4_990_000, 10_000]
    assert Enum.all?(manifest_objs, &(String.length(&1["sha256"]) == 64))
  end

  defp build_entitlement_doc(deployment_ref, revision, rec_overrides \\ %{}) do
    rec_base = %{
      "enabled" => true,
      "allocation_bytes" => 500_000_000_000,
      "overage" => %{"mode" => "off"},
      "capacity_policy" => "reap_oldest",
      "retention" => %{"max_days" => 365, "default_days" => 30},
      "limits" => %{"max_recording_cameras" => 4}
    }

    %{
      "schema_version" => 1,
      "deployment_ref" => deployment_ref,
      "revision" => revision,
      "issued_at" => "2026-11-17T10:00:00Z",
      "consumers" => %{
        "recordings" => Map.merge(rec_base, rec_overrides)
      }
    }
  end

  defp record_verified_receipt!(binding, storage_id, block, prefix, lengths, verified_at, actor) do
    [l1, l2, l3] = lengths

    payload = %{
      "version" => 2,
      "storage_id" => storage_id,
      "block_key" => block.block_key,
      "verified_at_ms" => DateTime.to_unix(verified_at, :millisecond),
      "objects" => [
        %{
          "name" => "init.mp4",
          "key" => "#{binding.namespace}/#{prefix}/init.mp4",
          "length" => l1,
          "sha256" => :sha256 |> :crypto.hash("#{prefix}:init") |> Base.encode16(case: :lower),
          "etag" => "\"etag-#{prefix}-1\"",
          "version_id" => "v1"
        },
        %{
          "name" => "media.m4s",
          "key" => "#{binding.namespace}/#{prefix}/media.m4s",
          "length" => l2,
          "sha256" => :sha256 |> :crypto.hash("#{prefix}:media") |> Base.encode16(case: :lower),
          "etag" => "\"etag-#{prefix}-2\"",
          "version_id" => "v1"
        },
        %{
          "name" => "descriptor.json",
          "key" => "#{binding.namespace}/#{prefix}/descriptor.json",
          "length" => l3,
          "sha256" => :sha256 |> :crypto.hash("#{prefix}:desc") |> Base.encode16(case: :lower),
          "etag" => "\"etag-#{prefix}-3\"",
          "version_id" => "v1"
        }
      ]
    }

    NVRArchiveReceipt
    |> Ash.Changeset.for_create(
      :record,
      %{
        archive_binding_id: binding.id,
        receipt_bytes: Jason.encode!(payload),
        recording_block_id: block.id
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp assert_constraint_violation(expected_constraint, sql, params) do
    assert {:error, %Postgrex.Error{postgres: %{constraint: ^expected_constraint}}} =
             Repo.query(sql, params, mode: :savepoint)
  end

  defp recording_descriptor_with_length(block, media_length) do
    base = Fixtures.recording_descriptor(block)
    [fragment] = base["fragments"]

    base
    |> put_in(["media", "length"], media_length)
    |> Map.put("fragments", [Map.put(fragment, "length", media_length)])
  end

  defp create_camera_with_blocks(total) do
    ctx = Fixtures.context()
    {:ok, session} = Fixtures.open(ctx)
    {:ok, session} = Fixtures.activate(ctx, session, "media-nvr-page")
    owner = Fixtures.owner(ctx)

    claim =
      RecorderClaim
      |> Ash.Changeset.for_create(:initialize, %{ingest_owner_id: owner.id}, ctx.opts)
      |> Ash.create!(ctx.opts)

    for index <- 0..(total - 4) do
      insert_block(ctx, owner, session, claim.id, 1, @storage_id_primary, index)
    end

    for index <- 0..2 do
      insert_block(ctx, owner, session, claim.id, 2, @storage_id_secondary, index)
    end

    ctx
  end

  defp insert_block(ctx, owner, session, claim_id, recorder_epoch, storage_id, sequence) do
    block_key =
      :sha256
      |> :crypto.hash("#{claim_id}:#{recorder_epoch}:#{sequence}")
      |> Base.encode16(case: :lower)

    base_ts =
      DateTime.shift(~U[2026-11-15 10:00:00.000000Z],
        second: recorder_epoch * 100 + sequence
      )

    SQL.query!(
      Repo,
      """
      INSERT INTO platform.camera_recording_blocks (
        id, block_key, camera_source_id, stream_profile_id, ingest_owner_id, ingest_epoch,
        recorder_claim_id, recorder_epoch, block_sequence, relay_session_id, media_ingest_id,
        storage_id, clock, state, upload_epoch, inserted_at, updated_at
      ) VALUES (
        $1, $2, $3, $4, $5, $6,
        $7, $8, $9, $10, $11,
        $12, $13::jsonb, 'open_local', 0, $14, $14
      )
      """,
      [
        Ecto.UUID.dump!(Ash.UUIDv7.generate()),
        block_key,
        Ecto.UUID.dump!(ctx.source.id),
        Ecto.UUID.dump!(ctx.profile.id),
        Ecto.UUID.dump!(owner.id),
        owner.epoch,
        Ecto.UUID.dump!(claim_id),
        recorder_epoch,
        sequence,
        Ecto.UUID.dump!(session.id),
        session.media_ingest_id,
        Ecto.UUID.dump!(storage_id),
        %{"timescale" => 90_000},
        base_ts
      ]
    )
  end

  defp create_s3_secret(label) do
    {:ok, built} =
      CredentialSecretBuilder.build(
        NativeDescriptors.s3_compatible(),
        "access_key",
        %{
          "access_key_id" => "SYNTHETICACCESSKEY01",
          "secret_access_key" => "invented-synthetic-secret-material"
        },
        %{name: "#{label}-#{System.unique_integer([:positive])}"}
      )

    NetworkCredentialSecret.create_secret!(
      built,
      actor: SystemActor.system(:nvr_operator_settings_test)
    )
  end

  defp create_non_s3_secret(label) do
    NetworkCredentialSecret.create_secret!(
      %{
        name: "#{label}-#{System.unique_integer([:positive])}",
        provider: "synthetic-api",
        credential_kind: :api_token,
        secret_payload: "invented-token-payload"
      },
      actor: SystemActor.system(:nvr_operator_settings_test)
    )
  end
end
