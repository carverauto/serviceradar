defmodule ServiceRadar.NetworkDiscovery.MapperDeviceCreationTest do
  @moduledoc """
  Integration tests for mapper device creation when no existing device
  matches the polled IP address.
  """

  use ServiceRadar.DataCase, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.InterfaceMacs
  alias ServiceRadar.Inventory.IdentityDecision
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.Sync.AttributeStrength
  alias ServiceRadar.Inventory.Sync.RankedAttributeWrite
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:mapper_device_creation_test)
    {:ok, actor: actor}
  end

  test "DIRE generates deterministic sr: UUID for mapper-discovered device", %{actor: _actor} do
    ids = %{
      agent_id: nil,
      armis_id: nil,
      integration_id: nil,
      netbox_id: nil,
      mac: "AABBCCDDEEFF",
      ip: "192.168.99.1",
      partition: "default"
    }

    device_uid = IdentityReconciler.generate_deterministic_device_id(ids)

    # Should be a proper sr: UUID
    assert String.starts_with?(device_uid, "sr:")

    # Should be deterministic — same input produces same output
    device_uid_2 = IdentityReconciler.generate_deterministic_device_id(ids)
    assert device_uid == device_uid_2
  end

  test "DIRE generates different UUIDs for different IPs with no MAC", %{actor: _actor} do
    ids_a = %{
      agent_id: nil,
      armis_id: nil,
      integration_id: nil,
      netbox_id: nil,
      mac: nil,
      ip: "192.168.99.10",
      partition: "default"
    }

    ids_b = %{
      agent_id: nil,
      armis_id: nil,
      integration_id: nil,
      netbox_id: nil,
      mac: nil,
      ip: "192.168.99.11",
      partition: "default"
    }

    uid_a = IdentityReconciler.generate_deterministic_device_id(ids_a)
    uid_b = IdentityReconciler.generate_deterministic_device_id(ids_b)

    assert uid_a != uid_b
  end

  test "mapper-created device gets correct discovery_sources", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    device_uid = "sr:" <> Ecto.UUID.generate()
    ip = unique_test_ip(198, 18, 150, uniq)

    attrs = %{
      uid: device_uid,
      ip: ip,
      discovery_sources: ["mapper"]
    }

    assert {:ok, device} =
             Device
             |> Ash.Changeset.for_create(:create, attrs)
             |> Ash.create(actor: actor)

    assert device.uid == device_uid
    assert device.ip == ip
    assert device.discovery_sources == ["mapper"]
    assert IdentityReconciler.serviceradar_uuid?(device.uid)
  end

  test "mapper does not create duplicate device for existing IP", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 18, uniq)
    existing_uid = "sr:" <> Ecto.UUID.generate()

    # Create an existing device at this IP
    {:ok, existing} =
      Device
      |> Ash.Changeset.for_create(:create, %{uid: existing_uid, ip: ip})
      |> Ash.create(actor: actor)

    # Verify lookup finds the existing device
    query = Ash.Query.for_read(Device, :by_ip, %{ip: ip})

    {:ok, devices} = Ash.read(query, actor: actor)

    refute Enum.empty?(devices)
    assert Enum.any?(devices, &(&1.uid == existing.uid))
  end

  test "device can be created with management_device_id", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    parent_uid = "sr:" <> Ecto.UUID.generate()
    child_uid = "sr:" <> Ecto.UUID.generate()
    parent_ip = unique_test_ip(192, 168, uniq)
    child_ip = unique_test_ip(203, 0, 113, uniq + 1)

    # Create parent device
    {:ok, _parent} =
      Device
      |> Ash.Changeset.for_create(:create, %{uid: parent_uid, ip: parent_ip})
      |> Ash.create(actor: actor)

    # Create child device with management_device_id pointing to parent
    {:ok, child} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: child_uid,
        ip: child_ip,
        management_device_id: parent_uid,
        discovery_sources: ["mapper"]
      })
      |> Ash.create(actor: actor)

    assert child.management_device_id == parent_uid
    assert child.ip == child_ip
  end

  test "device can be created without management_device_id", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    device_uid = "sr:" <> Ecto.UUID.generate()
    ip = unique_test_ip(198, 19, uniq)

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: device_uid,
        ip: ip,
        discovery_sources: ["mapper"]
      })
      |> Ash.create(actor: actor)

    assert device.management_device_id == nil
    assert device.ip == ip
  end

  test "mapper device UID is stable for same IP across reordered interface MAC payloads", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 18, 200, uniq)
    mac_a = unique_global_test_mac(uniq)
    mac_b = unique_global_test_mac(uniq + 1)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    payload_a =
      Jason.encode!([
        %{
          "device_id" => "default:#{ip}",
          "partition" => "default",
          "device_ip" => ip,
          "if_index" => 1,
          "if_name" => "eth0",
          "if_phys_address" => mac_a,
          "timestamp" => ts
        },
        %{
          "device_id" => "default:#{ip}",
          "partition" => "default",
          "device_ip" => ip,
          "if_index" => 2,
          "if_name" => "eth1",
          "if_phys_address" => mac_b,
          "timestamp" => ts
        }
      ])

    payload_b =
      Jason.encode!([
        %{
          "device_id" => "default:#{ip}",
          "partition" => "default",
          "device_ip" => ip,
          "if_index" => 2,
          "if_name" => "eth1",
          "if_phys_address" => mac_b,
          "timestamp" => ts
        },
        %{
          "device_id" => "default:#{ip}",
          "partition" => "default",
          "device_ip" => ip,
          "if_index" => 1,
          "if_name" => "eth0",
          "if_phys_address" => mac_a,
          "timestamp" => ts
        }
      ])

    :ok = Phoenix.PubSub.subscribe(ServiceRadar.PubSub, DevicePubSub.invalidation_topic())
    assert :ok = MapperResultsIngestor.ingest_interfaces(payload_a, %{})

    devices_after_first = wait_for_devices_by_ip(actor, ip)

    assert length(devices_after_first) == 1
    first_uid = hd(devices_after_first).uid
    assert_receive {:devices_invalidated, [^first_uid]}
    assert hd(devices_after_first).metadata["identity_state"] == "provisional"
    assert hd(devices_after_first).metadata["identity_source"] == "mapper_primary_mac_seed"

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload_b, %{})

    devices_after_second = wait_for_devices_by_ip(actor, ip)

    assert length(devices_after_second) == 1
    assert hd(devices_after_second).uid == first_uid
  end

  test "VRRP interface MAC cannot seed a first-sighting mapper device", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 18, 210, uniq)
    vrrp_mac = "E2:44:AC:EB:E7:44"
    normalized_vrrp_mac = IdentityReconciler.normalize_mac(vrrp_mac)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    expected_uid =
      IdentityReconciler.generate_deterministic_device_id(%{
        agent_id: nil,
        armis_id: nil,
        integration_id: nil,
        netbox_id: nil,
        mac: nil,
        ip: ip,
        partition: "default"
      })

    payload =
      Jason.encode!([
        %{
          "device_id" => "default:#{ip}",
          "partition" => "default",
          "device_ip" => ip,
          "if_index" => 2,
          "if_name" => "vrrp10",
          "if_descr" => "vrrp10",
          "if_type" => 6,
          "if_phys_address" => vrrp_mac,
          "timestamp" => ts
        }
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert [device] = wait_for_devices_by_ip(actor, ip)
    assert device.uid == expected_uid
    assert device.mac == nil
    assert device.metadata["identity_source"] == "mapper_ip_seed"

    identifier_query =
      Ash.Query.for_read(DeviceIdentifier, :lookup, %{
        identifier_type: :mac,
        identifier_value: normalized_vrrp_mac,
        partition: "default"
      })

    assert {:ok, []} = Ash.read(identifier_query, actor: actor)

    assert {:ok, interfaces} =
             Interface
             |> Ash.Query.filter(device_id == ^device.uid)
             |> Ash.read(actor: actor)

    assert Enum.any?(interfaces, &(&1.if_name == "vrrp10"))
  end

  test "mapper reuses the existing deterministic device when interface MAC is seen on a new IP",
       %{
         actor: actor
       } do
    uniq = System.unique_integer([:positive, :monotonic])
    old_ip = unique_test_ip(100, 120, uniq)
    new_ip = unique_test_ip(100, 121, uniq + 1)
    mac = unique_global_test_mac(uniq)
    normalized_mac = IdentityReconciler.normalize_mac(mac)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    old_payload =
      Jason.encode!([
        %{
          "device_id" => "default:#{old_ip}",
          "partition" => "default",
          "device_ip" => old_ip,
          "if_index" => 1,
          "if_name" => "eth0",
          "if_phys_address" => mac,
          "timestamp" => ts
        }
      ])

    new_payload =
      Jason.encode!([
        %{
          "device_id" => "default:#{new_ip}",
          "partition" => "default",
          "device_ip" => new_ip,
          "if_index" => 1,
          "if_name" => "eth0",
          "if_phys_address" => mac,
          "timestamp" => ts
        }
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(old_payload, %{})

    {:ok, [device_after_old]} =
      Device
      |> Ash.Query.for_read(:by_ip, %{ip: old_ip})
      |> Ash.read(actor: actor)

    assert device_after_old.metadata["identity_source"] == "mapper_primary_mac_seed"
    assert device_after_old.mac == normalized_mac

    assert :ok = MapperResultsIngestor.ingest_interfaces(new_payload, %{})

    # The MAC identifies the device, so the poll at the new address resolves to it, and the
    # device moves there: the old address is not one it reports any more.
    assert [moved] = wait_for_devices_by_ip(actor, new_ip)
    assert moved.uid == device_after_old.uid
    assert wait_for_devices_by_ip(actor, old_ip, 1) == []

    {:ok, interfaces} =
      Interface
      |> Ash.Query.filter(device_id == ^device_after_old.uid)
      |> Ash.read(actor: actor)

    assert Enum.any?(interfaces, fn interface ->
             IdentityReconciler.normalize_mac(interface.if_phys_address) == normalized_mac
           end)

    {:ok, old_aliases} = DeviceAliasState.lookup_by_value(:ip, old_ip, actor: actor)
    assert Enum.any?(old_aliases, &(&1.device_id == device_after_old.uid))

    {:ok, new_aliases} = DeviceAliasState.lookup_by_value(:ip, new_ip, actor: actor)
    assert Enum.any?(new_aliases, &(&1.device_id == device_after_old.uid))
  end

  test "mapper device creation registers interface MAC evidence through DIRE without the polling agent identity",
       %{
         actor: actor
       } do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 100, uniq)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    mac = unique_global_test_mac(uniq)
    normalized_mac = IdentityReconciler.normalize_mac(mac)
    polling_agent_id = "agent-mapper-poller-#{uniq}"

    payload =
      Jason.encode!([
        %{
          "agent_id" => polling_agent_id,
          "device_id" => "default:#{ip}",
          "partition" => "default",
          "device_ip" => ip,
          "if_index" => 1,
          "if_name" => "eth0",
          "if_phys_address" => mac,
          "timestamp" => ts
        }
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    devices = wait_for_devices_by_ip(actor, ip)
    assert length(devices) == 1
    device = hd(devices)

    # The interface MAC is registered as identity evidence for the polled
    # device, with confidence derived from the IEEE local bit.
    query =
      Ash.Query.for_read(DeviceIdentifier, :lookup, %{
        identifier_type: :mac,
        identifier_value: normalized_mac,
        partition: "default"
      })

    assert {:ok, [identifier | _]} = Ash.read(query, actor: actor)
    assert identifier.device_id == device.uid
    assert identifier.confidence == :strong

    # Polling Agent Exclusion: the agent that performed the poll must never
    # be registered as an identifier of the polled device.
    {:ok, device_identifiers} =
      DeviceIdentifier
      |> Ash.Query.for_read(:by_device, %{device_id: device.uid})
      |> Ash.read(actor: actor)

    refute Enum.any?(device_identifiers, &(&1.identifier_type == :agent_id))

    refute Enum.any?(
             device_identifiers,
             &(to_string(&1.identifier_value) == polling_agent_id)
           )
  end

  test "mapper resolves to existing device when interface MAC matches a registered identifier",
       %{
         actor: actor
       } do
    uniq = System.unique_integer([:positive, :monotonic])
    existing_uid = "sr:" <> Ecto.UUID.generate()
    existing_ip = unique_test_ip(10, 30, uniq)
    new_ip = unique_test_ip(10, 31, uniq + 1)
    mac = unique_global_test_mac(uniq)
    normalized_mac = IdentityReconciler.normalize_mac(mac)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    # Existing device with a non-deterministic uid: only the identifier row
    # (not uid derivation) can resolve the mapper update onto it.
    {:ok, _existing} =
      Device
      |> Ash.Changeset.for_create(:create, %{uid: existing_uid, ip: existing_ip})
      |> Ash.create(actor: actor)

    assert :ok =
             IdentityReconciler.register_identifiers(
               existing_uid,
               %{
                 agent_id: nil,
                 armis_id: nil,
                 integration_id: nil,
                 netbox_id: nil,
                 mac: normalized_mac,
                 macs: [normalized_mac],
                 legacy_mac: nil,
                 ip: existing_ip,
                 partition: "default"
               },
               actor: actor
             )

    payload =
      Jason.encode!([
        %{
          "device_id" => "default:#{new_ip}",
          "partition" => "default",
          "device_ip" => new_ip,
          "if_index" => 1,
          "if_name" => "eth0",
          "if_phys_address" => mac,
          "timestamp" => ts
        }
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    # No new device: DIRE resolves the MAC identifier to the existing device, which moves to
    # the polled address.
    assert [moved] = wait_for_devices_by_ip(actor, new_ip)
    assert moved.uid == existing_uid

    {:ok, interfaces} =
      Interface
      |> Ash.Query.filter(device_id == ^existing_uid)
      |> Ash.read(actor: actor)

    assert Enum.any?(interfaces, fn interface ->
             IdentityReconciler.normalize_mac(interface.if_phys_address) == normalized_mac
           end)
  end

  test "a MAC-identified poll never lands on a stale alias holder of the polled address", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    holder_uid = "sr:" <> Ecto.UUID.generate()
    holder_ip = unique_test_ip(10, 10, uniq)
    stale_alias_ip = unique_test_ip(198, 18, uniq + 1)
    mac = unique_global_test_mac(uniq)
    normalized_mac = IdentityReconciler.normalize_mac(mac)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    {:ok, _holder} =
      Device
      |> Ash.Changeset.for_create(:create, %{uid: holder_uid, ip: holder_ip})
      |> Ash.create(actor: actor)

    {:ok, alias_state} =
      DeviceAliasState.create_detected(
        %{
          device_id: holder_uid,
          partition: "default",
          alias_type: :ip,
          alias_value: stale_alias_ip,
          metadata: %{"source" => "test"}
        },
        actor: actor
      )

    {:ok, _stale} = DeviceAliasState.mark_stale(alias_state, actor: actor)

    payload =
      Jason.encode!([
        %{
          "device_id" => "default:#{stale_alias_ip}",
          "partition" => "default",
          "device_ip" => stale_alias_ip,
          "if_index" => 1,
          "if_name" => "eth0",
          "if_phys_address" => mac,
          "timestamp" => ts
        }
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    # The polled device reports a MAC no record holds, so it is a device of its own, whatever
    # a stale alias says about the address it was polled at.
    polled_uid = mac_owner(actor, normalized_mac)
    assert is_binary(polled_uid)
    assert polled_uid != holder_uid
    assert [%Device{uid: ^polled_uid}] = wait_for_devices_by_ip(actor, stale_alias_ip)

    assert interface_macs_of(actor, holder_uid) == MapSet.new()
    assert MapSet.member?(interface_macs_of(actor, polled_uid), normalized_mac)

    {:ok, interfaces} =
      Interface
      |> Ash.Query.filter(device_ip == ^stale_alias_ip)
      |> Ash.read(actor: actor)

    assert interfaces != []
    assert Enum.all?(interfaces, &(&1.device_id == polled_uid))

    {:ok, aliases} = DeviceAliasState.lookup_by_value(:ip, stale_alias_ip, actor: actor)

    refute Enum.any?(aliases, &(&1.device_id == holder_uid and &1.state == :confirmed))
  end

  test "a device polled at an address another device's record still holds gets its own record",
       %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 10, uniq)
    mac_a = unique_global_test_mac(uniq)
    mac_b = unique_global_test_mac(uniq + 1)
    normalized_a = IdentityReconciler.normalize_mac(mac_a)
    normalized_b = IdentityReconciler.normalize_mac(mac_b)

    # Device A is polled at the address and gets a record there.
    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac_a]), %{})
    assert [%Device{uid: a_uid}] = wait_for_devices_by_ip(actor, ip)
    assert mac_owner(actor, normalized_a) == a_uid

    # DHCP moves A away and gives the address to device B; A's record still holds it. Polling B
    # there must not hand B's interface table to A's record.
    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac_b]), %{})

    b_uid = mac_owner(actor, normalized_b)
    assert is_binary(b_uid)
    assert b_uid != a_uid

    refute MapSet.member?(interface_macs_of(actor, a_uid), normalized_b)
    assert MapSet.member?(interface_macs_of(actor, b_uid), normalized_b)

    {:ok, b_interfaces} =
      Interface
      |> Ash.Query.filter(device_id == ^b_uid)
      |> Ash.read(actor: actor)

    assert Enum.any?(b_interfaces, fn interface ->
             IdentityReconciler.normalize_mac(interface.if_phys_address) == normalized_b
           end)
  end

  test "a randomized MAC never identifies the polled device", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    owner_uid = "sr:" <> Ecto.UUID.generate()
    owner_ip = unique_test_ip(198, 51, 30, uniq)
    polled_ip = unique_test_ip(198, 51, 40, uniq + 1)
    laa_mac = unique_laa_test_mac(uniq)
    normalized_laa = IdentityReconciler.normalize_mac(laa_mac)

    {:ok, _owner} =
      Device
      |> Ash.Changeset.for_create(:create, %{uid: owner_uid, ip: owner_ip})
      |> Ash.create(actor: actor)

    ids =
      IdentityReconciler.extract_strong_identifiers(%{
        device_id: nil,
        ip: owner_ip,
        mac: laa_mac,
        partition: "default",
        metadata: %{}
      })

    assert :ok = IdentityReconciler.register_identifiers(owner_uid, ids, actor: actor)
    assert mac_owner(actor, normalized_laa) == owner_uid

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(interface_payload(polled_ip, [laa_mac]), %{})

    assert [%Device{uid: polled_uid}] = wait_for_devices_by_ip(actor, polled_ip)
    assert polled_uid != owner_uid
    assert mac_owner(actor, normalized_laa) == owner_uid
    assert interface_macs_of(actor, owner_uid) == MapSet.new()
  end

  test "a poll does not revive a device an operator deleted", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 50, uniq)
    new_ip = unique_test_ip(198, 51, 60, uniq + 1)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, ip)

    assert {:ok, _deleted} =
             Device.soft_delete(device, "manual", Ecto.UUID.generate(), actor: actor)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(new_ip, [mac]), %{})

    assert {:ok, tombstone} = Device.get_by_uid(uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.deleted_reason == "manual"
    assert wait_for_devices_by_ip(actor, new_ip, 1) == []

    {:ok, interfaces} =
      Interface
      |> Ash.Query.filter(device_ip == ^new_ip)
      |> Ash.read(actor: actor)

    assert interfaces == []
    assert revival_audit_rows(uid) == []
  end

  test "purged operator, DIRE, and nil-actor tombstones gain one stable successor", %{
    actor: actor
  } do
    deletes = [
      fn device -> Device.soft_delete(device, "manual", Ecto.UUID.generate(), actor: actor) end,
      fn device ->
        Device.soft_delete(
          device,
          "dire_remediation_test_duplicate",
          "system:dire_remediation",
          actor: actor
        )
      end,
      fn device ->
        {:ok, _} = Device.soft_delete(device, "manual", Ecto.UUID.generate(), actor: actor)

        Repo.query!("UPDATE platform.ocsf_devices SET deleted_by = NULL WHERE uid = $1", [
          device.uid
        ])

        {:ok, device}
      end
    ]

    for delete <- deletes do
      uniq = System.unique_integer([:positive, :monotonic])
      ip = unique_test_ip(198, 51, 51, uniq)
      mac = unique_global_test_mac(uniq)

      assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
      assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, ip)
      ordinal = fleet_ordinal!(uid)

      assert {:ok, _} = delete.(device)

      assert {%{errors: 0}, _deleted} =
               DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [%{uid: uid}])

      assert {:ok, tombstone} = Device.get_by_uid(uid, true, actor: actor)
      assert tombstone.identity_purged_at
      assert tombstone.deleted_at
      assert fleet_ordinal!(uid) == ordinal

      assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
      assert [%Device{uid: successor}] = wait_for_devices_by_ip(actor, ip)
      assert successor == Ids.reseeded_device_id(uid)
      assert successor != uid
      assert fleet_ordinal!(successor) != ordinal
      assert fleet_ordinal!(uid) == ordinal

      assert {:ok, kept} = Device.get_by_uid(uid, true, actor: actor)
      assert kept.deleted_at
      assert kept.identity_purged_at
      assert kept.metadata["_seed_successor"] == successor
      assert revival_audit_rows(uid) == []
      assert mac_owner(actor, IdentityReconciler.normalize_mac(mac)) == successor

      assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
      assert [%Device{uid: ^successor}] = wait_for_devices_by_ip(actor, ip)
      assert fleet_ordinal!(uid) == ordinal
      assert {:ok, still} = Device.get_by_uid(uid, true, actor: actor)
      assert still.deleted_at
      assert still.identity_purged_at
    end
  end

  test "purged merged and retained tombstones do not gain a successor", %{actor: actor} do
    for reason <- ["merged" | Device.retained_reasons()] do
      uniq = System.unique_integer([:positive, :monotonic])
      ip = unique_test_ip(198, 51, 52, uniq)
      mac = unique_global_test_mac(uniq)

      assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
      assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, ip)

      assert {:ok, _} = Device.soft_delete(device, reason, "system:mapper_test", actor: actor)

      assert {%{errors: 0}, _deleted} =
               DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [%{uid: uid}])

      assert {:ok, purged} = Device.get_by_uid(uid, true, actor: actor)
      purged_revision = purged.identity_revision

      assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

      assert wait_for_devices_by_ip(actor, ip, 1) == []
      assert {:ok, tombstone} = Device.get_by_uid(uid, true, actor: actor)
      assert tombstone.deleted_at
      assert tombstone.deleted_reason == reason
      assert tombstone.identity_purged_at
      assert tombstone.identity_revision == purged_revision
      refute get_in(tombstone.metadata || %{}, ["_seed_successor"])
      assert revival_audit_rows(uid) == []

      # An operator's deletion keeps the identifiers that recognize the device.
      expected_owner = if reason in Device.operator_delete_reasons(), do: uid
      assert mac_owner(actor, IdentityReconciler.normalize_mac(mac)) == expected_owner
    end
  end

  test "a purged restorable system successor is rehydrated without a further successor", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 53, uniq)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: root_uid} = root] = wait_for_devices_by_ip(actor, ip)
    root_ordinal = fleet_ordinal!(root_uid)
    hard_purge!(root, actor, "manual", Ecto.UUID.generate())

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: successor}] = wait_for_devices_by_ip(actor, ip)
    assert successor == Ids.reseeded_device_id(root_uid)
    successor_ordinal = fleet_ordinal!(successor)
    assert {:ok, %Device{} = successor_row} = Device.get_by_uid(successor, false, actor: actor)

    assert {:ok, _} =
             Device.soft_delete(successor_row, "stale", "system:mapper_test_reaper", actor: actor)

    hard_purge_deleted!(successor)
    Repo.query!("DELETE FROM platform.device_identifiers WHERE device_id = $1", [successor])

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

    assert [%Device{uid: ^successor}] = wait_for_devices_by_ip(actor, ip)
    assert {:ok, revived} = Device.get_by_uid(successor, false, actor: actor)
    assert revived.deleted_at == nil
    assert revived.identity_purged_at == nil
    assert fleet_ordinal!(successor) == successor_ordinal
    assert fleet_ordinal!(root_uid) == root_ordinal
    refute device_row?(Ids.reseeded_device_id(successor))

    assert {:ok, tombstone} = Device.get_by_uid(root_uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.identity_purged_at
    assert tombstone.metadata["_seed_successor"] == successor
  end

  test "an unpurged restorable system successor reached from the root is restored", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 54, uniq)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: root_uid} = root] = wait_for_devices_by_ip(actor, ip)
    hard_purge!(root, actor, "manual", Ecto.UUID.generate())

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: successor} = successor_row] = wait_for_devices_by_ip(actor, ip)
    assert successor == Ids.reseeded_device_id(root_uid)
    successor_ordinal = fleet_ordinal!(successor)

    assert {:ok, _} =
             Device.soft_delete(successor_row, "stale", "system:mapper_test_reaper", actor: actor)

    Repo.query!("DELETE FROM platform.device_identifiers WHERE device_id = $1", [successor])

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

    assert [%Device{uid: ^successor}] = wait_for_devices_by_ip(actor, ip)
    assert {:ok, restored} = Device.get_by_uid(successor, false, actor: actor)
    assert restored.deleted_at == nil
    assert fleet_ordinal!(successor) == successor_ordinal
    refute device_row?(Ids.reseeded_device_id(successor))

    assert {:ok, tombstone} = Device.get_by_uid(root_uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.metadata["_seed_successor"] == successor
    assert mac_owner(actor, IdentityReconciler.normalize_mac(mac)) == successor
  end

  test "address-only rediscovery follows the retained identity lifecycle", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 56, uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ip), %{})
    assert [%Device{uid: root_uid} = root] = wait_for_devices_by_ip(actor, ip)
    assert root.metadata["identity_source"] == "mapper_ip_seed"
    root_ordinal = fleet_ordinal!(root_uid)
    hard_purge!(root, actor, "manual", Ecto.UUID.generate())

    # An identity-purged operator delete yields one fresh address-seeded successor.
    assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ip), %{})
    assert [%Device{uid: successor} = successor_row] = wait_for_devices_by_ip(actor, ip)
    assert successor == Ids.reseeded_device_id(root_uid)
    assert successor_row.metadata["identity_source"] == "mapper_ip_seed"
    successor_ordinal = fleet_ordinal!(successor)
    assert successor_ordinal != root_ordinal
    assert fleet_ordinal!(root_uid) == root_ordinal
    assert {:ok, tombstone} = Device.get_by_uid(root_uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.identity_purged_at
    assert tombstone.metadata["_seed_successor"] == successor

    # A purged system expiry reached through the chain keeps its uid and ordinal.
    assert {:ok, _} =
             Device.soft_delete(successor_row, "stale", "system:mapper_test_reaper", actor: actor)

    hard_purge_deleted!(successor)
    assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ip), %{})
    assert [%Device{uid: ^successor}] = wait_for_devices_by_ip(actor, ip)
    assert {:ok, revived} = Device.get_by_uid(successor, false, actor: actor)
    assert revived.deleted_at == nil
    assert revived.identity_purged_at == nil
    assert fleet_ordinal!(successor) == successor_ordinal
    refute device_row?(Ids.reseeded_device_id(successor))
  end

  test "an address-only poll adds no record where an operator deleted another source's device", %{
    actor: actor
  } do
    for {reason, live_count} <- [{"ui_delete", 0}, {"stale_ephemeral", 1}] do
      uniq = System.unique_integer([:positive, :monotonic])
      ip = unique_test_ip(198, 51, 58, uniq)

      # A uid of its own: the address seed does not name this device.
      device =
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          ip: ip,
          partition: "default",
          hostname: "poll-#{uniq}.example.com",
          discovery_sources: ["netbox"]
        })
        |> Ash.create!(actor: actor)

      assert {:ok, _} = Device.soft_delete(device, reason, "poll-test", actor: actor)

      assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ip), %{})

      assert %{rows: [[^live_count]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.ocsf_devices WHERE ip = $1 AND deleted_at IS NULL",
                 [ip]
               )

      assert {:ok, %{deleted_reason: ^reason}} = Device.get_by_uid(device.uid, true, actor: actor)
    end
  end

  test "address-only rediscovery leaves a purged retained tombstone deleted", %{actor: actor} do
    for reason <- ["merged" | Device.retained_reasons()] do
      uniq = System.unique_integer([:positive, :monotonic])
      ip = unique_test_ip(198, 51, 57, uniq)

      assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ip), %{})
      assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, ip)
      hard_purge!(device, actor, reason, "system:mapper_test")

      assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ip), %{})
      assert wait_for_devices_by_ip(actor, ip, 1) == []
      assert {:ok, tombstone} = Device.get_by_uid(uid, true, actor: actor)
      assert tombstone.deleted_reason == reason
      refute get_in(tombstone.metadata || %{}, ["_seed_successor"])
      refute device_row?(Ids.reseeded_device_id(uid))
    end
  end

  # fix-device-attribute-source-precedence, decision 12: a platform inventory's
  # management_device_id outranks the mapper's, including a clear to none, so the
  # mapper's fill of an empty parent must not put one back.
  test "the mapper does not refill a management parent a platform inventory cleared", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    controller_ip = unique_test_ip(198, 51, 58, uniq)
    ap_ip = unique_test_ip(198, 51, 59, uniq + 1)

    payload =
      managed_pair_payload(
        controller_ip,
        unique_global_test_mac(uniq),
        ap_ip,
        unique_global_test_mac(uniq + 1)
      )

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})
    assert [%Device{uid: controller_uid}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{uid: ap_uid, management_device_id: ^controller_uid}] =
             wait_for_devices_by_ip(actor, ap_ip)

    # The camera inventory's write: platform tier, clear to none.
    assert :ok =
             RankedAttributeWrite.write(ap_uid, %{management_device_id: nil}, %{
               "management_device_id" =>
                 AttributeStrength.tag(
                   "management_device_id",
                   :platform_inventory,
                   "camera_plugin"
                 )
             })

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})
    assert [%Device{uid: ^controller_uid}] = wait_for_devices_by_ip(actor, controller_ip)

    assert {:ok, %Device{management_device_id: nil}} =
             Device.get_by_uid(ap_uid, false, actor: actor)
  end

  test "same-poll rediscovery links a dependent to the controller successor", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    controller_ip = unique_test_ip(198, 51, 55, uniq)
    ap_ip = unique_test_ip(198, 51, 56, uniq + 1)
    controller_mac = unique_global_test_mac(uniq)
    ap_mac = unique_global_test_mac(uniq + 1)

    payload = managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac)
    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})
    assert [%Device{uid: controller_uid}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{uid: ap_uid, management_device_id: ^controller_uid}] =
             wait_for_devices_by_ip(actor, ap_ip)

    assert {:ok, controller} = Device.get_by_uid(controller_uid, false, actor: actor)
    assert {:ok, ap} = Device.get_by_uid(ap_uid, false, actor: actor)
    hard_purge!(controller, actor, "manual", Ecto.UUID.generate())
    hard_purge!(ap, actor, "manual", Ecto.UUID.generate())

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})
    controller_successor = Ids.reseeded_device_id(controller_uid)
    ap_successor = Ids.reseeded_device_id(ap_uid)

    assert [%Device{uid: ^controller_successor}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{uid: ^ap_successor, management_device_id: ^controller_successor}] =
             wait_for_devices_by_ip(actor, ap_ip)

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert [%Device{uid: ^controller_successor}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{uid: ^ap_successor, management_device_id: ^controller_successor}] =
             wait_for_devices_by_ip(actor, ap_ip)

    assert {:ok, controller_tombstone} = Device.get_by_uid(controller_uid, true, actor: actor)
    assert controller_tombstone.deleted_at
    assert controller_tombstone.metadata["_seed_successor"] == controller_successor
  end

  test "same-poll rediscovery links a new dependent to its rehydrated controller", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    controller_ip = unique_test_ip(198, 51, 57, uniq)
    ap_ip = unique_test_ip(198, 51, 58, uniq + 1)
    controller_mac = unique_global_test_mac(uniq)
    ap_mac = unique_global_test_mac(uniq + 1)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               interface_payload(controller_ip, [controller_mac]),
               %{}
             )

    assert [%Device{uid: controller_uid} = controller] =
             wait_for_devices_by_ip(actor, controller_ip)

    hard_purge!(controller, actor, "stale", "system:mapper_test_reaper")

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac),
               %{}
             )

    assert [%Device{uid: ^controller_uid}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{management_device_id: ^controller_uid}] =
             wait_for_devices_by_ip(actor, ap_ip)

    refute device_row?(Ids.reseeded_device_id(controller_uid))
  end

  test "same-poll rediscovery links a new dependent to the controller successor", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    controller_ip = unique_test_ip(198, 51, 59, uniq)
    ap_ip = unique_test_ip(198, 51, 60, uniq + 1)
    controller_mac = unique_global_test_mac(uniq)
    ap_mac = unique_global_test_mac(uniq + 1)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               interface_payload(controller_ip, [controller_mac]),
               %{}
             )

    assert [%Device{uid: controller_uid} = controller] =
             wait_for_devices_by_ip(actor, controller_ip)

    hard_purge!(controller, actor, "manual", Ecto.UUID.generate())
    controller_successor = Ids.reseeded_device_id(controller_uid)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac),
               %{}
             )

    assert [%Device{uid: ^controller_successor}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{management_device_id: ^controller_successor}] =
             wait_for_devices_by_ip(actor, ap_ip)

    assert {:ok, tombstone} = Device.get_by_uid(controller_uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.metadata["_seed_successor"] == controller_successor
  end

  test "same-poll rediscovery links a rehydrated dependent to the controller successor", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    controller_ip = unique_test_ip(198, 51, 61, uniq)
    ap_ip = unique_test_ip(198, 51, 62, uniq + 1)
    controller_mac = unique_global_test_mac(uniq)
    ap_mac = unique_global_test_mac(uniq + 1)
    payload = managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac)

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert [%Device{uid: controller_uid} = controller] =
             wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{uid: ap_uid, management_device_id: ^controller_uid} = ap] =
             wait_for_devices_by_ip(actor, ap_ip)

    hard_purge!(controller, actor, "manual", Ecto.UUID.generate())
    hard_purge!(ap, actor, "stale", "system:mapper_test_reaper")
    controller_successor = Ids.reseeded_device_id(controller_uid)

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert [%Device{uid: ^controller_successor}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{uid: ^ap_uid, management_device_id: ^controller_successor}] =
             wait_for_devices_by_ip(actor, ap_ip)

    refute device_row?(Ids.reseeded_device_id(ap_uid))
    assert {:ok, tombstone} = Device.get_by_uid(controller_uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.metadata["_seed_successor"] == controller_successor
  end

  test "mapper rediscovery adopts an anchorless provisional seed at the purged address", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 70, uniq)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: root_uid} = root] = wait_for_devices_by_ip(actor, ip)
    ordinal = fleet_ordinal!(root_uid)
    hard_purge!(root, actor, "manual", Ecto.UUID.generate())

    seed_uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _seed} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: seed_uid,
        ip: ip,
        metadata: %{
          "identity_state" => "provisional",
          "identity_source" => "operator_ip_seed"
        }
      })
      |> Ash.create(actor: actor)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

    assert [%Device{uid: ^seed_uid}] = wait_for_devices_by_ip(actor, ip)
    refute device_row?(Ids.reseeded_device_id(root_uid))
    assert {:ok, tombstone} = Device.get_by_uid(root_uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.identity_purged_at
    assert tombstone.metadata["_seed_successor"] == seed_uid
    assert fleet_ordinal!(root_uid) == ordinal
  end

  test "mapper rediscovery keeps a fresh successor when the address seed has an archived anchor",
       %{
         actor: actor
       } do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 73, uniq)
    mac = unique_global_test_mac(uniq)
    serial = "sr-archived-anchor-#{uniq}"

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: root_uid} = root] = wait_for_devices_by_ip(actor, ip)
    ordinal = fleet_ordinal!(root_uid)
    hard_purge!(root, actor, "manual", Ecto.UUID.generate())

    seed_uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _seed} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: seed_uid,
        ip: ip,
        metadata: %{
          "identity_state" => "provisional",
          "identity_source" => "operator_ip_seed"
        }
      })
      |> Ash.create(actor: actor)

    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: seed_uid,
        identifier_type: :hardware_serial,
        identifier_value: serial,
        partition: "default",
        confidence: :strong,
        source: "mapper_device_creation_test"
      })
      |> Ash.create(actor: actor)

    assert :ok =
             ServiceRadar.TestSupport.IdentifierArchiveFixtures.archive!(
               :hardware_serial,
               serial
             )

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

    successor = Ids.reseeded_device_id(root_uid)
    assert [%Device{uid: ^successor}] = wait_for_devices_by_ip(actor, ip)
    assert {:ok, kept_seed} = Device.get_by_uid(seed_uid, true, actor: actor)
    assert kept_seed.deleted_at == nil
    assert kept_seed.ip == nil
    assert (kept_seed.metadata || %{})["identity_source"] == "operator_ip_seed"

    assert {:ok, tombstone} = Device.get_by_uid(root_uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.identity_purged_at
    assert tombstone.metadata["_seed_successor"] == successor
    assert fleet_ordinal!(root_uid) == ordinal
  end

  test "a later poll keeps a dependent linked to its live parent", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    controller_ip = unique_test_ip(198, 51, 74, uniq)
    ap_ip = unique_test_ip(198, 51, 75, uniq + 1)
    other_ip = unique_test_ip(198, 51, 76, uniq + 2)
    controller_mac = unique_global_test_mac(uniq)
    ap_mac = unique_global_test_mac(uniq + 1)
    other_mac = unique_global_test_mac(uniq + 2)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac),
               %{}
             )

    assert [%Device{uid: controller_uid}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{uid: ap_uid, management_device_id: ^controller_uid}] =
             wait_for_devices_by_ip(actor, ap_ip)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               managed_pair_payload(other_ip, other_mac, ap_ip, ap_mac),
               %{}
             )

    assert [%Device{uid: other_uid}] = wait_for_devices_by_ip(actor, other_ip)
    assert other_uid != controller_uid
    assert device_reports_address?(actor, other_uid, ap_ip)

    assert [%Device{uid: ^ap_uid, management_device_id: ^controller_uid}] =
             wait_for_devices_by_ip(actor, ap_ip)
  end

  test "a later poll repairs a dependent whose parent is no longer live", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    controller_ip = unique_test_ip(198, 51, 77, uniq)
    ap_ip = unique_test_ip(198, 51, 78, uniq + 1)
    other_ip = unique_test_ip(198, 51, 79, uniq + 2)
    controller_mac = unique_global_test_mac(uniq)
    ap_mac = unique_global_test_mac(uniq + 1)
    other_mac = unique_global_test_mac(uniq + 2)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac),
               %{}
             )

    assert [%Device{uid: controller_uid} = controller] =
             wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{uid: ap_uid, management_device_id: ^controller_uid}] =
             wait_for_devices_by_ip(actor, ap_ip)

    assert {:ok, _} =
             Device.soft_delete(controller, "manual", Ecto.UUID.generate(), actor: actor)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               managed_pair_payload(other_ip, other_mac, ap_ip, ap_mac),
               %{}
             )

    assert [%Device{uid: other_uid}] = wait_for_devices_by_ip(actor, other_ip)
    assert device_reports_address?(actor, other_uid, ap_ip)

    assert [%Device{uid: ^ap_uid, management_device_id: ^other_uid}] =
             wait_for_devices_by_ip(actor, ap_ip)
  end

  # A management_device_id written before attribute provenance existed has no
  # recorded strength. One that names a deleted device counts as empty, so the
  # weakest (mapper) tier refills it; one that names a live device is kept.
  for {parent_state, base_octet, description} <- [
        {:deleted, 210, "refills an unrecorded parent that names a deleted device"},
        {:live, 220, "keeps an unrecorded parent that names a live device"}
      ] do
    test "a later poll #{description}", %{actor: actor} do
      uniq = System.unique_integer([:positive, :monotonic])
      controller_ip = "192.0.2.#{unquote(base_octet) + 1}"
      ap_ip = "192.0.2.#{unquote(base_octet) + 2}"
      other_ip = "192.0.2.#{unquote(base_octet) + 3}"
      controller_mac = unique_global_test_mac(uniq)
      ap_mac = unique_global_test_mac(uniq + 1)
      other_mac = unique_global_test_mac(uniq + 2)

      assert :ok =
               MapperResultsIngestor.ingest_interfaces(
                 managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac),
                 %{}
               )

      assert [%Device{uid: controller_uid} = controller] =
               wait_for_devices_by_ip(actor, controller_ip)

      assert [%Device{uid: ap_uid, management_device_id: ^controller_uid}] =
               wait_for_devices_by_ip(actor, ap_ip)

      Repo.query!(
        "UPDATE platform.ocsf_devices SET attribute_provenance = '{}'::jsonb WHERE uid = $1",
        [ap_uid]
      )

      if unquote(parent_state) == :deleted do
        assert {:ok, _} =
                 Device.soft_delete(controller, "manual", Ecto.UUID.generate(), actor: actor)
      end

      assert :ok =
               MapperResultsIngestor.ingest_interfaces(
                 managed_pair_payload(other_ip, other_mac, ap_ip, ap_mac),
                 %{}
               )

      assert [%Device{uid: other_uid}] = wait_for_devices_by_ip(actor, other_ip)
      assert device_reports_address?(actor, other_uid, ap_ip)

      expected_parent = if unquote(parent_state) == :deleted, do: other_uid, else: controller_uid

      assert [%Device{uid: ^ap_uid, management_device_id: ^expected_parent} = ap] =
               wait_for_devices_by_ip(actor, ap_ip)

      expected_provenance =
        if unquote(parent_state) == :deleted,
          do: %{"management_device_id" => %{"source" => "mapper", "strength" => 1}},
          else: %{}

      assert Map.take(ap.attribute_provenance, ["management_device_id"]) == expected_provenance
    end
  end

  test "a later poll links an existing dependent after successor progress", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    controller_ip = unique_test_ip(198, 51, 71, uniq)
    ap_ip = unique_test_ip(198, 51, 72, uniq + 1)
    controller_mac = unique_global_test_mac(uniq)
    ap_mac = unique_global_test_mac(uniq + 1)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               interface_payload(controller_ip, [controller_mac]),
               %{}
             )

    assert [%Device{uid: controller_uid} = controller] =
             wait_for_devices_by_ip(actor, controller_ip)

    hard_purge!(controller, actor, "manual", Ecto.UUID.generate())
    chain = Enum.scan(1..8, controller_uid, fn _, uid -> Ids.reseeded_device_id(uid) end)
    progress = Ids.reseeded_device_id(List.last(chain))

    chain
    |> Enum.with_index(1)
    |> Enum.each(fn {uid, index} ->
      {:ok, device} =
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: uid,
          ip: unique_test_ip(198, 51, 80 + index, uniq + index)
        })
        |> Ash.create(actor: actor)

      hard_purge!(device, actor, "manual", Ecto.UUID.generate())
    end)

    payload = managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac)
    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert wait_for_devices_by_ip(actor, controller_ip, 1) == []
    assert [%Device{management_device_id: nil}] = wait_for_devices_by_ip(actor, ap_ip)
    assert {:ok, progressed} = Device.get_by_uid(controller_uid, true, actor: actor)
    assert progressed.metadata["_seed_successor"] == progress
    refute device_row?(progress)

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert [%Device{uid: ^progress}] = wait_for_devices_by_ip(actor, controller_ip)

    assert [%Device{management_device_id: ^progress}] = wait_for_devices_by_ip(actor, ap_ip)
  end

  test "a poll rehydrates a purged identity and leaves an unpurged tombstone's recorded identity",
       %{
         actor: actor
       } do
    uniq = System.unique_integer([:positive, :monotonic])
    purged_ip = reserved_test_ip(uniq)
    unpurged_ip = reserved_test_ip(uniq + 1)
    purged_mac = unique_global_test_mac(uniq)
    unpurged_mac = unique_global_test_mac(uniq + 1)
    recorded_host = "sr-unpurged-#{uniq}.example.com"

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               interface_payload(purged_ip, [purged_mac]),
               %{}
             )

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               interface_payload(unpurged_ip, [unpurged_mac]),
               %{}
             )

    assert [%Device{uid: purged_uid} = purged] = wait_for_devices_by_ip(actor, purged_ip)
    assert [%Device{uid: unpurged_uid} = unpurged] = wait_for_devices_by_ip(actor, unpurged_ip)

    assert {:ok, _} =
             Device.soft_delete(purged, "stale", "system:mapper_test_reaper", actor: actor)

    assert {:ok, _} =
             Device.soft_delete(unpurged, "stale", "system:mapper_test_reaper", actor: actor)

    Repo.query!(
      """
      UPDATE platform.ocsf_devices
      SET identity_purged_at = timezone('utc', now()), hostname = NULL, metadata = '{}'::jsonb
      WHERE uid = $1
      """,
      [purged_uid]
    )

    Repo.query!(
      """
      UPDATE platform.ocsf_devices
      SET hostname = $1, identity_purged_at = NULL, metadata = '{}'::jsonb
      WHERE uid = $2
      """,
      [recorded_host, unpurged_uid]
    )

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               interface_payload(purged_ip, [purged_mac]),
               %{}
             )

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               interface_payload(unpurged_ip, [unpurged_mac]),
               %{}
             )

    assert {:ok, revived} = Device.get_by_uid(purged_uid, false, actor: actor)
    assert revived.deleted_at == nil
    assert revived.identity_purged_at == nil
    assert (revived.metadata || %{})["identity_source"] == "mapper_primary_mac_seed"

    assert {:ok, kept} = Device.get_by_uid(unpurged_uid, false, actor: actor)
    assert kept.deleted_at == nil
    assert kept.hostname == recorded_host
    refute (kept.metadata || %{})["identity_source"] == "mapper_primary_mac_seed"
  end

  test "a poll restores a device an automatic process deleted, through the audited restore", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 70, uniq)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, ip)

    assert {:ok, deleted} =
             Device.soft_delete(device, "stale", "system:mapper_test_reaper", actor: actor)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

    assert {:ok, restored} = Device.get_by_uid(uid, false, actor: actor)
    assert restored.deleted_at == nil
    assert restored.deleted_by == nil
    assert restored.identity_revision > deleted.identity_revision

    assert [{"system:mapper_test_reaper", "stale"}] = revival_audit_rows(uid)

    {:ok, interfaces} =
      Interface
      |> Ash.Query.filter(device_id == ^uid)
      |> Ash.read(actor: actor)

    assert interfaces != []
  end

  test "a device polled at two of its own addresses stays one device at its first address", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    wan_ip = unique_test_ip(203, 0, 113, uniq)
    lan_ip = unique_test_ip(198, 51, 20, uniq + 1)
    wan_mac = unique_global_test_mac(uniq)
    lan_mac = unique_global_test_mac(uniq + 1)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    interfaces = fn device_ip ->
      Jason.encode!([
        %{
          "device_id" => "default:#{device_ip}",
          "partition" => "default",
          "device_ip" => device_ip,
          "if_index" => 1,
          "if_name" => "wan0",
          "if_phys_address" => wan_mac,
          "ip_addresses" => [wan_ip <> "/24"],
          "timestamp" => ts
        },
        %{
          "device_id" => "default:#{device_ip}",
          "partition" => "default",
          "device_ip" => device_ip,
          "if_index" => 2,
          "if_name" => "lan0",
          "if_phys_address" => lan_mac,
          "ip_addresses" => [lan_ip <> "/24"],
          "timestamp" => ts
        }
      ])
    end

    assert :ok = MapperResultsIngestor.ingest_interfaces(interfaces.(wan_ip), %{})
    assert [%Device{uid: router_uid}] = wait_for_devices_by_ip(actor, wan_ip)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interfaces.(lan_ip), %{})

    # Both polls resolve to the one record the interface MACs identify, and the record keeps
    # its address: the WAN address is still one the router reports.
    assert [%Device{uid: ^router_uid}] = wait_for_devices_by_ip(actor, wan_ip)
    assert wait_for_devices_by_ip(actor, lan_ip, 1) == []

    {:ok, lan_polled} =
      Interface
      |> Ash.Query.filter(device_ip == ^lan_ip)
      |> Ash.read(actor: actor)

    assert lan_polled != []
    assert Enum.all?(lan_polled, &(&1.device_id == router_uid))
  end

  test "a restored device polled at two addresses in one batch keeps both addresses' interfaces",
       %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    wan_ip = unique_test_ip(203, 0, 113, uniq)
    lan_ip = unique_test_ip(198, 51, 20, uniq + 1)
    wan_mac = unique_global_test_mac(uniq)
    lan_mac = unique_global_test_mac(uniq + 1)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    wan0 = {1, "wan0", wan_mac, wan_ip}
    lan0 = {2, "lan0", lan_mac, lan_ip}

    # Interfaces are current state, one row per (device, interface): a poll's rows carry the
    # address it was polled at. Each address below reports a different interface, so a dropped
    # poll leaves its interface row on the address of the earlier poll.
    payload = fn polls ->
      polls
      |> Enum.flat_map(fn {device_ip, interfaces} ->
        Enum.map(interfaces, fn {if_index, if_name, mac, address} ->
          %{
            "device_id" => "default:#{device_ip}",
            "partition" => "default",
            "device_ip" => device_ip,
            "if_index" => if_index,
            "if_name" => if_name,
            "if_phys_address" => mac,
            "ip_addresses" => [address <> "/24"],
            "timestamp" => ts
          }
        end)
      end)
      |> Jason.encode!()
    end

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload.([{wan_ip, [wan0, lan0]}]), %{})
    assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, wan_ip)

    assert {:ok, deleted} =
             Device.soft_delete(device, "stale", "system:mapper_test_reaper", actor: actor)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(
               payload.([{wan_ip, [wan0]}, {lan_ip, [lan0]}]),
               %{}
             )

    assert {:ok, restored} = Device.get_by_uid(uid, false, actor: actor)
    assert restored.deleted_at == nil
    assert restored.identity_revision > deleted.identity_revision
    assert [{"system:mapper_test_reaper", "stale"}] = revival_audit_rows(uid)

    for polled_ip <- [wan_ip, lan_ip] do
      {:ok, interfaces} =
        Interface
        |> Ash.Query.filter(device_ip == ^polled_ip)
        |> Ash.read(actor: actor)

      assert interfaces != []
      assert Enum.all?(interfaces, &(&1.device_id == uid))
    end
  end

  test "mapper alias updates do not promote mismatched device_ip records onto the management alias",
       %{
         actor: actor
       } do
    uniq = System.unique_integer([:positive, :monotonic])
    mgmt_ip = unique_test_ip(192, 0, 2, uniq)
    stray_ip = unique_test_ip(192, 0, 2, uniq + 1)
    mac_a = unique_global_test_mac(uniq)
    mac_b = unique_global_test_mac(uniq + 1)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    payload =
      Jason.encode!([
        %{
          "device_id" => "default:#{mgmt_ip}",
          "partition" => "default",
          "device_ip" => mgmt_ip,
          "if_index" => 1,
          "if_name" => "wlan0",
          "if_phys_address" => mac_a,
          "timestamp" => ts
        },
        %{
          "device_id" => "default:#{mgmt_ip}",
          "partition" => "default",
          "device_ip" => stray_ip,
          "if_index" => 2,
          "if_name" => "wlan1",
          "if_phys_address" => mac_b,
          "timestamp" => ts
        }
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert {:ok, mgmt_aliases} = DeviceAliasState.lookup_by_value(:ip, mgmt_ip, actor: actor)
    assert Enum.any?(mgmt_aliases, &(&1.state in [:detected, :updated, :confirmed]))

    assert {:ok, stray_aliases} = DeviceAliasState.lookup_by_value(:ip, stray_ip, actor: actor)
    assert Enum.all?(stray_aliases, &(&1.device_id != hd(mgmt_aliases).device_id))

    {:ok, stray_devices} =
      Device
      |> Ash.Query.for_read(:by_ip, %{ip: stray_ip})
      |> Ash.read(actor: actor)

    assert length(stray_devices) == 1
    assert hd(stray_devices).metadata["identity_source"] == "mapper_primary_mac_seed"
  end

  test "mapper alias updates do not promote router interface IPs into device aliases on stable device_ip",
       %{
         actor: actor
       } do
    uniq = System.unique_integer([:positive, :monotonic])
    mgmt_ip = unique_test_ip(198, 18, 10, uniq)
    lan_alias = unique_test_ip(10, 0, 0, uniq + 1)
    vlan_alias = unique_test_ip(10, 0, 1, uniq + 2)
    shared_bridge_mac = unique_global_test_mac(uniq)
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    payload =
      Jason.encode!([
        %{
          "device_id" => "default:#{mgmt_ip}",
          "partition" => "default",
          "device_ip" => mgmt_ip,
          "if_index" => 1,
          "if_name" => "br0",
          "if_phys_address" => shared_bridge_mac,
          "ip_addresses" => [lan_alias],
          "timestamp" => ts
        },
        %{
          "device_id" => "default:#{mgmt_ip}",
          "partition" => "default",
          "device_ip" => mgmt_ip,
          "if_index" => 2,
          "if_name" => "br100",
          "if_phys_address" => shared_bridge_mac,
          "ip_addresses" => [vlan_alias],
          "timestamp" => ts
        }
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert {:ok, mgmt_aliases} = DeviceAliasState.lookup_by_value(:ip, mgmt_ip, actor: actor)
    assert Enum.any?(mgmt_aliases, &(&1.state in [:detected, :updated, :confirmed]))

    assert {:ok, []} = DeviceAliasState.lookup_by_value(:ip, lan_alias, actor: actor)
    assert {:ok, []} = DeviceAliasState.lookup_by_value(:ip, vlan_alias, actor: actor)
  end

  test "an address-only poll prefers the canonical UID when duplicate devices share IP", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 19, uniq)
    canonical_uid = "sr:" <> Ecto.UUID.generate()
    provisional_uid = "sr:" <> Ecto.UUID.generate()
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    {:ok, _canonical} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: canonical_uid,
        ip: ip,
        metadata: %{"identity_state" => "canonical", "identity_source" => "unifi-api"}
      })
      |> Ash.create(actor: actor)

    provisional_temp_ip = unique_test_ip(198, 20, uniq + 1)

    {:ok, provisional} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: provisional_uid,
        ip: provisional_temp_ip,
        metadata: %{
          "identity_state" => "provisional",
          "identity_source" => "mapper_topology_sighting"
        }
      })
      |> Ash.create(actor: actor)

    {:ok, _deleted} =
      provisional
      |> Ash.Changeset.for_update(
        :soft_delete,
        %{
          deleted_reason: "mapper_test_duplicate",
          deleted_by: "system:mapper_device_creation_test"
        },
        actor: actor
      )
      |> Ash.update(actor: actor)

    Repo.query!(
      "UPDATE platform.ocsf_devices SET ip = $1 WHERE uid = $2",
      [ip, provisional_uid]
    )

    # No interface MAC: the polled address is the only evidence there is.
    payload =
      Jason.encode!([
        %{
          "device_id" => "default:#{ip}",
          "partition" => "default",
          "device_ip" => ip,
          "if_index" => 1,
          "if_name" => "eth0",
          "timestamp" => ts
        }
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    {:ok, interfaces} =
      Interface
      |> Ash.Query.filter(device_ip == ^ip)
      |> Ash.read(actor: actor)

    assert Enum.any?(interfaces, &(&1.device_id == canonical_uid))
    refute Enum.any?(interfaces, &(&1.device_id == provisional_uid))
  end

  test "a poll does not revive a device a DIRE remediation removed", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 51, 80, uniq)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
    assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, ip)

    assert {:ok, _deleted} =
             Device.soft_delete(
               device,
               "dire_remediation_test_duplicate",
               "system:dire_remediation",
               actor: actor
             )

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

    assert {:ok, tombstone} = Device.get_by_uid(uid, true, actor: actor)
    assert tombstone.deleted_at
    assert tombstone.deleted_reason == "dire_remediation_test_duplicate"
    assert revival_audit_rows(uid) == []
  end

  # Nor a retained tombstone (Device.retained_reasons/0), even one an automatic process
  # deleted: only an operator restore or the return of a retired source id revives it. The
  # poll leaves it deleted without attempting the restore, which its validation would refuse.
  test "a poll does not revive a retained tombstone", %{actor: actor} do
    for reason <- Device.retained_reasons() do
      uniq = System.unique_integer([:positive, :monotonic])
      ip = unique_test_ip(198, 51, 130, uniq)
      mac = unique_global_test_mac(uniq)

      assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
      assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, ip)

      assert {:ok, deleted} =
               Device.soft_delete(device, reason, "system:mapper_test", actor: actor)

      log =
        capture_log(fn ->
          assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})
        end)

      refute log =~ "Mapper could not restore device #{uid}"

      assert {:ok, tombstone} = Device.get_by_uid(uid, true, actor: actor)
      assert tombstone.deleted_at == deleted.deleted_at
      assert tombstone.deleted_reason == reason
      assert tombstone.identity_revision == deleted.identity_revision
      assert revival_audit_rows(uid) == []
    end
  end

  test "a restored device whose old address was leased again gives it up and moves to the polled address",
       %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    old_ip = unique_test_ip(198, 51, 90, uniq)
    polled_ip = unique_test_ip(198, 51, 100, uniq + 1)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(old_ip, [mac]), %{})
    assert [%Device{uid: uid} = device] = wait_for_devices_by_ip(actor, old_ip)

    assert {:ok, deleted} =
             Device.soft_delete(device, "stale_ephemeral", "system:mapper_test_expiry",
               actor: actor
             )

    # While the device was gone, another device leased its old address.
    holder_uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _holder} =
      Device
      |> Ash.Changeset.for_create(:create, %{uid: holder_uid, ip: old_ip})
      |> Ash.create(actor: actor)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(polled_ip, [mac]), %{})

    assert {:ok, restored} = Device.get_by_uid(uid, false, actor: actor)
    assert restored.deleted_at == nil
    assert restored.identity_revision > deleted.identity_revision
    assert restored.ip == polled_ip
    assert [{"system:mapper_test_expiry", "stale_ephemeral"}] = revival_audit_rows(uid)

    assert [%Device{uid: ^holder_uid}] = wait_for_devices_by_ip(actor, old_ip)

    {:ok, interfaces} =
      Interface
      |> Ash.Query.filter(device_ip == ^polled_ip)
      |> Ash.read(actor: actor)

    assert interfaces != []
    assert Enum.all?(interfaces, &(&1.device_id == uid))
  end

  test "an existing device polled at an address a newer-observed device holds keeps its own and records the conflict",
       %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    own_ip = unique_test_ip(198, 51, 110, uniq)
    held_ip = unique_test_ip(198, 51, 120, uniq + 1)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(own_ip, [mac]), %{})
    assert [%Device{uid: uid}] = wait_for_devices_by_ip(actor, own_ip)

    holder_uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _holder} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: holder_uid,
        ip: held_ip,
        last_seen_time: DateTime.shift(DateTime.utc_now(), hour: 1)
      })
      |> Ash.Changeset.force_change_attribute(
        :identity_observed_at,
        DateTime.shift(DateTime.utc_now(), hour: 1)
      )
      |> Ash.create(actor: actor)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(held_ip, [mac]), %{})

    assert [%Device{uid: ^uid}] = wait_for_devices_by_ip(actor, own_ip)
    assert [%Device{uid: ^holder_uid}] = wait_for_devices_by_ip(actor, held_ip)

    assert {:ok, decisions} = IdentityDecision.for_device(uid, actor: actor)

    assert Enum.any?(decisions, fn decision ->
             decision.decision_kind == :ip_conflict and decision.subject == held_ip and
               decision.device_uids == Enum.sort([uid, holder_uid])
           end)
  end

  test "an existing device polled at an address a stale device holds takes it and the holder releases it",
       %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    own_ip = unique_test_ip(198, 51, 110, uniq)
    held_ip = unique_test_ip(198, 51, 120, uniq + 1)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(own_ip, [mac]), %{})
    assert [%Device{uid: uid}] = wait_for_devices_by_ip(actor, own_ip)

    holder_uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _holder} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: holder_uid,
        ip: held_ip,
        last_seen_time: DateTime.shift(DateTime.utc_now(), hour: -1)
      })
      |> Ash.create(actor: actor)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(held_ip, [mac]), %{})

    assert [%Device{uid: ^uid}] = wait_for_devices_by_ip(actor, held_ip)
    assert wait_for_devices_by_ip(actor, own_ip, 1) == []

    assert {:ok, %Device{ip: nil, deleted_at: nil}} =
             Device.get_by_uid(holder_uid, false, actor: actor)

    assert {:ok, decisions} = IdentityDecision.for_device(uid, actor: actor)

    assert Enum.any?(decisions, fn decision ->
             decision.decision_kind == :ip_conflict and decision.subject == held_ip and
               decision.device_uids == Enum.sort([uid, holder_uid])
           end)
  end

  # A sweep seed is nothing but its address, so the poll that takes the address soft-deletes it
  # as seed_released (add-source-id-succession D8).
  test "an existing device polled at a sweep seed's address takes it and the seed is retired",
       %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    own_ip = unique_test_ip(198, 18, 220, uniq)
    seeded_ip = unique_test_ip(198, 18, 230, uniq + 1)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(own_ip, [mac]), %{})
    assert [%Device{uid: uid}] = wait_for_devices_by_ip(actor, own_ip)

    seed_uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _seed} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: seed_uid,
        ip: seeded_ip,
        discovery_sources: ["sweep"],
        metadata: %{"identity_state" => "provisional", "identity_source" => "sweep_ip_seed"}
      })
      |> Ash.create(actor: actor)

    assert :ok =
             MapperResultsIngestor.ingest_interfaces(interface_payload(seeded_ip, [mac]), %{})

    assert [%Device{uid: ^uid}] = wait_for_devices_by_ip(actor, seeded_ip)
    assert {:error, _} = Device.get_by_uid(seed_uid, false, actor: actor)

    assert {:ok, %Device{ip: nil, deleted_reason: "seed_released"}} =
             Device.get_by_uid(seed_uid, true, actor: actor)
  end

  test "a poll at an equally strong address does not move a primary another source recorded",
       %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    own_ip = unique_test_ip(198, 18, 250, uniq)
    polled_ip = unique_test_ip(198, 18, 251, uniq + 1)
    mac = unique_global_test_mac(uniq)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(own_ip, [mac]), %{})
    assert [%Device{uid: uid}] = wait_for_devices_by_ip(actor, own_ip)

    # The passive census recorded the primary and sighted it just now.
    %{num_rows: 1} =
      Repo.query!(
        "UPDATE platform.ocsf_devices SET ip_source = 'netprobe-census', ip_seen_at = $2 WHERE uid = $1",
        [uid, DateTime.to_naive(DateTime.utc_now())]
      )

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(polled_ip, [mac]), %{})

    # Moving it, which cleared the recorded source, let the next census snapshot move it
    # back, and the two sources took turns on every poll.
    assert {:ok, %Device{ip: ^own_ip, ip_source: "netprobe-census"}} =
             Device.get_by_uid(uid, false, actor: actor)

    %{num_rows: 1} =
      Repo.query!(
        "UPDATE platform.ocsf_devices SET ip_seen_at = now() - interval '30 days' WHERE uid = $1",
        [uid]
      )

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(polled_ip, [mac]), %{})

    assert {:ok, %Device{ip: ^polled_ip, ip_source: "mapper", ip_seen_at: %DateTime{}}} =
             Device.get_by_uid(uid, false, actor: actor)
  end

  # A poll of the device itself is an identity-bearing observation
  # (DeviceWrites.observed_after?/2), recorded when the poll creates the device and each time
  # the device is polled again.
  test "a poll records when it observed the device", %{actor: actor} do
    uniq = System.unique_integer([:positive, :monotonic])
    ip = unique_test_ip(198, 18, 240, uniq)
    mac = unique_global_test_mac(uniq)
    before = DateTime.truncate(DateTime.utc_now(), :second)

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

    assert [%Device{uid: uid, identity_observed_at: %DateTime{} = created_at}] =
             wait_for_devices_by_ip(actor, ip)

    refute DateTime.before?(created_at, before)

    %{num_rows: 1} =
      Repo.query!("UPDATE platform.ocsf_devices SET identity_observed_at = $2 WHERE uid = $1", [
        uid,
        DateTime.to_naive(DateTime.shift(before, hour: -1))
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(interface_payload(ip, [mac]), %{})

    assert {:ok, %Device{identity_observed_at: %DateTime{} = polled_at}} =
             Device.get_by_uid(uid, false, actor: actor)

    refute DateTime.before?(polled_at, before)
  end

  test "topology name index sees a short-label sibling known only by sysName metadata", %{
    actor: actor
  } do
    uniq = System.unique_integer([:positive, :monotonic])
    partition = "name-index-#{uniq}"
    label = "sw#{uniq}"

    create = fn attrs ->
      Device
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(%{uid: "sr:" <> Ecto.UUID.generate(), partition: partition}, attrs)
      )
      |> Ash.create!(actor: actor)
    end

    named = create.(%{ip: reserved_test_ip(uniq), name: "#{label}.a.example.com"})

    sys_named =
      create.(%{
        ip: "192.0.2.#{rem(uniq, 254) + 1}",
        metadata: %{"sysName" => "\t#{label}.b.example.com\n"}
      })

    record = %{
      local_device_id: nil,
      local_device_ip: nil,
      neighbor_device_id: nil,
      neighbor_mgmt_addr: nil,
      neighbor_system_name: label,
      neighbor_chassis_id: nil,
      protocol: "LLDP",
      partition: partition,
      metadata: %{"source" => "lldp"}
    }

    index = MapperResultsIngestor.build_topology_device_index([record])

    assert index.name_to_uid[{partition, label}] == :ambiguous
    assert index.name_to_uid[{partition, "#{label}.a.example.com"}] == named.uid
    assert index.name_to_uid[{partition, "#{label}.b.example.com"}] == sys_named.uid

    full = %{record | neighbor_system_name: "#{label}.b.example.com"}

    other_partition =
      MapperResultsIngestor.build_topology_device_index([%{record | partition: "#{partition}-x"}])

    refute Map.has_key?(other_partition.name_to_uid, {partition, label})

    local = %{full | local_device_id: named.uid}
    assert [resolved] = MapperResultsIngestor.resolve_topology_records([local], index)

    assert resolved.neighbor_device_id == sys_named.uid
  end

  defp hard_purge!(%Device{} = device, actor, reason, deleted_by) do
    assert {:ok, _} = Device.soft_delete(device, reason, deleted_by, actor: actor)
    hard_purge_deleted!(device.uid)
  end

  defp hard_purge_deleted!(uid) do
    assert {%{errors: 0}, _deleted} =
             DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [%{uid: uid}])
  end

  defp device_reports_address?(actor, device_uid, address) do
    assert {:ok, interfaces} =
             Interface
             |> Ash.Query.filter(device_id == ^device_uid)
             |> Ash.read(actor: actor)

    Enum.any?(interfaces, fn interface ->
      interface.ip_addresses
      |> List.wrap()
      |> Enum.any?(
        &(&1 == address or (is_binary(&1) and String.starts_with?(&1, address <> "/")))
      )
    end)
  end

  defp device_row?(uid) do
    %{rows: [[exists?]]} =
      Repo.query!("SELECT EXISTS(SELECT 1 FROM platform.ocsf_devices WHERE uid = $1)", [uid])

    exists?
  end

  defp managed_pair_payload(controller_ip, controller_mac, ap_ip, ap_mac) do
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    Jason.encode!([
      %{
        "device_id" => "default:#{controller_ip}",
        "partition" => "default",
        "device_ip" => controller_ip,
        "if_index" => 1,
        "if_name" => "eth1",
        "if_phys_address" => controller_mac,
        "ip_addresses" => [ap_ip <> "/24"],
        "timestamp" => ts
      },
      %{
        "device_id" => "default:#{ap_ip}",
        "partition" => "default",
        "device_ip" => ap_ip,
        "if_index" => 1,
        "if_name" => "wlan0",
        "if_phys_address" => ap_mac,
        "timestamp" => ts
      }
    ])
  end

  defp wait_for_devices_by_ip(actor, ip, attempts \\ 60)

  defp wait_for_devices_by_ip(actor, ip, attempts) when attempts > 0 do
    case Device |> Ash.Query.for_read(:by_ip, %{ip: ip}) |> Ash.read(actor: actor) do
      {:ok, %Ash.Page.Keyset{results: [%Device{} | _] = devices}} ->
        devices

      {:ok, [%Device{} | _] = devices} ->
        devices

      _ ->
        Process.sleep(100)
        wait_for_devices_by_ip(actor, ip, attempts - 1)
    end
  end

  defp wait_for_devices_by_ip(_actor, _ip, 0), do: []

  defp interface_payload(device_ip, macs) do
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    macs
    |> Enum.with_index(1)
    |> Enum.map(fn {mac, index} ->
      %{
        "device_id" => "default:#{device_ip}",
        "partition" => "default",
        "device_ip" => device_ip,
        "if_index" => index,
        "if_name" => "eth#{index}",
        "if_phys_address" => mac,
        "timestamp" => ts
      }
    end)
    |> Jason.encode!()
  end

  # One interface with no MAC: the polled address is the only evidence.
  defp address_payload(device_ip) do
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    Jason.encode!([
      %{
        "device_id" => "default:#{device_ip}",
        "partition" => "default",
        "device_ip" => device_ip,
        "if_index" => 1,
        "if_name" => "eth0",
        "timestamp" => ts
      }
    ])
  end

  defp mac_owner(actor, normalized_mac) do
    DeviceIdentifier
    |> Ash.Query.for_read(:lookup, %{
      identifier_type: :mac,
      identifier_value: normalized_mac,
      partition: "default"
    })
    |> Ash.read!(actor: actor)
    |> case do
      [identifier] -> identifier.device_id
      [] -> nil
    end
  end

  defp interface_macs_of(actor, device_uid),
    do: InterfaceMacs.registered_values(device_uid, actor)

  defp fleet_ordinal!(uid) do
    %{rows: [[ordinal]]} =
      Repo.query!("SELECT ordinal FROM platform.device_fleet_ordinals WHERE uid = $1", [uid])

    ordinal
  end

  defp revival_audit_rows(device_uid) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT previous_deleted_by, previous_deleted_reason
        FROM platform.device_revival_audit
        WHERE device_uid = $1
        ORDER BY event_id
        """,
        [device_uid]
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  defp reserved_test_ip(seed) do
    "198.51.100.#{rem(seed, 254) + 1}"
  end

  defp unique_test_ip(a, b, seed) do
    third = rem(seed, 250) + 1
    fourth = rem(div(seed, 250), 250) + 1
    "#{a}.#{b}.#{third}.#{fourth}"
  end

  defp unique_test_ip(a, b, c, seed) do
    third = rem(c + div(seed, 250), 250) + 1
    fourth = rem(seed, 250) + 1
    "#{a}.#{b}.#{third}.#{fourth}"
  end

  # Globally-unique unicast MAC (multicast + locally-administered bits of the
  # first octet cleared) so DIRE registers it with :strong confidence.
  defp unique_global_test_mac(seed) do
    <<b1, b2, b3, b4, b5, b6, _::binary>> =
      :crypto.hash(:sha256, "#{seed}:#{Ecto.UUID.generate()}")

    Enum.map_join(
      [Bitwise.band(b1, 0xFC), b2, b3, b4, b5, b6],
      ":",
      &Base.encode16(<<&1>>, case: :upper)
    )
  end

  defp wait_for_aliases(actor, type, value, predicate, attempts \\ 60)

  defp wait_for_aliases(actor, type, value, predicate, attempts) when attempts > 0 do
    case DeviceAliasState.lookup_by_value(type, value, actor: actor) do
      {:ok, aliases} ->
        if predicate.(aliases) do
          aliases
        else
          Process.sleep(100)
          wait_for_aliases(actor, type, value, predicate, attempts - 1)
        end

      _ ->
        Process.sleep(100)
        wait_for_aliases(actor, type, value, predicate, attempts - 1)
    end
  end

  defp wait_for_aliases(_actor, _type, _value, _predicate, 0), do: []

  # Locally administered unicast MAC (the IEEE local bit of the first octet set): a
  # randomized or virtual address that never identifies a device.
  defp unique_laa_test_mac(seed) do
    <<b1, b2, b3, b4, b5, b6, _::binary>> =
      :crypto.hash(:sha256, "#{seed}:#{Ecto.UUID.generate()}")

    Enum.map_join(
      [Bitwise.bor(Bitwise.band(b1, 0xFC), 0x02), b2, b3, b4, b5, b6],
      ":",
      &Base.encode16(<<&1>>, case: :upper)
    )
  end
end
