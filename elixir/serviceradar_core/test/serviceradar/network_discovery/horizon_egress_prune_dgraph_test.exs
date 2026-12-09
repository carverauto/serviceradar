defmodule ServiceRadar.NetworkDiscovery.HorizonEgressPruneDgraphTest do
  @moduledoc """
  Live Dgraph scratch-namespace integration tests for the online out-of-set
  external topology prune sweep (`ExternalPruneSweep`) and concurrent egress-only
  Horizon ingestion (`HorizonTopology`).

  Covers every scenario required by Task 3.6 of
  `openspec/changes/narrow-horizon-egress-topology`:
  - mixed in-set and out-of-set fixture (including `iface.prefixes` detachment)
  - entity becoming eligible mid-pass (after page read, before delete re-check)
  - interrupted and resumed pass using CNPG persisted watermark
  - lookup failing after an egress address change (defers prefix/ASN deletes)
  - out-of-set entity recreated after a completed pass and removed by the next
  - ingestion and egress topology reads running concurrently with the sweep
  """

  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Dgraph
  alias ServiceRadar.Dgraph.ExternalTopology
  alias ServiceRadar.EventWriter.Processors.HorizonTopology
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.ExternalPruneSweep
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.DgraphScratch

  @moduletag :integration
  @moduletag skip: DgraphScratch.fixture_state() == :unconfigured

  @projection_name "horizon_egress_online_prune"

  setup_all do
    TestSupport.start_core!()
    DgraphScratch.setup_scratch()
  end

  setup do
    clear_prune_watermark()
    on_exit(&clear_prune_watermark/0)
    :ok
  end

  test "mixed in-set/out-of-set prune keeps eligible entities, detaches out-of-set prefixes, and removes recreated entities on next pass" do
    seed_internal_router("sr:it-prune-rtr-1", "sr:it-prune-rtr-1|eth0", "eth0")

    now_iso = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    assert {:ok, _} =
             ExternalTopology.upsert_external_topology(%{
               generated_at: now_iso,
               ttl_secs: 3600,
               nodes: [
                 %{
                   id: "asn:64500",
                   kind: "ASN",
                   asn: 64_500,
                   label: "Keep ISP",
                   last_seen: now_iso
                 },
                 %{
                   id: "asn:64599",
                   kind: "ASN",
                   asn: 64_599,
                   label: "Drop ISP",
                   last_seen: now_iso
                 },
                 %{id: "vantage:probe-1", kind: "Vantage", label: "Probe 1", last_seen: now_iso},
                 %{id: "ixp:100", kind: "IXP", label: "Drop IX", last_seen: now_iso},
                 %{id: "saas:app-1", kind: "SaasTarget", label: "Drop SaaS", last_seen: now_iso},
                 %{
                   id: "203.0.113.0/24",
                   kind: "Prefix",
                   asn: 64_500,
                   rpki_state: "valid",
                   last_seen: now_iso
                 },
                 %{
                   id: "198.51.100.0/24",
                   kind: "Prefix",
                   asn: 64_599,
                   rpki_state: "valid",
                   last_seen: now_iso
                 }
               ],
               edges: [
                 %{
                   src_id: "sr:it-prune-rtr-1",
                   dst_id: "asn:64500",
                   kind: "egresses_to",
                   border_asn: 64_500,
                   if_name: "eth0",
                   egress_source: "bmp",
                   egress_primary: true,
                   ingestor: "egress_stitch_v1",
                   last_seen: now_iso
                 },
                 %{
                   src_id: "asn:64599",
                   dst_id: "asn:64500",
                   kind: "as_rel_provider",
                   last_seen: now_iso
                 },
                 %{
                   src_id: "asn:64599",
                   dst_id: "ixp:100",
                   kind: "ixp_member",
                   last_seen: now_iso
                 }
               ]
             })

    assert :ok = Dgraph.upsert_prefix(%{cidr: "10.0.0.0/24", family: "ipv4"})
    assert :ok = Dgraph.attach_prefix("sr:it-prune-rtr-1|eth0", "10.0.0.0/24")
    assert :ok = Dgraph.attach_prefix("sr:it-prune-rtr-1|eth0", "203.0.113.0/24")
    assert :ok = Dgraph.attach_prefix("sr:it-prune-rtr-1|eth0", "198.51.100.0/24")

    egress_set = %{
      eligible_asns: MapSet.new([64_500]),
      eligible_prefixes: MapSet.new(["203.0.113.0/24"]),
      has_egress_addresses?: true,
      lookup_fresh?: true
    }

    assert {:pass_complete, summary} =
             ExternalPruneSweep.run_pass(
               prune_sweep_enabled?: true,
               page_size: 2,
               delete_budget: 50,
               egress_set_loader: fn -> {:ok, egress_set} end
             )

    assert summary.deleted_edges >= 2
    assert summary.deleted_prefixes >= 1
    assert summary.deleted_nodes >= 4

    assert {:ok, egress} = ExternalTopology.egress_topology(max_hops: 2, limit: 100)
    ext_ids = MapSet.new(egress["external_nodes"] || [], & &1["id"])
    assert MapSet.member?(ext_ids, "asn:64500")
    assert MapSet.member?(ext_ids, "203.0.113.0/24")
    refute MapSet.member?(ext_ids, "asn:64599")
    refute MapSet.member?(ext_ids, "198.51.100.0/24")
    refute MapSet.member?(ext_ids, "vantage:probe-1")
    refute MapSet.member?(ext_ids, "ixp:100")
    refute MapSet.member?(ext_ids, "saas:app-1")

    assert {:ok, internal_blast} =
             ExternalTopology.blast_radius("10.0.0.0/24", max_hops: 1, limit: 10)

    assert Enum.any?(internal_blast["prefixes"] || [], &(&1["id"] == "10.0.0.0/24"))
    assert Enum.any?(internal_blast["internal_devices"] || [], &(&1["id"] == "sr:it-prune-rtr-1"))

    # Recreate an out-of-set entity after the pass completes (simulating an old replica).
    assert {:ok, _} =
             ExternalTopology.upsert_external_topology(%{
               generated_at: now_iso,
               ttl_secs: 3600,
               nodes: [
                 %{
                   id: "asn:64598",
                   kind: "ASN",
                   asn: 64_598,
                   label: "Recreated Old",
                   last_seen: now_iso
                 }
               ],
               edges: []
             })

    assert {:pass_complete, pass2} =
             ExternalPruneSweep.run_pass(
               prune_sweep_enabled?: true,
               page_size: 10,
               delete_budget: 50,
               egress_set_loader: fn -> {:ok, egress_set} end
             )

    assert pass2.pass_id == 2
    assert pass2.deleted_nodes >= 1
    assert {:ok, targets} = ExternalTopology.external_egress_targets(limit: 200)
    refute Enum.any?(targets["asns"] || [], &(&1["id"] == "asn:64598"))
  end

  test "keeps entity becoming eligible mid-pass, resumes interrupted watermark, and defers deletes when lookup fails" do
    now_iso = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    assert {:ok, _} =
             ExternalTopology.upsert_external_topology(%{
               generated_at: now_iso,
               ttl_secs: 3600,
               nodes: [
                 %{id: "asn:64510", kind: "ASN", asn: 64_510, last_seen: now_iso},
                 %{id: "asn:64511", kind: "ASN", asn: 64_511, last_seen: now_iso},
                 %{id: "asn:64512", kind: "ASN", asn: 64_512, last_seen: now_iso},
                 %{id: "192.0.2.0/24", kind: "Prefix", asn: 64_511, last_seen: now_iso},
                 %{id: "198.51.100.128/25", kind: "Prefix", asn: 64_512, last_seen: now_iso}
               ],
               edges: []
             })

    # 1. Lookup failed after egress address change -> prefix & ASN deletes are deferred.
    stale_set = %{
      eligible_asns: MapSet.new([64_510]),
      eligible_prefixes: MapSet.new(),
      has_egress_addresses?: true,
      lookup_fresh?: false
    }

    assert {:pass_complete, stale_summary} =
             ExternalPruneSweep.run_pass(
               prune_sweep_enabled?: true,
               page_size: 10,
               delete_budget: 50,
               egress_set_loader: fn -> {:ok, stale_set} end
             )

    assert stale_summary.deleted_prefixes == 0
    assert stale_summary.deferred >= 2

    assert {:ok, targets_after_stale} = ExternalTopology.external_egress_targets(limit: 200)
    assert Enum.any?(targets_after_stale["prefixes"] || [], &(&1["id"] == "192.0.2.0/24"))

    # 2. Mid-pass eligibility change: 192.0.2.0/24 becomes eligible right after the page scan.
    clear_prune_watermark()

    dynamic_set =
      fn ->
        %{
          eligible_asns: MapSet.new([64_510, 64_511]),
          eligible_prefixes: MapSet.new(),
          has_egress_addresses?: true,
          lookup_fresh?: true
        }
      end
      |> Agent.start_link()
      |> elem(1)

    wrapped_scan = fn phase, after_uid, page_size ->
      result = ExternalTopology.scan_external_prune_page(phase, after_uid, page_size)

      if phase == "prefixes" do
        Agent.update(dynamic_set, fn st ->
          %{st | eligible_prefixes: MapSet.put(st.eligible_prefixes, "192.0.2.0/24")}
        end)
      end

      result
    end

    # Run one paced step with delete_budget: 1 so watermark persists mid-pass in CNPG.
    assert {:in_progress, wm} =
             ExternalPruneSweep.run_step(
               prune_sweep_enabled?: true,
               page_size: 1,
               delete_budget: 1,
               scan_page_fun: wrapped_scan,
               egress_set_loader: fn -> {:ok, Agent.get(dynamic_set, & &1)} end
             )

    assert wm.phase in ["external_edges", "prefixes", "external_nodes"]
    assert read_prune_watermark()

    # Resume from the persisted CNPG watermark until completion.
    assert {:pass_complete, _resumed_summary} =
             ExternalPruneSweep.run_pass(
               prune_sweep_enabled?: true,
               page_size: 10,
               delete_budget: 50,
               scan_page_fun: wrapped_scan,
               egress_set_loader: fn -> {:ok, Agent.get(dynamic_set, & &1)} end
             )

    assert {:ok, targets_after_resume} = ExternalTopology.external_egress_targets(limit: 200)
    prefix_ids = Enum.map(targets_after_resume["prefixes"] || [], & &1["id"])
    assert "192.0.2.0/24" in prefix_ids
    refute "198.51.100.128/25" in prefix_ids
  end

  test "concurrent Horizon ingestion and egress reads succeed while online prune runs" do
    seed_internal_router("sr:it-prune-rtr-2", "sr:it-prune-rtr-2|eth0", "eth0")
    now_iso = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    assert {:ok, _} =
             ExternalTopology.upsert_external_topology(%{
               generated_at: now_iso,
               ttl_secs: 3600,
               nodes: [
                 %{
                   id: "asn:64520",
                   kind: "ASN",
                   asn: 64_520,
                   label: "Live ISP",
                   last_seen: now_iso
                 },
                 %{id: "vantage:concurrent-1", kind: "Vantage", last_seen: now_iso},
                 %{id: "vantage:concurrent-2", kind: "Vantage", last_seen: now_iso}
               ],
               edges: [
                 %{
                   src_id: "sr:it-prune-rtr-2",
                   dst_id: "asn:64520",
                   kind: "egresses_to",
                   border_asn: 64_520,
                   if_name: "eth0",
                   egress_source: "manual",
                   egress_primary: true,
                   ingestor: "egress_stitch_v1",
                   last_seen: now_iso
                 }
               ]
             })

    egress_set = %{
      eligible_asns: MapSet.new([64_520]),
      eligible_prefixes: MapSet.new(),
      has_egress_addresses?: false,
      lookup_fresh?: true
    }

    shard =
      Jason.encode!(%{
        "schema_version" => 1,
        "generated_at" => now_iso,
        "ttl_secs" => 3600,
        "nodes" => [
          %{
            "id" => "asn:64520",
            "kind" => "ASN",
            "asn" => 64_520,
            "label" => "Live ISP Refreshed"
          },
          %{"id" => "asn:64590", "kind" => "ASN", "asn" => 64_590}
        ],
        "edges" => []
      })

    prune_task =
      Task.async(fn ->
        ExternalPruneSweep.run_pass(
          prune_sweep_enabled?: true,
          page_size: 2,
          delete_budget: 2,
          egress_set_loader: fn -> {:ok, egress_set} end
        )
      end)

    ingest_task =
      Task.async(fn ->
        HorizonTopology.process_message(
          "serviceradar.horizon.topology.snapshot",
          shard,
          projection_narrowing_enabled?: true,
          egress_set: egress_set,
          reconcile_egress_fun: fn -> :ok end
        )
      end)

    read_task =
      Task.async(fn ->
        ExternalTopology.egress_topology(max_hops: 2, limit: 100)
      end)

    assert {:pass_complete, _} = Task.await(prune_task, 30_000)
    assert :ok = Task.await(ingest_task, 30_000)
    assert {:ok, egress} = Task.await(read_task, 30_000)
    assert Enum.any?(egress["external_nodes"] || [], &(&1["id"] == "asn:64520"))
  end

  defp seed_internal_router(device_id, iface_key, iface_name) do
    assert :ok =
             Dgraph.upsert_device(%{
               id: device_id,
               hostname: "edge-router.example.net",
               ip: "203.0.113.1"
             })

    assert :ok =
             Dgraph.upsert_interface(%{
               key: iface_key,
               device_id: device_id,
               name: iface_name,
               if_index: 1
             })
  end

  defp clear_prune_watermark do
    Repo.delete_all(
      from(m in "runtime_topology_projection_meta",
        prefix: "platform",
        where: m.projection_name == ^@projection_name
      )
    )
  end

  defp read_prune_watermark do
    Repo.one(
      from(m in "runtime_topology_projection_meta",
        prefix: "platform",
        where: m.projection_name == ^@projection_name,
        select: m.input_hash
      )
    )
  end
end
