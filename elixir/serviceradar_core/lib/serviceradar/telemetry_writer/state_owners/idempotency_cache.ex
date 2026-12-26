defmodule ServiceRadar.TelemetryWriter.StateOwners.IdempotencyCache do
  @moduledoc """
  Bounded node-local ETS idempotency cache for `StateOwners.Router`.

  Complements each owner's database-level `ON CONFLICT` / advisory-lock
  idempotency by short-circuiting immediate JetStream redeliveries of already
  applied `{family, idempotency_key}` pairs without unbounded memory growth.
  """

  use GenServer

  @table :serviceradar_telemetry_writer_idempotency
  @default_ttl_ms to_timeout(minute: 10)
  @default_max_entries 50_000
  @default_prune_interval_ms to_timeout(minute: 1)

  @doc "ETS table name used by default router callbacks."
  @spec table() :: atom()
  def table, do: @table

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Returns `true` when `{family, idempotency_key}` is cached and unexpired."
  @spec seen?(atom(), String.t(), keyword()) :: boolean()
  def seen?(family, idempotency_key, opts \\ [])
      when is_atom(family) and is_binary(idempotency_key) do
    table = Keyword.get(opts, :table, @table)
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)

    case :ets.lookup(table, {family, idempotency_key}) do
      [{_key, expires_at_ms}] when expires_at_ms > now_ms ->
        true

      [{key, _expired_at_ms}] ->
        :ets.delete(table, key)
        false

      [] ->
        false
    end
  rescue
    ArgumentError -> false
  end

  @doc "Records `{family, idempotency_key}` in the bounded cache with a TTL."
  @spec record(atom(), String.t(), keyword()) :: :ok
  def record(family, idempotency_key, opts \\ [])
      when is_atom(family) and is_binary(idempotency_key) do
    table = Keyword.get(opts, :table, @table)
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    max_entries = Keyword.get(opts, :max_entries, @default_max_entries)
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)

    maybe_trim(table, max_entries, now_ms)
    :ets.insert(table, {{family, idempotency_key}, now_ms + ttl_ms})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Deletes expired entries from `table` and returns the count removed."
  @spec prune(atom(), integer()) :: non_neg_integer()
  def prune(table \\ @table, now_ms \\ System.monotonic_time(:millisecond)) do
    :ets.select_delete(table, [{{:_, :"$1"}, [{:"=<", :"$1", now_ms}], [true]}])
  rescue
    ArgumentError -> 0
  end

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    prune_interval_ms = Keyword.get(opts, :prune_interval_ms, @default_prune_interval_ms)

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [
        :set,
        :public,
        :named_table,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    if prune_interval_ms > 0, do: Process.send_after(self(), :prune, prune_interval_ms)
    {:ok, %{table: table, prune_interval_ms: prune_interval_ms}}
  end

  @impl true
  def handle_info(:prune, %{table: table, prune_interval_ms: interval} = state) do
    prune(table)
    if interval > 0, do: Process.send_after(self(), :prune, interval)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp maybe_trim(table, max_entries, now_ms) do
    case :ets.info(table, :size) do
      size when is_integer(size) and size >= max_entries ->
        prune(table, now_ms)
        evict_if_still_full(table, max_entries)

      _ ->
        :ok
    end
  end

  defp evict_if_still_full(table, max_entries) do
    case :ets.info(table, :size) do
      size when is_integer(size) and size >= max_entries ->
        case :ets.first(table) do
          :"$end_of_table" -> :ok
          key -> :ets.delete(table, key)
        end

      _ ->
        :ok
    end
  end
end
