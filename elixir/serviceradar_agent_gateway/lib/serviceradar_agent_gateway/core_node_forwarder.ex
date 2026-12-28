defmodule ServiceRadarAgentGateway.CoreNodeForwarder do
  @moduledoc false

  alias ServiceRadar.Cluster.ClusterRPC
  alias ServiceRadarAgentGateway.ClusterProcessLocator

  require Logger

  def call(module, function, args, opts \\ []) do
    ClusterRPC.call(&core_nodes/0, module, function, args, put_core_defaults(opts))
  end

  def call_unwrap(module, function, args, opts \\ []) do
    ClusterRPC.call_unwrap(&core_nodes/0, module, function, args, put_core_defaults(opts))
  end

  def call_core(rpc_call, core_node, module, function, args, timeout) when is_function(rpc_call, 5) do
    result = rpc_call.(core_node, module, function, args, timeout)

    if ClusterRPC.peer_too_old?(result, module, function, args) do
      case ClusterRPC.call(
             fn -> Enum.uniq([core_node | core_nodes()]) end,
             module,
             function,
             args,
             timeout: timeout,
             rpc_call: rpc_call
           ) do
        {:ok, capable_result} -> capable_result
        {:error, {:badrpc, reason}} -> {:badrpc, reason}
        {:error, :peer_too_old} -> {:badrpc, :peer_too_old}
      end
    else
      result
    end
  end

  def core_nodes do
    coordinators = ClusterProcessLocator.nodes(ServiceRadar.ClusterHealth)
    named = Enum.filter(Node.list(), &core_node?/1)

    (named ++ coordinators)
    |> Enum.uniq()
    |> Enum.sort()
    |> rotate_nodes()
  end

  defp rotate_nodes([]), do: []
  defp rotate_nodes([_single] = nodes), do: nodes

  defp rotate_nodes(nodes) when is_list(nodes) do
    offset = rem(next_rotation_index() - 1, length(nodes))
    Enum.drop(nodes, offset) ++ Enum.take(nodes, offset)
  end

  defp next_rotation_index do
    counter =
      case :persistent_term.get({__MODULE__, :rotation_counter}, nil) do
        nil ->
          ref = :atomics.new(1, signed: false)
          :persistent_term.put({__MODULE__, :rotation_counter}, ref)
          ref

        ref ->
          ref
      end

    :atomics.add_get(counter, 1, 1)
  end

  def resolve_core_node(service_label, resolver) when is_function(resolver, 0) do
    case resolver.() do
      node when is_atom(node) and not is_nil(node) ->
        {:ok, node}

      other ->
        Logger.error(
          "Failed to resolve core node for #{service_label}: #{inspect(other)} (connected=#{inspect(Node.list())})"
        )

        {:error, :core_unavailable}
    end
  end

  def ensure_core_connected(node, connectivity_module) when is_atom(node) do
    case connectivity_module.ping(node) do
      :pong ->
        :ok

      :pang ->
        Logger.error("Failed to establish distributed Erlang connection to core node #{inspect(node)}")
        {:error, :core_unavailable}

      other ->
        Logger.error("Unexpected core connectivity probe result for #{inspect(node)}: #{inspect(other)}")
        {:error, :core_unavailable}
    end
  end

  def ensure_core_connected(node, _connectivity_module) do
    Logger.error("Failed to establish distributed Erlang connection to core node #{inspect(node)}")
    {:error, :core_unavailable}
  end

  def select_core_node(ingress_label) do
    case core_nodes() do
      [node | _] -> node
      [] -> raise ArgumentError, "no core-elx node available for #{ingress_label}"
    end
  end

  defp put_core_defaults(timeout) when is_integer(timeout) or timeout == :infinity do
    [timeout: timeout, unavailable_error: :core_unavailable]
  end

  defp put_core_defaults(opts) when is_list(opts) do
    Keyword.put_new(opts, :unavailable_error, :core_unavailable)
  end

  defp core_node?(node) when is_atom(node) do
    String.starts_with?(Atom.to_string(node), "#{core_node_basename()}@")
  end

  defp core_node?(_node), do: false

  defp core_node_basename do
    System.get_env("CLUSTER_CORE_NODE_BASENAME") ||
      Application.get_env(:serviceradar_agent_gateway, :cluster_core_node_basename, "serviceradar_core")
  end
end
