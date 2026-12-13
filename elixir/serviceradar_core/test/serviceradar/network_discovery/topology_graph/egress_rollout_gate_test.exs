defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.EgressRolloutGateTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressRolloutGate

  test "enables both narrowing and prune sweep when all core and web-ng replicas run PR 3" do
    nodes = [
      :"serviceradar_core@10.0.0.1",
      :"serviceradar_core@10.0.0.2",
      :"serviceradar_web_ng@10.0.0.3"
    ]

    multicall = fn query_nodes, EgressRolloutGate, :node_capabilities, [], _timeout ->
      Enum.map(query_nodes, fn
        :"serviceradar_web_ng@10.0.0.3" ->
          {:ok, %{role: :web_ng, mcp_horizon_egress?: true, egress_only_projector?: false}}

        _core ->
          {:ok, %{role: :core, mcp_horizon_egress?: true, egress_only_projector?: true}}
      end)
    end

    status = EgressRolloutGate.status(nodes: nodes, multicall: multicall)
    assert status.projection_narrowing_enabled? == true
    assert status.prune_sweep_enabled? == true
    assert status.blocking_nodes == []
  end

  test "blocks both narrowing and prune sweep when any web-ng replica predates MCP Horizon switch" do
    core = :"serviceradar_core@10.0.0.1"
    old_web = :"serviceradar_web_ng@10.0.0.4"

    multicall = fn query_nodes, mod, fun, args, _timeout ->
      Enum.map(query_nodes, fn peer ->
        case {peer, mod, fun, args} do
          {^core, EgressRolloutGate, :node_capabilities, []} ->
            {:ok, %{role: :core, mcp_horizon_egress?: true, egress_only_projector?: true}}

          {^old_web, EgressRolloutGate, :node_capabilities, []} ->
            {:error, {:exception, :undef, [{EgressRolloutGate, :node_capabilities, 0, []}]}}

          {^old_web, Application, :started_applications, []} ->
            {:ok, [{:serviceradar_web_ng, ~c"web", ~c"1.0.0"}]}

          {^old_web, Code, :ensure_loaded?, [ServiceRadarWebNG.HorizonProxy]} ->
            {:ok, true}

          {^old_web, :erlang, :function_exported,
           [ServiceRadarWebNG.HorizonProxy, :call_egress, 3]} ->
            {:ok, false}

          {^old_web, Code, :ensure_loaded?, _} ->
            {:ok, false}
        end
      end)
    end

    status = EgressRolloutGate.status(nodes: [core, old_web], multicall: multicall)
    assert status.projection_narrowing_enabled? == false
    assert status.prune_sweep_enabled? == false
    assert status.blocking_nodes == [old_web]
  end

  test "allows narrowing once all web-ng and core replicas have PR 2, but holds prune sweep until every core runs PR 3" do
    new_core = :"serviceradar_core@10.0.0.1"
    pr2_core = :"serviceradar_core@10.0.0.2"
    pr2_web = :"serviceradar_web_ng@10.0.0.3"

    multicall = fn query_nodes, mod, fun, args, _timeout ->
      Enum.map(query_nodes, fn peer ->
        case {peer, mod, fun, args} do
          {^new_core, EgressRolloutGate, :node_capabilities, []} ->
            {:ok, %{role: :core, mcp_horizon_egress?: true, egress_only_projector?: true}}

          {_, EgressRolloutGate, :node_capabilities, []} ->
            {:error, {:exception, :undef, [{EgressRolloutGate, :node_capabilities, 0, []}]}}

          {^pr2_web, Application, :started_applications, []} ->
            {:ok, [{:serviceradar_web_ng, ~c"web", ~c"1.0.0"}]}

          {^pr2_core, Application, :started_applications, []} ->
            {:ok, [{:serviceradar_core_elx, ~c"core", ~c"1.0.0"}]}

          {^pr2_web, Code, :ensure_loaded?, [ServiceRadarWebNG.HorizonProxy]} ->
            {:ok, true}

          {^pr2_web, :erlang, :function_exported,
           [ServiceRadarWebNG.HorizonProxy, :call_egress, 3]} ->
            {:ok, true}

          {^pr2_core, Code, :ensure_loaded?,
           [ServiceRadar.NetworkDiscovery.TopologyGraph.EgressScope]} ->
            {:ok, true}

          _ ->
            {:ok, false}
        end
      end)
    end

    status = EgressRolloutGate.status(nodes: [new_core, pr2_core, pr2_web], multicall: multicall)
    assert status.projection_narrowing_enabled? == true
    assert status.prune_sweep_enabled? == false
    assert status.blocking_nodes == [pr2_core]
  end

  test "ignores agent-gateway nodes and fails closed on unreachable serving replicas" do
    core = :"serviceradar_core@10.0.0.1"
    gateway = :"serviceradar_agent_gateway@10.0.0.9"
    dead_web = :"serviceradar_web_ng@10.0.0.8"

    multicall_with_gateway = fn query_nodes,
                                EgressRolloutGate,
                                :node_capabilities,
                                [],
                                _timeout ->
      assert query_nodes == [core]
      [{:ok, %{role: :core, mcp_horizon_egress?: true, egress_only_projector?: true}}]
    end

    ok_status =
      EgressRolloutGate.status(nodes: [core, gateway], multicall: multicall_with_gateway)

    assert ok_status.projection_narrowing_enabled? == true
    assert ok_status.prune_sweep_enabled? == true

    multicall_with_dead = fn query_nodes, EgressRolloutGate, :node_capabilities, [], _timeout ->
      Enum.map(query_nodes, fn
        ^core -> {:ok, %{role: :core, mcp_horizon_egress?: true, egress_only_projector?: true}}
        ^dead_web -> {:error, {:erpc, :noconnection}}
      end)
    end

    fail_status =
      EgressRolloutGate.status(nodes: [core, dead_web], multicall: multicall_with_dead)

    assert fail_status.projection_narrowing_enabled? == false
    assert fail_status.prune_sweep_enabled? == false
    assert fail_status.blocking_nodes == [dead_web]
  end

  test "caches partial and closed gate states for 2s, invalidates immediately on node membership change, and never creates ETS lazily from transient callers" do
    core = :"serviceradar_core@10.0.0.1"
    dead_web = :"serviceradar_web_ng@10.0.0.8"
    calls = fn -> 0 end |> Agent.start_link() |> elem(1)
    table = :ets.new(:egress_rollout_gate_test_cache, [:set, :public])

    multicall = fn query_nodes, EgressRolloutGate, :node_capabilities, [], _timeout ->
      Agent.update(calls, &(&1 + 1))

      Enum.map(query_nodes, fn
        ^core -> {:ok, %{role: :core, mcp_horizon_egress?: true, egress_only_projector?: true}}
        ^dead_web -> {:error, {:erpc, :noconnection}}
      end)
    end

    # Closed state is cached for the same sorted node list.
    closed1 =
      EgressRolloutGate.status(
        nodes: [core, dead_web],
        multicall: multicall,
        cache?: true,
        cache_table: table
      )

    assert closed1.projection_narrowing_enabled? == false
    assert closed1.prune_sweep_enabled? == false
    assert Agent.get(calls, & &1) == 1

    closed2 =
      EgressRolloutGate.status(
        nodes: [dead_web, core],
        multicall: multicall,
        cache?: true,
        cache_table: table
      )

    assert closed2 == closed1
    assert Agent.get(calls, & &1) == 1

    # Cluster membership change invalidates immediately.
    open =
      EgressRolloutGate.status(
        nodes: [core],
        multicall: multicall,
        cache?: true,
        cache_table: table
      )

    assert open.projection_narrowing_enabled? == true
    assert open.prune_sweep_enabled? == true
    assert Agent.get(calls, & &1) == 2

    # A transient task calling status with an uncreated named table does not create it.
    missing_table = :"egress_rollout_gate_missing_#{System.unique_integer([:positive])}"

    {pid, ref} =
      spawn_monitor(fn ->
        EgressRolloutGate.status(
          nodes: [core],
          multicall: multicall,
          cache?: true,
          cache_table: missing_table
        )
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    assert :ets.whereis(missing_table) == :undefined
  end
end
