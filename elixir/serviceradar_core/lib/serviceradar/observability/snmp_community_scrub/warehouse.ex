defmodule ServiceRadar.Observability.SnmpCommunityScrub.Warehouse do
  @moduledoc """
  Reads and writes the StarRocks rows of `ServiceRadar.Observability.SnmpCommunityScrubWorker`.

  Rows are changed with `UPDATE`, which names them by their full key. A
  partial-update Stream Load is an upsert: for a row that retention dropped since
  it was read, it would store a new, nearly empty one.

  StarRocks can log SQL. Find rows by markers or by words around a community.
  For each edited value send only substring offsets and a fixed mask. This keeps
  other communities in the same row out of statements across pages and retries.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Literal
  alias ServiceRadar.Analytics.StarRocks.MySQL
  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.SchemaMigrator
  alias ServiceRadar.Analytics.StarRocks.StreamLoad
  alias ServiceRadar.Observability.SnmpCommunityScrub.Filter
  alias ServiceRadar.Observability.SnmpCommunityScrub.Page
  alias ServiceRadar.Observability.SnmpCommunityScrub.WarehouseMask

  @max_statement_bytes 1_048_576
  @conditions 50

  @doc """
  Whether the warehouse answers and has the schema of this release. Until then a
  table can lack a column, or be replaced by a copy made of its old rows.
  """
  @spec ready(keyword()) :: {:ok, boolean()} | {:error, atom()}
  def ready(opts) do
    with {:ok, rows} <-
           query("SELECT version FROM #{Env.table(SchemaMigrator.ledger_table())}", opts) do
      applied = List.flatten(rows)
      {:ok, Enum.all?(Schema.migrations(), &(&1.version in applied))}
    end
  end

  @doc """
  The time of the first row at or after `from`, or `nil` when there is none.

  A table has a partition for each day, and a statement without an end opens every
  later one. The day of `from` is therefore asked first.
  """
  def next_time(target, nil, opts), do: first_time(target, "", opts)

  def next_time(target, from, opts) do
    day_end = from |> NaiveDateTime.end_of_day() |> literal()
    where = "WHERE `#{target.time}` >= #{literal(from)}"

    with {:ok, nil} <- first_time(target, "#{where} AND `#{target.time}` <= #{day_end}", opts) do
      first_time(target, where, opts)
    end
  end

  defp first_time(target, where, opts) do
    sql =
      "SELECT `#{target.time}` FROM #{Env.table(target.table)} #{where} " <>
        "ORDER BY `#{target.time}` LIMIT 1"

    with {:ok, rows} <- query(sql, opts) do
      {:ok, rows |> List.flatten() |> List.first()}
    end
  end

  @doc """
  Up to `limit` rows after `{time, id}` and before `until` that `filter` matches,
  in key order.
  """
  def page(target, filter, {time, id}, until, limit, opts) do
    names = Enum.map(target.columns, &elem(&1, 0))

    where =
      [filter(filter, target)] ++
        after_key(target, time, id) ++
        if(until, do: ["`#{target.time}` < #{literal(until)}"], else: [])

    sql = """
    SELECT `#{target.time}`, #{target.id}, `#{target.origin}`, `#{target.created}`,
      #{Enum.map_join(names, ", ", &"`#{&1}`")}
    FROM #{Env.table(target.table)}
    WHERE #{Enum.join(where, " AND ")}
    ORDER BY `#{target.time}`, #{target.id}
    LIMIT #{limit}
    """

    with {:ok, rows} <- query(sql, opts) do
      {:ok,
       Enum.map(rows, fn [time, id, origin, created | values] ->
         %{
           time: time,
           id: id,
           origin: origin,
           created: created,
           columns: names |> Enum.zip(values) |> Map.new()
         }
       end)}
    end
  end

  @doc """
  Writes `changes`, pairs of a row and its new columns, in statements of bounded
  size. Only ingestion and retention write these tables, so a row does not change
  after it is read, and no row is `missed`. The `refused` rows are those that the
  warehouse does not take.
  """
  def update(target, changes, opts) do
    {safe, refused} =
      Enum.reduce(changes, {[], []}, fn {row, columns}, {safe, refused} ->
        case expressions(target.columns, row.columns, columns) do
          {:ok, edits} -> {[{row, edits} | safe], refused}
          :refused -> {safe, [row | refused]}
        end
      end)

    case safe do
      [] ->
        {:ok, %{written: 0, missed: [], refused: refused}}

      safe ->
        safe
        |> Enum.reverse()
        |> Enum.chunk_while({[], 0}, &chunk/2, &{:cont, Enum.reverse(elem(&1, 0)), nil})
        |> then(&update_chunks(target, &1, opts))
        |> case do
          {:ok, result} -> {:ok, %{result | refused: refused ++ result.refused}}
          {:error, _reason} = error -> error
        end
    end
  end

  defp expressions(columns, original, clean) do
    for {name, type} <- columns, original[name] != clean[name], reduce: {:ok, %{}} do
      {:ok, edits} ->
        case WarehouseMask.expression(name, original[name], clean[name], type) do
          {:ok, sql} -> {:ok, Map.put(edits, name, sql)}
          :refused -> :refused
        end

      :refused ->
        :refused
    end
  end

  defp chunk({_row, columns} = change, {chunk, bytes}) do
    size = columns |> Map.values() |> Enum.map(&byte_size(&1 || "")) |> Enum.sum()

    if chunk != [] and bytes + size > @max_statement_bytes,
      do: {:cont, Enum.reverse(chunk), {[change], size}},
      else: {:cont, {[change | chunk], bytes + size}}
  end

  defp update_chunks(target, chunks, opts) do
    none = %{written: 0, missed: [], refused: []}

    Enum.reduce_while(chunks, {:ok, none}, fn chunk, {:ok, result} ->
      case update_chunk(target, chunk, opts) do
        {:ok, more} ->
          written = result.written + more.written
          {:cont, {:ok, %{result | written: written, refused: more.refused ++ result.refused}}}

        {:error, {:too_long, written}} ->
          {:halt, {:error, {:too_long, result.written + written}}}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  # A refused statement is halved, so that one row does not hold up the others and a few
  # statements find it. A timeout instead stops the whole page, including sibling chunks.
  defp update_chunk(target, chunk, opts) do
    count = length(chunk)

    case Page.write_statement(opts, fn -> query(update_sql(target, chunk), opts) end) do
      {:ok, _rows} ->
        {:ok, %{written: count, refused: []}}

      {:error, :too_long} ->
        {:error, {:too_long, 0}}

      {:error, :refused} when count == 1 ->
        {:ok, %{written: 0, refused: Enum.map(chunk, &elem(&1, 0))}}

      {:error, :refused} ->
        {first, second} = Enum.split(chunk, div(count, 2))
        update_chunks(target, [first, second], opts)

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  # One statement changes a whole chunk, because every statement adds a version to
  # the tablets it touches.
  defp update_sql(target, chunk) do
    changed =
      for {name, _type} <- target.columns,
          Enum.any?(chunk, fn {_row, edits} -> Map.has_key?(edits, name) end),
          do: name

    sets =
      Enum.map_join(changed, ", ", fn name ->
        cases =
          for {row, edits} <- chunk, Map.has_key?(edits, name) do
            " WHEN #{key(target, row)} THEN #{edits[name]}"
          end

        "`#{name}` = CASE#{cases} ELSE `#{name}` END"
      end)

    times = Enum.map(chunk, fn {row, _columns} -> row.time end)

    """
    UPDATE #{Env.table(target.table)} SET #{sets}
    WHERE `#{target.time}` >= #{times |> Enum.min(NaiveDateTime) |> literal()}
      AND `#{target.time}` <= #{times |> Enum.max(NaiveDateTime) |> literal()}
      AND (#{Enum.map_join(chunk, " OR ", fn {row, _columns} -> key(target, row) end)})
    """
  end

  defp key(target, row),
    do: "(#{target.id} = #{literal(row.id)} AND `#{target.time}` = #{literal(row.time)})"

  defp filter({:candidates, before}, target) do
    columns = quoted(target)

    "(#{Filter.marked(columns)} OR (`#{target.created}` < #{literal(before)} AND " <>
      "(#{Filter.open_trap(columns)} OR #{Filter.trap_origin(columns, target.origin)})))"
  end

  # Rows that hold a trap's text, its group keys, or the words of a custom one.
  defp filter({:copies, words}, target) do
    columns = quoted(target)

    custom =
      for {name, type} <- target.columns,
          words <- words,
          words <- Filter.stored_words(words, type) do
        "instr(`#{name}`, #{literal(words)}) > 0"
      end

    any([Filter.copy(columns) | custom])
  end

  # A page can have many words, and the warehouse limits how deep an expression is.
  defp any(conditions) when length(conditions) > @conditions,
    do: conditions |> Enum.chunk_every(@conditions) |> Enum.map(&any/1) |> any()

  defp any(conditions), do: "(#{Enum.join(conditions, " OR ")})"

  defp quoted(target), do: Enum.map(target.columns, fn {name, _type} -> "`#{name}`" end)

  defp after_key(_target, nil, _id), do: []
  defp after_key(target, time, nil), do: ["`#{target.time}` >= #{literal(time)}"]

  defp after_key(target, time, id) do
    time = literal(time)

    [
      "`#{target.time}` >= #{time}",
      "(`#{target.time}` > #{time} OR #{target.id} > #{literal(id)})"
    ]
  end

  defp literal(%NaiveDateTime{} = time), do: "'#{NaiveDateTime.to_string(time)}'"
  defp literal(text), do: Literal.string(text)

  defp query(sql, opts),
    do: Keyword.get(opts, :warehouse_query, &run(&1, Page.statement_ms(opts))).(sql)

  defp run(sql, limit_ms) do
    case MySQL.query(sql, timeout: limit_ms) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, :deadline} -> {:error, :too_long}
      {:error, {:starrocks_mysql, message}} -> {:error, error_kind(message)}
      {:error, _connection} -> {:error, :unavailable}
    end
  end

  @doc """
  Whether an error message is about the warehouse, which can take the same
  statement later, about a statement that reached its time limit, or refuses the
  statement itself. Only the kind is kept, because the message can quote the
  statement.
  """
  @spec error_kind(String.t()) :: :unavailable | :too_long | :refused
  def error_kind(message) do
    # What a warehouse without a node, or an operator who ends a statement, says, beside what a
    # Stream Load reports as well. A missing privilege is a matter of the account, not of a row.
    away =
      ~r/node not found|lost replicas|no alive|no available|not alive|not available|time ?out|timed out|killed|access denied/i

    cond do
      message =~ "reached its timeout" -> :too_long
      message =~ away -> :unavailable
      StreamLoad.transient?({:load_status, "Fail", message, nil}) -> :unavailable
      true -> :refused
    end
  end
end
