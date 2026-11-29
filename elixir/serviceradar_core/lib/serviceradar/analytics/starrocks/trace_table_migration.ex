defmodule ServiceRadar.Analytics.StarRocks.TraceTableMigration do
  @moduledoc """
  StarRocks schema version 0047: gives a warehouse without trace data the
  partitioned trace layout, and leaves every other warehouse on the legacy
  layout (`ServiceRadar.Analytics.StarRocks.TraceLayout`; OpenSpec
  `partition-starrocks-trace-tables`).

  A warehouse whose `otel_traces` or `otel_trace_summaries` holds a row is not
  touched: no DDL and no copy. The step is recorded at once and startup
  carries on, and every trace reader and writer keeps serving the legacy
  layout. Moving such a warehouse is a separate, online step, not this one.

  When both tables hold no rows (a new install runs 0022 and this on the same
  start; so does an existing warehouse that never received a span), the
  partitioned tables are created under `__0047` names and swapped in, in an
  order whose every intermediate state the readers and writers serve:

    1. `otel_trace_summaries__0047` and `otel_traces__0047` created with the
       partitioned layout.
    2. The summary table swapped. The warehouse is still `:legacy`, so the
       legacy summary writer fails on the new table and holds its watermark.
    3. The span table swapped, which makes the warehouse `:partitioned` (the
       node forgets its cached layout) and leaves the rollups over the span
       table inactive.
    4. The spans the old span table (now `otel_traces__0047`) holds carried
       into the new one: spans written between the emptiness check and the
       swap. Their `created_at` is set to the carry's instant, so the summary
       worker summarizes them as just ingested; a summary it had already
       written for them went with the old summary table.
    5. `traces_stats_5m` and `spans_red_1h` dropped and recreated from the
       newest shipped definition with the shipped refresh ALTERs. Their tables
       hold seconds of rows, so their scheduled refresh fills them. Nothing
       reads a rollup's status: a StarRocks 3.5 Frontend in its first minute
       lists no materialized view at all in
       `information_schema.materialized_views`.
    6. After a pause, for a load that was under way at the swap and commits
       to the old table, the spans carried again; then both `__0047` tables
       dropped.

  Each run reads the layout of the four tables from `information_schema`, not
  their names. Once the summary table is partitioned, a run finishes steps 3
  to 6 whatever the tables hold; a `__0047` table still present means steps
  4 to 6 are not done. Before the summary swap, a partitioned `__0047` table
  left by an interrupted run is dropped (nothing writes it) and the
  emptiness check decides again.
  """

  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.TraceLayout

  require Logger

  @version 47
  @name "partition_trace_tables"
  @spans "otel_traces"
  @summaries "otel_trace_summaries"
  @suffix "__0047"
  @rollups ["traces_stats_5m", "spans_red_1h"]
  # How long a load that began before the span swap is given to commit to the
  # old table before its rows are carried the second time.
  @carry_pause_ms 5_000

  # The span columns are 0022's, with 0041's widened text. The bucket count
  # is 0039's for spans. A day of summaries is a fraction of a day of spans
  # (one row per trace), the size 0039 gives a single bucket.
  @spans_ddl """
  CREATE TABLE IF NOT EXISTS serviceradar.<table> (
    trace_id VARCHAR(32) NOT NULL,
    span_id VARCHAR(16) NOT NULL,
    `timestamp` DATETIME NOT NULL,
    parent_span_id VARCHAR(16),
    trace_state VARCHAR(1048576),
    name VARCHAR(1048576),
    kind INT,
    start_time_unix_nano BIGINT,
    end_time_unix_nano BIGINT,
    service_name VARCHAR(1048576),
    service_version VARCHAR(1048576),
    service_instance VARCHAR(1048576),
    service_namespace VARCHAR(1048576),
    deployment_environment VARCHAR(1048576),
    scope_name VARCHAR(1048576),
    scope_version VARCHAR(1048576),
    scope_attributes VARCHAR(1048576),
    status_code INT,
    status_message VARCHAR(1048576),
    attributes VARCHAR(1048576),
    resource_attributes VARCHAR(1048576),
    events VARCHAR(1048576),
    links VARCHAR(1048576),
    dropped_attributes_count INT,
    dropped_events_count INT,
    dropped_links_count INT,
    created_at DATETIME,
    ingest_identity VARCHAR(1048576),
    ingest_agent_id VARCHAR(1048576),
    ingest_partition VARCHAR(1048576)
  )
  PRIMARY KEY (trace_id, span_id, `timestamp`)
  PARTITION BY date_trunc('day', `timestamp`)
  DISTRIBUTED BY HASH(trace_id) BUCKETS 2
  ORDER BY (`timestamp`, trace_id)
  PROPERTIES (
    "replication_num" = "3",
    "enable_persistent_index" = "true",
    "bloom_filter_columns" = "trace_id",
    "partition_live_number" = "<days>"
  )
  """

  @summaries_ddl """
  CREATE TABLE IF NOT EXISTS serviceradar.<table> (
    trace_id VARCHAR(32) NOT NULL,
    day DATETIME NOT NULL,
    `timestamp` DATETIME,
    root_span_id VARCHAR(16),
    root_span_name VARCHAR(1048576),
    root_service_name VARCHAR(1048576),
    root_service_namespace VARCHAR(1048576),
    deployment_environment VARCHAR(1048576),
    root_span_kind INT,
    start_time_unix_nano BIGINT,
    end_time_unix_nano BIGINT,
    duration_ms DOUBLE,
    status_code INT,
    status_message VARCHAR(1048576),
    service_set ARRAY<VARCHAR(1024)>,
    span_count BIGINT,
    error_count BIGINT,
    refreshed_at DATETIME,
    created_at DATETIME NOT NULL
  )
  PRIMARY KEY (trace_id, day)
  PARTITION BY date_trunc('day', day)
  DISTRIBUTED BY HASH(trace_id) BUCKETS 1
  ORDER BY (`timestamp`)
  PROPERTIES (
    "replication_num" = "3",
    "enable_persistent_index" = "true",
    "bloom_filter_columns" = "trace_id",
    "partition_live_number" = "<days>"
  )
  """

  @doc "The schema version this step is recorded under."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The name recorded with the version."
  @spec name() :: String.t()
  def name, do: @name

  @doc """
  Runs the step. `state` is the migrator's: `:query`, `:database`,
  `:replication_num`, `:migrations` (for the rollup definitions),
  `:retention_days` (`[{table, days}]`; the `otel_traces` entry sizes both
  new tables), `:sleep`, and `:still_locked`, called before every statement.
  """
  @spec run(map()) :: :ok | {:error, term()}
  def run(state) do
    with {:ok, tables} <- tables(state) do
      case {tables[@spans], tables[@summaries]} do
        {nil, _summaries} -> {:error, {:missing_table, @spans}}
        {_spans, nil} -> {:error, {:missing_table, @summaries}}
        {_spans, :partitioned} -> finish(state)
        {_spans, :legacy} -> choose(state, tables)
      end
    end
  end

  # Before the summary swap: partitioned only when both tables are empty.
  defp choose(state, tables) do
    with :ok <- drop_unswapped(state, tables),
         {:ok, empty?} <- empty?(state) do
      if empty? do
        Logger.info("StarRocks trace tables hold no rows; creating them partitioned")

        with :ok <- create(state, @summaries, @summaries_ddl),
             :ok <- create(state, @spans, @spans_ddl),
             :ok <- swap(state, @summaries) do
          finish(state)
        end
      else
        Logger.info("StarRocks trace tables hold data; they stay on the legacy layout")
        :ok
      end
    end
  end

  defp drop_unswapped(state, tables) do
    statements =
      for table <- [@spans, @summaries], tables[tmp(table)] == :partitioned do
        "DROP TABLE IF EXISTS #{qualified(state, tmp(table))} FORCE"
      end

    exec_all(state, statements)
  end

  defp empty?(state) do
    Enum.reduce_while([@spans, @summaries], {:ok, true}, fn table, {:ok, true} ->
      case query(state, "SELECT 1 FROM #{qualified(state, table)} LIMIT 1") do
        {:ok, %{rows: []}} -> {:cont, {:ok, true}}
        {:ok, %{rows: [_ | _]}} -> {:halt, {:ok, false}}
        {:ok, other} -> {:halt, {:error, {:unexpected_result, table, other}}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # After the summary swap: steps 3 to 6. A `__0047` table left means the
  # rollups and the cleanup are still to do.
  defp finish(state) do
    with :ok <- swap_spans(state),
         {:ok, tables} <- tables(state) do
      TraceLayout.forget()

      case Enum.filter([@spans, @summaries], &Map.has_key?(tables, tmp(&1))) do
        [] ->
          :ok

        leftovers ->
          with :ok <- carry(state, tables),
               :ok <- recreate_rollups(state) do
            state.sleep.(@carry_pause_ms)
            drop_after_carry(state, tables, leftovers)
          end
      end
    end
  end

  defp swap_spans(state) do
    with {:ok, tables} <- tables(state) do
      case {tables[@spans], tables[tmp(@spans)]} do
        {:partitioned, _tmp} ->
          :ok

        {:legacy, :partitioned} ->
          swap(state, @spans)

        {:legacy, nil} ->
          with :ok <- create(state, @spans, @spans_ddl), do: swap(state, @spans)

        # Two legacy span tables: neither is this step's, and neither is
        # dropped.
        {:legacy, :legacy} ->
          {:error, {:unexpected_layout, tmp(@spans)}}
      end
    end
  end

  # The old span table's rows into the new one, as spans ingested now. A
  # carry is an upsert on the primary key, so carrying twice is harmless.
  defp carry(state, tables) do
    if tables[tmp(@spans)] == :legacy do
      with {:ok, columns} <- shared_columns(state, tmp(@spans), @spans) do
        now = literal(DateTime.utc_now())
        list = Enum.map_join(columns, ", ", &"`#{&1}`")

        select =
          Enum.map_join(columns, ", ", fn
            "created_at" -> "#{now} AS `created_at`"
            column -> "`#{column}`"
          end)

        exec(
          state,
          "INSERT INTO #{qualified(state, @spans)} (#{list}) " <>
            "SELECT #{select} FROM #{qualified(state, tmp(@spans))}"
        )
      end
    else
      :ok
    end
  end

  defp drop_after_carry(state, tables, leftovers) do
    with :ok <- carry(state, tables) do
      exec_all(
        state,
        Enum.map(leftovers, &"DROP TABLE IF EXISTS #{qualified(state, tmp(&1))} FORCE")
      )
    end
  end

  # A fresh `__0047` table of `table` on the partitioned layout, kept for the
  # traces retention so no partition is expired on the DDL's default.
  defp create(state, table, template) do
    sql =
      template
      |> String.replace("<table>", tmp(table))
      |> String.replace("<days>", Integer.to_string(retention(state, @spans)))
      |> Schema.retarget(state.database, state.replication_num)

    with :ok <- exec(state, "DROP TABLE IF EXISTS #{qualified(state, tmp(table))} FORCE") do
      exec(state, sql)
    end
  end

  defp swap(state, table),
    do: exec(state, "ALTER TABLE #{qualified(state, table)} SWAP WITH #{tmp(table)}")

  # Each rollup dropped and created again from its shipped definition, then
  # given its shipped refresh ALTERs. The span table holds only seconds of
  # rows here, so this costs nothing, and it needs no status read.
  defp recreate_rollups(state) do
    Enum.reduce_while(@rollups, :ok, fn view, :ok ->
      with {:ok, {create, alters}} <- rollup_statements(state, view),
           :ok <-
             exec_all(state, [
               "DROP MATERIALIZED VIEW IF EXISTS #{qualified(state, view)}",
               create | alters
             ]) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, {:rollup, view, reason}}}
      end
    end)
  end

  # The newest shipped CREATE of the view and every ALTER of it shipped after
  # that one: a view created REFRESH DEFERRED MANUAL only gets its schedule
  # from the ALTER that follows.
  defp rollup_statements(state, view) do
    create = ~r/^CREATE\s+MATERIALIZED\s+VIEW\s+IF\s+NOT\s+EXISTS\s+\S+\.#{view}\b/i
    alter = ~r/^ALTER\s+MATERIALIZED\s+VIEW\s+\S+\.#{view}\s/i
    statements = Enum.flat_map(state.migrations, & &1.statements)

    case statements |> Enum.with_index() |> Enum.filter(fn {sql, _} -> sql =~ create end) do
      [] ->
        {:error, :no_shipped_definition}

      creates ->
        {created, index} = List.last(creates)
        retarget = &Schema.retarget(&1, state.database, state.replication_num)
        alters = statements |> Enum.drop(index + 1) |> Enum.filter(&(&1 =~ alter))
        {:ok, {retarget.(created), Enum.map(alters, retarget)}}
    end
  end

  defp tables(state) do
    names = [@spans, @summaries, tmp(@spans), tmp(@summaries)]
    TraceLayout.tables(&query(state, &1), state.database, names)
  end

  defp shared_columns(state, from, to) do
    with {:ok, from_columns} <- columns(state, from),
         {:ok, to_columns} <- columns(state, to) do
      case Enum.filter(from_columns, &(&1 in to_columns)) do
        [] -> {:error, {:no_shared_columns, from, to}}
        shared -> {:ok, shared}
      end
    end
  end

  defp columns(state, table) do
    sql =
      "SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema = '#{state.database}' " <>
        "AND table_name = '#{table}' ORDER BY ORDINAL_POSITION"

    with {:ok, %{rows: rows}} <- query(state, sql) do
      {:ok, Enum.map(rows, fn [column | _] -> to_string(column) end)}
    end
  end

  defp retention(state, table) do
    case List.keyfind(state.retention_days, table, 0) do
      {^table, days} -> days
      nil -> raise ArgumentError, "no retention days supplied for #{table}"
    end
  end

  defp tmp(table), do: table <> @suffix
  defp qualified(state, table), do: "#{state.database}.#{table}"

  # A UTC DATETIME literal with microseconds, as the summary builder renders it.
  defp literal(%DateTime{} = instant) do
    naive = instant |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()
    {micros, _precision} = naive.microsecond
    fraction = micros |> Integer.to_string() |> String.pad_leading(6, "0")
    "'" <> Calendar.strftime(naive, "%Y-%m-%d %H:%M:%S") <> "." <> fraction <> "'"
  end

  defp exec_all(state, statements) do
    Enum.reduce_while(statements, :ok, fn sql, :ok ->
      case exec(state, sql) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Every statement goes through here: the migration lock lives in PostgreSQL
  # and can be lost while this runs, so it is checked before each one.
  defp query(state, sql) do
    state.still_locked.()
    state.query.(sql)
  end

  defp exec(state, sql) do
    case query(state, sql) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
