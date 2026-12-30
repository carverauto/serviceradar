defmodule ServiceRadarWebNG.SRQLCatalogCache do
  @moduledoc """
  Shared ETS TTL cache for scoped SRQL catalog responses.

  Owned by `ServiceRadarWebNG.Application` so the named ETS table lives for the
  lifetime of the OTP application while `ServiceRadarWebNGWeb.SRQL.Catalog`
  reads and writes bounded per-scope entries without hitting CNPG or recomputing
  the catalog ETag on every request.
  """

  @table :serviceradar_srql_catalog_cache
  @max_entries 512

  @doc "Initializes the shared ETS cache table for scoped SRQL catalogs."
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

  @doc "Removes all cached scoped SRQL catalog entries on this node."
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

  @doc "Looks up a cached catalog entry if present and unexpired at `now_ms`."
  @spec get(term(), integer()) :: {:ok, map()} | :miss
  def get(key, now_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :miss

      _tid ->
        case :ets.lookup(@table, key) do
          [{^key, catalog, expires_at_ms}] when now_ms < expires_at_ms -> {:ok, catalog}
          _ -> :miss
        end
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Stores a cached catalog entry until `expires_at_ms`, clearing if bounded size is reached."
  @spec put(term(), map(), integer()) :: :ok
  def put(key, catalog, expires_at_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _tid ->
        if :ets.info(@table, :size) >= @max_entries do
          :ets.delete_all_objects(@table)
        end

        :ets.insert(@table, {key, catalog, expires_at_ms})
        :ok
    end
  rescue
    ArgumentError -> :ok
  end
end
