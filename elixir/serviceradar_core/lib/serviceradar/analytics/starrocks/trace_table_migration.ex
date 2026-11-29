defmodule ServiceRadar.Analytics.StarRocks.TraceTableMigration do
  @moduledoc """
  StarRocks schema version 0047: moves `otel_traces` and
  `otel_trace_summaries` onto the partitioned trace layout (OpenSpec
  `partition-starrocks-trace-tables`, design Decision 7).

  * `otel_traces` keeps its day partitions and primary key, and is sorted by
    `(timestamp, trace_id)` with a bloom filter on `trace_id`, so a
    time-bounded scan prunes within a day and a trace lookup stays cheap.
  * `otel_trace_summaries` gains a stored `day`, is keyed `(trace_id, day)`
    and partitioned on it. Its rows are re-derived from the spans by
    `ServiceRadar.Analytics.StarRocks.TraceSummaries`, never copied.

  StarRocks can change neither a primary key nor the partitioning with ALTER,
  so both tables are built beside the old ones under a `__0047` name and
  swapped in. This is a one-shot step, not a live rebuild: spans and summary
  writes arriving while it runs may be lost or summarized late, a short gap
  accepted for the installations this ships to.

  Every run reads the layout of the canonical and `__0047` tables from
  `information_schema` (not their names) and continues from the first step
  whose result is missing:

    1. Spans copied: an old-layout `otel_traces` is copied into a new-layout
       `otel_traces__0047`, one in-retention hour a statement, planned from
       the old table's per-hour counts: an hour the copy already holds as
       many rows of is skipped, and every planned hour is verified against
       its planned count.
    2. Summaries derived: an old-layout `otel_trace_summaries` gets a fresh
       new-layout `otel_trace_summaries__0047`, derived one event-time day at a
       time in ascending order from the new-layout spans only (the canonical
       table once swapped, else the fully copied `__0047` one).
    3. The trace rollups are dropped (a swap leaves them inactive) and the
       spans swapped.
    4. The summaries swapped.
    5. `traces_stats_5m` and `spans_red_1h` recreated from the newest shipped
       definition when missing or inactive, given the shipped refresh ALTERs
       when still on manual refresh, and refreshed synchronously one day
       partition at a time, oldest first.
    6. Only then every remaining `__0047` table dropped: after the swaps they
       hold the old layouts.

  A warehouse whose canonical tables have the new layout, whose rollups are
  active on their shipped refresh and that has no `__0047` table is left
  untouched. A fresh install runs the same steps over the empty tables 0022
  created.

  `PartitionRebuild` leaves these two tables to this step.
  """

  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.TraceSummaries

  require Logger

  @version 47
  @name "partition_trace_tables"
  @spans "otel_traces"
  @summaries "otel_trace_summaries"
  @suffix "__0047"
  @rollups ["traces_stats_5m", "spans_red_1h"]
  @layouts %{
    "otel_traces" => %{
      partition: ["timestamp"],
      sort: ["timestamp", "trace_id"],
      primary: ["trace_id", "span_id", "timestamp"]
    },
    "otel_trace_summaries" => %{
      partition: ["day"],
      sort: ["timestamp"],
      primary: ["trace_id", "day"]
    }
  }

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
  `:retention_days` (`[{table, days}]`) and `:still_locked`, called before
  every statement.
  """
  @spec run(map()) :: :ok | {:error, term()}
  def run(state) do
    state = Map.put(state, :now, Map.get_lazy(state, :now, &DateTime.utc_now/0))

    with {:ok, layout} <- layout(state) do
      if done?(state, layout) do
        :ok
      else
        Logger.info("Moving the StarRocks trace tables onto the partitioned layout")

        with :ok <- copy_spans(state, layout),
             :ok <- derive_summaries(state),
             :ok <- swap_spans(state),
             :ok <- swap_summaries(state),
             :ok <- converge_rollups(state),
             :ok <- cleanup(state) do
          Logger.info("StarRocks trace tables are on the partitioned layout")
          :ok
        end
      end
    end
  end

  defp done?(state, layout) do
    layout[@spans] == :new and layout[@summaries] == :new and
      not Map.has_key?(layout, tmp(@spans)) and not Map.has_key?(layout, tmp(@summaries)) and
      match?({:ok, []}, pending_rollups(state))
  end

  # 1. Spans copied into a new-layout `otel_traces__0047`.
  defp copy_spans(state, layout) do
    case {layout[@spans], layout[tmp(@spans)]} do
      {:new, _tmp} ->
        :ok

      {nil, _tmp} ->
        {:error, {:missing_table, @spans}}

      {:old, tmp_layout} ->
        with :ok <- drop_unless_new(state, tmp(@spans), tmp_layout),
             :ok <- exec(state, ddl(state, @spans_ddl, tmp(@spans))) do
          sync_span_hours(state)
        end
    end
  end

  # Plans from the old span table's in-retention row count per hour, copies
  # every planned hour the copy holds fewer rows of, one hour a statement,
  # then verifies each planned hour against its planned count. A copy is an
  # upsert on the primary key, so a repeated hour is harmless, and spans that
  # arrive after the plan can only add rows; the live source is never
  # counted again.
  defp sync_span_hours(state) do
    with {:ok, columns} <- shared_columns(state, @spans, tmp(@spans)),
         {:ok, days} <- span_days(state, @spans),
         {:ok, planned} <- hour_counts(state, @spans, days),
         {:ok, copied} <- hour_counts(state, tmp(@spans), days),
         :ok <- copy_hours(state, columns, short_hours(planned, copied)),
         {:ok, copied} <- hour_counts(state, tmp(@spans), days) do
      case short_hours(planned, copied) do
        [] -> :ok
        hours -> {:error, {:span_copy_incomplete, hours}}
      end
    end
  end

  defp short_hours(planned, copied) do
    planned
    |> Enum.filter(fn {hour, count} -> Map.get(copied, hour, 0) < count end)
    |> Enum.map(fn {hour, _count} -> hour end)
    |> Enum.sort()
  end

  defp copy_hours(state, columns, hours) do
    list = Enum.map_join(columns, ", ", &"`#{&1}`")

    if hours != [] do
      Logger.info("StarRocks trace migration: copying #{length(hours)} hours of spans")
    end

    Enum.reduce_while(hours, :ok, fn hour, :ok ->
      sql =
        "INSERT INTO #{qualified(state, tmp(@spans))} (#{list}) " <>
          "SELECT #{list} FROM #{qualified(state, @spans)} " <>
          "WHERE `timestamp` >= '#{hour}' AND `timestamp` < DATE_ADD('#{hour}', INTERVAL 1 HOUR) " <>
          "AND #{retention_floor(state, @spans)}"

      case exec(state, sql) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:copy_spans, hour, reason}}}
      end
    end)
  end

  # 2. Summaries re-derived into a fresh new-layout `otel_trace_summaries__0047`.
  defp derive_summaries(state) do
    with {:ok, layout} <- layout(state) do
      case layout[@summaries] do
        :new ->
          :ok

        nil ->
          {:error, {:missing_table, @summaries}}

        :old ->
          with {:ok, source} <- span_source(layout),
               :ok <-
                 exec(state, "DROP TABLE IF EXISTS #{qualified(state, tmp(@summaries))} FORCE"),
               :ok <- exec(state, ddl(state, @summaries_ddl, tmp(@summaries))) do
            derive_days(state, source)
          end
      end
    end
  end

  # Summaries are derived from new-layout spans only: the canonical table once
  # it is swapped, otherwise the copy, which this run's step 1 has just
  # verified against its plan.
  defp span_source(layout) do
    cond do
      layout[@spans] == :new -> {:ok, @spans}
      layout[tmp(@spans)] == :new -> {:ok, tmp(@spans)}
      true -> {:error, :no_new_layout_span_table}
    end
  end

  defp derive_days(state, source) do
    with {:ok, days} <- span_days(state, source) do
      if days != [] do
        Logger.info("StarRocks trace migration: deriving summaries for #{length(days)} days")
      end

      opts = [
        query: &query(state, &1),
        spans_table: qualified(state, source),
        summaries_table: qualified(state, tmp(@summaries)),
        now: state.now
      ]

      Enum.reduce_while(days, :ok, fn day, :ok ->
        case TraceSummaries.derive_day(day, retention(state, @summaries), opts) do
          {:ok, _written} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, {:derive_summaries, day, reason}}}
        end
      end)
    end
  end

  # 3. Rollups dropped, spans swapped. The copy is planned, run and verified
  # again first, which carries most spans written since; any written after
  # that plan are the accepted gap.
  defp swap_spans(state) do
    with {:ok, layout} <- layout(state) do
      case {layout[@spans], layout[tmp(@spans)]} do
        {:old, :new} ->
          with :ok <- sync_span_hours(state),
               :ok <- drop_rollups(state) do
            exec(state, "ALTER TABLE #{qualified(state, @spans)} SWAP WITH #{tmp(@spans)}")
          end

        {:old, _other} ->
          {:error, :span_copy_missing}

        _swapped ->
          :ok
      end
    end
  end

  # 4. Summaries swapped.
  defp swap_summaries(state) do
    with {:ok, layout} <- layout(state) do
      case {layout[@summaries], layout[tmp(@summaries)]} do
        {:old, :new} ->
          exec(state, "ALTER TABLE #{qualified(state, @summaries)} SWAP WITH #{tmp(@summaries)}")

        {:old, _other} ->
          {:error, :summary_derivation_missing}

        _swapped ->
          :ok
      end
    end
  end

  defp drop_rollups(state) do
    Enum.reduce_while(@rollups, :ok, fn view, :ok ->
      case exec(state, "DROP MATERIALIZED VIEW IF EXISTS #{qualified(state, view)}") do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # 5. Each rollup recreated when missing or inactive, given its shipped
  # refresh ALTERs unless it already runs on their schedule, and refreshed to
  # completion. Runs whenever the step is not done, so a run that stopped
  # after a CREATE still gets the ALTER and the refresh.
  defp converge_rollups(state) do
    Enum.reduce_while(@rollups, :ok, fn view, :ok ->
      case converge_rollup(state, view) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:rollup, view, reason}}}
      end
    end)
  end

  defp converge_rollup(state, view) do
    with {:ok, {create, alters}} <- rollup_statements(state, view),
         {:ok, current} <- rollup_state(state, view),
         :ok <- maybe_create(state, view, current, create),
         {:ok, current} <- rollup_state(state, view),
         :ok <- maybe_alter(state, current, alters),
         {:ok, days} <- span_days(state, @spans) do
      refresh_days(state, view, days)
    end
  end

  # A synchronous refresh does not batch partitions, so the initial refresh
  # runs one day partition per statement, oldest first, as the shipped
  # "partition_refresh_number" = "1" does asynchronously.
  defp refresh_days(state, view, days) do
    Enum.reduce_while(days, :ok, fn day, :ok ->
      {from, to} = day_range(day)

      sql =
        "REFRESH MATERIALIZED VIEW #{qualified(state, view)} " <>
          "PARTITION START (#{from}) END (#{to}) WITH SYNC MODE"

      case exec(state, sql) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The in-retention event-time days of a span table, oldest first, read
  # from its day partitions (`pYYYYMMDD`) rather than from the spans.
  defp span_days(state, table) do
    sql =
      "SELECT PARTITION_NAME FROM information_schema.partitions_meta " <>
        "WHERE DB_NAME = '#{state.database}' AND TABLE_NAME = '#{table}'"

    floor_day = state.now |> DateTime.shift(day: -retention(state, @spans)) |> DateTime.to_date()

    with {:ok, %{rows: rows}} <- query(state, sql) do
      days =
        for [name | _] <- rows,
            [_, digits] <- [Regex.run(~r/^p(\d{8})$/, to_string(name))],
            {:ok, day} <- [Date.from_iso8601(day_text(digits))],
            Date.compare(day, floor_day) != :lt,
            do: day

      {:ok, days |> Enum.uniq() |> Enum.sort(Date)}
    end
  end

  defp day_text(<<y::binary-4, m::binary-2, d::binary-2>>), do: "#{y}-#{m}-#{d}"

  defp maybe_create(_state, _view, %{active?: true}, _create), do: :ok

  defp maybe_create(state, view, %{active?: false}, create) do
    with :ok <- exec(state, "DROP MATERIALIZED VIEW IF EXISTS #{qualified(state, view)}") do
      exec(state, create)
    end
  end

  defp maybe_create(state, _view, :missing, create), do: exec(state, create)

  defp maybe_alter(_state, :missing, _alters), do: {:error, :rollup_not_created}

  defp maybe_alter(state, %{ddl: ddl}, alters) do
    if scheduled?(ddl, alters), do: :ok, else: exec_all(state, alters)
  end

  # The rollups still to converge: missing, inactive or not on their shipped
  # refresh schedule.
  defp pending_rollups(state) do
    Enum.reduce_while(@rollups, {:ok, []}, fn view, {:ok, pending} ->
      with {:ok, {_create, alters}} <- rollup_statements(state, view),
           {:ok, current} <- rollup_state(state, view) do
        case current do
          %{active?: true, ddl: ddl} ->
            if scheduled?(ddl, alters),
              do: {:cont, {:ok, pending}},
              else: {:cont, {:ok, [view | pending]}}

          _other ->
            {:cont, {:ok, [view | pending]}}
        end
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # :missing, or whether the view is active and its definition as StarRocks
  # reports it. information_schema.materialized_views reports REFRESH_TYPE
  # ASYNC for a view created REFRESH DEFERRED MANUAL, so the schedule is read
  # from SHOW CREATE instead.
  defp rollup_state(state, view) do
    sql =
      "SELECT IS_ACTIVE FROM information_schema.materialized_views " <>
        "WHERE TABLE_SCHEMA = '#{state.database}' AND TABLE_NAME = '#{view}'"

    with {:ok, %{rows: rows}} <- query(state, sql) do
      case rows do
        [] ->
          {:ok, :missing}

        [[active | _] | _] ->
          with {:ok, %{rows: [[_name, ddl | _] | _]}} <-
                 query(state, "SHOW CREATE MATERIALIZED VIEW #{qualified(state, view)}") do
            {:ok,
             %{active?: active |> to_string() |> String.downcase() == "true", ddl: to_string(ddl)}}
          end
      end
    end
  end

  # Whether the view refreshes on the schedule its shipped ALTERs set: not
  # manual, and every `EVERY(INTERVAL n UNIT)` they name is in its definition
  # (StarRocks shows it as `REFRESH DEFERRED SCHEDULE EVERY(...)`).
  defp scheduled?(ddl, alters) do
    normalized = normalize(ddl)

    not String.contains?(normalized, "REFRESHDEFERREDMANUAL") and
      Enum.all?(alters, fn alter ->
        case Regex.run(~r/EVERY\s*\(\s*INTERVAL\s+\d+\s+\w+\s*\)/i, alter) do
          [every] -> String.contains?(normalized, normalize(every))
          nil -> true
        end
      end)
  end

  defp normalize(text), do: text |> String.upcase() |> String.replace(~r/\s+/, "")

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

  # 6. Cleanup, only after both rollups converged.
  defp cleanup(state) do
    exec_all(state, [
      "DROP TABLE IF EXISTS #{qualified(state, tmp(@spans))} FORCE",
      "DROP TABLE IF EXISTS #{qualified(state, tmp(@summaries))} FORCE"
    ])
  end

  # The four tables -> :new or :old; a table missing from the map does not
  # exist. A table is :new only when its partition key, sort key and primary
  # key are all the new layout's; a `__0047` table is held to its canonical
  # table's.
  defp layout(state) do
    names = Enum.map_join([@spans, @summaries, tmp(@spans), tmp(@summaries)], ", ", &"'#{&1}'")

    sql =
      "SELECT TABLE_NAME, PARTITION_KEY, SORT_KEY, PRIMARY_KEY FROM information_schema.tables_config " <>
        "WHERE TABLE_SCHEMA = '#{state.database}' AND TABLE_NAME IN (#{names})"

    with {:ok, %{rows: rows}} <- query(state, sql) do
      {:ok,
       Map.new(rows, fn [table, partition_key, sort_key, primary_key | _] ->
         table = to_string(table)

         actual = %{
           partition: key_columns(partition_key),
           sort: key_columns(sort_key),
           primary: key_columns(primary_key)
         }

         wanted = Map.fetch!(@layouts, String.replace_suffix(table, @suffix, ""))
         {table, if(actual == wanted, do: :new, else: :old)}
       end)}
    end
  end

  defp key_columns(value) do
    value
    |> to_string()
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.trim("`") |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
  end

  defp drop_unless_new(_state, _table, :new), do: :ok
  defp drop_unless_new(_state, _table, nil), do: :ok

  defp drop_unless_new(state, table, _old),
    do: exec(state, "DROP TABLE IF EXISTS #{qualified(state, table)} FORCE")

  # Row counts per in-retention hour of `days`, one day a statement, as
  # `%{"YYYY-MM-DD HH:00:00" => count}`.
  defp hour_counts(state, table, days) do
    Enum.reduce_while(days, {:ok, %{}}, fn day, {:ok, counts} ->
      {from, to} = day_range(day)

      sql =
        "SELECT date_trunc('hour', `timestamp`), COUNT(*) FROM #{qualified(state, table)} " <>
          "WHERE `timestamp` >= #{from} AND `timestamp` < #{to} " <>
          "AND #{retention_floor(state, @spans)} GROUP BY 1"

      case query(state, sql) do
        {:ok, %{rows: rows}} ->
          day_counts = Map.new(rows, fn [hour, n | _] -> {hour_text(hour), to_integer(n)} end)
          {:cont, {:ok, Map.merge(counts, day_counts)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp hour_text(%NaiveDateTime{} = hour), do: Calendar.strftime(hour, "%Y-%m-%d %H:00:00")
  defp hour_text(%DateTime{} = hour), do: Calendar.strftime(hour, "%Y-%m-%d %H:00:00")
  defp hour_text(hour), do: hour |> to_string() |> String.slice(0, 13) |> Kernel.<>(":00:00")

  defp retention_floor(state, table) do
    from = DateTime.shift(state.now, day: -retention(state, table))
    "`timestamp` >= #{literal(from)}"
  end

  defp retention(state, table) do
    case List.keyfind(state.retention_days, table, 0) do
      {^table, days} -> days
      nil -> raise ArgumentError, "no retention days supplied for #{table}"
    end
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

  defp ddl(state, template, table) do
    days = retention(state, String.replace_suffix(table, @suffix, ""))

    template
    |> String.replace("<table>", table)
    |> String.replace("<days>", Integer.to_string(days))
    |> Schema.retarget(state.database, state.replication_num)
  end

  defp tmp(table), do: table <> @suffix
  defp qualified(state, table), do: "#{state.database}.#{table}"

  defp day_range(%Date{} = day), do: {"'#{day} 00:00:00'", "'#{Date.add(day, 1)} 00:00:00'"}

  # A UTC DATETIME literal with microseconds, as the summary builder renders it.
  defp literal(%DateTime{} = instant) do
    naive = instant |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()
    {micros, _precision} = naive.microsecond
    fraction = micros |> Integer.to_string() |> String.pad_leading(6, "0")
    "'" <> Calendar.strftime(naive, "%Y-%m-%d %H:%M:%S") <> "." <> fraction <> "'"
  end

  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(value), do: value |> to_string() |> String.to_integer()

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
