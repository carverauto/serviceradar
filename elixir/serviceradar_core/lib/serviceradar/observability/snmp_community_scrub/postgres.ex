defmodule ServiceRadar.Observability.SnmpCommunityScrub.Postgres do
  @moduledoc """
  Reads and writes the CNPG rows of `ServiceRadar.Observability.SnmpCommunityScrubWorker`.

  Neither a statement nor its parameters ever hold a community: rows are found by
  marker or by the words around a community, and an update is guarded by the
  digest of the columns as they were read. An error is reduced to its code,
  because its message can quote a row; `:too_long` is a statement that was ended
  at its time limit.
  """

  alias ServiceRadar.Logging.ExactJson
  alias ServiceRadar.Observability.SnmpCommunityScrub.Filter
  alias ServiceRadar.Observability.SnmpCommunityScrub.Page
  alias ServiceRadar.Repo

  # The server ends a statement before the client gives up on it.
  @client_grace_ms 30_000

  # An error of this kind says nothing about the row: the same statement can succeed later.
  @transient_codes [
    :lock_not_available,
    :deadlock_detected,
    :serialization_failure,
    :admin_shutdown,
    :crash_shutdown,
    :cannot_connect_now,
    :too_many_connections,
    :read_only_sql_transaction,
    :insufficient_resources,
    :out_of_memory,
    :disk_full
  ]

  @doc "The names by which the alert rules of the deployment group."
  def group_names(opts) do
    sql = "SELECT DISTINCT unnest(group_by) FROM platform.stateful_alert_rules"
    with {:ok, %{rows: rows}} <- query(sql, [], opts), do: {:ok, List.flatten(rows)}
  end

  @doc """
  The templates for deduplication keys of each notification route, by its id: first the one
  it has, then those it had, which made the keys of older deliveries, and last `nil`, because
  a change does not say that there was no template before.
  """
  def key_templates(opts) do
    sql = """
    SELECT route, template FROM (
      SELECT id::text AS route, dedupe_key_template AS template, 'infinity'::timestamptz AS until
      FROM platform.notification_routes
      UNION ALL
      SELECT version_source_id::text, changes->>'dedupe_key_template', version_inserted_at
      FROM platform.notification_route_versions WHERE changes ? 'dedupe_key_template'
    ) AS templates ORDER BY until DESC
    """

    with {:ok, %{rows: rows}} <- query(sql, [], opts) do
      templates = Enum.group_by(rows, &hd/1, &List.last/1)
      {:ok, Map.new(templates, fn {route, all} -> {route, Enum.uniq(all ++ [nil])} end)}
    end
  end

  @doc "The time of the first row at or after `from`, or `nil` when there is none."
  def next_time(target, from, opts) do
    {where, params} =
      if from, do: {"WHERE \"#{target.time}\" >= $1", [utc(from)]}, else: {"", []}

    sql = "SELECT min(\"#{target.time}\") FROM platform.#{target.table} #{where}"

    with {:ok, %{rows: [[time]]}} <- query(sql, params, opts) do
      {:ok, time && DateTime.to_naive(time)}
    end
  end

  @doc """
  The id of the last of `count` rows behind `id`, or `nil` when the table has fewer.
  Up to there a page reads a table without a time column.
  """
  def last_id(target, id, count, opts) do
    {where, params} =
      if id, do: {"WHERE #{target.id} > $1::text::uuid", [id]}, else: {"", []}

    sql = """
    SELECT #{target.id}::text FROM platform.#{target.table} #{where}
    ORDER BY #{target.id} OFFSET #{count - 1} LIMIT 1
    """

    with {:ok, %{rows: rows}} <- query(sql, params, opts),
         do: {:ok, rows |> List.flatten() |> List.first()}
  end

  @doc """
  Up to `limit` rows after `{time, id}` and before the time `until` that `filter`
  matches, in key order. In a table without a time column, `until` is the last id.
  """
  def page(target, filter, {time, id}, until, limit, opts) do
    columns = Enum.map(target.columns, &read/1)
    {filter_sql, params} = filter(filter, target)
    {key_sql, params} = after_key(target, time, id, params)
    {until_sql, params} = before(target, until, params)

    sql = """
    SELECT #{time_column(target)}, #{target.id}::text AS row_id, #{digest(target)},
      #{target.origin || "NULL"}, #{created_column(target)}, #{route_column(target)},
      #{alert_id_column(target)}, #{revision_column(target)}, #{Enum.join(columns, ", ")}
    FROM platform.#{target.table}
    WHERE #{Enum.join([filter_sql | key_sql ++ until_sql], " AND ")}
    ORDER BY #{Enum.join(order(target), ", ")}
    LIMIT #{limit}
    """

    with {:ok, %{rows: rows}} <- query(sql, params, opts) do
      names = Enum.map(target.columns, &elem(&1, 0))

      {:ok,
       Enum.map(rows, fn [time, id, digest, origin, created, route, alert_id, revision | values] ->
         %{
           time: naive(time),
           id: id,
           digest: digest,
           origin: origin,
           created: naive(created),
           route: route,
           alert_id: alert_id,
           rule_revision: revision,
           columns: names |> Enum.zip(values) |> Map.new()
         }
       end)}
    end
  end

  @doc """
  Writes `changes`, pairs of a row and its new columns.

  Returns how many were `written`. A row that changed or went away since it was read
  is not written and is one of the `missed` rows: the caller reads the page again. The
  `refused` rows are those that the database does not take. A timeout stops the page
  and reports how many rows were already committed.
  """
  # The evaluator owns the group key and its linked incident. Report any
  # would-be changes in either the direct pass or a copy sweep as unresolved.
  def update(%{table: "stateful_alert_rule_states"}, changes, _opts) do
    {:ok, %{written: 0, missed: [], refused: Enum.map(changes, &elem(&1, 0))}}
  end

  def update(target, changes, opts) do
    none = %{written: 0, missed: [], refused: []}

    Enum.reduce_while(changes, {:ok, none}, fn {row, _columns} = change, {:ok, result} ->
      case Page.write_statement(opts, fn -> update_row(target, change, opts) end) do
        {:ok, %{num_rows: 0}} ->
          {:cont, {:ok, %{result | missed: [row | result.missed]}}}

        {:ok, _written} ->
          {:cont, {:ok, %{result | written: result.written + 1}}}

        {:error, :unavailable} ->
          {:halt, {:error, :unavailable}}

        {:error, :too_long} ->
          {:halt, {:error, {:too_long, result.written}}}

        {:error, _code} ->
          {:cont, {:ok, %{result | refused: [row | result.refused]}}}
      end
    end)
  end

  defp update_row(target, {row, columns}, opts) do
    changed =
      Enum.filter(target.columns, fn {name, _type} -> columns[name] != row.columns[name] end)

    {sets, count} =
      Enum.map_reduce(changed, 0, fn {name, type}, count ->
        {"\"#{name}\" = #{write(type, count + 1)}", count + 1}
      end)

    values = Enum.map(changed, fn {name, _type} -> columns[name] end)

    {sets, values, count} =
      maybe_payload_bytes(target, row, columns, changed, sets, values, count)

    {key, key_params} =
      if target.time,
        do: {" AND \"#{target.time}\" = $#{count + 3}", [utc(row.time)]},
        else: {"", []}

    query(
      """
      UPDATE platform.#{target.table} SET #{Enum.join(sets, ", ")}
      WHERE #{target.id} = $#{count + 1}::text::uuid
        AND #{digest(target)} = $#{count + 2}#{key}
      """,
      values ++ [row.id, row.digest] ++ key_params,
      opts
    )
  end

  defp maybe_payload_bytes(
         %{table: "alert_evaluation_work"},
         %{rule_revision: revision},
         columns,
         changed,
         sets,
         values,
         count
       )
       when is_binary(revision) do
    if Enum.any?(changed, &(elem(&1, 0) == "payload")) do
      bytes = json_byte_size(columns["payload"]) + json_byte_size(revision)
      {sets ++ ["\"payload_bytes\" = $#{count + 1}"], values ++ [bytes], count + 1}
    else
      {sets, values, count}
    end
  end

  defp maybe_payload_bytes(_target, _row, _columns, _changed, sets, values, count),
    do: {sets, values, count}

  defp json_byte_size(text) when is_binary(text) do
    case ExactJson.decode(text) do
      {:ok, decoded} -> byte_size(ExactJson.encode!(decoded))
      {:error, _reason} -> byte_size(text)
    end
  end

  defp filter({:candidates, before}, target) do
    columns = Enum.map(target.columns, &read/1)

    {"(#{Enum.join([Filter.marked(columns) | uncheckable(target, columns, before)], " OR ")})",
     []}
  end

  # Rows that hold a trap's text, its group keys, or the words of a custom one.
  defp filter({:copies, words}, target) do
    columns = Enum.map(target.columns, &read/1)
    {custom, params} = custom_copies(words, target)

    {"(#{Enum.join([Filter.copy(columns) | custom], " OR ")})", params}
  end

  defp uncheckable(%{created: nil}, _columns, _before), do: []

  defp uncheckable(target, columns, before) do
    origin = if target.origin, do: [Filter.trap_origin(columns, target.origin)], else: []

    [
      "(\"#{target.created}\" < '#{NaiveDateTime.to_iso8601(before)}Z' AND " <>
        "(#{Enum.join([Filter.open_trap(columns) | origin], " OR ")}))"
    ]
  end

  defp custom_copies([], _target), do: {[], []}

  defp custom_copies(words, target) do
    matches =
      Enum.map(target.columns, fn {_name, type} = column ->
        index = if type == :text, do: 1, else: 2

        """
        EXISTS (
          SELECT 1 FROM unnest($#{index}::text[]) AS words
          WHERE strpos(#{read(column)}, words) > 0
        )
        """
      end)

    # Never true. Every parameter has to occur, also in a table with only one kind of column.
    used = "cardinality($1::text[]) + cardinality($2::text[]) < 0"

    {[used | matches],
     [
       Enum.flat_map(words, &Filter.stored_words(&1, :text)),
       Enum.flat_map(words, &Filter.stored_words(&1, :jsonb))
     ]}
  end

  defp after_key(%{time: nil}, _time, nil, params), do: {[], params}

  defp after_key(%{time: nil} = target, _time, id, params),
    do: {["#{target.id} > $#{length(params) + 1}::text::uuid"], params ++ [id]}

  defp after_key(_target, nil, _id, params), do: {[], params}

  defp after_key(target, time, nil, params),
    do: {["\"#{target.time}\" >= $#{length(params) + 1}"], params ++ [utc(time)]}

  defp after_key(target, time, id, params) do
    n = length(params)

    {["(\"#{target.time}\", #{target.id}) > ($#{n + 1}, $#{n + 2}::text::uuid)"],
     params ++ [utc(time), id]}
  end

  defp before(_target, nil, params), do: {[], params}

  defp before(%{time: nil} = target, id, params),
    do: {["#{target.id} <= $#{length(params) + 1}::text::uuid"], params ++ [id]}

  defp before(target, until, params),
    do: {["\"#{target.time}\" < $#{length(params) + 1}"], params ++ [utc(until)]}

  defp time_column(%{time: nil}), do: "NULL"
  defp time_column(target), do: "\"#{target.time}\""

  defp route_column(%{route: nil}), do: "NULL"
  defp route_column(target), do: target.route <> "::text"

  defp alert_id_column(%{alert_id: nil}), do: "NULL"
  defp alert_id_column(target), do: target.alert_id <> "::text"

  defp revision_column(%{table: "alert_evaluation_work"}), do: "\"rule_revision\"::text"
  defp revision_column(_target), do: "NULL"

  defp created_column(%{created: nil}), do: "NULL"
  defp created_column(target), do: "\"#{target.created}\""

  defp naive(%DateTime{} = time), do: DateTime.to_naive(time)
  defp naive(time), do: time

  defp order(%{time: nil} = target), do: [target.id]
  defp order(target), do: ["\"#{target.time}\"", target.id]

  defp digest(target),
    do: "md5(ROW(#{Enum.map_join(target.columns, ", ", &~s("#{elem(&1, 0)}"))})::text)"

  defp read({name, type}) when type in [:text, :json_text], do: "\"#{name}\""
  defp read({name, :jsonb}), do: "\"#{name}\"::text"
  defp read({name, :jsonb_array}), do: "to_jsonb(\"#{name}\")::text"

  defp write(type, index) when type in [:text, :json_text], do: "$#{index}::text"
  defp write(:jsonb, index), do: "$#{index}::text::jsonb"

  defp write(:jsonb_array, index),
    do: "ARRAY(SELECT jsonb_array_elements($#{index}::text::jsonb))"

  defp utc(time), do: DateTime.from_naive!(time, "Etc/UTC")

  # The database role can have a limit of its own, which is made for the statements of a page and
  # of ingestion. This one ends with the transaction.
  defp query(sql, params, opts) do
    limit_ms = Page.statement_ms(opts)

    result =
      Repo.transaction(
        fn ->
          Repo.query!("SELECT set_config('statement_timeout', $1, true)", ["#{limit_ms}ms"])

          case Repo.query(sql, params, timeout: limit_ms + @client_grace_ms) do
            {:ok, result} -> result
            {:error, error} -> Repo.rollback(error)
          end
        end,
        timeout: limit_ms + 2 * @client_grace_ms
      )

    case result do
      {:ok, result} -> {:ok, result}
      {:error, %Postgrex.Error{postgres: %{code: code}}} -> {:error, reason(code)}
      {:error, _connection} -> {:error, :unavailable}
    end
  rescue
    # What the transaction itself needs failed, so the statement was not sent.
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp reason(:query_canceled), do: :too_long
  defp reason(code) when code in @transient_codes, do: :unavailable
  defp reason(code), do: code
end
