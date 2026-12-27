defmodule ServiceRadar.Inventory.DeletedDeviceSightingEvidenceDbTest do
  @moduledoc """
  What a sighting keeps of the evidence that found an operator-deleted device (change
  `keep-operator-deletions`, D3 and D5): the MAC a sweep reports, and the integration instance
  or plugin assignment that reported it. Every case runs through its own ingest entry point.
  """
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceDiscoveryIngestor
  alias ServiceRadar.Inventory.SyncIngestor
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
     n: n,
     actor: SystemActor.system(:deleted_device_sighting_evidence_db_test),
     ip: TestSupport.unique_device_ip(),
     hostname: "evidence-#{n}.example.com"}
  end

  test "a sweep that reports a new MAC after Keep deleted brings the sighting back", ctx do
    device = deleted_device!(ctx)
    group = sweep_group!(ctx)
    answer = %{"available" => true, "hostname" => ctx.hostname, "mac" => "00:00:5E:00:53:21"}

    sweep!(ctx, group, answer)
    assert [sighting] = sightings(ctx, device.uid)
    assert sighting.mac == "00005E005321"
    assert {:ok, _} = DeletedDeviceSighting.acknowledge(sighting, actor: ctx.actor)

    # The same report again is not a change; only the MAC differs in the next one.
    sweep!(ctx, group, answer)
    assert [%{acknowledged: true}] = sightings(ctx, device.uid)

    sweep!(ctx, group, %{answer | "mac" => "00:00:5E:00:53:22"})
    assert [%{acknowledged: false, mac: "00005E005322"}] = sightings(ctx, device.uid)
  end

  test "a plugin sync without an integration source records its source instance", ctx do
    instance = "netbox-instance-#{ctx.n}"

    update = %{
      "ip" => ctx.ip,
      "mac" => mac(ctx.n),
      "hostname" => ctx.hostname,
      "source" => "netbox",
      "source_instance" => instance,
      "metadata" => %{"netbox_device_id" => "evidence-#{ctx.n}"}
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: ctx.actor)
    assert {:ok, [device]} = live_at(ctx)
    assert {:ok, _} = Device.soft_delete(device, "ui_delete", "operator-1", actor: ctx.actor)

    SyncIngestor.ingest_updates([update], actor: ctx.actor)

    assert [sighting] = sightings(ctx, device.uid)
    assert {sighting.observer_kind, sighting.observer_ref} == {:sync, instance}
  end

  # Both assignments run one plugin, which names itself the same way in each, claims the mapper
  # as its source and carries a stray assignment of its own. The agent's provenance stamp on the
  # result is what tells them apart, so a plugin has nothing to declare.
  test "plugin discovery is named by the assignment the agent ran it for", ctx do
    payload = %{
      "schema" => "serviceradar.device_discovery.v1",
      "source" => "mapper",
      "metadata" => %{"source_instance" => "same-in-both", "job_id" => "plugin-claimed-job"},
      "devices" => [%{"ip" => ctx.ip, "mac" => mac(ctx.n), "hostname" => ctx.hostname}]
    }

    [first, second] = assignments = [Ash.UUID.generate(), Ash.UUID.generate()]
    claimed = Ash.UUID.generate()

    discover =
      &DeviceDiscoveryIngestor.ingest(
        payload,
        %{
          assignment_id: claimed,
          labels: %{"assignment_id" => claimed},
          plugin_provenance: %{"assignment_id" => &1}
        },
        actor: ctx.actor
      )

    assert :ok = discover.(first)
    assert {:ok, [device]} = live_at(ctx)
    assert {:ok, _} = Device.soft_delete(device, "ui_delete", "operator-1", actor: ctx.actor)

    Enum.each([first, second], discover)

    assert ctx |> sightings(device.uid) |> Enum.map(& &1.observer_ref) |> Enum.sort() ==
             Enum.sort(assignments)
  end

  defp sightings(ctx, device_uid) do
    DeletedDeviceSighting
    |> Ash.Query.filter(device_uid == ^device_uid)
    |> Ash.read!(actor: ctx.actor)
  end

  defp deleted_device!(ctx) do
    device =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{uid: "sr:" <> Ash.UUID.generate(), ip: ctx.ip, hostname: ctx.hostname},
        actor: ctx.actor
      )
      |> Ash.create!()

    assert {:ok, _} = Device.soft_delete(device, "ui_delete", "operator-1", actor: ctx.actor)
    device
  end

  defp live_at(ctx) do
    Device |> Ash.Query.for_read(:by_ip, %{ip: ctx.ip}) |> Ash.read(actor: ctx.actor)
  end

  defp sweep_group!(ctx) do
    SweepGroup
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Sighting evidence #{ctx.n}",
        partition: "default",
        agent_ids: [],
        static_targets: [ctx.ip]
      },
      actor: ctx.actor
    )
    |> Ash.create!()
  end

  defp sweep!(ctx, group, result) do
    agent_id = "agent-evidence-#{ctx.n}"

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [Map.put(result, "host_ip", ctx.ip)],
               Ash.UUID.generate(),
               actor: ctx.actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: "default",
               config_version: "sighting-evidence"
             )
  end

  defp mac(n) do
    <<a, b, c>> = <<rem(n, 16_777_216)::24>>

    Enum.map_join([0x00, 0x00, 0x0C, a, b, c], ":", fn octet ->
      octet |> Integer.to_string(16) |> String.pad_leading(2, "0")
    end)
  end
end
