defmodule ServiceRadar.EventWriter.Health do
  @moduledoc """
  Health check module for the EventWriter coordinator subsystem.

  The legacy Broadway pipelines have been retired in favor of the Rust
  `serviceradar-telemetry-writer`. This module reports the coordinator-owned
  `ConsumerReconciler` state for callers such as `ServiceRadar.ClusterHealth`.
  """

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerReconciler
  alias ServiceRadar.FlowAttribution

  @doc """
  Returns the full health status of the EventWriter coordinator subsystem.
  """
  @spec status() :: map()
  def status do
    config = Config.load()
    running = reconciler_running?()
    reconciler = if running, do: ConsumerReconciler.status()
    result = health_result(config.enabled, running, reconciler)

    %{
      enabled: config.enabled,
      running: running,
      healthy: result == :ok,
      reason: result,
      pipelines: %{},
      reconciler: reconciler,
      config: config_summary(config),
      flow_attribution: FlowAttribution.health(),
      timestamp: DateTime.utc_now()
    }
  end

  @doc """
  Performs a quick health check.

  Returns:
  - `:ok` if EventWriter is healthy (or disabled)
  - `{:error, reason}` if there's a problem
  """
  @spec check() :: :ok | {:error, term()}
  def check do
    status().reason
  end

  @doc """
  Returns true if the EventWriter coordinator is healthy (or disabled).
  """
  @spec healthy?() :: boolean()
  def healthy? do
    check() == :ok
  end

  @doc """
  `status/0` of every core node that hosts `ConsumerReconciler`, keyed by node,
  with `healthy` true only when every one of them is healthy.
  """
  @spec cluster_status(timeout()) :: %{healthy: boolean(), nodes: %{node() => map()}}
  def cluster_status(timeout \\ 5_000) do
    nodes = [node() | Node.list()]
    cluster_status_from(nodes, :erpc.multicall(nodes, __MODULE__, :node_status, [], timeout))
  end

  @doc false
  @spec cluster_status_from([node()], [term()]) :: %{
          healthy: boolean(),
          nodes: %{node() => map()}
        }
  def cluster_status_from(nodes, results) when is_list(nodes) and is_list(results) do
    statuses =
      results
      |> Enum.zip(nodes)
      |> Enum.flat_map(&node_call/1)
      |> Map.new()

    %{healthy: Enum.all?(statuses, fn {_node, status} -> status.healthy end), nodes: statuses}
  end

  @doc false
  # Called over RPC by cluster_status/1. nil on a node that does not host the reconciler.
  def node_status do
    if reconciler_running?() do
      Map.take(status(), [:enabled, :running, :healthy, :reason, :pipelines, :reconciler])
    end
  end

  defp unreachable(reason) do
    %{enabled: true, running: false, healthy: false, reason: {:error, {:unreachable, reason}}}
  end

  defp node_call({{:ok, nil}, _node}), do: []
  defp node_call({{:ok, status}, node}) when is_map(status), do: [{node, status}]

  defp node_call(
         {{:error, {:exception, :undef, [{__MODULE__, :node_status, arity, _} | _]}}, _node}
       )
       when arity == 0 or arity == [] do
    []
  end

  defp node_call({{:error, reason}, node}), do: [{node, unreachable(reason)}]
  defp node_call({result, node}), do: [{node, unreachable(result)}]

  defp reconciler_running? do
    case Process.whereis(ConsumerReconciler) do
      nil -> false
      pid -> Process.alive?(pid)
    end
  end

  defp health_result(false, _running, _reconciler), do: :ok
  defp health_result(true, false, _reconciler), do: {:error, :consumer_reconciler_not_running}
  defp health_result(true, true, %{ready: true}), do: :ok

  defp health_result(true, true, %{failed_streams: failed}),
    do: {:error, {:consumer_reconciler_not_ready, failed}}

  defp health_result(true, true, _reconciler), do: :ok

  defp config_summary(config) do
    %{
      nats_host: config.nats.host,
      nats_port: config.nats.port,
      batch_size: config.batch_size,
      batch_timeout: config.batch_timeout,
      consumer_name: config.consumer_name,
      streams: Enum.map(config.streams, & &1.name)
    }
  end
end
