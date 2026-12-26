defmodule ServiceRadarWebNG.Devices.ManualDeviceCreatorTest do
  use ServiceRadarWebNG.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.DeduplicationTask
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Inventory.IdentityDecision
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Devices.BulkDeviceImporter
  alias ServiceRadarWebNG.Devices.ManualDeviceCreator
  alias ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport

  @moduletag :web_ng_shared_fixture_db

  defmodule HostnameResolverStub do
    @moduledoc false

    def resolve("missing-hostname.example"), do: {:error, :nxdomain}

    def resolve(hostname) when is_binary(hostname) do
      hash = :erlang.phash2(hostname, 65_025)
      third_octet = div(hash, 255)
      fourth_octet = rem(hash, 255)

      {:ok, "198.18.#{third_octet}.#{fourth_octet}"}
    end
  end

  setup do
    previous_resolver = Application.get_env(:serviceradar_web_ng, :device_hostname_resolver)
    Application.put_env(:serviceradar_web_ng, :device_hostname_resolver, HostnameResolverStub)

    on_exit(fn ->
      restore_app_env(:device_hostname_resolver, previous_resolver)
    end)

    user = AshTestHelpers.admin_user_fixture()

    {:ok, scope: Scope.for_user(user)}
  end

  test "manual ownership updates preserve metadata written after the device was read", %{
    scope: scope
  } do
    assert {:ok, stale} =
             create_device(scope, %{
               uid: "sr:" <> Ecto.UUID.generate(),
               ip: "192.0.2.85",
               hostname: "metadata-race.example.com",
               type: "Switch",
               type_id: 10,
               discovery_sources: ["armis"],
               metadata: %{"initial" => "retained"}
             })

    assert {:ok, _} =
             stale
             |> Ash.Changeset.for_update(:merge_metadata, %{
               metadata_patch: %{"later_enrichment" => "retained", "type_manually_set" => true}
             })
             |> Ash.update(scope: scope)

    assert {:ok, updated} = ManualDeviceCreator.update_existing_device(stale, %{}, scope)
    assert updated.metadata["type_manually_set"] == true
    assert updated.metadata["initial"] == "retained"
    assert updated.metadata["later_enrichment"] == "retained"

    assert {:ok, _} =
             updated
             |> Ash.Changeset.for_update(:merge_metadata, %{
               metadata_patch: %{"new_identity_fact" => "retained"}
             })
             |> Ash.update(scope: scope)

    assert {:ok, _} =
             ManualDeviceCreator.update_existing_device(
               stale,
               %{type: "Switch", type_id: 10},
               scope
             )

    assert {:ok, persisted} = Device.get_by_uid(stale.uid, false, scope: scope)
    assert persisted.metadata["type_manually_set"] == true
    assert persisted.metadata["later_enrichment"] == "retained"
    assert persisted.metadata["new_identity_fact"] == "retained"
  end

  # The update runs inside a Repo transaction, where Ash cannot send its own notifications.
  test "re-adding an existing device hints it once the update commits", %{scope: scope} do
    assert {:ok, existing} =
             create_device(scope, %{
               uid: "sr:" <> Ecto.UUID.generate(),
               ip: "192.0.2.87",
               hostname: "readd-hint.example.com"
             })

    uid = existing.uid
    Phoenix.PubSub.subscribe(ServiceRadar.PubSub, DevicePubSub.invalidation_topic())

    assert {:ok, %Device{hostname: "readd-hint-renamed.example.com"}} =
             ManualDeviceCreator.update_existing_device(
               existing,
               %{hostname: "readd-hint-renamed.example.com"},
               scope
             )

    assert_receive {:devices_invalidated, [^uid]}
  end

  test "manual selection replaces an inference committed after the import read", %{scope: scope} do
    ip = "192.0.2.86"
    hostname = "classification-race.example.com"

    assert {:ok, stale} =
             create_device(scope, %{
               uid: "sr:" <> Ecto.UUID.generate(),
               ip: ip,
               hostname: hostname,
               type: "Switch",
               type_id: 10,
               discovery_sources: ["armis"],
               metadata: %{"type_manually_set" => false}
             })

    integration_update = %{
      "ip" => ip,
      "hostname" => hostname,
      "source" => "armis",
      "metadata" => %{"armis_type" => "Tablet"}
    }

    assert :ok = SyncIngestor.ingest_updates([integration_update])
    assert {:ok, inferred} = Device.get_by_uid(stale.uid, false, scope: scope)
    assert {inferred.type, inferred.type_id} == {"Tablet", 4}

    assert {:ok, selected} =
             ManualDeviceCreator.update_existing_device(
               stale,
               %{type: "Switch", type_id: 10},
               scope
             )

    assert {selected.type, selected.type_id} == {"Switch", 10}
    assert selected.metadata["type_manually_set"] == true
    assert {:ok, persisted} = Device.get_by_uid(stale.uid, false, scope: scope)
    assert {persisted.type, persisted.type_id} == {"Switch", 10}

    assert :ok = SyncIngestor.ingest_updates([integration_update])
    assert {:ok, protected} = Device.get_by_uid(stale.uid, false, scope: scope)
    assert {protected.type, protected.type_id} == {"Switch", 10}
    assert protected.metadata["type_manually_set"] == true
  end

  test "an unchanged explicit type is protected but provenance alone is not", %{scope: scope} do
    ip = "192.0.2.84"
    hostname = "manual-selection.example.com"

    assert {:ok, existing} =
             create_device(scope, %{
               uid: "sr:" <> Ecto.UUID.generate(),
               ip: ip,
               hostname: hostname,
               type: "Switch",
               type_id: 10,
               discovery_sources: ["armis"]
             })

    assert {:ok, provenance_only} =
             ManualDeviceCreator.create(scope, %{ip: ip, hostname: hostname})

    assert provenance_only.uid == existing.uid
    assert "manual" in provenance_only.discovery_sources
    assert provenance_only.metadata["type_manually_set"] == false

    assert {:ok, refreshed} =
             provenance_only
             |> Ash.Changeset.for_update(:update, %{type: "camera", type_id: 99})
             |> Ash.update(scope: scope)

    assert refreshed.type == "camera"
    assert refreshed.metadata["type_manually_set"] == false

    for type <- ["Tablet", "Switch"] do
      assert :ok =
               SyncIngestor.ingest_updates([
                 %{
                   "ip" => ip,
                   "hostname" => hostname,
                   "source" => "armis",
                   "metadata" => %{"armis_type" => type}
                 }
               ])

      assert {:ok, inferred} = Device.get_by_uid(existing.uid, false, scope: scope)
      assert inferred.type == type
      assert inferred.metadata["type_manually_set"] == false
    end

    assert {:ok, selected} =
             ManualDeviceCreator.create(scope, %{ip: ip, hostname: hostname, type: "Switch"})

    assert selected.uid == existing.uid
    assert selected.type == "Switch"
    assert selected.type_id == 10
    assert selected.metadata["type_manually_set"] == true

    assert :ok =
             SyncIngestor.ingest_updates([
               %{
                 "ip" => ip,
                 "hostname" => hostname,
                 "source" => "armis",
                 "metadata" => %{"armis_type" => "Tablet"}
               }
             ])

    assert {:ok, protected} = Device.get_by_uid(existing.uid, false, scope: scope)
    assert protected.type == "Switch"
    assert protected.type_id == 10
    assert protected.metadata["type_manually_set"] == true
  end

  test "resolves hostname-only devices and persists the resolved IP", %{scope: scope} do
    first_hostname = "manual-host-a-#{System.unique_integer([:positive])}.example"
    second_hostname = "manual-host-b-#{System.unique_integer([:positive])}.example"

    assert {:ok, first} =
             ManualDeviceCreator.create(scope, %{
               "hostname" => first_hostname,
               "ip" => "",
               "type" => "server",
               "tags" => ["source=test"]
             })

    assert {:ok, second} =
             ManualDeviceCreator.create(scope, %{
               hostname: second_hostname,
               ip: nil,
               type: "server",
               tags: []
             })

    assert first.hostname == first_hostname
    assert second.hostname == second_hostname
    assert first.ip =~ "198.18."
    assert second.ip =~ "198.18."
    assert first.ip != second.ip
    assert first.discovery_sources == ["manual"]
    assert first.tags == %{"source" => "test"}
    assert first.is_managed == true
    assert first.is_active == true
    assert second.is_managed == true
    assert second.is_active == true
  end

  test "does not add hostname-only devices when DNS resolution fails", %{scope: scope} do
    assert {:error, {:hostname_resolution_failed, "missing-hostname.example", :nxdomain}} =
             ManualDeviceCreator.create(scope, %{
               hostname: "missing-hostname.example",
               ip: "",
               type: "server",
               tags: []
             })
  end

  test "requires either a resolvable hostname or an IP address", %{scope: scope} do
    assert {:error, :missing_device_address} =
             ManualDeviceCreator.create(scope, %{hostname: "", ip: "", type: "server", tags: []})
  end

  test "keeps a user-provided IP when both hostname and IP are supplied", %{scope: scope} do
    assert {:ok, device} =
             ManualDeviceCreator.create(scope, %{
               hostname: "missing-hostname.example",
               ip: "203.0.113.10",
               type: "server",
               tags: []
             })

    assert device.hostname == "missing-hostname.example"
    assert device.ip == "203.0.113.10"
  end

  test "does not update an existing hostname-only manual device after resolving its IP", %{scope: scope} do
    hostname = "manual-existing-host-#{System.unique_integer([:positive])}.example"
    assert {:ok, resolved_ip} = HostnameResolverStub.resolve(hostname)

    assert {:ok, legacy} =
             create_device(scope, %{
               uid: "legacy-hostname-only-#{System.unique_integer([:positive])}",
               hostname: hostname,
               ip: nil,
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, device} =
             ManualDeviceCreator.create(scope, %{
               hostname: hostname,
               ip: "",
               type: "server",
               tags: ["source=test"]
             })

    assert device.uid != legacy.uid
    assert device.hostname == hostname
    assert device.ip == resolved_ip
    assert device.type == "server"
    assert device.type_id == 1
    assert device.tags == %{"source" => "test"}
    assert device.discovery_sources == ["manual"]
    assert device.is_active == true

    assert {:ok, unchanged_legacy} = Device.get_by_uid(legacy.uid, false, scope: scope)
    assert unchanged_legacy.ip == nil
    assert unchanged_legacy.type_id == 0
    assert unchanged_legacy.tags == %{}

    assert_hostname_decision_and_task(device.uid, legacy.uid, hostname, resolved_ip)
  end

  test "restores a soft-deleted deterministic manual device instead of failing", %{scope: scope} do
    hostname = "manual-restore-#{System.unique_integer([:positive])}.example"

    assert {:ok, original} =
             ManualDeviceCreator.create(scope, %{
               hostname: hostname,
               ip: "",
               type: "server",
               tags: []
             })

    assert {:ok, deleted} =
             original
             |> Ash.Changeset.for_update(:soft_delete, %{
               deleted_by: "test",
               deleted_reason: "manual re-add test"
             })
             |> Ash.update(scope: scope)

    assert deleted.deleted_at

    assert {:ok, restored} =
             ManualDeviceCreator.create(scope, %{
               hostname: hostname,
               ip: "",
               type: "server",
               tags: ["owner=ops"]
             })

    assert restored.uid == original.uid
    assert restored.hostname == hostname
    assert restored.ip == original.ip
    assert is_nil(restored.deleted_at)
    assert restored.deleted_by == nil
    assert restored.deleted_reason == nil
    assert restored.tags == %{"owner" => "ops"}
  end

  test "upsert merges spreadsheet tags and metadata onto an existing IP-matched device", %{
    scope: scope
  } do
    ip = "203.0.113.#{rem(System.unique_integer([:positive]), 200) + 20}"

    assert {:ok, existing} =
             create_device(scope, %{
               uid: "armis-existing-#{System.unique_integer([:positive])}",
               hostname: "armis-host",
               ip: ip,
               type: "server",
               type_id: 1,
               tags: %{"env" => "prod"},
               metadata: %{"other_writer" => "keep-me"},
               is_managed: true,
               is_active: true
             })

    assert {:ok, :updated, device} =
             ManualDeviceCreator.upsert(scope, %{
               hostname: "host05.example.com",
               ip: ip,
               type: "kiosk",
               tags: ["role=kiosk", "site=SITE01", "room=R204"],
               metadata: %{"wing" => "north", "model" => "ACME-K100"}
             })

    assert device.uid == existing.uid
    assert device.hostname == "host05.example.com"
    assert device.ip == ip
    assert device.type == "server"
    assert device.type_id == 1
    assert device.tags["env"] == "prod"
    assert device.tags["role"] == "kiosk"
    assert device.tags["site"] == "SITE01"
    assert device.tags["room"] == "R204"
    assert device.metadata["other_writer"] == "keep-me"
    assert device.metadata["wing"] == "north"
    assert device.metadata["model"] == "ACME-K100"
    assert "manual" in device.discovery_sources
  end

  test "an IP-only reimport keeps the display name and only an explicit name replaces it", %{scope: scope} do
    ip = "203.0.113.#{rem(System.unique_integer([:positive]), 200) + 20}"

    assert {:ok, :created, created} = ManualDeviceCreator.upsert(scope, %{ip: ip, name: "Lobby Camera"})
    assert created.name == "Lobby Camera"

    assert {:ok, :updated, reimported} = ManualDeviceCreator.upsert(scope, %{ip: ip, tags: ["site=SITE01"]})
    assert reimported.uid == created.uid
    assert reimported.name == "Lobby Camera"

    assert {:ok, :updated, renamed} = ManualDeviceCreator.upsert(scope, %{ip: ip, name: "Dock Camera"})
    assert renamed.name == "Dock Camera"
  end

  test "an IP-only device without a name is created with its IP as the name", %{scope: scope} do
    ip = "203.0.113.#{rem(System.unique_integer([:positive]), 200) + 20}"

    assert {:ok, :created, device} = ManualDeviceCreator.upsert(scope, %{ip: ip})
    assert device.name == ip
  end

  test "prefers a live IP match over a tombstoned uid when both match the row", %{scope: scope} do
    ip = "203.0.113.#{rem(System.unique_integer([:positive]), 200) + 20}"
    hostname = "host070#{System.unique_integer([:positive])}.example.com"

    assert {:ok, live} =
             create_device(scope, %{
               uid: "sr:" <> Ecto.UUID.generate(),
               hostname: "live-inventory",
               ip: ip,
               type: "server",
               type_id: 1,
               is_managed: true,
               is_active: true
             })

    assert {:ok, tombstoned} =
             create_device(scope, %{
               uid: "sr:" <> Ecto.UUID.generate(),
               hostname: hostname,
               ip: nil,
               type: "kiosk",
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, _} =
             tombstoned
             |> Ash.Changeset.for_update(:soft_delete, %{
               deleted_by: "test",
               deleted_reason: "merged away"
             })
             |> Ash.update(scope: scope)

    assert {:ok, :updated, device} =
             ManualDeviceCreator.upsert(scope, %{
               hostname: hostname,
               ip: ip,
               type: "kiosk",
               tags: ["site=SITE01"]
             })

    assert device.uid == live.uid
    assert device.hostname == hostname
    assert is_nil(device.deleted_at)
    assert {:ok, still_deleted} = Device.get_by_uid(tombstoned.uid, true, scope: scope)
    assert still_deleted.deleted_at
  end

  test "does not merge active hostname-only duplicate into resolved-IP canonical device", %{scope: scope} do
    hostname = "manual-merge-#{System.unique_integer([:positive])}.example"
    assert {:ok, resolved_ip} = HostnameResolverStub.resolve(hostname)

    assert {:ok, canonical} =
             ManualDeviceCreator.create(scope, %{
               hostname: "",
               ip: resolved_ip,
               type: "server",
               tags: []
             })

    assert {:ok, legacy} =
             create_device(scope, %{
               uid: "legacy-duplicate-#{System.unique_integer([:positive])}",
               hostname: hostname,
               ip: nil,
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, device} =
             ManualDeviceCreator.create(scope, %{
               hostname: hostname,
               ip: "",
               type: "router",
               tags: ["location=lab"]
             })

    assert device.uid == canonical.uid
    assert device.hostname == hostname
    assert device.ip == resolved_ip
    assert device.type == "router"
    assert device.type_id == 12
    assert device.tags == %{"location" => "lab"}

    assert {:ok, untouched_legacy} = Device.get_by_uid(legacy.uid, false, scope: scope)
    assert is_nil(untouched_legacy.deleted_at)
    assert untouched_legacy.ip == nil
    assert untouched_legacy.type_id == 0
    assert untouched_legacy.tags == %{}

    assert_hostname_decision_and_task(canonical.uid, legacy.uid, hostname, resolved_ip)
  end

  test "hostname-only match on a soft-deleted device leaves it deleted with no revival audit and records a decision",
       %{scope: scope} do
    hostname = "manual-tombstone-#{System.unique_integer([:positive])}.example.com"
    submitted_ip = "198.51.100.70"

    assert {:ok, tombstone} =
             create_device(scope, %{
               uid: "tombstone-hostname-only-#{System.unique_integer([:positive])}",
               hostname: hostname,
               ip: nil,
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, _deleted} =
             tombstone
             |> Ash.Changeset.for_update(:soft_delete, %{
               deleted_by: "operator",
               deleted_reason: "retired"
             })
             |> Ash.update(scope: scope)

    assert {:ok, created} =
             ManualDeviceCreator.create(scope, %{
               hostname: hostname,
               ip: submitted_ip,
               type: "server"
             })

    assert created.uid != tombstone.uid
    assert created.ip == submitted_ip
    assert {:ok, still_deleted} = Device.get_by_uid(tombstone.uid, true, scope: scope)
    assert still_deleted.deleted_at
    assert revival_audit_count(tombstone.uid) == 0

    assert_hostname_decision_and_task(created.uid, tombstone.uid, hostname, submitted_ip)
  end

  test "a merged-away tombstone carrying the hostname is not reviewed as a hostname candidate", %{scope: scope} do
    hostname = "merged-tombstone-#{System.unique_integer([:positive])}.example.com"
    submitted_ip = "198.51.100.72"

    assert {:ok, merged} =
             create_device(scope, %{
               uid: "merged-tombstone-#{System.unique_integer([:positive])}",
               hostname: hostname,
               ip: nil,
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, _deleted} =
             merged
             |> Ash.Changeset.for_update(:soft_delete, %{
               deleted_by: "merge_engine",
               deleted_reason: "merged"
             })
             |> Ash.update(scope: scope)

    assert {:ok, created} =
             ManualDeviceCreator.create(scope, %{
               hostname: hostname,
               ip: submitted_ip,
               type: "server"
             })

    assert created.uid != merged.uid

    {:ok, decisions} = IdentityDecision.for_device(created.uid, actor: SystemActor.system(:test))
    refute Enum.any?(decisions, &(&1.reason == "hostname_agreement_not_identity"))
  end

  test "CSV import matching only a tombstone by hostname leaves it deleted and records a decision", %{
    scope: scope
  } do
    hostname = "csv-tombstone-#{System.unique_integer([:positive])}.example.com"
    submitted_ip = "198.51.100.71"

    assert {:ok, tombstone} =
             create_device(scope, %{
               uid: "csv-tombstone-#{System.unique_integer([:positive])}",
               hostname: hostname,
               ip: nil,
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, _deleted} =
             tombstone
             |> Ash.Changeset.for_update(:soft_delete, %{
               deleted_by: "operator",
               deleted_reason: "retired"
             })
             |> Ash.update(scope: scope)

    assert {:ok, {1, 0}} =
             IndexCsvImport.import_devices(scope, [
               %{hostname: hostname, ip: submitted_ip, type: "server", source_line: 2}
             ])

    assert {:ok, still_deleted} = Device.get_by_uid(tombstone.uid, true, scope: scope)
    assert still_deleted.deleted_at
    assert revival_audit_count(tombstone.uid) == 0

    assert {:ok, [created]} = Device.get_by_ip(submitted_ip, false, scope: scope)
    assert created.uid != tombstone.uid
    assert_hostname_decision_and_task(created.uid, tombstone.uid, hostname, submitted_ip)
  end

  test "when both a live device and a tombstone carry the hostname, reviews only the live device", %{
    scope: scope
  } do
    hostname = "live-and-tombstone-#{System.unique_integer([:positive])}.example.com"
    submitted_ip = "198.51.100.12"

    assert {:ok, live} =
             create_device(scope, %{
               uid: "live-host-#{System.unique_integer([:positive])}",
               hostname: hostname,
               ip: nil,
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, tombstone} =
             create_device(scope, %{
               uid: "dead-host-#{System.unique_integer([:positive])}",
               hostname: hostname,
               ip: nil,
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, _deleted} =
             tombstone
             |> Ash.Changeset.for_update(:soft_delete, %{
               deleted_by: "operator",
               deleted_reason: "retired"
             })
             |> Ash.update(scope: scope)

    assert {:ok, created} =
             ManualDeviceCreator.create(scope, %{
               hostname: hostname,
               ip: submitted_ip,
               type: "server"
             })

    assert created.uid != live.uid
    assert created.uid != tombstone.uid
    assert {:ok, still_deleted} = Device.get_by_uid(tombstone.uid, true, scope: scope)
    assert still_deleted.deleted_at
    assert revival_audit_count(tombstone.uid) == 0

    assert_hostname_decision_and_task(created.uid, live.uid, hostname, submitted_ip)

    {:ok, tombstone_decisions} = IdentityDecision.for_device(tombstone.uid, actor: SystemActor.system(:test))
    refute Enum.any?(tombstone_decisions, &(&1.reason == "hostname_agreement_not_identity"))
  end

  test "hostname review records the submitted address instead of the matched device's primary IP", %{
    scope: scope
  } do
    hostname = "submitted-ip-review-#{System.unique_integer([:positive])}.example.com"
    primary_ip = "192.0.2.10"
    submitted_ip = "192.0.2.50"

    assert {:ok, existing} =
             create_device(scope, %{
               uid: "ip-ident-holder-#{System.unique_integer([:positive])}",
               hostname: "initial-name.example.com",
               ip: primary_ip,
               type: "server",
               type_id: 1,
               is_managed: true,
               is_active: true
             })

    assert {:ok, _identifier} =
             DeviceIdentifier
             |> Ash.Changeset.for_create(:register, %{
               device_id: existing.uid,
               identifier_type: :ip,
               identifier_value: submitted_ip,
               partition: "default"
             })
             |> Ash.create(scope: scope)

    assert {:ok, other} =
             create_device(scope, %{
               uid: "same-host-other-#{System.unique_integer([:positive])}",
               hostname: hostname,
               ip: nil,
               type_id: 0,
               is_managed: true,
               is_active: true
             })

    assert {:ok, :updated, updated} =
             ManualDeviceCreator.upsert(scope, %{
               hostname: hostname,
               ip: submitted_ip
             })

    assert updated.uid == existing.uid
    assert updated.ip == primary_ip

    assert_hostname_decision_and_task(updated.uid, other.uid, hostname, submitted_ip)
  end

  test "multiple live devices sharing a hostname open no decision and surface the collision count", %{
    scope: scope
  } do
    hostname = "shared-appliance-#{System.unique_integer([:positive])}.example.com"

    for idx <- 1..2 do
      assert {:ok, _} =
               create_device(scope, %{
                 uid: "shared-host-#{idx}-#{System.unique_integer([:positive])}",
                 hostname: hostname,
                 ip: "198.51.100.#{80 + idx}",
                 type_id: 0,
                 is_managed: true,
                 is_active: true
               })
    end

    assert {:ok, created, {:hostname_collision, collision}} =
             ManualDeviceCreator.create(scope, %{
               hostname: hostname,
               ip: "198.51.100.90",
               type: "server"
             })

    assert collision == %{hostname: hostname, partition: "default", count: 2}

    actor = SystemActor.system(:test)
    {:ok, decisions} = IdentityDecision.for_device(created.uid, actor: actor)
    refute Enum.any?(decisions, &(&1.reason == "hostname_agreement_not_identity"))
    {:ok, tasks} = DeduplicationTask.for_device(created.uid, actor: actor)
    assert tasks == []

    assert {:ok, summary} =
             BulkDeviceImporter.import_chunks(
               scope,
               [%{hostname: hostname, ip: "198.51.100.91", type: "server", source_line: 2}],
               reconcile: false
             )

    assert summary.created == 1
    assert summary.failed == 0
    assert [warning] = summary.warnings
    assert warning =~ "3 other live devices"
    assert warning =~ hostname

    assert {:ok, csv_result} =
             IndexCsvImport.import_devices(scope, [
               %{hostname: hostname, ip: "198.51.100.92", type: "server", source_line: 3}
             ])

    assert csv_result.created == 1
    assert csv_result.failed == 0
    assert [csv_warning] = csv_result.warnings
    assert csv_warning =~ "4 other live devices"
    assert csv_warning =~ hostname
  end

  test "the same IP can be created independently in default and another partition", %{
    scope: scope
  } do
    ip = "203.0.113.#{rem(System.unique_integer([:positive]), 200) + 20}"

    assert {:ok, isolation} =
             ManualDeviceCreator.create(scope, %{
               hostname: "host08.example.com",
               ip: ip,
               type: "kiosk",
               tags: ["role=isolation"]
             })

    assert isolation.partition == "default"

    assert {:ok, monitoring} =
             ManualDeviceCreator.create(scope, %{
               hostname: "host09.example.com",
               ip: ip,
               partition: "lab",
               type: "kiosk",
               tags: ["role=monitoring"]
             })

    assert monitoring.partition == "lab"
    assert monitoring.uid != isolation.uid
    assert monitoring.ip == isolation.ip

    assert {:ok, :updated, updated_monitoring} =
             ManualDeviceCreator.upsert(scope, %{
               hostname: "host09.example.com",
               ip: ip,
               partition: "lab",
               tags: ["site=SITE03"]
             })

    assert updated_monitoring.uid == monitoring.uid
    assert updated_monitoring.tags["role"] == "monitoring"
    assert updated_monitoring.tags["site"] == "SITE03"

    assert {:ok, still_isolation} = Device.get_by_uid(isolation.uid, false, scope: scope)
    assert still_isolation.tags == %{"role" => "isolation"}
    refute still_isolation.tags["site"]
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_app_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  defp create_device(scope, attrs) do
    Device
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(scope: scope)
  end

  defp assert_hostname_decision_and_task(incoming_uid, existing_uid, hostname, submitted_ip) do
    actor = SystemActor.system(:test)
    pair = Enum.sort([incoming_uid, existing_uid])

    {:ok, decisions} = IdentityDecision.for_device(incoming_uid, actor: actor)

    assert [decision] =
             Enum.filter(
               decisions,
               &(&1.decision_kind == :policy_block and
                   &1.reason == "hostname_agreement_not_identity" and
                   &1.source == "manual_device_hostname" and
                   &1.device_uids == pair)
             )

    assert decision.subject == submitted_ip
    assert decision.evidence["ip"] == submitted_ip
    assert decision.evidence["name"] == hostname
    assert decision.evidence["incoming_device_uid"] == incoming_uid
    assert decision.evidence["existing_device_uid"] == existing_uid

    {:ok, tasks} = DeduplicationTask.for_device(incoming_uid, actor: actor)
    assert Enum.any?(tasks, &(&1.device_uids == pair and &1.status == :open))
  end

  defp revival_audit_count(uid) do
    {:ok, %{rows: [[count]]}} =
      Repo.query("SELECT count(*) FROM platform.device_revival_audit WHERE device_uid = $1", [uid])

    count
  end
end
