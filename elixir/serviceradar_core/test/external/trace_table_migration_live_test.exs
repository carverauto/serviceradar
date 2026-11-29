defmodule ServiceRadar.External.TraceTableMigrationLiveTest do
  @moduledoc false

  # Runs schema version 0047 (TraceTableMigration) and the trace summary
  # builder against a live StarRocks warehouse, because which span lands in
  # which summary row is StarRocks SQL and nothing short of the engine checks
  # it. Excluded by default (`:external`); run with
  #
  #   SERVICERADAR_TEST_STARROCKS_HOST=127.0.0.1 SERVICERADAR_TEST_STARROCKS_PORT=9030 \
  #   SERVICERADAR_TEST_STARROCKS_USER=... SERVICERADAR_TEST_STARROCKS_PASSWORD=... \
  #   mix test --include external test/external/trace_table_migration_live_test.exs
  #
  # Each test creates its own database (the user needs CREATE DATABASE) named
  # `trace_parts_live_<n>` and drops it afterwards. Point it at a scratch
  # warehouse, never a deployment's. Every span is invented.

  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.TraceSummaries
  alias ServiceRadar.Analytics.StarRocks.TraceTableMigration
  alias ServiceRadar.Observability.OtelTraceSummary
  alias ServiceRadar.Observability.TelemetryIndexRead

  @moduletag :external
  @moduletag :starrocks_live
  @moduletag timeout: 1_800_000

  setup do
    {:ok, conn} = MyXQL.start_link(conn_opts())
    database = "trace_parts_live_#{System.unique_integer([:positive])}"

    query = fn sql ->
      conn |> MyXQL.query(sql, [], query_type: :text, timeout: 900_000) |> to_result()
    end

    on_exit(fn ->
      {:ok, cleanup} = MyXQL.start_link(conn_opts())
      MyXQL.query!(cleanup, "DROP DATABASE IF EXISTS #{database} FORCE", [], query_type: :text)
    end)

    {:ok, query: query, database: database}
  end

  describe "the 0047 migration" do
    test "re-derives summaries in event-time order and is a no-op once done", ctx do
      old_warehouse!(ctx)

      spans!(ctx, [
        span("a001000000000000000000000000000a", "a1", at(-3, ~T[23:00:00])),
        span("a001000000000000000000000000000a", "a2", at(-2, ~T[02:00:00]), parent: "a1"),
        span("c003000000000000000000000000000c", "c1", at(-5, ~T[01:00:00])),
        span("c003000000000000000000000000000c", "c2", at(-2, ~T[12:00:00]), parent: "c1")
      ])

      assert TraceTableMigration.run(state(ctx)) == :ok

      # The design's worked example: one row keyed by the earlier day, two
      # spans, the newer timestamp. Spans more than a day plus the horizon
      # apart get a row each.
      assert summaries(ctx) == [
               {"a001000000000000000000000000000a", day(-3), at(-2, ~T[02:00:00]), 2},
               {"c003000000000000000000000000000c", day(-5), at(-5, ~T[01:00:00]), 1},
               {"c003000000000000000000000000000c", day(-2), at(-2, ~T[12:00:00]), 1}
             ]

      assert migrated?(ctx)
      before = summaries(ctx)
      {recording, sent} = recording(ctx.query)
      assert TraceTableMigration.run(state(ctx, %{query: recording})) == :ok
      assert summaries(ctx) == before

      # A completed migration only reads: no copy, swap, rollup DDL or refresh.
      assert Enum.reject(sent.(), &read_only?/1) == []
    end

    for {label, pattern, nth} <- [
          {"the span copy", "INSERT INTO \\S+\\.otel_traces__0047", 2},
          {"the summary derivation", "INSERT INTO \\S+\\.otel_trace_summaries__0047", 1},
          {"the span and summary swaps", "SWAP WITH otel_trace_summaries__0047", 1},
          {"a rollup's CREATE and its ALTER", "^ALTER MATERIALIZED VIEW", 1},
          {"the cleanup", "^DROP TABLE IF EXISTS \\S+\\.otel_trace_summaries__0047 FORCE", 2}
        ] do
      test "a run interrupted during #{label} completes on the next run", ctx do
        old_warehouse!(ctx)

        spans!(ctx, [
          span("b002000000000000000000000000000b", "b1", at(-1, ~T[10:00:00])),
          span("b002000000000000000000000000000b", "b2", at(-1, ~T[11:05:00]), parent: "b1"),
          span("d004000000000000000000000000000d", "d1", at(-4, ~T[09:00:00]))
        ])

        failing = fail_once(ctx.query, Regex.compile!(unquote(pattern)), unquote(nth))
        assert {:error, _reason} = TraceTableMigration.run(state(ctx, %{query: failing}))
        assert TraceTableMigration.run(state(ctx)) == :ok

        assert migrated?(ctx)

        assert summaries(ctx) == [
                 {"b002000000000000000000000000000b", day(-1), at(-1, ~T[11:05:00]), 2},
                 {"d004000000000000000000000000000d", day(-4), at(-4, ~T[09:00:00]), 1}
               ]
      end
    end
  end

  describe "the summary builder" do
    setup ctx do
      old_warehouse!(ctx)
      assert TraceTableMigration.run(state(ctx)) == :ok
      :ok
    end

    test "late spans within the horizon upsert in place across midnight", ctx do
      trace = "e005000000000000000000000000000e"
      spans!(ctx, [span(trace, "s1", at(-9, ~T[23:50:00]))])
      refresh!(ctx, at(-9, ~T[23:50:00]), at(-9, ~T[23:51:00]))
      spans!(ctx, [span(trace, "s2", at(-8, ~T[00:10:00]), parent: "s1")])
      refresh!(ctx, at(-9, ~T[23:51:00]), at(-8, ~T[00:11:00]))

      assert rows_of(ctx, trace) == [{trace, day(-9), at(-8, ~T[00:10:00]), 2}]
    end

    test "a late span stamped before the row's first span joins the row", ctx do
      trace = "f006000000000000000000000000000f"
      spans!(ctx, [span(trace, "s1", at(-8, ~T[01:00:00]))])
      refresh!(ctx, at(-8, ~T[01:00:00]), at(-8, ~T[01:01:00]))
      spans!(ctx, [span(trace, "s0", at(-9, ~T[22:00:00]), created: at(-8, ~T[01:30:30]))])
      refresh!(ctx, at(-8, ~T[01:01:00]), at(-8, ~T[01:31:00]))

      assert rows_of(ctx, trace) == [{trace, day(-8), at(-8, ~T[01:00:00]), 2}]
    end

    test "unowned spans far apart become a row each; a future-stamped one does not move the key",
         ctx do
      trace = "a007000000000000000000000000000a"

      spans!(ctx, [
        span(trace, "s1", at(-7, ~T[10:00:00])),
        span(trace, "s2", at(-5, ~T[10:00:00]), parent: "s1", created: at(-7, ~T[10:00:40]))
      ])

      {recording, sent} = recording(ctx.query)
      opts = Keyword.put(builder_opts(ctx), :query, recording)

      assert {:ok, _} =
               TraceSummaries.upsert(at(-7, ~T[10:00:00]), at(-7, ~T[10:01:00]), 30, opts)

      assert rows_of(ctx, trace) == [
               {trace, day(-7), at(-7, ~T[10:00:00]), 1},
               {trace, day(-5), at(-5, ~T[10:00:00]), 1}
             ]

      # Both rows come from one write.
      assert Enum.count(sent.(), &(&1 =~ ~r/^\s*INSERT/i)) == 1
    end

    test "a row created first keeps its spans when an earlier day's row is created after it",
         ctx do
      trace = "e011000000000000000000000000000e"

      spans!(ctx, [span(trace, "t", at(-2, ~T[00:00:00]), created: at(-3, ~T[23:50:10]))])
      refresh!(ctx, at(-3, ~T[23:50:00]), at(-3, ~T[23:51:00]))
      before = refreshed_at(ctx, trace, day(-2))

      spans!(ctx, [span(trace, "m", at(-3, ~T[19:59:00]), created: at(-3, ~T[23:55:30]))])
      refresh!(ctx, at(-3, ~T[23:51:00]), at(-3, ~T[23:56:00]))

      # The Monday row's window holds the Tuesday span, but the Tuesday row
      # was created first and keeps it; that row is not rewritten.
      assert rows_of(ctx, trace) == [
               {trace, day(-3), at(-3, ~T[19:59:00]), 1},
               {trace, day(-2), at(-2, ~T[00:00:00]), 1}
             ]

      assert refreshed_at(ctx, trace, day(-2)) == before
    end

    test "a span stamped after midnight joins the row created first the day before", ctx do
      trace = "f012000000000000000000000000000f"

      spans!(ctx, [span(trace, "m", at(-3, ~T[19:59:00]), created: at(-3, ~T[20:00:00]))])
      refresh!(ctx, at(-3, ~T[19:59:30]), at(-3, ~T[20:01:00]))
      spans!(ctx, [span(trace, "t", at(-2, ~T[00:00:00]), parent: "m")])
      refresh!(ctx, at(-2, ~T[00:00:00]), at(-2, ~T[00:01:00]))

      assert rows_of(ctx, trace) == [{trace, day(-3), at(-2, ~T[00:00:00]), 2}]
    end

    test "a selected span leaves a row whose window cannot hold it untouched", ctx do
      trace = "a013000000000000000000000000000a"

      spans!(ctx, [span(trace, "f1", at(-2, ~T[10:00:00]))])
      refresh!(ctx, at(-2, ~T[10:00:00]), at(-2, ~T[10:01:00]))
      spans!(ctx, [span(trace, "m1", at(-6, ~T[10:00:00]))])
      refresh!(ctx, at(-6, ~T[10:00:00]), at(-6, ~T[10:01:00]))
      before = refreshed_at(ctx, trace, day(-2))

      spans!(ctx, [span(trace, "m2", at(-6, ~T[11:00:00]), parent: "m1")])
      refresh!(ctx, at(-6, ~T[11:00:00]), at(-6, ~T[11:01:00]))

      assert rows_of(ctx, trace) == [
               {trace, day(-6), at(-6, ~T[11:00:00]), 2},
               {trace, day(-2), at(-2, ~T[10:00:00]), 1}
             ]

      assert refreshed_at(ctx, trace, day(-2)) == before
    end

    test "a late span in two rows' windows counts in the row created first", ctx do
      trace = "b008000000000000000000000000000b"
      spans!(ctx, [span(trace, "x1", at(-6, ~T[12:00:00]))])
      refresh!(ctx, at(-6, ~T[12:00:00]), at(-6, ~T[12:01:00]))
      spans!(ctx, [span(trace, "x2", at(-5, ~T[05:00:00]), parent: "x1")])
      refresh!(ctx, at(-5, ~T[05:00:00]), at(-5, ~T[05:01:00]))

      spans!(ctx, [
        span(trace, "x3", at(-5, ~T[01:30:00]), parent: "x1", created: at(-5, ~T[05:10:30]))
      ])

      refresh!(ctx, at(-5, ~T[05:01:00]), at(-5, ~T[05:20:00]))

      # x3 at -5 01:30 lies in the windows of rows -6 and -5; -6 was created first.
      assert rows_of(ctx, trace) == [
               {trace, day(-6), at(-5, ~T[01:30:00]), 2},
               {trace, day(-5), at(-5, ~T[05:00:00]), 1}
             ]
    end

    test "a later row never takes spans from an earlier one", ctx do
      trace = "c009000000000000000000000000000c"

      spans!(ctx, [
        span(trace, "p", at(-6, ~T[21:00:00])),
        span(trace, "q", at(-5, ~T[21:00:00]), parent: "p"),
        span(trace, "r", at(-4, ~T[05:00:00]), parent: "p")
      ])

      opts = builder_opts(ctx)
      assert {:ok, _} = TraceSummaries.derive_day(Date.add(Date.utc_today(), -5), 30, opts)
      assert {:ok, _} = TraceSummaries.derive_day(Date.add(Date.utc_today(), -4), 30, opts)

      # Row -5 takes p and q (both in its window). Row -4's window also
      # holds q, which stays with row -5, created first.
      assert rows_of(ctx, trace) == [
               {trace, day(-5), at(-5, ~T[21:00:00]), 2},
               {trace, day(-4), at(-4, ~T[05:00:00]), 1}
             ]
    end

    test "the candidate floor admits a span stamped at it and not one stamped before", ctx do
      trace = "d010000000000000000000000000000d"
      spans!(ctx, [span(trace, "s1", at(-3, ~T[10:00:00]))])
      refresh!(ctx, at(-3, ~T[10:00:00]), at(-3, ~T[10:01:00]))

      # The run ending 15:01 has its floor four hours earlier, at 11:01.
      spans!(ctx, [
        span(trace, "s2", at(-3, ~T[11:00:59]), parent: "s1", created: at(-3, ~T[15:00:30])),
        span(trace, "s3", at(-3, ~T[11:01:00]), parent: "s1", created: at(-3, ~T[15:00:40]))
      ])

      refresh!(ctx, at(-3, ~T[10:01:00]), at(-3, ~T[15:01:00]))

      # s3 is selected and its row recomputed from every span it owns, s2 included.
      assert rows_of(ctx, trace) == [{trace, day(-3), at(-3, ~T[11:01:00]), 3}]
    end

    test "a span stamped before the floor and touched by no selected span has no update",
         ctx do
      trace = "d014000000000000000000000000000d"
      spans!(ctx, [span(trace, "s1", at(-3, ~T[10:00:00]))])
      refresh!(ctx, at(-3, ~T[10:00:00]), at(-3, ~T[10:01:00]))

      spans!(ctx, [
        span(trace, "s2", at(-3, ~T[11:00:59]), parent: "s1", created: at(-3, ~T[15:00:30]))
      ])

      refresh!(ctx, at(-3, ~T[10:01:00]), at(-3, ~T[15:01:00]))

      assert rows_of(ctx, trace) == [{trace, day(-3), at(-3, ~T[10:00:00]), 1}]
    end
  end

  describe "the summary JSON:API index" do
    setup ctx do
      old_warehouse!(ctx)
      assert TraceTableMigration.run(state(ctx)) == :ok

      previous_database = System.get_env("SERVICERADAR_STARROCKS_DATABASE")
      previous_config = Application.get_env(:serviceradar_core, StarRocks, [])
      System.put_env("SERVICERADAR_STARROCKS_DATABASE", ctx.database)

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.merge(previous_config, enabled: true, cutover_datasets: [])
      )

      on_exit(fn ->
        Application.put_env(:serviceradar_core, StarRocks, previous_config)

        if previous_database,
          do: System.put_env("SERVICERADAR_STARROCKS_DATABASE", previous_database),
          else: System.delete_env("SERVICERADAR_STARROCKS_DATABASE")
      end)

      :ok
    end

    test "serves each trace once, its newest row, under its trace id", ctx do
      older = "a015000000000000000000000000000a"
      other = "b016000000000000000000000000000b"

      {:ok, _} =
        ctx.query.(
          "INSERT INTO #{ctx.database}.otel_trace_summaries " <>
            "(trace_id, day, `timestamp`, span_count, error_count, refreshed_at, created_at) VALUES " <>
            Enum.map_join(
              [
                {older, day(-3), at(-3, ~T[10:00:00])},
                {older, day(-2), at(-2, ~T[10:00:00])},
                {other, day(-1), at(-1, ~T[10:00:00])}
              ],
              ", ",
              fn {trace, d, ts} ->
                "('#{trace}', '#{d} 00:00:00', #{lit(ts)}, 1, 0, #{lit(ts)}, #{lit(ts)})"
              end
            )
        )

      # Oldest first, one per page: a read that paged or sorted before keeping
      # one row per trace would return the day -3 row here.
      query =
        OtelTraceSummary
        |> Ash.Query.for_read(:api_index)
        |> Ash.Query.sort(timestamp: :asc)
        |> Ash.Query.limit(1)
        |> Ash.Query.page(count: true)
        |> Ash.Query.set_context(%{starrocks_query: ctx.query})

      assert {:ok, [row], %{full_count: 2}} =
               TelemetryIndexRead.read(
                 query,
                 :data_layer_query,
                 [table: "otel_trace_summaries"],
                 %{}
               )

      assert row.trace_id == older
      assert DateTime.compare(row.timestamp, at(-2, ~T[10:00:00])) == :eq
      assert AshJsonApi.Resource.encode_primary_key(row) == older
    end
  end

  # -- warehouse ------------------------------------------------------------

  defp old_warehouse!(ctx) do
    {:ok, _} = ctx.query.("CREATE DATABASE #{ctx.database}")
    create = Enum.find(Schema.migrations(), &(&1.version == 22))

    for statement <- create.statements, not (statement =~ ~r/^CREATE DATABASE/i) do
      {:ok, _} = ctx.query.(Schema.retarget(statement, ctx.database, 1))
    end
  end

  defp state(ctx, extra \\ %{}) do
    Map.merge(
      %{
        query: ctx.query,
        database: ctx.database,
        replication_num: 1,
        migrations: Schema.migrations(),
        retention_days: [{"otel_traces", 30}, {"otel_trace_summaries", 30}],
        still_locked: fn -> :ok end
      },
      extra
    )
  end

  defp migrated?(ctx) do
    {:ok, %{rows: layout}} =
      ctx.query.(
        "SELECT TABLE_NAME, PARTITION_KEY, SORT_KEY FROM information_schema.tables_config " <>
          "WHERE TABLE_SCHEMA = '#{ctx.database}' ORDER BY TABLE_NAME"
      )

    rollups_shipped? =
      Enum.all?(
        [
          {"traces_stats_5m", "EVERY(INTERVAL 1 MINUTE)"},
          {"spans_red_1h", "EVERY(INTERVAL 5 MINUTE)"}
        ],
        fn {view, cadence} ->
          {:ok, %{rows: [[_name, ddl | _]]}} =
            ctx.query.("SHOW CREATE MATERIALIZED VIEW #{ctx.database}.#{view}")

          {:ok, %{rows: [[active, refresh_state]]}} =
            ctx.query.(
              "SELECT IS_ACTIVE, LAST_REFRESH_STATE FROM information_schema.materialized_views " <>
                "WHERE TABLE_SCHEMA = '#{ctx.database}' AND TABLE_NAME = '#{view}'"
            )

          ddl =~ cadence and not (ddl =~ "MANUAL") and to_string(active) == "true" and
            refresh_state == "SUCCESS"
        end
      )

    layout == [
      ["otel_trace_summaries", "`day`", "`timestamp`"],
      ["otel_traces", "`timestamp`", "`timestamp`, `trace_id`"],
      ["spans_red_1h", "`day`", "`day`, `bucket`, `service_name`"],
      ["traces_stats_5m", "`day`", "`day`, `bucket`, `service_name`"]
    ] and rollups_shipped?
  end

  defp recording(query) do
    {:ok, log} = Agent.start_link(fn -> [] end)

    {fn sql ->
       Agent.update(log, &[sql | &1])
       query.(sql)
     end, fn -> log |> Agent.get(& &1) |> Enum.reverse() end}
  end

  defp read_only?(sql), do: sql =~ ~r/^\s*(SELECT|SHOW)\b/i

  defp refreshed_at(ctx, trace, day) do
    {:ok, %{rows: [[value]]}} =
      ctx.query.(
        "SELECT refreshed_at FROM #{ctx.database}.otel_trace_summaries " <>
          "WHERE trace_id = '#{trace}' AND day = '#{day} 00:00:00'"
      )

    value
  end

  defp builder_opts(ctx) do
    [
      query: ctx.query,
      spans_table: "#{ctx.database}.otel_traces",
      summaries_table: "#{ctx.database}.otel_trace_summaries"
    ]
  end

  defp refresh!(ctx, from, to) do
    assert {:ok, _written} = TraceSummaries.upsert(from, to, 30, builder_opts(ctx))
  end

  defp summaries(ctx) do
    {:ok, %{rows: rows}} =
      ctx.query.(
        "SELECT trace_id, day, `timestamp`, span_count FROM #{ctx.database}.otel_trace_summaries " <>
          "ORDER BY trace_id, day"
      )

    Enum.map(rows, fn [trace, day, ts, count] -> {trace, to_date(day), to_utc(ts), count} end)
  end

  defp rows_of(ctx, trace) do
    {:ok, %{rows: rows}} =
      ctx.query.(
        "SELECT trace_id, day, `timestamp`, span_count FROM #{ctx.database}.otel_trace_summaries " <>
          "WHERE trace_id = '#{trace}' ORDER BY day"
      )

    Enum.map(rows, fn [trace, day, ts, count] -> {trace, to_date(day), to_utc(ts), count} end)
  end

  defp spans!(ctx, spans) do
    columns =
      "trace_id, span_id, `timestamp`, parent_span_id, name, kind, start_time_unix_nano, " <>
        "end_time_unix_nano, service_name, status_code, created_at"

    {:ok, _} =
      ctx.query.(
        "INSERT INTO #{ctx.database}.otel_traces (#{columns}) VALUES #{Enum.join(spans, ", ")}"
      )
  end

  # An invented span; `created` defaults to its own timestamp plus 30 seconds.
  defp span(trace, span, ts, opts \\ []) do
    parent = if p = opts[:parent], do: "'#{p}'", else: "NULL"
    created = Keyword.get(opts, :created, DateTime.shift(ts, second: 30))
    start_ns = DateTime.to_unix(ts, :nanosecond) - 1_000_000

    "('#{trace}', '#{span}', #{lit(ts)}, #{parent}, 'op-#{span}', 1, #{start_ns}, " <>
      "#{start_ns + 1_000_000}, 'example-service', 0, #{lit(created)})"
  end

  # Fails the nth statement matching `pattern`, once.
  defp fail_once(query, pattern, nth) do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    fn sql ->
      if sql =~ pattern and Agent.get_and_update(counter, &{&1 + 1, &1 + 1}) == nth,
        do: {:error, :interrupted},
        else: query.(sql)
    end
  end

  defp at(offset, time), do: DateTime.new!(Date.add(Date.utc_today(), offset), time, "Etc/UTC")
  defp day(offset), do: Date.add(Date.utc_today(), offset)
  defp lit(%DateTime{} = t), do: "'" <> Calendar.strftime(t, "%Y-%m-%d %H:%M:%S") <> "'"

  defp to_date(%NaiveDateTime{} = value), do: NaiveDateTime.to_date(value)
  defp to_date(value), do: value |> to_string() |> String.slice(0, 10) |> Date.from_iso8601!()
  defp to_utc(%NaiveDateTime{} = value), do: DateTime.from_naive!(value, "Etc/UTC")

  defp to_utc(value),
    do: value |> to_string() |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive!("Etc/UTC")

  defp to_result({:ok, %MyXQL.Result{columns: columns, rows: rows, num_rows: num_rows}}),
    do: {:ok, %{columns: columns, rows: rows || [], num_rows: num_rows}}

  defp to_result({:error, %MyXQL.Error{message: message}}),
    do: {:error, {:starrocks_mysql, message}}

  defp to_result({:error, reason}), do: {:error, reason}

  defp conn_opts do
    [
      hostname: required_env("SERVICERADAR_TEST_STARROCKS_HOST"),
      port: String.to_integer(System.get_env("SERVICERADAR_TEST_STARROCKS_PORT", "9030")),
      username: required_env("SERVICERADAR_TEST_STARROCKS_USER"),
      password: System.get_env("SERVICERADAR_TEST_STARROCKS_PASSWORD", ""),
      pool_size: 1,
      ssl: false
    ]
  end

  defp required_env(name) do
    System.get_env(name) || raise "set #{name} to run the StarRocks live tests"
  end
end
