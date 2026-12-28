defmodule ServiceRadar.EventWriter.LeafSources do
  @moduledoc """
  Reconciles hub telemetry stream `sources` against the active enrolled edge
  sites and reports per-source replication health.

  Each hub stream in `leaf_sourced_streams/0` sources the stream of the same
  name from every edge site's JetStream domain (`edge_<site>`). Only those
  leaf-managed sources are added or removed: any other source an operator or
  another component configured on the stream is preserved as-is.

  The reconcile is skipped entirely when the edge-site inventory cannot be
  read, so a database outage can never be mistaken for "no edge sites" and
  wipe every leaf source.

  Health is transition-based: `ServiceRadar.EventWriter.StreamHealth` receives
  every observation (for telemetry) together with the previous status of the
  same source, and records a health event only when a source enters or leaves
  the stalled/error states.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.Edge.NatsLeafServer
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.TelemetryWriter.TrapLeafStream

  require Ash.Query
  require Logger

  @leaf_sourced_streams ["events", "flows", "metrics", "SNMP_TRAPS", "ARANCINI_CAUSAL"]
  @leaf_api ~r/\A\$JS\.(edge_[0-9a-f]{32})\.API\z/

  @type lag_state :: %{optional({String.t(), String.t(), String.t() | nil}) => map()}

  @doc "Hub streams whose sources are managed per enrolled edge site."
  @spec leaf_sourced_streams() :: [String.t()]
  def leaf_sourced_streams, do: @leaf_sourced_streams

  @doc """
  Reconciles every leaf-sourced hub stream.

  `request` is a JetStream API request function, `loader` returns
  `{:ok, edge_sites}` or `{:error, reason}`. Returns the updated lag state, or
  the given one untouched when the loader fails.
  """
  @spec reconcile((String.t(), binary() -> term()), (-> term()), module() | nil, lag_state()) ::
          lag_state()
  def reconcile(request, loader, health_mod, lag_state)
      when is_function(request, 2) and is_function(loader, 0) do
    case loader.() do
      {:ok, edge_sites} when is_list(edge_sites) ->
        Enum.reduce(@leaf_sourced_streams, lag_state || %{}, fn stream_name, acc ->
          reconcile_stream(request, stream_name, edge_sites, health_mod, acc)
        end)

      other ->
        Logger.warning(
          "Skipping JetStream leaf-source reconcile: active edge sites unavailable",
          reason: inspect(other)
        )

        lag_state
    end
  end

  @doc "Desired leaf-managed sources of `stream_name` for `edge_sites`."
  @spec build_leaf_sources(String.t(), [map()]) :: [map()]
  def build_leaf_sources(stream_name, edge_sites)
      when is_binary(stream_name) and is_list(edge_sites) do
    edge_sites
    |> Enum.map(&edge_site_id/1)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.map(fn site_id ->
      domain = ManagedComponentNatsPermissions.jetstream_domain(site_id)
      %{"name" => stream_name, "external" => %{"api" => JetstreamConsumer.js_api(domain)}}
    end)
    |> JetstreamConsumer.normalize_stream_sources()
  end

  @doc """
  Replaces the leaf-managed entries of `current_sources` with `leaf_sources`,
  keeping every source that does not point at an edge JetStream domain.
  """
  @spec merge_sources([map()] | nil, [map()]) :: [map()]
  def merge_sources(current_sources, leaf_sources) when is_list(leaf_sources) do
    preserved =
      current_sources
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.reject(&leaf_managed?/1)

    JetstreamConsumer.normalize_stream_sources(preserved ++ leaf_sources) || []
  end

  @doc "Whether a stream source entry is one this module manages."
  @spec leaf_managed?(map()) :: boolean()
  def leaf_managed?(source) when is_map(source) do
    not is_nil(source_domain(source))
  end

  def leaf_managed?(_source), do: false

  @doc """
  Edge JetStream domain a source replicates from (`edge_<site>`), or nil for a
  source without an external edge API.
  """
  @spec source_domain(map()) :: String.t() | nil
  def source_domain(source) when is_map(source) do
    case Regex.run(@leaf_api, source_api(source) || "") do
      [_, domain] -> domain
      _ -> nil
    end
  end

  def source_domain(_source), do: nil

  @enrolled_statuses [:provisioned, :connected, :disconnected]

  @doc """
  Enrolled `NatsLeafServer` statuses kept in the hub JetStream source set.

  Disconnected enrolled leaves stay reconciled so a hub outage or transient WAN
  drop never removes an active leaf's source or prunes its lag history; only
  unprovisioned (`:pending`) or removed/revoked sites are excluded.
  """
  @spec enrolled_statuses() :: [atom()]
  def enrolled_statuses, do: @enrolled_statuses

  @doc """
  Reads the enrolled edge sites (including temporarily disconnected leaves), or
  `{:error, :repo_unavailable}` when `repo` is not running.
  """
  @spec load_active_edge_sites(atom()) :: {:ok, [map()]} | {:error, term()}
  def load_active_edge_sites(repo \\ ServiceRadar.Repo) do
    if Process.whereis(repo) do
      actor = SystemActor.system(:consumer_reconciler)

      try do
        NatsLeafServer
        |> Ash.Query.filter(status in ^@enrolled_statuses)
        |> Ash.read(actor: actor)
        |> case do
          {:ok, servers} ->
            sites = Enum.map(servers, &%{edge_site_id: &1.edge_site_id, status: &1.status})
            {:ok, TrapLeafStream.tag_sites(sites, actor)}

          {:error, reason} ->
            {:error, reason}
        end
      rescue
        error -> {:error, error}
      end
    else
      {:error, :repo_unavailable}
    end
  end

  defp reconcile_stream(request, stream_name, edge_sites, health_mod, lag_state) do
    case JetstreamConsumer.stream_info_with_sources(request, stream_name, nil) do
      :absent ->
        prune_stream(lag_state, stream_name, [])

      {:ok, config, stored, statuses} ->
        if stream_name == "SNMP_TRAPS", do: TrapLeafStream.ensure_queues(request, edge_sites)
        leaf_sources = build_leaf_sources(stream_name, edge_sites)
        desired = merge_sources(Map.get(config, "sources"), leaf_sources)
        payload = Map.put(config, "sources", desired)

        case JetstreamConsumer.update_stream_if_changed(
               request,
               stream_name,
               config,
               payload,
               stored,
               nil
             ) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning("Failed to reconcile JetStream leaf sources",
              stream: stream_name,
              reason: inspect(reason)
            )
        end

        report_statuses(health_mod, stream_name, statuses, lag_state)

      {:error, reason} ->
        Logger.warning("Leaf-source stream info check failed; retrying next tick",
          stream: stream_name,
          reason: inspect(reason)
        )

        lag_state
    end
  end

  defp report_statuses(health_mod, stream_name, statuses, lag_state) do
    now = System.monotonic_time(:nanosecond)
    leaf_statuses = Enum.filter(statuses, &leaf_managed?/1)

    next =
      Enum.reduce(leaf_statuses, lag_state, fn source, acc ->
        key = status_key(stream_name, source)
        prev = Map.get(acc, key)
        status = classify(source, prev, now)
        notify(health_mod, stream_name, source, status, prev && prev.status)

        Map.put(acc, key, %{
          lag: source_lag(source),
          active: source.active,
          status: status,
          at: now
        })
      end)

    prune_stream(next, stream_name, Enum.map(leaf_statuses, &status_key(stream_name, &1)))
  end

  defp prune_stream(lag_state, stream_name, live_keys) do
    live = MapSet.new(live_keys)

    lag_state
    |> Enum.reject(fn {{stream, _name, _api} = key, _value} ->
      stream == stream_name and not MapSet.member?(live, key)
    end)
    |> Map.new()
  end

  defp notify(health_mod, stream_name, source, status, previous) do
    if is_atom(health_mod) and not is_nil(health_mod) and Code.ensure_loaded?(health_mod) and
         function_exported?(health_mod, :leaf_source_lag, 4) do
      health_mod.leaf_source_lag(stream_name, source, status, previous)
    end

    :ok
  end

  defp classify(source, prev, now) do
    lag = source_lag(source)

    cond do
      not is_nil(Map.get(source, :error)) -> :error
      lag <= 0 -> :healthy
      is_nil(prev) or prev.lag <= 0 or lag < prev.lag -> :lagging
      recently_active?(source.active, prev, now) -> :lagging
      true -> :stalled
    end
  end

  defp recently_active?(active, prev, now) do
    case prev do
      %{at: at} when is_integer(active) and active >= 0 -> active <= now - at
      _ -> false
    end
  end

  defp source_lag(source) do
    case Map.get(source, :lag) do
      lag when is_integer(lag) -> lag
      _ -> 0
    end
  end

  defp status_key(stream_name, source),
    do: {stream_name, Map.get(source, :name), source_api(source)}

  defp source_api(source) do
    external = Map.get(source, :external) || Map.get(source, "external")

    case external do
      %{} -> Map.get(external, "api") || Map.get(external, :api)
      _ -> nil
    end
  end

  defp edge_site_id(%{edge_site_id: id}) when is_binary(id), do: id
  defp edge_site_id(%{id: id}) when is_binary(id), do: id
  defp edge_site_id(_), do: nil
end
