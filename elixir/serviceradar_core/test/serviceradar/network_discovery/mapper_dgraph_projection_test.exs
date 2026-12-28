defmodule ServiceRadar.NetworkDiscovery.MapperDgraphProjectionTest do
  @moduledoc """
  End-to-end mapper topology projection against a live Dgraph scratch
  namespace.

  Restores the graph-state half of `mapper_graph_ingestion_test.exs` that
  the AGE retirement (#6306) removed: that module still proves CNPG
  evidence persistence, and this one proves the same mapper payloads land
  in Dgraph as evidence + canonical edges, read back through
  `ServiceRadar.Dgraph.query_canonical_edges/0`. Payloads mirror what
  go/pkg/mapper emits; every id and address is invented.
  """

  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Dgraph
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.CanonicalRebuild
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.CanonicalRebuild.DgraphRebuild
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.Links
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.Pruning
  alias ServiceRadar.NetworkDiscovery.TopologyProjectionWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.DgraphScratch

  @moduletag :integration
  # Three-state fixture gating (see DgraphScratch): unconfigured skips,
  # partial fails loudly in setup_all, configured runs against dgraph-ci.
  @moduletag skip: DgraphScratch.fixture_state() == :unconfigured

  setup_all do
    TestSupport.start_core!()
    DgraphScratch.setup_scratch()
  end

  setup do
    clear_report_fingerprints()
    on_exit(&clear_report_fingerprints/0)
    key = :mapper_topology_edge_stale_minutes
    previous = Application.fetch_env(:serviceradar_core, key)
    Application.put_env(:serviceradar_core, key, 180)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:serviceradar_core, key, value)
        :error -> Application.delete_env(:serviceradar_core, key)
      end
    end)
  end

  test "LLDP ingest projects a canonical backbone edge with interface identity" do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)
    purge_topology_rows(["sr:it-dg-lldp-a"])

    payload = [
      %{
        "timestamp" => now,
        "protocol" => "LLDP",
        "agent_id" => "agent-it-dgraph",
        "gateway_id" => "agent-it-dgraph",
        "partition" => "default",
        "local_device_id" => "sr:it-dg-lldp-a",
        "local_device_ip" => "198.51.100.21",
        "local_if_index" => 10,
        "local_if_name" => "eth0",
        "neighbor_device_id" => "sr:it-dg-lldp-b",
        "neighbor_port_id" => "Gi0/1",
        "neighbor_system_name" => "dg-lldp-b",
        "neighbor_mgmt_addr" => "198.51.100.22",
        "metadata" => %{"source" => "lldp", "evidence_class" => "direct-physical"}
      }
    ]

    assert :ok = MapperResultsIngestor.ingest_topology(Jason.encode!(payload), %{})
    project_into_graph(payload)

    edges = canonical_edges()

    assert edge = find_pair(edges, "sr:it-dg-lldp-a", "sr:it-dg-lldp-b"),
           "expected canonical edge for the LLDP pair in #{inspect(edges)}"

    assert edge.evidence_class == "direct-physical"
    assert edge.if_name_ab == "eth0" or edge.if_name_ba == "eth0"
    assert edge.link_key != ""
  end

  test "Sysmon observations use the mapper projection to link the interface to its host" do
    ctx = TestSupport.HostInterfaceObservation.prepare()
    assert {:ok, %{result: 1}} = TestSupport.HostInterfaceObservation.observe(ctx, 0)
    assert [job] = TestSupport.HostInterfaceObservation.pending(ctx.device)
    assert :ok = TopologyProjectionWorker.perform(job)
    device = ctx.device
    key = TopologyGraph.Utils.interface_id(device, "eth0", 7)

    assert {:ok, [iface]} = Dgraph.query_interfaces_by_key([key])
    assert iface["iface.key"] == key
    assert iface["iface.name"] == "eth0"
    assert iface["iface.if_index"] == 7
    assert [%{"device.id" => ^device}] = iface["~device.interfaces"]
  end

  test "wireguard ingest projects a canonical logical edge" do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)
    purge_topology_rows(["sr:it-dg-wg-a"])

    payload = [
      %{
        "timestamp" => now,
        "protocol" => "wireguard-derived",
        "agent_id" => "agent-it-dgraph",
        "gateway_id" => "agent-it-dgraph",
        "partition" => "default",
        "local_device_id" => "sr:it-dg-wg-a",
        "local_device_ip" => "203.0.113.21",
        "local_if_name" => "wg0",
        "neighbor_device_id" => "sr:it-dg-wg-b",
        "neighbor_port_id" => "wg0",
        "neighbor_port_descr" => "wireguard",
        "neighbor_system_name" => "dg-wg-b",
        "neighbor_mgmt_addr" => "203.0.113.22",
        "metadata" => %{
          "source" => "wireguard-derived",
          "evidence_class" => "direct-logical",
          "relation_family" => "LOGICAL_PEER",
          "confidence_tier" => "high",
          "confidence_score" => 95
        }
      }
    ]

    assert :ok = MapperResultsIngestor.ingest_topology(Jason.encode!(payload), %{})
    project_into_graph(payload)

    assert edge = find_pair(canonical_edges(), "sr:it-dg-wg-a", "sr:it-dg-wg-b")
    assert edge.evidence_class == "direct-logical"
  end

  test "LLDP without interface identity is gated out of the graph but kept as CNPG evidence" do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)
    purge_topology_rows(["sr:it-dg-gated-a"])

    payload = [
      %{
        "timestamp" => now,
        "protocol" => "LLDP",
        "agent_id" => "agent-it-dgraph",
        "gateway_id" => "agent-it-dgraph",
        "partition" => "default",
        "local_device_id" => "sr:it-dg-gated-a",
        "local_device_ip" => "198.51.100.31",
        "neighbor_device_id" => "sr:it-dg-gated-b",
        "neighbor_port_id" => "Gi0/2",
        "neighbor_system_name" => "dg-gated-b",
        "neighbor_mgmt_addr" => "198.51.100.32",
        "metadata" => %{"source" => "lldp", "evidence_class" => "direct-physical"}
      }
    ]

    assert :ok = MapperResultsIngestor.ingest_topology(Jason.encode!(payload), %{})
    project_into_graph(payload)

    # The strict-ifindex policy keeps this evidence out of Dgraph...
    refute find_pair(canonical_edges(), "sr:it-dg-gated-a", "sr:it-dg-gated-b")

    # ...while the CNPG evidence row still persists, so the gate is the
    # projection policy, not an ingest rejection.
    assert [%{"protocol" => "LLDP"}] = topology_rows("sr:it-dg-gated-a")
  end

  test "editing an owned interface changes the durable rebuild fingerprint" do
    source = "sr:it-dg-fingerprint-a"
    target = "sr:it-dg-fingerprint-b"
    port = %{key: source <> "/port1", device_id: source, name: "port1", if_index: 12}

    assert {:ok, []} = Dgraph.upsert_device_graphs([%{id: source}, %{id: target}], [port])
    assert :ok = Dgraph.upsert_edge(physical_link(source, target))
    initial = fingerprint_for(source, target, "port1", 12)

    renamed = %{port | name: "uplink"}
    assert :ok = Dgraph.upsert_interface(renamed)
    after_rename = fingerprint_for(source, target, "uplink", 12)
    refute after_rename == initial

    assert :ok = Dgraph.upsert_interface(%{renamed | if_index: 35})
    refute fingerprint_for(source, target, "uplink", 35) == after_rename
  end

  test "a supported uplink wins its port without suppressing a second site's link" do
    switch = "sr:it-dg-a-switch"
    uplink = "sr:it-dg-a-uplink"
    other = "sr:it-dg-a-witness"
    remote = "sr:it-dg-b-switch"
    peer = "sr:it-dg-b-uplink"
    devices = Enum.map([switch, uplink, other, remote, peer], &%{id: &1})
    assert {:ok, []} = Dgraph.upsert_device_graphs(devices, [])

    # Both sites use port1. Initially the first switch has only the competing
    # neighbor, so the next pass must retire a previously published adjacency.
    local_link = physical_link(switch, other)
    remote_link = physical_link(remote, peer)
    assert {:ok, []} = Dgraph.upsert_edges([local_link, remote_link])
    rebuild_canonical!()
    first = canonical_edges()
    assert find_pair(first, switch, other)
    assert find_pair(first, remote, peer)

    supported = physical_link(switch, uplink)
    assert {:ok, []} = Dgraph.upsert_edges([supported, %{supported | kind: :attached_to}])
    rebuild_canonical!()
    rebuilt = canonical_edges()
    assert find_pair(rebuilt, switch, uplink)
    refute find_pair(rebuilt, switch, other)
    assert find_pair(rebuilt, remote, peer)
    refute find_pair(rebuilt, switch, peer)
  end

  test "the mapper prune removes only expired evidence" do
    source = "sr:it-dg-prune-a"
    old = "sr:it-dg-prune-b"
    fresh = "sr:it-dg-prune-c"
    devices = Enum.map([source, old, fresh], &%{id: &1})
    assert {:ok, []} = Dgraph.upsert_device_graphs(devices, [])

    earlier = DateTime.utc_now() |> DateTime.shift(day: -1) |> DateTime.to_iso8601()
    stale = %{physical_link(source, old) | last_seen: earlier}
    assert {:ok, []} = Dgraph.upsert_edges([stale, physical_link(source, fresh)])
    assert {:ok, before} = DgraphRebuild.read_inputs()
    assert find_pair(before.evidence, source, old)
    assert find_pair(before.evidence, source, fresh)

    assert :ok = Pruning.prune_stale_mapper_evidence_links()
    assert {:ok, after_prune} = DgraphRebuild.read_inputs()
    refute find_pair(after_prune.evidence, source, old)
    assert find_pair(after_prune.evidence, source, fresh)
  end

  defp physical_link(source, target) do
    %{
      source: source,
      target: target,
      kind: :connects_to,
      protocol: "lldp",
      evidence_class: "direct-physical",
      confidence_tier: "high",
      if_name_ab: "port1",
      if_name_ba: "port7",
      last_seen: DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  defp fingerprint_for(source, target, name, index) do
    assert {:ok, inputs} = DgraphRebuild.read_inputs()
    assert %{if_name_ab: ^name, if_index_ab: ^index} = find_pair(inputs.evidence, source, target)
    DgraphRebuild.fingerprint(inputs)
  end

  defp project_into_graph([%{"local_device_id" => device_id}]) do
    jobs =
      Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "ServiceRadar.NetworkDiscovery.TopologyProjectionWorker" and
              j.state in ["available", "scheduled", "retryable"],
          where: j.args["device_id"] == ^device_id,
          order_by: j.id
        ),
        prefix: "platform"
      )

    assert jobs != [], "mapper ingest enqueued no topology projection"
    Enum.each(jobs, &assert(:ok = TopologyProjectionWorker.perform(&1)))
    assert :ok = TopologyGraph.run_global_passes()
  end

  defp rebuild_canonical! do
    assert {:ok,
            %{
              lock_skipped: false,
              input_fingerprint: "dgraph:" <> _,
              same_port_demotions: {:ok, _}
            } = stats} = CanonicalRebuild.rebuild_canonical_links_from_current_with_stats()

    stats
  end

  defp canonical_edges do
    assert {:ok, edges} = Dgraph.query_canonical_edges()
    edges
  end

  defp find_pair(edges, a, b) do
    Enum.find(edges, fn edge ->
      MapSet.new([edge.source, edge.target]) == MapSet.new([a, b])
    end)
  end

  defp purge_topology_rows(local_device_ids) do
    SQL.query!(
      Repo,
      "DELETE FROM platform.mapper_topology_links WHERE local_device_id = ANY($1)",
      [local_device_ids]
    )

    :ok
  end

  defp topology_rows(local_device_id) do
    %Postgrex.Result{rows: rows, columns: columns} =
      SQL.query!(
        Repo,
        "SELECT protocol FROM platform.mapper_topology_links WHERE local_device_id = $1",
        [local_device_id]
      )

    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end

  defp clear_report_fingerprints do
    Enum.each(:persistent_term.get(), fn
      {{Links, :report_fingerprint, _scope} = key, _value} ->
        :persistent_term.erase(key)

      _other ->
        :ok
    end)

    :ok
  end
end
