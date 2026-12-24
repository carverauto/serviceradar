defmodule ServiceRadar.ClusterSupervisorTest do
  use ExUnit.Case, async: false

  alias Cluster.Strategy.DNSPoll
  alias ServiceRadar.ClusterSupervisor

  @peer :"core@192.0.2.18"

  test "DNS discovery requires two consecutive empty polls before disconnecting a peer" do
    ip = {192, 0, 2, 18}
    response_sequence = [[ip], [], [ip], [], []]
    answers = start_supervised!({Agent, fn -> response_sequence end})

    resolver = fn _query ->
      Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end)
    end

    topology = [
      strategy: DNSPoll,
      list_nodes: {__MODULE__, :connected, []},
      disconnect: {__MODULE__, :disconnect, [self()]},
      config: [
        query: "core.example.org",
        node_basename: "core",
        polling_interval: 60_000,
        resolver: resolver
      ]
    ]

    previous = Application.fetch_env(:libcluster, :topologies)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:libcluster, :topologies, value)
        :error -> Application.delete_env(:libcluster, :topologies)
      end
    end)

    Application.put_env(:libcluster, :topologies, test_dns: topology)
    start_supervised!(ClusterSupervisor)
    assert_empty_poll_policy(:test_dns)

    Agent.update(answers, fn _ -> response_sequence end)
    assert {:ok, _} = ClusterSupervisor.update_topology(:replacement_dns, topology)
    assert_empty_poll_policy(:replacement_dns)
  end

  defp assert_empty_poll_policy(topology_name) do
    [{^topology_name, poller, _, _}] = Supervisor.which_children(ClusterSupervisor.Cluster)

    for _ <- 1..3 do
      send(poller, :poll)
      :sys.get_state(poller)
      refute_received {:disconnect, _}
    end

    send(poller, :poll)
    assert_receive {:disconnect, @peer}
  end

  test "DNS discovery requires two consecutive misses for an omitted peer in a partial poll" do
    ip_a = {192, 0, 2, 18}
    ip_b = {192, 0, 2, 19}
    peer_b = :"core@192.0.2.19"
    response_sequence = [[ip_a, ip_b], [ip_a], [ip_a, ip_b], [ip_a], [ip_a]]
    answers = start_supervised!({Agent, fn -> response_sequence end})

    resolver = fn _query ->
      Agent.get_and_update(answers, fn [answer | rest] -> {answer, rest} end)
    end

    topology = [
      strategy: DNSPoll,
      list_nodes: {__MODULE__, :connected_pair, []},
      disconnect: {__MODULE__, :disconnect, [self()]},
      config: [
        query: "core-partial.example.org",
        node_basename: "core",
        polling_interval: 60_000,
        resolver: resolver
      ]
    ]

    previous = Application.fetch_env(:libcluster, :topologies)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:libcluster, :topologies, value)
        :error -> Application.delete_env(:libcluster, :topologies)
      end
    end)

    Application.put_env(:libcluster, :topologies, partial_dns: topology)
    start_supervised!(ClusterSupervisor)

    [{:partial_dns, poller, _, _}] = Supervisor.which_children(ClusterSupervisor.Cluster)

    for _ <- 1..3 do
      send(poller, :poll)
      :sys.get_state(poller)
      refute_received {:disconnect, _}
    end

    send(poller, :poll)
    assert_receive {:disconnect, ^peer_b}
    refute_received {:disconnect, @peer}
  end

  test "DNS discovery defaults to non-destructive disconnect to avoid overlapping-partition cascades" do
    ip = {192, 0, 2, 18}
    response_sequence = [[ip], [], []]
    answers = start_supervised!({Agent, fn -> response_sequence end})

    resolver = fn _query ->
      Agent.get_and_update(answers, fn
        [answer | rest] -> {answer, rest}
        [] -> {[], []}
      end)
    end

    topology = [
      strategy: DNSPoll,
      list_nodes: {__MODULE__, :connected, []},
      config: [
        query: "core-default-disconnect.example.org",
        node_basename: "core",
        polling_interval: 60_000,
        resolver: resolver
      ]
    ]

    previous = Application.fetch_env(:libcluster, :topologies)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:libcluster, :topologies, value)
        :error -> Application.delete_env(:libcluster, :topologies)
      end
    end)

    Application.put_env(:libcluster, :topologies, default_disconnect_dns: topology)
    start_supervised!(ClusterSupervisor)

    [{:default_disconnect_dns, poller, _, _}] =
      Supervisor.which_children(ClusterSupervisor.Cluster)

    state = :sys.get_state(poller)
    assert state.disconnect == {ClusterSupervisor, :ignore_disconnect, []}
    assert ClusterSupervisor.ignore_disconnect(@peer) == true
  end

  def connected, do: [@peer]
  def connected_pair, do: [@peer, :"core@192.0.2.19"]

  def disconnect(owner, node) do
    send(owner, {:disconnect, node})
    true
  end
end
