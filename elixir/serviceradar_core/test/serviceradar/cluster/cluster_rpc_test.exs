defmodule ServiceRadar.Cluster.ClusterRPCTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.Cluster.ClusterRPC
  alias ServiceRadar.Edge.AgentGatewaySync

  test "skips an older peer that returns :undef and succeeds on a capable peer without logging" do
    undef_exit =
      {:badrpc,
       {:EXIT,
        {:undef,
         [
           {AgentGatewaySync, :start_sweep_lease_refresh, ["agent-1", self(), 0], []}
         ]}}}

    rpc_call = fn
      :core_old@host, AgentGatewaySync, :start_sweep_lease_refresh, ["agent-1", _, 0], _timeout ->
        undef_exit

      :core_new@host, AgentGatewaySync, :start_sweep_lease_refresh, ["agent-1", _, 0], _timeout ->
        :ok
    end

    assert own_log(fn ->
             assert :ok =
                      ClusterRPC.call_unwrap(
                        [:core_old@host, :core_new@host],
                        AgentGatewaySync,
                        :start_sweep_lease_refresh,
                        ["agent-1", self(), 0],
                        rpc_call: rpc_call,
                        undef_wait_ms: 0
                      )
           end) == []
  end

  test "waits boundedly when only an old peer exists and succeeds once a capable peer joins" do
    {:ok, state} = Agent.start_link(fn -> [:core_old@host] end)

    Task.start(fn ->
      Process.sleep(40)
      Agent.update(state, fn _ -> [:core_old@host, :core_new@host] end)
    end)

    rpc_call = fn
      :core_old@host, Mod, :new_fun, [:arg], _timeout ->
        {:badrpc, {:EXIT, {:undef, [{Mod, :new_fun, [:arg], []}]}}}

      :core_new@host, Mod, :new_fun, [:arg], _timeout ->
        {:ok, :from_capable_peer}
    end

    assert own_log(fn ->
             assert {:ok, {:ok, :from_capable_peer}} =
                      ClusterRPC.call(
                        fn -> Agent.get(state, & &1) end,
                        Mod,
                        :new_fun,
                        [:arg],
                        rpc_call: rpc_call,
                        undef_wait_ms: 500,
                        undef_poll_ms: 15
                      )
           end) == []
  end

  test "returns {:error, :peer_too_old} without crashing or logging when bound expires" do
    rpc_call = fn :core_old@host, Mod, :new_fun, [:arg], _timeout ->
      {:badrpc, {:EXIT, {:undef, [{Mod, :new_fun, 1, []}]}}}
    end

    assert own_log(fn ->
             assert {:error, :peer_too_old} =
                      ClusterRPC.call_unwrap(
                        [:core_old@host],
                        Mod,
                        :new_fun,
                        [:arg],
                        rpc_call: rpc_call,
                        undef_wait_ms: 30,
                        undef_poll_ms: 10
                      )
           end) == []
  end

  test "does not mistake an internal :undef inside the remote function for :peer_too_old" do
    internal_undef =
      {:badrpc,
       {:EXIT,
        {:undef,
         [
           {SomeInternalDependency, :missing_helper, [], []},
           {Mod, :new_fun, 1, [file: ~c"lib/mod.ex", line: 12]}
         ]}}}

    rpc_call = fn :core_new@host, Mod, :new_fun, [:arg], _timeout ->
      internal_undef
    end

    refute ClusterRPC.peer_too_old?(internal_undef, Mod, :new_fun, [:arg])

    assert {:error, {:EXIT, {:undef, [{SomeInternalDependency, :missing_helper, [], []} | _]}}} =
             ClusterRPC.call_unwrap(
               [:core_new@host],
               Mod,
               :new_fun,
               [:arg],
               rpc_call: rpc_call,
               undef_wait_ms: 0
             )
  end

  test "reports a capable peer's failure instead of :peer_too_old when another peer is old" do
    rpc_call = fn
      :core_old@host, Mod, :new_fun, [:arg], _timeout ->
        {:badrpc, {:EXIT, {:undef, [{Mod, :new_fun, [:arg], []}]}}}

      :core_new@host, Mod, :new_fun, [:arg], _timeout ->
        {:badrpc, :timeout}
    end

    for nodes <- [[:core_old@host, :core_new@host], [:core_new@host, :core_old@host]] do
      started = System.monotonic_time(:millisecond)

      assert {:error, {:badrpc, :timeout}} =
               ClusterRPC.call(nodes, Mod, :new_fun, [:arg],
                 rpc_call: rpc_call,
                 undef_wait_ms: 5_000
               )

      assert System.monotonic_time(:millisecond) - started < 1_000
    end
  end

  test "await_capable_peer re-runs the attempt until it stops returning :peer_too_old" do
    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    attempt = fn ->
      case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
        n when n < 2 -> :peer_too_old
        _n -> :done
      end
    end

    assert :done = ClusterRPC.await_capable_peer(attempt, undef_wait_ms: 500, undef_poll_ms: 5)
    assert Agent.get(attempts, & &1) == 3

    assert {:error, :peer_too_old} =
             ClusterRPC.await_capable_peer(fn -> :peer_too_old end, undef_wait_ms: 20)
  end

  # capture_log/2 records the whole VM. Only events logged by the calling process
  # say anything about ClusterRPC, which runs in it.
  defp own_log(fun) do
    marker = "cluster-rpc-test-#{System.unique_integer([:positive])}"
    Logger.metadata(cluster_rpc_test: marker)

    [metadata: [:cluster_rpc_test], format: "$metadata$message\n"]
    |> capture_log(fun)
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, marker))
  end
end
