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
      [{_key, expires_at_ms, _order}] ->
        expires_at_ms > now_ms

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

    call(table, {:record, {family, idempotency_key}, now_ms + ttl_ms, max_entries}, :ok)
  end

  @doc "Deletes expired entries from `table` and returns the count removed."
  @spec prune(atom(), integer()) :: non_neg_integer()
  def prune(table \\ @table, now_ms \\ System.monotonic_time(:millisecond)) do
    call(table, {:prune, now_ms}, 0)
  end

  defp call(table, request, fallback) do
    case :ets.info(table, :owner) do
      :undefined -> fallback
      owner -> GenServer.call(owner, request)
    end
  catch
    :exit, _ -> fallback
  end

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    interval = Keyword.get(opts, :prune_interval_ms, @default_prune_interval_ms)
    :ets.new(table, [:set, :protected, :named_table, read_concurrency: true])
    order = :ets.new(:eviction_order, [:private, :ordered_set])
    if interval > 0, do: Process.send_after(self(), :prune, interval)
    {:ok, %{table: table, order: order, interval: interval}}
  end

  @impl true
  def handle_call({:record, key, expiry, capacity}, _, %{table: table, order: order} = state) do
    case :ets.lookup(table, key) do
      [{_, _, old}] -> :ets.delete(order, old)
      [] -> :ok
    end

    id = System.unique_integer([:monotonic])
    :ets.insert(order, {id, key})
    :ets.insert(table, {key, expiry, id})

    if :ets.info(table, :size) > capacity do
      [{_, oldest}] = :ets.take(order, :ets.first(order))
      :ets.delete(table, oldest)
    end

    {:reply, :ok, state}
  end

  def handle_call({:prune, now}, _, state), do: {:reply, expire(state, now), state}

  @impl true
  def handle_info(:prune, %{interval: interval} = state) do
    expire(state, System.monotonic_time(:millisecond))
    if interval > 0, do: Process.send_after(self(), :prune, interval)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp expire(%{table: table, order: order}, now) do
    expired = :ets.select(table, [{{:_, :"$1", :"$2"}, [{:"=<", :"$1", now}], [:"$2"]}])

    for id <- expired, reduce: 0 do
      count ->
        [{_, key}] = :ets.take(order, id)
        :ets.delete(table, key)
        count + 1
    end
  end
end
