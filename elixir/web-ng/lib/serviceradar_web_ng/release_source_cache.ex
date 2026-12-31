defmodule ServiceRadarWebNG.ReleaseSourceCache do
  @moduledoc """
  Shared ETS TTL cache for recent repository release listings.

  Owned by `ServiceRadarWebNG.Application` so the named ETS table lives for the
  lifetime of the OTP application while
  `ServiceRadarWebNG.Edge.ReleaseSourceImporter` reads and writes bounded entries
  without making redundant GitHub API requests on every page load or refresh.
  """

  @table :serviceradar_agent_recent_releases_cache
  @max_entries 32

  @doc "Initializes the shared ETS cache table for recent repository releases."
  @spec init() :: :ok
  def init do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        :ok

      _tid ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Clears all cached recent repository release listings on this node."
  @spec clear() :: :ok
  def clear do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _tid -> :ets.delete_all_objects(@table)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Looks up a cached release listing if present and unexpired at `now_ms`."
  @spec get(term(), integer()) :: {:ok, [map()]} | :miss
  def get(key, now_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :miss

      _tid ->
        case :ets.lookup(@table, key) do
          [{^key, releases, expires_at_ms}] when now_ms < expires_at_ms ->
            {:ok, releases}

          [{^key, _releases, _expired}] ->
            :ets.delete(@table, key)
            :miss

          _ ->
            :miss
        end
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Stores a cached release listing until `expires_at_ms`, clearing if bounded size is reached."
  @spec put(term(), [map()], integer()) :: :ok
  def put(key, releases, expires_at_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _tid ->
        if :ets.info(@table, :size) >= @max_entries do
          :ets.delete_all_objects(@table)
        end

        :ets.insert(@table, {key, releases, expires_at_ms})
        :ok
    end
  rescue
    ArgumentError -> :ok
  end
end
