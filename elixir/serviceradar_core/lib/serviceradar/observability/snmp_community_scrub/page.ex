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

  defp page_rows(opts), do: Keyword.get(opts, :page_rows, @page_rows)

  defp window_end(time, window) do
    {seconds, _microseconds} = NaiveDateTime.to_gregorian_seconds(time)
    NaiveDateTime.from_gregorian_seconds((div(seconds, window) + 1) * window)
  end
end
