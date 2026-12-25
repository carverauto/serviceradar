defmodule ServiceRadarWebNG.Dashboards.MapTileOriginCache do
  @moduledoc """
  Caches validated `https://host[:port]` origins for the configured map tile
  source so browser responses can include them in the CSP `img-src` directive
  without querying the database on every request.
  """

  use GenServer

  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNG.Dashboards.MapTileSource

  @table __MODULE__
  @key :origins
  @ttl_ms 60_000
  @error_ttl_ms 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns cached tile origins, refreshing in the caller process when expired.
  Returns `[]` when the cache table is not started (for example in DB-free tests).
  """
  @spec origins() :: [String.t()]
  def origins do
    case :ets.whereis(@table) do
      :undefined ->
        []

      _table ->
        now = System.monotonic_time(:millisecond)

        case :ets.lookup(@table, @key) do
          [{@key, cached, expires_at}] when now < expires_at -> cached
          _ -> refresh(now)
        end
    end
  end

  @doc "Updates the cached origins immediately after settings are saved."
  @spec put(MapboxSettings.t() | nil) :: :ok
  def put(settings) do
    if :ets.whereis(@table) != :undefined do
      origins = MapTileSource.origins(settings)
      :ets.insert(@table, {@key, origins, System.monotonic_time(:millisecond) + @ttl_ms})
    end

    :ok
  end

  @doc "Drops the cached entry so the next request re-reads the database."
  @spec invalidate() :: :ok
  def invalidate do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, @key)
    end

    :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end

  defp refresh(now) do
    case MapTileSource.read() do
      %MapboxSettings{} = settings ->
        origins = MapTileSource.origins(settings)
        :ets.insert(@table, {@key, origins, now + @ttl_ms})
        origins

      nil ->
        :ets.insert(@table, {@key, [], now + @error_ttl_ms})
        []
    end
  end
end
