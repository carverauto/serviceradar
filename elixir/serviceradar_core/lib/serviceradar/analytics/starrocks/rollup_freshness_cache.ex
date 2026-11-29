defmodule ServiceRadar.Analytics.StarRocks.RollupFreshnessCache do
  @moduledoc """
  Short-lived store for the high-water marks the rollup gate compares.

  `RollupFreshness` answers one question -- how far has an hourly view fallen
  behind the table it aggregates -- from two `MAX(...)` probes. Those probes
  are aggregates over the warehouse's largest partitioned tables, and a single
  dashboard render issues several rollup-eligible queries, so without a cache
  every chart pays its own pair of round trips.

  This cache is a performance decision, not part of the freshness contract.
  Marks are held for `rollup_cache_ttl_seconds` (default 60, `0` disables reuse
  entirely), so a view that goes stale keeps being served
  for up to that long, and one that catches up keeps paying the raw scan for
  up to that long. That window is the accepted price of not probing per query;
  it is small against the hour the marks are compared on. Only successful marks
  are stored, so a failed probe is retried rather than pinning the gate closed.

  It also keeps each view's last verdict for longer than the ttl, so a probe
  that fails while the warehouse restarts reuses it instead of sending the
  query to the raw table (`RollupFreshness`).

  This process owns the table. When it is not running -- StarRocks disabled,
  or a database-free test -- every lookup misses and every probe runs, so the
  gate's verdict never depends on the cache existing.
  """

  use GenServer

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.Env

  @table __MODULE__

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec child_spec(term()) :: Supervisor.child_spec() | nil
  def child_spec(opts) do
    if Env.config()[:enabled] do
      %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
    end
  end

  @spec fetch(term()) :: {:ok, term()} | :miss
  def fetch(key) do
    with tid when tid != :undefined <- :ets.whereis(@table),
         [{^key, value, expires_at, _observed_at}] <- :ets.lookup(tid, key),
         true <- expires_at > now_ms() do
      {:ok, value}
    else
      _ -> :miss
    end
  end

  @doc """
  Stores `value` under `key` for the configured ttl, or for `lifetime_ms` when
  given, unless the entry already held was observed after `observed_at` (a
  `System.monotonic_time/0` taken when the caller began observing): a probe
  that answered late never replaces what a later probe saw. A ttl of 0
  disables every entry, whatever its lifetime.
  """
  @spec put(term(), value, integer(), pos_integer() | nil) :: value when value: term()
  def put(key, value, observed_at, lifetime_ms \\ nil) do
    case {ttl_ms(), :ets.whereis(@table)} do
      {0, _tid} ->
        :ok

      {_ttl, :undefined} ->
        :ok

      {ttl, tid} ->
        entry = {key, value, now_ms() + (lifetime_ms || ttl), observed_at}

        if !:ets.insert_new(tid, entry) do
          :ets.select_replace(tid, [
            {{key, :_, :_, :"$1"}, [{:"=<", :"$1", observed_at}], [{:const, entry}]}
          ])
        end
    end

    value
  end

  @spec ttl_seconds() :: non_neg_integer()
  def ttl_seconds do
    :serviceradar_core
    |> Application.get_env(StarRocks, [])
    |> Keyword.get(:rollup_cache_ttl_seconds, Env.default_rollup_cache_ttl_seconds())
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    {:ok, %{}}
  end

  defp ttl_ms, do: ttl_seconds() * 1_000

  defp now_ms, do: System.monotonic_time(:millisecond)
end
