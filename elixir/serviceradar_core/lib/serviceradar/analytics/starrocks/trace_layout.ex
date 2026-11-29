defmodule ServiceRadar.Analytics.StarRocks.TraceLayout do
  @moduledoc """
  Which layout a warehouse's trace tables are on. Every warehouse trace
  reader and writer that depends on it asks this module (OpenSpec
  `partition-starrocks-trace-tables`).

    * `:legacy` is 0022's layout: `otel_trace_summaries` keyed by `trace_id`
      alone and not partitioned, its expired rows deleted by
      `RefreshTraceSummariesWorker`; `otel_traces` sorted by
      `(trace_id, timestamp)`.
    * `:partitioned` keys `otel_trace_summaries` by `(trace_id, day)` and
      partitions it on that fixed `day`; `otel_traces` is sorted by
      `(timestamp, trace_id)`. `priv/starrocks/0022` creates it on a new
      warehouse; a warehouse that applied 0022 before it shipped this layout
      stays on `:legacy`.

  The layout is read from the tables themselves
  (`information_schema.tables_config`), not from a marker that could disagree
  with them: a warehouse is `:partitioned` exactly when `otel_trace_summaries`
  has the primary key `(trace_id, day)` and `otel_traces` is sorted by
  `(timestamp, trace_id)`, and `:legacy` otherwise. A later step that moves
  a warehouse with data onto the partitioned layout swaps both tables in, so
  the layout flips only when the second swap completes. Between the two swaps
  it is `:legacy`, and the legacy summary writer fails on the partitioned
  summary table (below) rather than write to it.

  ## Cache

  `current/1` without `:query` caches the layout per node for one minute.
  A swap made by another node is seen within that minute. Until then the
  node keeps the old layout, and each writer fails rather than writing the
  wrong shape: the legacy summary `INSERT` names neither `day` nor
  `created_at`, which the partitioned table requires (`NOT NULL`, no
  default), and the partitioned builder reads `day`, which the legacy table
  does not have. A failed run holds the worker's watermark, so the next run
  writes those spans. A reader still on `:legacy` sends SQL that is valid
  on both layouts and can list a trace more than once until the minute
  passes. The node that runs the swap forgets its cached value at once
  (`forget/0`); a read already under way when it forgets does not publish
  its result. An error is never cached.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Query

  @type layout :: :legacy | :partitioned

  @spans "otel_traces"
  @summaries "otel_trace_summaries"
  @spans_sort_key ["timestamp", "trace_id"]
  @summaries_primary_key ["trace_id", "day"]

  @cache_key {__MODULE__, :cache}
  @max_age_ms 60_000
  @detect_timeout_ms 10_000

  @doc """
  The warehouse's trace layout.

  With `:query` (an arity-1 SQL function) it is read now through that
  function, from `:database` (default `Env.database/0`); this is how the
  retention applier and the legacy summary expiry ask.
  Without it the per-node cached value is returned, read again once it is a
  minute old.
  """
  @spec current(keyword()) :: {:ok, layout()} | {:error, term()}
  def current(opts \\ []) do
    case Keyword.get(opts, :query) do
      query when is_function(query, 1) ->
        detect(query, Keyword.get_lazy(opts, :database, &Env.database/0))

      nil ->
        cached()
    end
  end

  @doc "Drops this node's cached layout, so the next `current/0` reads it again."
  @spec forget() :: :ok
  def forget do
    ref = cache()
    word = :atomics.get(ref, 1)

    case :atomics.compare_exchange(ref, 1, word, (generation(word) + 1) * 4) do
      :ok -> :ok
      _changed -> forget()
    end
  end

  defp detect(query, database) do
    sql =
      "SELECT TABLE_NAME, SORT_KEY, PRIMARY_KEY FROM information_schema.tables_config " <>
        "WHERE TABLE_SCHEMA = '#{database}' AND TABLE_NAME IN ('#{@spans}', '#{@summaries}')"

    with {:ok, result} <- query.(sql) do
      keys =
        result
        |> Map.get(:rows)
        |> List.wrap()
        |> Map.new(fn [table, sort_key, primary_key | _] ->
          {to_string(table), {key_columns(sort_key), key_columns(primary_key)}}
        end)

      case keys do
        %{@spans => {@spans_sort_key, _}, @summaries => {_, @summaries_primary_key}} ->
          {:ok, :partitioned}

        %{@spans => _spans, @summaries => _summaries} ->
          {:ok, :legacy}

        _missing ->
          {:error, :no_trace_tables}
      end
    end
  end

  # Slot 1 holds a generation and the layout as generation * 4 + code (code
  # 0 unknown, 1 legacy, 2 partitioned), slot 2 the monotonic millisecond the
  # layout was read. `forget/0` moves to the next generation with code 0. A
  # read publishes only if slot 1 still holds the word it started from, so a
  # read that began before a `forget/0` cannot bring the old layout back.
  defp cached do
    ref = cache()
    now = System.monotonic_time(:millisecond)
    word = :atomics.get(ref, 1)

    if rem(word, 4) != 0 and now - :atomics.get(ref, 2) < @max_age_ms,
      do: {:ok, decode(rem(word, 4))},
      else: refresh(ref, word, now)
  end

  defp refresh(ref, word, now) do
    with {:ok, layout} <-
           detect(&Query.execute(&1, timeout: @detect_timeout_ms), Env.database()) do
      published = generation(word) * 4 + encode(layout)

      if :atomics.compare_exchange(ref, 1, word, published) == :ok,
        do: :atomics.put(ref, 2, now)

      {:ok, layout}
    end
  end

  defp generation(word), do: div(word, 4)

  # The atomics are made once per node: a cold start's callers serialize on
  # a node-local lock, and only the first installs the reference.
  defp cache do
    case :persistent_term.get(@cache_key, nil) do
      nil ->
        :global.trans({@cache_key, self()}, &install/0, [node()])

      ref ->
        ref
    end
  end

  defp install do
    case :persistent_term.get(@cache_key, nil) do
      nil ->
        ref = :atomics.new(2, signed: true)
        :persistent_term.put(@cache_key, ref)
        ref

      ref ->
        ref
    end
  end

  defp encode(:legacy), do: 1
  defp encode(:partitioned), do: 2
  defp decode(1), do: :legacy
  defp decode(2), do: :partitioned

  # `a`, `b` as information_schema.tables_config reports a key: unquoted,
  # lower-cased names in order.
  defp key_columns(value) do
    value
    |> to_string()
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.trim("`") |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
  end
end
