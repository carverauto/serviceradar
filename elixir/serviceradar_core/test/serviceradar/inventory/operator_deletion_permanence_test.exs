defmodule ServiceRadar.Inventory.OperatorDeletionPermanenceTest do
  @moduledoc """
  A device an operator deleted stays deleted, before and after its data is purged, whatever
  sees it again (requirement "Restore Soft-Deleted Devices"). Neither the record nor another
  one for the same device comes back until an operator restores it.
  """
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    n = System.unique_integer([:positive, :monotonic])

    {:ok,
     actor: SystemActor.system(:operator_deletion_permanence_test),
     ip: TestSupport.unique_device_ip(),
     hostname: "deleted-#{n}.example.com",
     netbox_id: "operator-deletion-#{n}",
     mac: mac(n),
     live_mac: mac(System.unique_integer([:positive, :monotonic]))}
  end

  for reason <- ["ui_delete", "bulk_delete"], state <- [:deleted, :purged] do
    test "an integration reporting a #{state} device (#{reason}) brings nothing back", ctx do
      device = sync_device!(ctx)
      delete!(ctx, device, unquote(reason), unquote(state))
      before = row(device.uid)

      SyncIngestor.ingest_updates([netbox_update(ctx)], actor: ctx.actor)

      assert row(device.uid) == before
      assert live_uids(ctx) == []
    end

    test "a sweep answered at the address of a #{state} device (#{reason}) brings nothing back",
         ctx do
      device = sync_device!(ctx)
      delete!(ctx, device, unquote(reason), unquote(state))
      before = row(device.uid)

      assert {:ok, %{devices_created: 0}} = sweep(ctx)

      assert row(device.uid) == before
      assert live_uids(ctx) == []
    end
  end

  for state <- [:deleted, :purged] do
    test "an agent checking in on a #{state} device brings nothing back", ctx do
      agent_id = "agent-#{ctx.netbox_id}"

      attrs = %{
        hostname: ctx.hostname,
        os: "linux",
        arch: "amd64",
        partition: "default",
        source_ip: ctx.ip,
        capabilities: []
      }

      assert {:ok, uid} = AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)
      {:ok, device} = Device.get_by_uid(uid, false, actor: ctx.actor)
      delete!(ctx, device, "ui_delete", unquote(state))
      before = row(uid)

      assert {:error, {:retained_tombstone, ^uid}} =
               AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)

      assert row(uid) == before
      assert live_uids(ctx) == []
    end
  end

  for state <- [:deleted, :purged] do
    test "an agent on a #{state} device an integration created brings nothing back", ctx do
      device = sync_device!(ctx)
      agent_id = "agent-#{ctx.netbox_id}"
      register!(ctx, device.uid, :agent_id, agent_id)
      delete!(ctx, device, "ui_delete", unquote(state))
      before = row(device.uid)
      uid = device.uid

      # Only the agent id ties the check-in to the device.
      ip = TestSupport.unique_device_ip()
      hostname = "agent-" <> ctx.hostname

      assert {:error, {:retained_tombstone, ^uid}} =
               AgentGatewaySync.ensure_device_for_agent(agent_id, %{
                 hostname: hostname,
                 partition: "default",
                 source_ip: ip,
                 capabilities: []
               })

      assert row(uid) == before
      assert live_uids(%{ip: ip, hostname: hostname}) == []
    end
  end

  test "an agent whose MAC a live device holds reaches that device", ctx do
    deleted = sync_device!(ctx)
    agent_id = "agent-#{ctx.netbox_id}"
    register!(ctx, deleted.uid, :agent_id, agent_id)
    delete!(ctx, deleted, "ui_delete", :deleted)

    live = %{
      ctx
      | netbox_id: ctx.netbox_id <> "-live",
        ip: TestSupport.unique_device_ip(),
        hostname: "live-" <> ctx.hostname,
        mac: mac(System.unique_integer([:positive, :monotonic]))
    }

    live_uid = sync_device!(live).uid

    assert {:ok, ^live_uid} =
             IdentityReconciler.resolve_device_id(
               %{
                 device_id: nil,
                 ip: live.ip,
                 mac: live.mac,
                 partition: "default",
                 metadata: %{"agent_id" => agent_id}
               },
               actor: ctx.actor
             )
  end

  test "a purge keeps what recognizes the device, and an operator can still restore it", ctx do
    device = sync_device!(ctx)
    delete!(ctx, device, "ui_delete", :purged)

    assert {:ok, purged} = Device.get_by_uid(device.uid, true, actor: ctx.actor)
    assert purged.identity_purged_at
    assert {purged.hostname, purged.ip} == {ctx.hostname, ctx.ip}

    assert {:ok, _} = Device.restore(purged, %{allow_retained: true}, actor: ctx.actor)
    SyncIngestor.ingest_updates([netbox_update(ctx)], actor: ctx.actor)

    assert live_uids(ctx) == [device.uid]
  end

  test "another source id behind the deleted device's MAC gets a record of its own", ctx do
    device = sync_device!(ctx)
    delete!(ctx, device, "ui_delete", :deleted)

    other = %{
      ctx
      | netbox_id: ctx.netbox_id <> "-other",
        ip: TestSupport.unique_device_ip(),
        hostname: "other-" <> ctx.hostname
    }

    SyncIngestor.ingest_updates([netbox_update(other)], actor: ctx.actor)

    assert [uid] = live_uids(other)
    assert uid != device.uid
    assert live_uids(ctx) == []
  end

  test "an address-only sweep, poll or sync after an expiry and a later operator deletion brings nothing back",
       ctx do
    expired = address_seed!(ctx)
    expire!(ctx, expired)
    deleted = sync_device!(ctx)
    delete!(ctx, deleted, "ui_delete", :deleted)
    before = {row(expired.uid), row(deleted.uid)}

    sweep(ctx)
    assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ctx.ip), %{})
    SyncIngestor.ingest_updates([address_update(ctx)], actor: ctx.actor)

    assert {row(expired.uid), row(deleted.uid)} == before
    assert live_uids(ctx) == []
  end

  test "a sweep answered after an operator deletion and a later expiry brings the expired device back",
       ctx do
    deleted = sync_device!(ctx)
    delete!(ctx, deleted, "ui_delete", :deleted)
    expired = address_seed!(ctx)
    expire!(ctx, expired)
    before = row(deleted.uid)

    sweep(ctx)

    assert live_uids(ctx) == [expired.uid]
    assert row(deleted.uid) == before
  end

  test "an address-only poll after an operator deletion and a later expiry brings the expired device back",
       ctx do
    deleted = address_seed!(ctx)
    delete!(ctx, deleted, "ui_delete", :deleted)
    expired = sync_device!(ctx)
    expire!(ctx, expired)
    before = row(deleted.uid)

    assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ctx.ip), %{})

    assert live_uids(ctx) == [expired.uid]
    assert row(deleted.uid) == before
  end

  test "a live device sharing a purged operator deletion's address keeps its address-only syncs",
       ctx do
    deleted = sync_device!(ctx)
    delete!(ctx, deleted, "ui_delete", :purged)
    live = address_seed!(ctx)
    before = row(deleted.uid)

    SyncIngestor.ingest_updates([address_update(ctx)], actor: ctx.actor)

    assert live_uids(ctx) == [live.uid]
    assert row(deleted.uid) == before
    assert {:ok, updated} = Device.get_by_uid(live.uid, false, actor: ctx.actor)
    assert updated.hostname == ctx.hostname
    assert "netbox" in updated.discovery_sources
  end

  test "a bulk delete gives a tombstone without a reason the operator's reason", ctx do
    device = sync_device!(ctx)
    assert {:ok, _} = Device.soft_delete(device, nil, "operator-1", actor: ctx.actor)

    assert :ok = Device.bulk_soft_delete([device.uid], "bulk_delete", actor: ctx.actor)

    assert {:ok, %Device{deleted_reason: "bulk_delete"}} =
             Device.get_by_uid(device.uid, true, actor: ctx.actor)
  end

  test "an agent with two NICs, one on an operator-deleted device, registers on the live device",
       ctx do
    {deleted, live_uid, agent_id} = agent_on_two_devices!(ctx)
    before = {row(deleted.uid), identifiers(deleted.uid) -- [{"agent_id", agent_id}]}
    new_mac = new_mac()

    # The deleted device's NIC comes first.
    assert {:ok, ^live_uid} =
             AgentGatewaySync.ensure_device_for_agent(
               agent_id,
               agent_attrs(ctx, [ctx.mac, ctx.live_mac, new_mac])
             )

    assert {"mac", stored_mac(new_mac)} in identifiers(live_uid)
    # The agent id repair moves the agent id to the live device; nothing else leaves.
    assert {row(deleted.uid), identifiers(deleted.uid) -- [{"agent_id", agent_id}]} == before
  end

  test "an agent matching two operator-deleted devices and a live one registers on the live device",
       ctx do
    {deleted, live_uid, agent_id} = agent_on_two_devices!(ctx)

    other =
      sync_device!(%{ctx | netbox_id: ctx.netbox_id <> "-other", mac: new_mac(), ip: new_ip()})

    sha256 = 32 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    register!(ctx, other.uid, :tls_certificate_fingerprint, "pve:sha256:" <> sha256)
    delete!(ctx, other, "ui_delete", :deleted)
    before = held(deleted, other, agent_id)
    new_mac = new_mac()

    attrs =
      ctx
      |> agent_attrs([ctx.mac, ctx.live_mac, new_mac])
      |> Map.put(:host_tls_fingerprints, [%{port: 8006, sha256: sha256}])

    assert {:ok, ^live_uid} = AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)

    assert {"mac", stored_mac(new_mac)} in identifiers(live_uid)
    assert held(deleted, other, agent_id) == before
  end

  defp held(deleted, other, agent_id) do
    Map.new([deleted.uid, other.uid], fn uid ->
      {uid, {row(uid), identifiers(uid) -- [{"agent_id", agent_id}]}}
    end)
  end

  # An operator-deleted device holding an agent id and a MAC, and a live device holding
  # another MAC of the same host.
  defp agent_on_two_devices!(ctx) do
    deleted = sync_device!(ctx)
    agent_id = "agent-#{ctx.netbox_id}"
    register!(ctx, deleted.uid, :agent_id, agent_id)
    delete!(ctx, deleted, "ui_delete", :deleted)

    live = %{
      ctx
      | netbox_id: ctx.netbox_id <> "-live",
        ip: new_ip(),
        hostname: "live-" <> ctx.hostname,
        mac: ctx.live_mac
    }

    {deleted, sync_device!(live).uid, agent_id}
  end

  defp agent_attrs(ctx, macs) do
    %{
      hostname: "agent-" <> ctx.hostname,
      partition: "default",
      source_ip: new_ip(),
      host_macs: macs,
      capabilities: []
    }
  end

  defp identifiers(uid) do
    %{rows: rows} =
      Repo.query!(
        "SELECT identifier_type, identifier_value FROM platform.device_identifiers WHERE device_id = $1 ORDER BY 1, 2",
        [uid]
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  # A MAC identifier is stored as its 12 hex digits, without separators.
  defp stored_mac(mac), do: String.replace(mac, ":", "")

  defp new_ip, do: TestSupport.unique_device_ip()
  defp new_mac, do: mac(System.unique_integer([:positive, :monotonic]))

  defp sync_device!(ctx) do
    assert :ok = SyncIngestor.ingest_updates([netbox_update(ctx)], actor: ctx.actor)
    assert [uid] = live_uids(ctx)
    {:ok, device} = Device.get_by_uid(uid, false, actor: ctx.actor)
    device
  end

  defp register!(ctx, uid, type, value) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(:upsert, %{
      device_id: uid,
      identifier_type: type,
      identifier_value: value,
      partition: "default",
      confidence: :strong,
      source: "operator_deletion_permanence_test"
    })
    |> Ash.create!(actor: ctx.actor)
  end

  defp netbox_update(ctx) do
    %{
      "ip" => ctx.ip,
      "mac" => ctx.mac,
      "hostname" => ctx.hostname,
      "source" => "netbox",
      "metadata" => %{"netbox_device_id" => ctx.netbox_id}
    }
  end

  # A device named by its address alone, as a sweep seeds it.
  defp address_seed!(ctx) do
    uid =
      IdentityReconciler.generate_deterministic_device_id(%{
        agent_id: nil,
        armis_id: nil,
        integration_id: nil,
        netbox_id: nil,
        mac: nil,
        ip: ctx.ip,
        partition: "default"
      })

    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: uid,
      ip: ctx.ip,
      partition: "default",
      discovery_sources: ["sweep"]
    })
    |> Ash.create!(actor: ctx.actor)
  end

  defp expire!(ctx, device) do
    assert {:ok, _} =
             Device.soft_delete(device, "stale_ephemeral", "system:ephemeral_device_expiry",
               actor: ctx.actor
             )
  end

  defp address_update(ctx) do
    %{"ip" => ctx.ip, "hostname" => ctx.hostname, "source" => "netbox"}
  end

  defp address_payload(ip) do
    Jason.encode!([
      %{
        "device_id" => "default:#{ip}",
        "partition" => "default",
        "device_ip" => ip,
        "if_index" => 1,
        "if_name" => "eth0",
        "timestamp" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      }
    ])
  end

  defp delete!(ctx, device, reason, state) do
    assert {:ok, _} = Device.soft_delete(device, reason, "operator-1", actor: ctx.actor)

    if state == :purged do
      assert {%{errors: 0}, 1} =
               DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [
                 %{uid: device.uid}
               ])
    end
  end

  defp sweep(ctx) do
    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Operator deletion #{ctx.netbox_id}",
          partition: "default",
          agent_ids: [],
          static_targets: [ctx.ip]
        },
        actor: ctx.actor
      )
      |> Ash.create()

    agent_id = "agent-" <> Ash.UUID.generate()

    SweepResultsIngestor.ingest_results(
      [%{"host_ip" => ctx.ip, "available" => true}],
      Ash.UUID.generate(),
      actor: ctx.actor,
      sweep_group_id: group.id,
      agent_id: agent_id,
      authenticated_agent_id: agent_id,
      authenticated_partition_id: "default",
      config_version: "operator-deletion"
    )
  end

  # The device a source would bring back, by the address or the name it reports.
  defp live_uids(ctx) do
    %{rows: rows} =
      Repo.query!(
        "SELECT uid FROM platform.ocsf_devices WHERE deleted_at IS NULL AND (ip = $1 OR hostname = $2) ORDER BY uid",
        [ctx.ip, ctx.hostname]
      )

    List.flatten(rows)
  end

  defp row(uid) do
    %{rows: [row]} =
      Repo.query!(
        "SELECT deleted_at, deleted_by, deleted_reason, identity_revision, last_seen_time FROM platform.ocsf_devices WHERE uid = $1",
        [uid]
      )

    row
  end

  # A globally unique address: a locally administered one does not identify a device.
  defp mac(n) do
    <<a, b, c>> = <<rem(n, 16_777_216)::24>>

    Enum.map_join([0x00, 0x00, 0x5E, a, b, c], ":", fn octet ->
      octet |> Integer.to_string(16) |> String.pad_leading(2, "0")
    end)
  end
end
