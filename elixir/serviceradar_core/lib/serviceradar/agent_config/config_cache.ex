defmodule ServiceRadar.AgentConfig.ConfigCache do
  @moduledoc """
  ETS-based cache for compiled agent configurations.

  Provides fast lookups for compiled configs with hash-based change detection.
  A lookup never leaves the node: it is one ETS read.

  ## Invalidation across nodes

  Every node keeps its own table, and an agent's config is compiled on whichever
  node serves it, so an invalidation has to reach all of them. `invalidate/1`
  and `invalidate_key/4` drop the entries here and broadcast the same
  invalidation on `ServiceRadar.PubSub`; the cache process on every other
  connected node drops its own entries when the broadcast arrives.

  A broadcast only reaches nodes connected at that moment, so a node also
  empties its table whenever another node connects: it cannot know what it
  missed while the two were apart. A node that starts later starts empty.

  What remains is bounded by the five-minute entry TTL: a compile already running on another node when the invalidation
  arrives can still cache what it read, and a node running a release from
  before this broadcast neither sends nor receives it, so during a rolling
  upgrade those nodes rely on the TTL as before.

  ## Cache Key Structure

  Keys are tuples: `{config_type, partition, agent_id, scope}`

  ## Cache Entry Structure

  Values are maps with:
  - `config`: The compiled configuration
  - `hash`: SHA256 hash of the config for change detection
  - `version`: Config version number
  - `cached_at`: When the config was cached
  - `source_ids`: IDs of resources that contributed to this config
  """

  use GenServer

  require Logger

  @table_name :agent_config_cache
  @default_ttl_ms to_timeout(minute: 5)

  @invalidation_topic "agent_config:cache_invalidation"

  # Client API

  @doc """
  Starts the cache GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Gets a cached config by key.

  Returns `{:ok, entry}` if found, `:miss` if not cached. Expiry is judged at
  monotonic millisecond `now_ms` (default: the current monotonic time).
  """
  @spec get(atom(), String.t(), String.t() | nil, term(), integer() | nil) ::
          {:ok, map()} | :miss
  def get(config_type, partition, agent_id \\ nil, scope \\ nil, now_ms \\ nil) do
    if :ets.whereis(@table_name) == :undefined do
      :miss
    else
      key = cache_key(config_type, partition, agent_id, scope)
      now = now_ms || System.monotonic_time(:millisecond)

      case :ets.lookup(@table_name, key) do
        [{^key, entry, expires_at}] when now < expires_at ->
          {:ok, entry}

        [{^key, _entry, _expires_at}] ->
          # Expired - delete and return miss
          :ets.delete(@table_name, key)
          :miss

        [] ->
          :miss
      end
    end
  end

  @doc """
  Gets a cached config only if the hash matches.

  Returns `:unchanged` if hash matches (no need to download),
  `{:ok, entry}` if hash differs or not cached,
  `:miss` if not cached.
  """
  @spec get_if_changed(atom(), String.t(), String.t() | nil, String.t(), term()) ::
          :unchanged | {:ok, map()} | :miss
  def get_if_changed(config_type, partition, agent_id, current_hash, scope \\ nil) do
    case get(config_type, partition, agent_id, scope) do
      {:ok, entry} ->
        if entry.hash == current_hash do
          :unchanged
        else
          {:ok, entry}
        end

      :miss ->
        :miss
    end
  end

  @doc """
  Puts a compiled config into the cache. The entry expires `ttl_ms` after
  monotonic millisecond `now_ms` (default: the current monotonic time).
  """
  @spec put(atom(), String.t(), String.t() | nil, map(), term(), integer(), integer() | nil) ::
          :ok
  def put(
        config_type,
        partition,
        agent_id,
        entry,
        scope \\ nil,
        ttl_ms \\ @default_ttl_ms,
        now_ms \\ nil
      ) do
    if :ets.whereis(@table_name) == :undefined do
      :ok
    else
      key = cache_key(config_type, partition, agent_id, scope)
      expires_at = (now_ms || System.monotonic_time(:millisecond)) + ttl_ms

      :ets.insert(@table_name, {key, entry, expires_at})
      :ok
    end
  end

  @doc """
  Invalidates all cached configs for a config type, on every connected node.
  """
  @spec invalidate(atom()) :: :ok
  def invalidate(config_type) do
    invalidate_local(config_type, :_, :all_online)
    broadcast({:config_cache_invalidate, config_type, node()})
  end

  @doc "Invalidates matching configs in a partition, including its agentless config."
  @spec invalidate(
          atom(),
          String.t(),
          ServiceRadar.AgentConfig.DependencyResolvers.agent_selection()
        ) ::
          :ok
  def invalidate(config_type, partition, agents) do
    invalidate_local(config_type, partition, agents)
    broadcast({:config_cache_invalidate, config_type, partition, agents, node()})
  end

  @doc "The PubSub topic invalidations are broadcast on."
  @spec invalidation_topic() :: String.t()
  def invalidation_topic, do: @invalidation_topic

  defp invalidate_local(config_type, partition, agents) do
    if :ets.whereis(@table_name) == :undefined do
      :ok
    else
      agent_keys = if agents == :all_online, do: [:_], else: [nil | agents]

      match_spec =
        for agent <- agent_keys do
          {{{config_type, partition, agent, :_}, :_, :_}, [], [true]}
        end

      :ets.select_delete(@table_name, match_spec)
      :ok
    end
  end

  @doc """
  Invalidates a specific cache entry, on every connected node.
  """
  @spec invalidate_key(atom(), String.t(), String.t() | nil, term()) :: :ok
  def invalidate_key(config_type, partition, agent_id, scope \\ nil) do
    key = cache_key(config_type, partition, agent_id, scope)
    invalidate_key_local(key)
    broadcast({:config_cache_invalidate_key, key, node()})
  end

  defp invalidate_key_local(key) do
    if :ets.whereis(@table_name) != :undefined do
      :ets.delete(@table_name, key)
    end

    :ok
  end

  # Other nodes drop their own entries on receipt. Where PubSub is not running
  # the invalidation stays local, as it was before the broadcast existed.
  defp broadcast(message) do
    if Process.whereis(ServiceRadar.PubSub) do
      Phoenix.PubSub.broadcast(ServiceRadar.PubSub, @invalidation_topic, message)
    end

    :ok
  end

  @doc """
  Clears all cached configs.
  """
  @spec clear_all() :: :ok
  def clear_all do
    if :ets.whereis(@table_name) == :undefined do
      :ok
    else
      :ets.delete_all_objects(@table_name)
      :ok
    end
  end

  @doc """
  Returns cache statistics.
  """
  @spec stats() :: map()
  def stats do
    if :ets.whereis(@table_name) == :undefined do
      %{size: 0, memory_bytes: 0}
    else
      %{
        size: :ets.info(@table_name, :size),
        memory_bytes: :ets.info(@table_name, :memory) * :erlang.system_info(:wordsize)
      }
    end
  end

  # GenServer callbacks

  @impl true
  def init(_opts) do
    table =
      :ets.new(@table_name, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

    if Process.whereis(ServiceRadar.PubSub) do
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, @invalidation_topic)
    end

    # A node that connects may have invalidated entries while it was out of
    # reach of the broadcast.
    :net_kernel.monitor_nodes(true)

    # Schedule periodic cleanup of expired entries
    schedule_cleanup()

    {:ok, %{table: table}}
  end

  @impl true
  def handle_info(:cleanup, state) do
    cleanup_expired()
    schedule_cleanup()
    {:noreply, state}
  end

  # This node already dropped its entries when it sent the broadcast.
  def handle_info({:config_cache_invalidate, config_type, origin}, state) do
    handle_info({:config_cache_invalidate, config_type, :_, :all_online, origin}, state)
  end

  def handle_info({:config_cache_invalidate, _config_type, _partition, _agents, origin}, state)
      when origin == node(),
      do: {:noreply, state}

  def handle_info({:config_cache_invalidate, config_type, partition, agents, _origin}, state) do
    invalidate_local(config_type, partition, agents)
    {:noreply, state}
  end

  def handle_info({:config_cache_invalidate_key, _key, origin}, state) when origin == node(),
    do: {:noreply, state}

  def handle_info({:config_cache_invalidate_key, key, _origin}, state) do
    invalidate_key_local(key)
    {:noreply, state}
  end

  def handle_info({:nodeup, _node}, state) do
    clear_all()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Private helpers

  defp cache_key(config_type, partition, agent_id, scope) do
    {config_type, partition, agent_id, scope}
  end

  defp schedule_cleanup do
    # Run cleanup every minute
    Process.send_after(self(), :cleanup, to_timeout(minute: 1))
  end

  defp cleanup_expired do
    now = System.monotonic_time(:millisecond)

    # Delete all entries where expires_at < now
    match_spec = [
      {{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}
    ]

    deleted = :ets.select_delete(@table_name, match_spec)

    if deleted > 0 do
      Logger.debug("ConfigCache: cleaned up #{deleted} expired entries")
    end
  end
end
