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
  alias ServiceRadar.Inventory.HypervisorEnrichmentIngestor
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor
  alias ServiceRadar.TestSupport
  alias ServiceRadar.WifiMap.BatchIngestor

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

  # Each handler reports a deleted device in its own shape and names no assignment of its own;
  # the WiFi map's own tables are stubbed, its device inventory sync is not.
  test "every plugin inventory handler is named by the assignment the agent ran it for", ctx do
    handlers = [
      hypervisor: fn status, hostname ->
        HypervisorEnrichmentIngestor.ingest(
          %{
            "details" => %{
              "schema" => "serviceradar.hypervisor_enrichment.v1",
              "provider" => "testhv",
              "hosts" => [
                %{
                  "provider_ref" => "testhv:node:evidence-#{ctx.n}",
                  "name" => hostname,
                  "status" => "online",
                  "metadata" => %{"ip" => ctx.ip}
                }
              ]
            }
          },
          status,
          actor: ctx.actor
        )
      end,
      wifi_map: fn status, hostname ->
        BatchIngestor.ingest(
          %{
            "schema" => "serviceradar.wifi_map.batch.v1",
            "collection_timestamp" => "2026-04-30T12:34:56Z",
            "source" => %{"name" => "example-wifi-#{ctx.n}", "source_kind" => "wifi_map"},
            "search_index" => [
              %{
                "kind" => "ap",
                "iata" => "zza",
                "name" => hostname,
                "mac" => mac(ctx.n),
                "serial" => "SN-EVIDENCE-#{ctx.n}",
                "status" => "Up"
              }
            ]
          },
          status,
          actor: ctx.actor,
          source_upsert: fn _attrs, _context -> {:ok, Ash.UUID.generate()} end,
          batch_upsert: fn _attrs, _context -> {:ok, Ash.UUID.generate()} end,
          bulk_upsert: fn _rows, _table, _conflict_target, _replace_fields, _context -> :ok end
        )
      end
    ]

    for {handler, ingest} <- handlers do
      assignment = Ash.UUID.generate()
      status = %{plugin_provenance: %{"assignment_id" => assignment}}
      hostname = "#{handler}-#{ctx.hostname}"

      assert :ok = ingest.(status, hostname), "#{handler} first report"
      assert [device] = named(ctx, hostname), "#{handler} created no device"
      assert {:ok, _} = Device.soft_delete(device, "ui_delete", "operator-1", actor: ctx.actor)

      ingest.(status, hostname)

      assert [sighting] = sightings(ctx, device.uid), "#{handler} recorded no sighting"

      assert {handler, sighting.observer_kind, sighting.observer_ref} ==
               {handler, :sync, assignment}
    end
  end

  defp named(ctx, hostname) do
    Device
    |> Ash.Query.filter(hostname == ^hostname and is_nil(deleted_at))
    |> Ash.read!(actor: ctx.actor)
    |> case do
      %Ash.Page.Keyset{results: rows} -> rows
      rows -> rows
    end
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
