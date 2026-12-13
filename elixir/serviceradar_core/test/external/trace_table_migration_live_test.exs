defmodule ServiceRadar.External.TraceTableMigrationLiveTest do
  @moduledoc false

  # Runs the schema migrator, the trace summary builders and the summary
  # JSON:API index against a live StarRocks warehouse, on both trace layouts:
  # the partitioned one priv/starrocks/0022 creates, and the legacy one a
  # warehouse that applied an earlier 0022 keeps, because which span lands in which summary row is StarRocks
  # SQL and nothing short of the engine checks it. Excluded by default
  # (`:external`); run with
  #
  #   SERVICERADAR_TEST_STARROCKS_HOST=127.0.0.1 SERVICERADAR_TEST_STARROCKS_PORT=9030 \
  #   SERVICERADAR_TEST_STARROCKS_USER=... SERVICERADAR_TEST_STARROCKS_PASSWORD=... \
  #   mix test --include external test/external/trace_table_migration_live_test.exs
  #
  # Each test creates its own database (the user needs CREATE DATABASE) named
  # `trace_parts_live_<n>`, points the warehouse table names at it, and drops
  # it afterwards. Point it at a scratch warehouse, never a deployment's. Every
  # span is invented.

  use ExUnit.Case, async: false

  alias Ash.Page.Offset
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.PartitionRebuild
  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.SchemaMigrator
  alias ServiceRadar.Analytics.StarRocks.TraceLayout
  alias ServiceRadar.Analytics.StarRocks.TraceSummaries
  alias ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration
  alias ServiceRadar.Analytics.StarRocks.TraceWriteGate
  alias ServiceRadar.Observability.OtelTraceSummary

  require Ash.Query

  @moduletag :external
  @moduletag :starrocks_live
  @moduletag timeout: 1_800_000

  setup do
    {:ok, conn} = MyXQL.start_link(conn_opts())
    database = "trace_parts_live_#{System.unique_integer([:positive])}"

    query = fn sql ->
      conn |> MyXQL.query(sql, [], query_type: :text, timeout: 900_000) |> to_result()
    end

    # Env.table/1 and TraceLayout name the warehouse tables in this database.
    previous_database = System.get_env("SERVICERADAR_STARROCKS_DATABASE")
    System.put_env("SERVICERADAR_STARROCKS_DATABASE", database)
    TraceLayout.forget()

    on_exit(fn ->
      if previous_database,
        do: System.put_env("SERVICERADAR_STARROCKS_DATABASE", previous_database),
        else: System.delete_env("SERVICERADAR_STARROCKS_DATABASE")

      TraceLayout.forget()
      {:ok, cleanup} = MyXQL.start_link(conn_opts())
      MyXQL.query!(cleanup, "DROP DATABASE IF EXISTS #{database} FORCE", [], query_type: :text)
    end)

    {:ok, query: query, database: database}
  end

  describe "the legacy summary builder" do
    setup ctx do
      legacy_warehouse!(ctx)
      assert layout(ctx) == :legacy
      :ok
    end

    test "a span table rebuild an earlier release left is finished without losing a span",
         ctx do
      trace = "a028000000000000000000000000000a"
      ts = lit(at(-2, ~T[10:00:00]))

      {:ok, _} =
        ctx.query.("""
        CREATE TABLE #{ctx.database}.otel_traces__rebuild (#{legacy_span_columns()})
        PRIMARY KEY (trace_id, span_id, `timestamp`)
        DISTRIBUTED BY HASH(trace_id) BUCKETS 2
        PROPERTIES ("replication_num" = "1", "enable_persistent_index" = "true")
        """)

      # The canonical table has since rewritten the shared span; the copy also
      # holds a span written during the swap.
      {:ok, _} =
        ctx.query.(
          "INSERT INTO #{ctx.database}.otel_traces (trace_id, span_id, `timestamp`, name) " <>
            "VALUES ('#{trace}', 'shared', #{ts}, 'newer')"
        )

      {:ok, _} =
        ctx.query.(
          "INSERT INTO #{ctx.database}.otel_traces__rebuild " <>
            "(trace_id, span_id, `timestamp`, name) VALUES " <>
            "('#{trace}', 'shared', #{ts}, 'older'), " <>
            "('#{trace}', 'copy-only', #{lit(at(-2, ~T[10:05:00]))}, 'during swap')"
        )

      assert :ok =
               PartitionRebuild.run(%{
                 query: ctx.query,
                 database: ctx.database,
                 replication_num: 1,
                 migrations: Schema.migrations(),
                 sleep: fn _ms -> :ok end,
                 still_locked: fn -> :ok end,
                 retention_days: [{"otel_traces", 30}]
               })

      {:ok, %{rows: rows}} =
        ctx.query.(
          "SELECT span_id, name FROM #{ctx.database}.otel_traces WHERE trace_id = '#{trace}'"
        )

      assert Map.new(rows, fn [span_id, name] -> {span_id, name} end) == %{
               "shared" => "newer",
               "copy-only" => "during swap"
             }

      assert {:ok, %{rows: []}} =
               ctx.query.(
                 "SELECT 1 FROM information_schema.tables WHERE table_schema = " <>
                   "'#{ctx.database}' AND table_name = 'otel_traces__rebuild'"
               )
    end

    test "summarizes one row per trace and prunes past the retention", ctx do
      trace = "d004000000000000000000000000000d"
      spans!(ctx, [span(trace, "s1", at(-2, ~T[10:00:00]))])
      spans!(ctx, [span(trace, "s2", at(-2, ~T[10:05:00]), parent: "s1")])
      refresh!(ctx, at(-2, ~T[09:59:00]), at(-2, ~T[10:06:00]))

      {:ok, %{rows: [[^trace, ts, 2]]}} =
        ctx.query.(
          "SELECT trace_id, `timestamp`, span_count FROM #{ctx.database}.otel_trace_summaries " <>
            "WHERE trace_id = '#{trace}'"
        )

      assert DateTime.compare(to_utc(ts), at(-2, ~T[10:05:00])) == :eq

      assert {:ok, _deleted} = TraceSummaries.expire(1, query: ctx.query)

      assert {:ok, %{rows: []}} =
               ctx.query.("SELECT 1 FROM #{ctx.database}.otel_trace_summaries")
    end
  end

  describe "the partitioned summary builder" do
    setup ctx do
      fresh_warehouse!(ctx)
      assert layout(ctx) == :partitioned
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

    test "a far-future span is summarized without reading the days in between", ctx do
      trace = "c017000000000000000000000000000c"
      other = "d018000000000000000000000000000d"

      spans!(ctx, [
        span(trace, "s1", at(-5, ~T[10:00:00])),
        span(trace, "s2", at(360, ~T[10:00:00]), parent: "s1", created: at(-5, ~T[10:00:40])),
        # A day between them that this window selects nothing on.
        span(other, "o1", at(180, ~T[10:00:00]), created: at(-30, ~T[10:00:00]))
      ])

      {recording, sent} = recording(ctx.query)
      opts = Keyword.put(builder_opts(ctx), :query, recording)

      assert {:ok, _} =
               TraceSummaries.upsert(at(-5, ~T[09:59:00]), at(-5, ~T[10:01:00]), 30, opts)

      assert rows_of(ctx, trace) == [
               {trace, day(-5), at(-5, ~T[10:00:00]), 1},
               {trace, day(360), at(360, ~T[10:00:00]), 1}
             ]

      assert [insert] = Enum.filter(sent.(), &(&1 =~ ~r/^\s*INSERT/i))

      # StarRocks' own plan for the write: its every read of the span table
      # skips the day between, so it selects at most two of its three
      # partitions. (The reads that find the dates, and the check after the
      # write, have no upper bound, so that they see a future-stamped span.)
      {:ok, %{rows: plan}} = ctx.query.("EXPLAIN " <> insert)
      plan = Enum.map_join(plan, "\n", fn [line | _] -> to_string(line) end)

      scans =
        plan
        |> String.split("OlapScanNode")
        |> Enum.filter(&(&1 =~ ~r/TABLE: otel_traces\b/))
        |> Enum.map(fn node ->
          [selected, total] =
            Regex.run(~r/partitions=(\d+)\/(\d+)/, node, capture: :all_but_first)

          {String.to_integer(selected), String.to_integer(total)}
        end)

      assert scans != []
      assert Enum.all?(scans, fn {selected, total} -> total == 3 and selected <= 2 end)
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

    test "two batches within one second keep their creation order through a later rewrite",
         ctx do
      trace = "e019000000000000000000000000000e"
      # Both batches run with the same `now`, as the migration's day replay
      # does, and are stamped a tenth of a second apart within one second.
      base = Keyword.put(builder_opts(ctx), :now, at(-1, ~T[12:00:00.500000]))

      stamp = fn micros ->
        Keyword.put(base, :created_at, at(-1, Time.new!(12, 0, 1, {micros, 6})))
      end

      spans!(ctx, [span(trace, "t", at(-2, ~T[00:00:00]), created: at(-3, ~T[23:50:10]))])

      assert {:ok, _} =
               TraceSummaries.upsert(
                 at(-3, ~T[23:50:00]),
                 at(-3, ~T[23:51:00]),
                 30,
                 stamp.(100_000)
               )

      spans!(ctx, [span(trace, "m", at(-3, ~T[19:59:00]), created: at(-3, ~T[23:55:30]))])

      assert {:ok, _} =
               TraceSummaries.upsert(
                 at(-3, ~T[23:51:00]),
                 at(-3, ~T[23:56:00]),
                 30,
                 stamp.(200_000)
               )

      # Stored to the microsecond: Tuesday's row first, Monday's after it.
      assert DateTime.compare(created_at(ctx, trace, day(-2)), at(-1, ~T[12:00:01.100000])) ==
               :eq

      assert DateTime.compare(created_at(ctx, trace, day(-3)), at(-1, ~T[12:00:01.200000])) ==
               :eq

      # A later span that arrived within H (ingested 23:57:30) and before the
      # Tuesday window's start (20:00) rewrites the Monday row; the Tuesday span, in both
      # windows, stays with the Tuesday row created first.
      spans!(ctx, [span(trace, "m2", at(-3, ~T[19:59:30]), created: at(-3, ~T[23:57:30]))])
      tuesday_refreshed = refreshed_at(ctx, trace, day(-2))
      later = at(-1, ~T[12:05:00])

      assert {:ok, _} =
               TraceSummaries.upsert(
                 at(-3, ~T[23:56:00]),
                 at(-3, ~T[23:58:00]),
                 30,
                 Keyword.put(stamp.(300_000), :now, later)
               )

      # Only the rewritten Monday row carries the later refresh.
      assert DateTime.compare(to_utc(refreshed_at(ctx, trace, day(-3))), later) == :eq
      assert refreshed_at(ctx, trace, day(-2)) == tuesday_refreshed

      assert rows_of(ctx, trace) == [
               {trace, day(-3), at(-3, ~T[19:59:30]), 2},
               {trace, day(-2), at(-2, ~T[00:00:00]), 1}
             ]

      # The rewrite kept both rows' creation stamps.
      assert DateTime.compare(created_at(ctx, trace, day(-2)), at(-1, ~T[12:00:01.100000])) ==
               :eq

      assert DateTime.compare(created_at(ctx, trace, day(-3)), at(-1, ~T[12:00:01.200000])) ==
               :eq
    end

    test "a selected span that arrives after the range is read is left out, and the run fails",
         ctx do
      selected = "a020000000000000000000000000000a"
      late = "b021000000000000000000000000000b"

      spans!(ctx, [
        span(selected, "s", at(-3, ~T[10:00:00]), created: at(-3, ~T[10:00:30])),
        span(late, "x1", at(-3, ~T[21:00:00]), created: at(-4, ~T[00:00:00]))
      ])

      # The outlier is written right after the builder reads the dates of the
      # selection: ingested inside the window, stamped on another date.
      outlier =
        span(late, "x2", at(-2, ~T[05:00:00]), parent: "x1", created: at(-3, ~T[10:00:40]))

      {:ok, written} = Agent.start_link(fn -> false end)

      query = fn sql ->
        result = ctx.query.(sql)

        if sql =~ ~r/MIN\(`timestamp`\), MAX\(`timestamp`\)/ and not Agent.get(written, & &1) do
          Agent.update(written, fn _ -> true end)
          spans!(ctx, [outlier])
        end

        result
      end

      opts = Keyword.put(builder_opts(ctx), :query, query)

      assert {:error, :trace_summaries_bounds_missed} =
               TraceSummaries.upsert(at(-3, ~T[10:00:00]), at(-3, ~T[10:01:00]), 30, opts)

      assert rows_of(ctx, selected) == [{selected, day(-3), at(-3, ~T[10:00:00]), 1}]
      assert rows_of(ctx, late) == []
    end

    # Each span below is written right after the builder reads the selection
    # and before its write, ingested inside the window. It is written, and
    # on its own fails the run, so the watermark holds.
    for {name, selected_at, from, to, outlier_at} <- [
          # An hour after the latest span read, on the date read.
          {"after the range read", {-5, ~T[10:00:00]}, {-5, ~T[10:00:00]}, {-5, ~T[10:01:00]},
           {-5, ~T[11:00:00]}},
          # Exactly at the candidate floor (its ingest time, 10:00:40, less
          # four hours), on the date read.
          {"at the candidate floor", {-5, ~T[10:00:00]}, {-5, ~T[10:00:00]}, {-5, ~T[10:01:00]},
           {-5, ~T[06:00:40]}},
          # At the candidate floor, on the date before any span read.
          {"at the candidate floor the day before", {-4, ~T[03:00:00]}, {-4, ~T[03:03:00]},
           {-4, ~T[03:04:00]}, {-5, ~T[23:03:40]}}
        ] do
      test "a selected span arriving #{name} is written and fails the run", ctx do
        selected = "a022000000000000000000000000000a"
        late = "b023000000000000000000000000000b"

        [selected_at, from, to, outlier_at] =
          Enum.map(
            unquote(Macro.escape([selected_at, from, to, outlier_at])),
            fn {offset, time} -> at(offset, time) end
          )

        spans!(ctx, [span(selected, "s", selected_at, created: DateTime.shift(from, second: 30))])
        outlier = span(late, "x", outlier_at, created: DateTime.shift(from, second: 40))
        probe = ~r/MIN\(`timestamp`\), MAX\(`timestamp`\)/
        opts = Keyword.put(builder_opts(ctx), :query, after_statement(ctx, probe, [outlier]))

        assert {:error, :trace_summaries_bounds_missed} =
                 TraceSummaries.upsert(from, to, 30, opts)

        assert rows_of(ctx, selected) == [
                 {selected, DateTime.to_date(selected_at), selected_at, 1}
               ]

        assert rows_of(ctx, late) == [{late, DateTime.to_date(outlier_at), outlier_at, 1}]
      end
    end

    # The windows the worker's runs read again: the replay overlap and the
    # retry of a failed run.

    test "an ingest time gets the same answer in its first window and in the overlap's replay",
         ctx do
      # Two equivalent pairs, ingested at 10:02: one span exactly H after its
      # timestamp, one eight minutes later than that. Each pair has its own
      # traces, so each window is judged on rows only it can write.
      first_within = "c031000000000000000000000000000c"
      first_beyond = "d031000000000000000000000000000d"
      replay_within = "c032000000000000000000000000000c"
      replay_beyond = "d032000000000000000000000000000d"

      pair = fn within, beyond ->
        [
          span(within, "s", at(-2, ~T[06:02:00]), created: at(-2, ~T[10:02:00])),
          span(beyond, "s", at(-2, ~T[05:54:00]), created: at(-2, ~T[10:02:00]))
        ]
      end

      # The first window, 09:58-10:03, read with its pair visible.
      spans!(ctx, pair.(first_within, first_beyond))
      refresh!(ctx, at(-2, ~T[09:58:00]), at(-2, ~T[10:03:00]))
      assert rows_of(ctx, first_within) == [{first_within, day(-2), at(-2, ~T[06:02:00]), 1}]
      assert rows_of(ctx, first_beyond) == []

      # The other pair is committed after that window was read; the next
      # window, 10:01-10:05, reads its ingest time again.
      spans!(ctx, pair.(replay_within, replay_beyond))
      refresh!(ctx, at(-2, ~T[10:01:00]), at(-2, ~T[10:05:00]))
      assert rows_of(ctx, replay_within) == [{replay_within, day(-2), at(-2, ~T[06:02:00]), 1}]
      assert rows_of(ctx, replay_beyond) == []
    end

    test "a window that failed on a span written after its read summarizes it when run again",
         ctx do
      selected = "a025000000000000000000000000000a"
      late = "b026000000000000000000000000000b"
      from = at(-4, ~T[03:03:00])
      # Ingested at 03:03:40, so its floor is 23:03:40 the day before.
      floor = at(-5, ~T[23:03:40])

      spans!(ctx, [span(selected, "s", at(-4, ~T[03:00:00]), created: at(-4, ~T[03:03:30]))])

      # Visible only after the write, at the floor, ingested inside the window.
      outlier = span(late, "x", floor, created: at(-4, ~T[03:03:40]))
      query = after_statement(ctx, ~r/^\s*INSERT/i, [outlier])
      opts = Keyword.put(builder_opts(ctx), :query, query)

      assert {:error, :trace_summaries_bounds_missed} =
               TraceSummaries.upsert(from, at(-4, ~T[03:04:00]), 30, opts)

      assert rows_of(ctx, late) == []

      # The worker commits no watermark for a failed run, so its retry reads
      # the same window again.
      refresh!(ctx, from, at(-4, ~T[03:04:10]))
      assert rows_of(ctx, late) == [{late, DateTime.to_date(floor), floor, 1}]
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

      # q is selected first and creates row -5, which also owns p; r then
      # creates row -4.
      refresh!(ctx, at(-5, ~T[21:00:00]), at(-5, ~T[21:01:00]))
      refresh!(ctx, at(-4, ~T[05:00:00]), at(-4, ~T[05:01:00]))

      # Row -5 takes p and q (both in its window). Row -4's window also
      # holds q, which stays with row -5, created first.
      assert rows_of(ctx, trace) == [
               {trace, day(-5), at(-5, ~T[21:00:00]), 2},
               {trace, day(-4), at(-4, ~T[05:00:00]), 1}
             ]
    end

    test "one batch of spans days apart gives every row only spans inside its window", ctx do
      trace = "c017000000000000000000000000000c"
      created = at(-6, ~T[12:00:30])

      spans!(ctx, [
        span(trace, "mon", at(-6, ~T[12:00:00]), created: created),
        span(trace, "tue", at(-5, ~T[05:00:00]), parent: "mon", created: created),
        span(trace, "wed", at(-4, ~T[01:00:00]), parent: "mon", created: created),
        span(trace, "thu", at(-3, ~T[01:00:00]), parent: "mon", created: created)
      ])

      refresh!(ctx, at(-6, ~T[12:00:00]), at(-6, ~T[12:01:00]))

      # Candidates on -6, -5, -4 and -3; each span goes to the earliest
      # candidate whose window holds it, and the -3 candidate owns nothing.
      assert rows_of(ctx, trace) == [
               {trace, day(-6), at(-6, ~T[12:00:00]), 1},
               {trace, day(-5), at(-4, ~T[01:00:00]), 2},
               {trace, day(-4), at(-3, ~T[01:00:00]), 1}
             ]

      h = TraceSummaries.horizon_seconds()

      for {_trace, row_day, ts, _count} <- rows_of(ctx, trace) do
        start = DateTime.new!(row_day, ~T[00:00:00], "Etc/UTC")
        assert DateTime.compare(ts, DateTime.shift(start, second: -h)) != :lt
        assert DateTime.before?(ts, DateTime.shift(start, second: 86_400 + h))
      end
    end

    test "the probes count a span stamped at the candidate floor and not one before it",
         ctx do
      opts = Keyword.put(builder_opts(ctx), :layout, :partitioned)
      from = at(-2, ~T[15:00:00])
      to = at(-2, ~T[15:01:00])

      spans!(ctx, [
        span("e018000000000000000000000000000e", "early", at(-2, ~T[11:00:29]),
          created: at(-2, ~T[15:00:30])
        )
      ])

      # A span's floor is four hours before its own ingest time: 11:00:30
      # here. The trailing probe is given the watermark, as the worker does.
      assert {:ok, false} = TraceSummaries.any_ingested?(from, to, opts)
      assert {:ok, false} = TraceSummaries.ingested_after?(from, from, opts)

      spans!(ctx, [
        span("f019000000000000000000000000000f", "edge", at(-2, ~T[11:00:40]),
          created: at(-2, ~T[15:00:40])
        )
      ])

      assert {:ok, true} = TraceSummaries.any_ingested?(from, to, opts)
      assert {:ok, true} = TraceSummaries.ingested_after?(from, from, opts)
    end

    test "the candidate floor admits a span stamped at it and not one stamped before", ctx do
      below = "d010000000000000000000000000000d"
      at_floor = "e010000000000000000000000000000e"

      # Each span's floor is four hours before its own ingest time.
      spans!(ctx, [
        span(below, "s", at(-3, ~T[11:00:29]), created: at(-3, ~T[15:00:30])),
        span(at_floor, "s", at(-3, ~T[11:00:40]), created: at(-3, ~T[15:00:40]))
      ])

      refresh!(ctx, at(-3, ~T[10:01:00]), at(-3, ~T[15:01:00]))

      assert rows_of(ctx, below) == []
      assert rows_of(ctx, at_floor) == [{at_floor, day(-3), at(-3, ~T[11:00:40]), 1}]
    end

    test "a span stamped before the floor and touched by no selected span has no update",
         ctx do
      trace = "d014000000000000000000000000000d"
      spans!(ctx, [span(trace, "s1", at(-3, ~T[10:00:00]))])
      refresh!(ctx, at(-3, ~T[10:00:00]), at(-3, ~T[10:01:00]))

      # Just below its floor, four hours before its ingest time (11:00:30).
      spans!(ctx, [
        span(trace, "s2", at(-3, ~T[11:00:29]), parent: "s1", created: at(-3, ~T[15:00:30]))
      ])

      refresh!(ctx, at(-3, ~T[10:01:00]), at(-3, ~T[15:01:00]))

      assert rows_of(ctx, trace) == [{trace, day(-3), at(-3, ~T[10:00:00]), 1}]
    end
  end

  defmodule RetentionSettings do
    @moduledoc false
    alias ServiceRadar.Analytics.StarRocks.Env

    def list do
      {:ok,
       Enum.map(Env.default_retention_days(), fn {dataset, seed} ->
         %{
           dataset: Atom.to_string(dataset),
           seed_days: seed,
           days: if(dataset == :traces, do: 3, else: seed),
           last_applied_status: "applied",
           last_applied_days: seed
         }
       end)}
    end

    def record_outcome(row, attrs) do
      send(self(), {:retention_outcome, row.dataset, attrs.last_applied_status})
      {:ok, Map.merge(row, attrs)}
    end
  end

  @tag :trace_retention
  test "the migrator gives a new warehouse the partitioned layout and retains both tables",
       ctx do
    assert {:ok, [_ | _]} = SchemaMigrator.migrate(migrator_opts(ctx))
    assert {:ok, []} = SchemaMigrator.migrate(migrator_opts(ctx))
    assert layout(ctx) == :partitioned
    assert retained(ctx) == %{"otel_traces" => "3", "otel_trace_summaries" => "3"}

    # Both rollups carry their shipped refresh schedule, read from the view's
    # own definition (a young Frontend lists no view in
    # information_schema.materialized_views).
    for {view, cadence} <- [
          {"traces_stats_5m", "EVERY(INTERVAL 1 MINUTE)"},
          {"spans_red_1h", "EVERY(INTERVAL 5 MINUTE)"}
        ] do
      {:ok, %{rows: [[_name, ddl | _]]}} =
        ctx.query.("SHOW CREATE MATERIALIZED VIEW #{ctx.database}.#{view}")

      assert ddl =~ cadence
      refute ddl =~ "MANUAL"
    end

    assert srql_options(ctx) == %{
             "trace_summary_horizon_seconds" => 14_400,
             "trace_layout" => "partitioned"
           }
  end

  @tag :trace_retention
  test "the migrator leaves a legacy warehouse's trace tables and spans as they are", ctx do
    legacy_warehouse!(ctx)
    trace = "e005000000000000000000000000000e"
    spans!(ctx, [span(trace, "s1", at(-1, ~T[10:00:00]))])
    before = show_create(ctx)

    # The ledger of a warehouse that applied the earlier 0022.
    ledger = "#{ctx.database}.#{SchemaMigrator.ledger_table()}"
    legacy_checksum = String.duplicate("0", 64)

    {:ok, _} =
      ctx.query.("""
      CREATE TABLE #{ledger} (
        version INT NOT NULL, name VARCHAR(255) NOT NULL, checksum VARCHAR(64) NOT NULL,
        applied_at DATETIME NOT NULL
      )
      PRIMARY KEY (version) DISTRIBUTED BY HASH(version) BUCKETS 1
      PROPERTIES ("replication_num" = "1")
      """)

    {:ok, _} =
      ctx.query.(
        "INSERT INTO #{ledger} VALUES (22, 'otel_traces', '#{legacy_checksum}', '2025-01-01 00:00:00')"
      )

    assert {:ok, applied} = SchemaMigrator.migrate(migrator_opts(ctx))
    refute 22 in applied

    assert {:ok, %{rows: [[^legacy_checksum]]}} =
             ctx.query.("SELECT checksum FROM #{ledger} WHERE version = 22")

    assert layout(ctx) == :legacy
    assert show_create(ctx) == before
    assert span_ids(ctx, trace) == ["s1"]
    # The unpartitioned summary table has no partitions to keep.
    assert retained(ctx) == %{"otel_traces" => "3", "otel_trace_summaries" => nil}
    assert srql_options(ctx)["trace_layout"] == "legacy"
  end

  describe "the summary JSON:API index" do
    setup ctx do
      previous_config = Application.get_env(:serviceradar_core, StarRocks, [])

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.merge(previous_config, enabled: true, cutover_datasets: [])
      )

      on_exit(fn -> Application.put_env(:serviceradar_core, StarRocks, previous_config) end)
      :ok
    end

    test "serves the legacy table's one row per trace, with no day", ctx do
      trace = "c003000000000000000000000000000c"
      legacy_warehouse!(ctx)
      assert layout(ctx) == :legacy

      {:ok, _} =
        ctx.query.(
          "INSERT INTO #{ctx.database}.otel_trace_summaries " <>
            "(trace_id, `timestamp`, span_count, error_count, refreshed_at) VALUES " <>
            "('#{trace}', #{lit(at(-1, ~T[10:00:00]))}, 1, 0, #{lit(at(-1, ~T[10:00:00]))})"
        )

      actor = SystemActor.system(:trace_table_migration_live_test)

      assert {:ok, %Offset{results: [row], count: 1} = page} =
               OtelTraceSummary
               |> Ash.Query.for_read(:api_index, %{}, actor: actor)
               |> Ash.Query.set_context(%{starrocks_query: ctx.query})
               |> Ash.read(actor: actor, page: [limit: 10, count: true])

      assert row.trace_id == trace
      assert row.day == nil

      body =
        %AshJsonApi.Request{
          url: "http://example.test/api/v2",
          includes_keyword: [],
          fields: %{},
          route: %{},
          domain: ServiceRadar.Observability,
          all_domains: [ServiceRadar.Observability],
          resource: OtelTraceSummary
        }
        |> AshJsonApi.Serializer.serialize_many(page, [], %{})
        |> Jason.decode!()

      assert [%{"id" => ^trace, "attributes" => %{"day" => nil}}] = body["data"]
    end

    test "serves each partitioned trace once, its newest row, under its trace id", ctx do
      fresh_warehouse!(ctx)
      assert layout(ctx) == :partitioned

      older = "a015000000000000000000000000000a"
      other = "b016000000000000000000000000000b"

      {:ok, _} =
        ctx.query.(
          "INSERT INTO #{ctx.database}.otel_trace_summaries " <>
            "(trace_id, day, `timestamp`, span_count, error_count, refreshed_at, created_at) VALUES " <>
            Enum.map_join(
              [
                {older, day(-3), at(-3, ~T[10:00:00]), 1},
                {older, day(-2), at(-2, ~T[10:00:00]), 0},
                {other, day(-1), at(-1, ~T[10:00:00]), 0}
              ],
              ", ",
              fn {trace, d, ts, errors} ->
                "('#{trace}', '#{d} 00:00:00', #{lit(ts)}, 1, #{errors}, #{lit(ts)}, #{lit(ts)})"
              end
            )
        )

      actor = SystemActor.system(:trace_table_migration_live_test)

      assert {:ok, %Offset{results: [row], count: 2} = page} =
               OtelTraceSummary
               |> Ash.Query.for_read(:api_index, %{}, actor: actor)
               |> Ash.Query.sort(timestamp: :asc)
               |> Ash.Query.set_context(%{starrocks_query: ctx.query})
               |> Ash.read(actor: actor, page: [limit: 1, count: true])

      assert row.trace_id == older

      body =
        %AshJsonApi.Request{
          url: "http://example.test/api/v2",
          includes_keyword: [],
          fields: %{},
          route: %{},
          domain: ServiceRadar.Observability,
          all_domains: [ServiceRadar.Observability],
          resource: OtelTraceSummary
        }
        |> AshJsonApi.Serializer.serialize_many(page, [], %{})
        |> Jason.decode!()

      assert [%{"id" => ^older, "attributes" => attributes}] = body["data"]
      assert {:ok, served_day, 0} = DateTime.from_iso8601(attributes["day"])
      assert DateTime.to_date(served_day) == day(-2)
      assert {:ok, served_ts, 0} = DateTime.from_iso8601(attributes["timestamp"])
      assert DateTime.compare(served_ts, at(-2, ~T[10:00:00])) == :eq

      # Only the older row has an error: the filter applies before one row per
      # trace is kept, so that row is served.
      assert {:ok, %Offset{results: [errored], count: 1}} =
               OtelTraceSummary
               |> Ash.Query.for_read(:api_index, %{}, actor: actor)
               |> Ash.Query.filter(error_count > 0)
               |> Ash.Query.set_context(%{starrocks_query: ctx.query})
               |> Ash.read(actor: actor, page: [limit: 10, count: true])

      assert errored.trace_id == older
      assert DateTime.compare(errored.timestamp, at(-3, ~T[10:00:00])) == :eq
      assert DateTime.to_date(errored.day) == day(-3)

      # A timestamp window also bounds the days read; it serves the same row.
      from = at(-2, ~T[09:00:00])
      to = at(-2, ~T[11:00:00])

      assert {:ok, %Offset{results: [windowed], count: 1}} =
               OtelTraceSummary
               |> Ash.Query.for_read(:api_index, %{}, actor: actor)
               |> Ash.Query.filter(timestamp >= ^from and timestamp <= ^to)
               |> Ash.Query.set_context(%{starrocks_query: ctx.query})
               |> Ash.read(actor: actor, page: [limit: 10, count: true])

      assert windowed.trace_id == older
      assert DateTime.to_date(windowed.day) == day(-2)
    end

    test "pages partitioned traces in one total order, ties broken by trace id", ctx do
      fresh_warehouse!(ctx)

      [a, b, c, d, e, f, g] =
        for p <- ~w(a b c d e f g), do: p <> "017000000000000000000000000000" <> p

      {:ok, _} =
        ctx.query.(
          "INSERT INTO #{ctx.database}.otel_trace_summaries " <>
            "(trace_id, day, `timestamp`, span_count, error_count, refreshed_at, created_at) VALUES " <>
            Enum.map_join(
              [
                # b and c tie on timestamp across the page boundary. d's
                # matching row is on day -3 and its newer row, outside the
                # window, on day -2, the day of c on the same page: only the
                # (trace_id, day) pair keeps that row out. g's row is on day
                # -4 with a timestamp after midnight inside the window: the
                # window's day floor is the date of its start less H, not of
                # its start. e and f, after and before the window, add
                # partitions no statement may read.
                {a, day(-2), at(-2, ~T[10:00:00])},
                {c, day(-2), at(-2, ~T[09:00:00])},
                {b, day(-2), at(-2, ~T[09:00:00])},
                {d, day(-3), at(-3, ~T[23:00:00])},
                {d, day(-2), at(-2, ~T[13:00:00])},
                {e, day(0), at(0, ~T[00:30:00])},
                {f, day(-6), at(-6, ~T[10:00:00])},
                {g, day(-4), at(-3, ~T[03:00:00])}
              ],
              ", ",
              fn {trace, on_day, ts} ->
                "('#{trace}', '#{on_day} 00:00:00', #{lit(ts)}, 1, 0, #{lit(ts)}, #{lit(ts)})"
              end
            )
        )

      actor = SystemActor.system(:trace_table_migration_live_test)
      from = at(-3, ~T[02:00:00])
      to = at(-2, ~T[12:00:00])

      {recording, sent} = recording(ctx.query)

      page = fn offset ->
        assert {:ok, %Offset{results: rows, count: 5}} =
                 OtelTraceSummary
                 |> Ash.Query.for_read(:api_index, %{}, actor: actor)
                 |> Ash.Query.filter(timestamp >= ^from and timestamp <= ^to)
                 |> Ash.Query.sort(timestamp: :desc)
                 |> Ash.Query.set_context(%{starrocks_query: recording})
                 |> Ash.read(actor: actor, page: [limit: 2, offset: offset, count: true])

        Enum.map(rows, &{&1.trace_id, DateTime.to_date(&1.day)})
      end

      assert page.(0) == [{a, day(-2)}, {b, day(-2)}]
      assert page.(2) == [{c, day(-2)}, {d, day(-3)}]
      assert page.(4) == [{g, day(-4)}]

      # StarRocks' own plan: every scan of the summary table, in the page
      # statement (the payload's included) and in its count, reads only days
      # -4 to -2 of the five, leaving out e's day after the window and f's
      # before it.
      for prefix <- ["WITH page AS", "SELECT COUNT("] do
        statement = sent.() |> Enum.filter(&String.starts_with?(&1, prefix)) |> List.last()
        {:ok, %{rows: plan}} = ctx.query.("EXPLAIN " <> statement)
        plan = Enum.map_join(plan, "\n", fn [line | _] -> to_string(line) end)

        scans =
          plan
          |> String.split("OlapScanNode")
          |> Enum.filter(&(&1 =~ ~r/TABLE: otel_trace_summaries\b/))
          |> Enum.map(fn node ->
            [selected, total] =
              Regex.run(~r/partitions=(\d+)\/(\d+)/, node, capture: :all_but_first)

            {String.to_integer(selected), String.to_integer(total)}
          end)

        assert scans != []
        assert Enum.all?(scans, fn {selected, total} -> total == 5 and selected <= 3 end)
      end
    end
  end

  describe "the online trace table migration" do
    test "converts a populated legacy warehouse online with concurrent spans and flips layout",
         ctx do
      legacy_warehouse!(ctx)
      assert layout(ctx) == :legacy

      cross_midnight = "a040000000000000000000000000000a"
      recent_trace = "b041000000000000000000000000000b"
      live_trace = "c042000000000000000000000000000c"

      # Initial legacy spans across multiple days, including a trace crossing midnight.
      spans!(ctx, [
        span(cross_midnight, "s1", at(-3, ~T[23:50:00])),
        span(cross_midnight, "s2", at(-2, ~T[00:10:00]), parent: "s1"),
        span(recent_trace, "r1", at(-1, ~T[10:00:00]))
      ])

      # Concurrent span arriving on legacy otel_traces during the hourly backfill copy.
      concurrent_span =
        span(live_trace, "l1", at(-1, ~T[10:05:00]), created: DateTime.utc_now())

      query =
        after_statement(
          ctx,
          ~r/^INSERT INTO #{ctx.database}\.otel_traces__migrate /i,
          [concurrent_span]
        )

      {:ok, wm_agent} = Agent.start_link(fn -> nil end)

      opts = [
        query: query,
        database: ctx.database,
        replication_num: 1,
        retention_days: 7,
        throttle_ms: 0,
        try_lock: fn fun -> fun.(fn -> :ok end) end,
        with_summary_lock: fn fun ->
          fun.(fn wm ->
            Agent.update(wm_agent, fn _ -> wm end)
            {:ok, wm}
          end)
        end,
        write_gate: %{
          pause_cluster: fn ms -> TraceWriteGate.pause_cluster(ms, nodes: [node()]) end,
          drain_cluster: fn ms -> TraceWriteGate.drain_cluster(ms, nodes: [node()]) end,
          resume_cluster: fn -> TraceWriteGate.resume_cluster(nodes: [node()]) end
        }
      ]

      assert {:ok, :migrated} = TraceTableOnlineMigration.run(opts)
      assert layout(ctx) == :partitioned
      refute TraceWriteGate.paused?()
      assert %DateTime{} = Agent.get(wm_agent, & &1)

      # Every span — initial and concurrent during backfill — survived the swap.
      assert span_ids(ctx, cross_midnight) == ["s1", "s2"]
      assert span_ids(ctx, recent_trace) == ["r1"]
      assert span_ids(ctx, live_trace) == ["l1"]

      # Partitioned summaries derived ascending by day preserve cross-midnight ownership.
      assert rows_of(ctx, cross_midnight) == [
               {cross_midnight, day(-3), at(-2, ~T[00:10:00]), 2}
             ]

      assert rows_of(ctx, recent_trace) == [{recent_trace, day(-1), at(-1, ~T[10:00:00]), 1}]
      assert rows_of(ctx, live_trace) == [{live_trace, day(-1), at(-1, ~T[10:05:00]), 1}]

      # Both rollups recreated with their shipped async refresh cadences.
      for {view, cadence} <- [
            {"traces_stats_5m", "EVERY(INTERVAL 1 MINUTE)"},
            {"spans_red_1h", "EVERY(INTERVAL 5 MINUTE)"}
          ] do
        {:ok, %{rows: [[_name, ddl | _]]}} =
          ctx.query.("SHOW CREATE MATERIALIZED VIEW #{ctx.database}.#{view}")

        assert ddl =~ cadence
        refute ddl =~ "MANUAL"
      end

      # Staging tables dropped and retention applied to otel_trace_summaries.
      assert {:ok, %{rows: []}} =
               ctx.query.(
                 "SELECT table_name FROM information_schema.tables " <>
                   "WHERE table_schema = '#{ctx.database}' " <>
                   "AND table_name IN ('otel_traces__migrate', 'otel_trace_summaries__migrate')"
               )

      {:ok, %{rows: [[_t, summaries_ddl | _]]}} =
        ctx.query.("SHOW CREATE TABLE #{ctx.database}.otel_trace_summaries")

      assert summaries_ddl =~ ~s("partition_live_number" = "7")

      # Re-running against the now-partitioned warehouse is a no-op.
      assert {:ok, :already_partitioned} =
               TraceTableOnlineMigration.run(Keyword.put(opts, :query, ctx.query))
    end
  end

  # The warehouse transport, writing `spans` right after the first statement
  # that matches `pattern`.
  defp after_statement(ctx, pattern, spans) do
    {:ok, written} = Agent.start_link(fn -> false end)

    fn sql ->
      result = ctx.query.(sql)

      if sql =~ pattern and not Agent.get(written, & &1) do
        Agent.update(written, fn _ -> true end)
        spans!(ctx, spans)
      end

      result
    end
  end

  # The legacy span table's columns, as the earlier 0022 created them.
  defp legacy_span_columns do
    text = "VARCHAR(1048576)"

    """
    trace_id VARCHAR(32) NOT NULL, span_id VARCHAR(16) NOT NULL,
    `timestamp` DATETIME NOT NULL, parent_span_id VARCHAR(16), trace_state #{text},
    name #{text}, kind INT, start_time_unix_nano BIGINT, end_time_unix_nano BIGINT,
    service_name #{text}, service_version #{text}, service_instance #{text},
    service_namespace #{text}, deployment_environment #{text}, scope_name #{text},
    scope_version #{text}, scope_attributes #{text}, status_code INT,
    status_message #{text}, attributes #{text}, resource_attributes #{text},
    events #{text}, links #{text}, dropped_attributes_count INT,
    dropped_events_count INT, dropped_links_count INT, created_at DATETIME,
    ingest_identity #{text}, ingest_agent_id #{text}, ingest_partition #{text}
    """
  end

  # A new warehouse: this release's 0022.
  defp fresh_warehouse!(ctx) do
    {:ok, _} = ctx.query.("CREATE DATABASE #{ctx.database}")
    create = Enum.find(Schema.migrations(), &(&1.version == 22))

    for statement <- create.statements, not (statement =~ ~r/^CREATE DATABASE/i) do
      {:ok, _} = ctx.query.(Schema.retarget(statement, ctx.database, 1))
    end
  end

  # A warehouse that applied 0022 before it shipped the partitioned layout:
  # its trace tables as that version created them.
  defp legacy_warehouse!(ctx) do
    {:ok, _} = ctx.query.("CREATE DATABASE #{ctx.database}")
    text = "VARCHAR(1048576)"

    {:ok, _} =
      ctx.query.("""
      CREATE TABLE #{ctx.database}.otel_traces (#{legacy_span_columns()})
      PRIMARY KEY (trace_id, span_id, `timestamp`)
      PARTITION BY date_trunc('day', `timestamp`)
      DISTRIBUTED BY HASH(trace_id) BUCKETS 2
      ORDER BY (trace_id, `timestamp`)
      PROPERTIES ("replication_num" = "1", "enable_persistent_index" = "true",
                  "partition_live_number" = "365")
      """)

    {:ok, _} =
      ctx.query.("""
      CREATE TABLE #{ctx.database}.otel_trace_summaries (
        trace_id VARCHAR(32) NOT NULL, `timestamp` DATETIME, root_span_id VARCHAR(16),
        root_span_name #{text}, root_service_name #{text}, root_service_namespace #{text},
        deployment_environment #{text}, root_span_kind INT, start_time_unix_nano BIGINT,
        end_time_unix_nano BIGINT, duration_ms DOUBLE, status_code INT,
        status_message #{text}, service_set ARRAY<VARCHAR(1024)>, span_count BIGINT,
        error_count BIGINT, refreshed_at DATETIME
      )
      PRIMARY KEY (trace_id)
      DISTRIBUTED BY HASH(trace_id) BUCKETS 8
      ORDER BY (`timestamp`)
      PROPERTIES ("replication_num" = "1", "enable_persistent_index" = "true",
                  "bloom_filter_columns" = "trace_id")
      """)

    # 0022's two rollups, whose definitions this release did not change.
    rollups =
      Schema.migrations()
      |> Enum.find(&(&1.version == 22))
      |> Map.fetch!(:statements)
      |> Enum.filter(&(&1 =~ ~r/^CREATE MATERIALIZED VIEW/i))

    assert length(rollups) == 2

    for statement <- rollups do
      {:ok, _} = ctx.query.(Schema.retarget(statement, ctx.database, 1))
    end
  end

  # TraceSummaries.srql_options/0 reads the layout through the application's
  # warehouse transport, pointed here at this test's database.
  defp srql_options(ctx) do
    previous = Application.get_env(:serviceradar_core, StarRocks, [])
    Application.put_env(:serviceradar_core, StarRocks, Keyword.put(previous, :mysql, ctx.query))
    TraceLayout.forget()

    try do
      TraceSummaries.srql_options()
    after
      Application.put_env(:serviceradar_core, StarRocks, previous)
      TraceLayout.forget()
    end
  end

  defp layout(ctx) do
    {:ok, layout} = TraceLayout.current(query: ctx.query)
    layout
  end

  defp show_create(ctx) do
    for table <- ["otel_traces", "otel_trace_summaries"] do
      {:ok, %{rows: [[_name, ddl | _]]}} =
        ctx.query.("SHOW CREATE TABLE #{ctx.database}.#{table}")

      ddl
    end
  end

  defp migrator_opts(ctx) do
    [
      query: ctx.query,
      database: ctx.database,
      replication_num: 1,
      retention_days:
        StarRocks.Retention.days_by_table(retention_days: StarRocks.Env.default_retention_days()),
      try_lock: fn fun -> fun.(fn -> :ok end) end,
      workload_groups: fn _query -> :ok end
    ]
  end

  # Applies the stored retention (traces kept 3 days) and returns each trace
  # table's partition_live_number, nil where it has none.
  defp retained(ctx) do
    assert {:ok, _} = ctx.query.("USE #{ctx.database}")

    assert :ok =
             StarRocks.Retention.reconcile(
               query: ctx.query,
               store: RetentionSettings,
               seeds: StarRocks.Env.default_retention_days()
             )

    assert_received {:retention_outcome, "traces", "applied"}

    Map.new(["otel_traces", "otel_trace_summaries"], fn table ->
      {:ok, %{rows: [[_table, ddl]]}} = ctx.query.("SHOW CREATE TABLE #{table}")
      value = Regex.run(~r/"partition_live_number" = "(\d+)"/, ddl, capture: :all_but_first)
      {table, value && hd(value)}
    end)
  end

  defp recording(query) do
    {:ok, log} = Agent.start_link(fn -> [] end)

    {
      fn sql ->
        Agent.update(log, &[sql | &1])
        query.(sql)
      end,
      # -- warehouse ------------------------------------------------------------
      fn -> log |> Agent.get(& &1) |> Enum.reverse() end
    }
  end

  defp created_at(ctx, trace, day) do
    {:ok, %{rows: [[value]]}} =
      ctx.query.(
        "SELECT created_at FROM #{ctx.database}.otel_trace_summaries " <>
          "WHERE trace_id = '#{trace}' AND day = '#{day} 00:00:00'"
      )

    to_utc(value)
  end

  defp refreshed_at(ctx, trace, day) do
    {:ok, %{rows: [[value]]}} =
      ctx.query.(
        "SELECT refreshed_at FROM #{ctx.database}.otel_trace_summaries " <>
          "WHERE trace_id = '#{trace}' AND day = '#{day} 00:00:00'"
      )

    value
  end

  defp builder_opts(ctx), do: [query: ctx.query]

  defp refresh!(ctx, from, to) do
    assert {:ok, _written} = TraceSummaries.upsert(from, to, 30, builder_opts(ctx))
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

  defp span_ids(ctx, trace) do
    {:ok, %{rows: rows}} =
      ctx.query.(
        "SELECT span_id FROM #{ctx.database}.otel_traces WHERE trace_id = '#{trace}' " <>
          "ORDER BY span_id"
      )

    Enum.map(rows, fn [id] -> id end)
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
