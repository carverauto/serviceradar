defmodule ServiceRadar.Observability.SnmpCommunityScrub.Page do
  @moduledoc """
  Reads the rows of a target page by page.

  Every statement reads a bounded part of a table: a window of time, or a number of
  rows in the order of their ids when the table has no time column. Windows without
  rows are skipped.

  A statement that reaches its time limit is ended. The next one reads a quarter of
  that part, down to one second or one row, and once statements are fast again they
  read more. `part` says into how many parts a window is divided; the caller keeps
  it, so a job that is started again does not begin with a statement that is too
  long.
  """

  alias ServiceRadar.Observability.SnmpCommunityScrub.Target

  @page_rows 200
  @key_rows 20_000
  @statement_ms 120_000

  @typedoc "The next row to read: its time and id, or `nil` for the first."
  @type cursor :: {NaiveDateTime.t() | nil, String.t() | nil}

  @doc """
  The next rows of `target` that `filter` matches, the cursor behind them, which is
  `:done` at the end of the table, and the `part` for the next page. `window` is in
  seconds.
  A timeout returns an empty page at the same cursor for a smaller retry.
  At minimum size, `:too_long` carries the next position so the pass can
  count the missed range and continue.
  """
  @spec read(Target.t(), tuple(), cursor(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, [map()], cursor() | :done, pos_integer()}
          | {:error, {:too_long, cursor() | :done} | atom()}
  def read(target, filter, cursor, window, part, opts) do
    size = max(div(if(target.time, do: window, else: @key_rows), part), 1)
    started = System.monotonic_time(:millisecond)

    case read_part(target, filter, cursor, size, opts) do
      {:ok, rows, next} ->
        fast? = (System.monotonic_time(:millisecond) - started) * 4 < statement_ms(opts)
        {:ok, rows, next, if(fast?, do: max(div(part, 2), 1), else: part)}

      {:error, {:too_long, _skip}} when size > 1 ->
        {:ok, [], cursor, part * 4}

      {:error, {:too_long, _skip}} = error ->
        error

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Writes the changed rows. A timeout on a multi-row page stops at the current cursor
  and reduces the next read, even when some writes have already committed. A lone
  timed-out row counts as refused, so later rows can still be checked.
  """
  def write(target, rows, opts) do
    changes = for row <- rows, row.columns != row.redacted, do: {row, row.redacted}

    case changes do
      [] ->
        {:ok, %{written: 0, missed: [], refused: []}, opts}

      _ ->
        until = System.monotonic_time(:millisecond) + statement_ms(opts)
        result = target.store.update(target, changes, Keyword.put(opts, :write_until, until))
        written(result, changes, opts)
    end
  end

  defp written({:error, {:too_long, 0}}, [{row, _columns}], opts),
    do: {:ok, %{written: 0, missed: [], refused: [row]}, opts}

  defp written({:error, {:too_long, count}}, changes, opts),
    do: {:retry, count, Keyword.put(opts, :write_rows, div(length(changes), 2))}

  defp written({:ok, result}, _changes, opts) do
    opts =
      if opts[:write_rows] && result.refused == [] && result.missed == [] do
        size = 2 * page_rows(opts)
        limit = Keyword.get(opts, :page_rows, @page_rows)
        Keyword.put(opts, :write_rows, if(size < limit, do: size))
      else
        opts
      end

    {:ok, result, opts}
  end

  defp written({:error, _reason} = error, _changes, _opts), do: error

  @doc "Do not start another statement when several slow ones have used the write budget."
  def write_statement(opts, execute) do
    if opts[:write_until] && System.monotonic_time(:millisecond) >= opts[:write_until],
      do: {:error, :too_long},
      else: execute.()
  end

  @doc "How long one statement of the job may take, in milliseconds."
  @spec statement_ms(keyword()) :: pos_integer()
  def statement_ms(opts), do: Keyword.get(opts, :statement_ms, @statement_ms)

  @doc "Whether `rows` are as many as one page takes."
  @spec full?([map()], keyword()) :: boolean()
  def full?(rows, opts), do: length(rows) >= page_rows(opts)

  defp read_part(%{time: nil} = target, filter, {_time, id} = cursor, size, opts) do
    case target.store.last_id(target, id, size, opts) do
      {:ok, until} ->
        skip = if(until, do: {nil, until}, else: :done)

        case page(target, filter, cursor, until, opts) do
          {:ok, rows} -> {:ok, rows, next(rows, skip, opts)}
          {:error, :too_long} -> {:error, {:too_long, skip}}
          {:error, _reason} = error -> error
        end

      {:error, :too_long} ->
        {:error, {:too_long, :done}}

      {:error, _reason} = error ->
        error
    end
  end

  defp read_part(target, filter, {from, nil}, size, opts) do
    case target.store.next_time(target, from, opts) do
      {:ok, nil} -> {:ok, [], :done}
      {:ok, time} -> read_window(target, filter, {time, nil}, size, opts)
      {:error, :too_long} -> {:error, {:too_long, :done}}
      {:error, _reason} = error -> error
    end
  end

  defp read_part(target, filter, cursor, size, opts),
    do: read_window(target, filter, cursor, size, opts)

  defp read_window(target, filter, {time, _id} = cursor, size, opts) do
    until = window_end(time, size)

    case page(target, filter, cursor, until, opts) do
      {:ok, rows} -> {:ok, rows, next(rows, {until, nil}, opts)}
      {:error, :too_long} -> {:error, {:too_long, {until, nil}}}
      {:error, _reason} = error -> error
    end
  end

  defp page(target, filter, cursor, until, opts),
    do: target.store.page(target, filter, cursor, until, page_rows(opts), opts)

  defp next(rows, otherwise, opts) do
    if full?(rows, opts) do
      last = List.last(rows)
      {last.time, last.id}
    else
      otherwise
    end
  end

  defp page_rows(opts), do: opts[:write_rows] || Keyword.get(opts, :page_rows, @page_rows)

  defp window_end(time, window) do
    {seconds, _microseconds} = NaiveDateTime.to_gregorian_seconds(time)
    NaiveDateTime.from_gregorian_seconds((div(seconds, window) + 1) * window)
  end
end
