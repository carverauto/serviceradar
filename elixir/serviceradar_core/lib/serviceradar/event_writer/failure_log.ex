defmodule ServiceRadar.EventWriter.FailureLog do
  @moduledoc """
  The failures this node saw for each delivery that is still being retried, keyed by its source
  `{stream, stream_sequence}`: when it first failed and how often it has failed since.

  An edge record's dead-letter uses the first failure, so it can say when the record first failed
  rather than only when it last did. `ServiceRadar.EventWriter.Pipeline` uses the count to decide
  when to give up on a message. The broker's delivery count cannot decide that: it also counts
  deliveries that failed because a store was down, and deliveries the producer returned unread.

  It is a hint, not a ledger: a NAK carries no state, and redeliveries can move between
  replicas, so a node only knows the failures it handled. A message is therefore retried for
  longer than its limit when it moves between nodes, never for less. An entry leaves when its
  delivery succeeds or is given up on this node; a delivery that moved to another replica leaves
  its entry behind. The table is therefore bounded at 50,000 entries: recording a new delivery
  in a full table evicts the entry recorded earliest, found through a second table ordered by
  `{at_ms, key}`. Noting a recorded delivery again only raises its count. When the owner is not
  running (a test that drives the pipeline's ack callback directly), nothing is recorded and
  every failure is a first one.
  """

  use GenServer

  @table __MODULE__
  @order Module.concat(__MODULE__, Order)
  @max_entries 50_000

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Records a failure of `key` at `at_ms` and returns how many this node has recorded for it. The
  first one's time is kept.
  """
  @spec note(term(), integer()) :: pos_integer()
  def note(key, at_ms) do
    if !:ets.member(@table, key) do
      if :ets.info(@table, :size) >= @max_entries, do: evict_earliest()
      if :ets.insert_new(@table, {key, at_ms, 0}), do: :ets.insert(@order, {{at_ms, key}})
    end

    :ets.update_counter(@table, key, {3, 1})
  rescue
    ArgumentError -> 1
  end

  @doc "The first recorded failure of `key`, in milliseconds, or `nil`."
  @spec first(term()) :: integer() | nil
  def first(key) do
    case lookup(key) do
      {at_ms, _count} -> at_ms
      nil -> nil
    end
  end

  @doc "How many failures of `key` are recorded."
  @spec count(term()) :: non_neg_integer()
  def count(key) do
    case lookup(key) do
      {_at_ms, count} -> count
      nil -> 0
    end
  end

  @doc "Drops the record of `key`."
  @spec forget(term()) :: :ok
  def forget(key) do
    case :ets.take(@table, key) do
      [{^key, at_ms, _count}] -> :ets.delete(@order, {at_ms, key})
      [] -> true
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, at_ms, count}] -> {at_ms, count}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp evict_earliest do
    case :ets.first(@order) do
      {_at_ms, key} = earliest ->
        :ets.delete(@order, earliest)
        :ets.delete(@table, key)

      :"$end_of_table" ->
        true
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@order, [:named_table, :public, :ordered_set, write_concurrency: true])
    {:ok, nil}
  end
end
