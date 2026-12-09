defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.EgressRolloutGate do
  @moduledoc """
  Cluster-wide rollout gate for egress-only Horizon projection and online prune.

  Reuses the `:erpc.multicall/5` cluster capability check pattern used across
  `serviceradar_core` (`StatefulAlertEngine.PeerReadiness` and
  `Camera.StreamSecretScrubWorker`), extended to include `web-ng` replicas that
  serve MCP `topology_blast_radius`.

  Two gates are computed from all serving `:core` and `:web_ng` replicas in the
  connected ERTS cluster (non-serving nodes such as `serviceradar_agent_gateway`
  do not block either gate):

  1. `projection_narrowing_enabled?/1`: true only when every serving `core` and
     `web-ng` replica reports a version whose MCP `shared_fate_spofs` and
     `customer_cone` modes are served by Horizon (`mcp_horizon_egress?: true`).
  2. `prune_sweep_enabled?/1`: true only when `projection_narrowing_enabled?/1`
     is true AND every serving `core` replica runs the egress-only projector
     (`egress_only_projector?: true`).

  Any unreachable, timed-out, or unverified serving replica fails closed
  (`false`). Results (open, partial, or closed) are cached briefly (2s) keyed
  by sorted cluster node membership so membership changes invalidate
  immediately. The cache ETS table is owned by this supervised GenServer;
  transient callers never create it.
  """

  use GenServer

  alias ServiceRadar.ProcessRegistry

  @cache_table :serviceradar_egress_rollout_gate_cache
  @cache_ttl_ms 2_000
  @default_timeout_ms 1_500

  @type role :: :core | :web_ng | :other

  @type capabilities :: %{
          role: role(),
          mcp_horizon_egress?: boolean(),
          egress_only_projector?: boolean()
        }

  @type gate_status :: %{
          projection_narrowing_enabled?: boolean(),
          prune_sweep_enabled?: boolean(),
          blocking_nodes: [node()]
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    init_cache_table()
    {:ok, %{}}
  end

  @doc """
  Creates the shared ETS cache table if it does not already exist. Must only be
  called from a long-lived owner process.
  """
  @spec init_cache_table() :: :ok
  def init_cache_table do
    if :ets.whereis(@cache_table) == :undefined do
      :ets.new(@cache_table, [:set, :public, :named_table, read_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Reports this node's rollout capabilities for peer `:erpc` checks.
  """
  @spec node_capabilities() :: capabilities()
  def node_capabilities do
    role = local_role()

    %{
      role: role,
      mcp_horizon_egress?: local_mcp_horizon_egress?(role),
      egress_only_projector?: role == :core
    }
  end

  @doc """
  Evaluates both rollout gates across all serving `core` and `web-ng` replicas.

  Options:
  - `:nodes` - explicit list of cluster nodes to inspect (defaults to `[node() | Node.list(:visible)]`)
  - `:multicall` - `:erpc.multicall/5`-shaped function for tests
  - `:timeout_ms` - per-call RPC timeout (default `#{@default_timeout_ms}`)
  - `:cache?` - enable short ETS cache for gate status results (default `true` when `:nodes` and `:multicall` are not overridden)
  - `:cache_table` - explicit ETS table name or tid (defaults to `#{@cache_table}`)
  """
  @spec status(keyword()) :: gate_status()
  def status(opts \\ []) when is_list(opts) do
    custom? = Keyword.has_key?(opts, :nodes) or Keyword.has_key?(opts, :multicall)
    use_cache? = Keyword.get(opts, :cache?, not custom?)
    table = Keyword.get(opts, :cache_table, @cache_table)

    nodes =
      opts
      |> Keyword.get_lazy(:nodes, fn -> [node() | Node.list(:visible)] end)
      |> Enum.reject(&gateway_node?/1)
      |> Enum.uniq()
      |> Enum.sort()

    if use_cache? do
      case cached_status(table, nodes) do
        {:ok, status} -> status
        :miss -> evaluate_and_cache(table, nodes, opts)
      end
    else
      evaluate(nodes, opts)
    end
  end

  @doc """
  Returns `true` iff every serving `core` and `web-ng` replica runs a version
  whose MCP `shared_fate_spofs` and `customer_cone` modes are served by Horizon.
  """
  @spec projection_narrowing_enabled?(keyword()) :: boolean()
  def projection_narrowing_enabled?(opts \\ []) when is_list(opts) do
    case Keyword.fetch(opts, :projection_narrowing_enabled?) do
      {:ok, value} when is_boolean(value) -> value
      _ -> status(opts).projection_narrowing_enabled?
    end
  end

  @doc """
  Returns `true` iff `projection_narrowing_enabled?/1` is true AND every serving
  `core` replica runs the egress-only Horizon projector.
  """
  @spec prune_sweep_enabled?(keyword()) :: boolean()
  def prune_sweep_enabled?(opts \\ []) when is_list(opts) do
    case Keyword.fetch(opts, :prune_sweep_enabled?) do
      {:ok, value} when is_boolean(value) -> value
      _ -> status(opts).prune_sweep_enabled?
    end
  end

  @doc "Clears the short-lived ETS gate cache (primarily for tests)."
  @spec invalidate_cache(atom() | :ets.tid()) :: :ok
  def invalidate_cache(table \\ @cache_table) do
    if cache_table_available?(table) do
      :ets.delete_all_objects(table)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp evaluate_and_cache(table, nodes, opts) do
    result = evaluate(nodes, opts)
    put_cache(table, nodes, result)
    result
  end

  defp evaluate([], _opts) do
    %{
      projection_narrowing_enabled?: false,
      prune_sweep_enabled?: false,
      blocking_nodes: []
    }
  end

  defp evaluate(nodes, opts) do
    multicall = Keyword.get(opts, :multicall, &:erpc.multicall/5)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    results =
      try do
        multicall.(nodes, __MODULE__, :node_capabilities, [], timeout_ms)
      catch
        _, _ -> Enum.map(nodes, fn _ -> {:error, :erpc_failed} end)
      end

    {known, legacy_nodes, failed_nodes} =
      nodes
      |> Enum.zip(results)
      |> Enum.reduce({[], [], []}, fn
        {peer, {:ok, %{role: role} = caps}}, {ok_acc, legacy_acc, fail_acc}
        when role in [:core, :web_ng, :other] ->
          {[{peer, caps} | ok_acc], legacy_acc, fail_acc}

        {peer, {:error, {:exception, :undef, [{__MODULE__, :node_capabilities, _, _} | _]}}},
        {ok_acc, legacy_acc, fail_acc} ->
          {ok_acc, [peer | legacy_acc], fail_acc}

        {peer, _other}, {ok_acc, legacy_acc, fail_acc} ->
          {ok_acc, legacy_acc, [peer | fail_acc]}
      end)

    {legacy_known, legacy_failed} =
      probe_legacy_peers(Enum.reverse(legacy_nodes), multicall, timeout_ms)

    all_caps = known ++ legacy_known
    all_failed = Enum.reverse(failed_nodes, legacy_failed)

    serving = Enum.filter(all_caps, fn {_peer, caps} -> caps.role in [:core, :web_ng] end)
    cores = Enum.filter(serving, fn {_peer, caps} -> caps.role == :core end)

    mcp_blocking =
      for {peer, caps} <- serving, caps[:mcp_horizon_egress?] != true, do: peer

    core_projector_blocking =
      for {peer, caps} <- cores, caps[:egress_only_projector?] != true, do: peer

    narrowing_enabled? = all_failed == [] and mcp_blocking == []
    prune_enabled? = narrowing_enabled? and core_projector_blocking == []

    blocking =
      (all_failed ++ mcp_blocking ++ core_projector_blocking)
      |> Enum.uniq()
      |> Enum.sort()

    %{
      projection_narrowing_enabled?: narrowing_enabled?,
      prune_sweep_enabled?: prune_enabled?,
      blocking_nodes: blocking
    }
  end

  # Peers running a release that predates EgressRolloutGate return :undef.
  # Probe their started apps and exported Horizon-egress modules so:
  # - gateway nodes are classified :other (non-blocking)
  # - web-ng nodes running PR 2 (HorizonProxy.call_egress/3 exported) satisfy
  #   projection_narrowing_enabled? while older web-ng nodes block both gates
  # - core nodes running PR 2 (EgressScope loaded) satisfy MCP narrowing but
  #   still block prune_sweep_enabled? because they lack the egress-only projector
  defp probe_legacy_peers([], _multicall, _timeout_ms), do: {[], []}

  defp probe_legacy_peers(peers, multicall, timeout_ms) do
    apps_results =
      safe_multicall(multicall, peers, Application, :started_applications, [], timeout_ms)

    web_results =
      safe_multicall(
        multicall,
        peers,
        Code,
        :ensure_loaded?,
        [ServiceRadarWebNG.HorizonProxy],
        timeout_ms
      )

    web_export_results =
      safe_multicall(
        multicall,
        peers,
        :erlang,
        :function_exported,
        [ServiceRadarWebNG.HorizonProxy, :call_egress, 3],
        timeout_ms
      )

    scope_results =
      safe_multicall(
        multicall,
        peers,
        Code,
        :ensure_loaded?,
        [ServiceRadar.NetworkDiscovery.TopologyGraph.EgressScope],
        timeout_ms
      )

    [peers, apps_results, web_results, web_export_results, scope_results]
    |> Enum.zip()
    |> Enum.reduce({[], []}, fn
      {peer, {:ok, apps}, web_loaded, web_exported, scope_loaded}, {known, failed}
      when is_list(apps) ->
        app_names = Enum.map(apps, &elem(&1, 0))
        role = classify_role_from_apps(peer, app_names)

        case role do
          :other ->
            {[
               {peer, %{role: :other, mcp_horizon_egress?: true, egress_only_projector?: false}}
               | known
             ], failed}

          :web_ng ->
            mcp_ok? = web_loaded == {:ok, true} and web_exported == {:ok, true}

            {[
               {peer,
                %{role: :web_ng, mcp_horizon_egress?: mcp_ok?, egress_only_projector?: false}}
               | known
             ], failed}

          :core ->
            mcp_ok? = scope_loaded == {:ok, true}

            {[
               {peer, %{role: :core, mcp_horizon_egress?: mcp_ok?, egress_only_projector?: false}}
               | known
             ], failed}
        end

      {peer, _apps, _web_loaded, _web_exported, _scope_loaded}, {known, failed} ->
        {known, [peer | failed]}
    end)
  end

  defp safe_multicall(multicall, peers, mod, fun, args, timeout_ms) do
    multicall.(peers, mod, fun, args, timeout_ms)
  catch
    _, _ -> Enum.map(peers, fn _ -> {:error, :erpc_failed} end)
  end

  defp local_role do
    apps = Enum.map(Application.started_applications(), &elem(&1, 0))
    classify_role_from_apps(node(), apps)
  end

  defp classify_role_from_apps(peer, app_names) do
    cond do
      :serviceradar_web_ng in app_names or node_has_basename?(peer, "serviceradar_web_ng") ->
        :web_ng

      :serviceradar_agent_gateway in app_names or gateway_node?(peer) ->
        :other

      :serviceradar_core_elx in app_names or
        node_has_basename?(peer, ProcessRegistry.core_node_basename()) or
          :serviceradar_core in app_names ->
        :core

      true ->
        :other
    end
  end

  defp local_mcp_horizon_egress?(:web_ng) do
    Code.ensure_loaded?(ServiceRadarWebNG.HorizonProxy) and
      function_exported?(ServiceRadarWebNG.HorizonProxy, :call_egress, 3)
  end

  defp local_mcp_horizon_egress?(_role), do: true

  defp gateway_node?(peer) when is_atom(peer) do
    node_has_basename?(peer, ProcessRegistry.gateway_node_basename())
  end

  defp node_has_basename?(peer, basename) when is_atom(peer) and is_binary(basename) do
    peer
    |> Atom.to_string()
    |> String.starts_with?(basename <> "@")
  end

  defp cached_status(table, nodes) do
    with true <- cache_table_available?(table),
         [{:status, ^nodes, expires_at, status}] <- :ets.lookup(table, :status),
         true <- expires_at > System.monotonic_time(:millisecond) do
      {:ok, status}
    else
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp put_cache(table, nodes, status) do
    if cache_table_available?(table) do
      :ets.insert(
        table,
        {:status, nodes, System.monotonic_time(:millisecond) + @cache_ttl_ms, status}
      )
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp cache_table_available?(table) when is_reference(table), do: true
  defp cache_table_available?(table) when is_atom(table), do: :ets.whereis(table) != :undefined
  defp cache_table_available?(_), do: false
end
