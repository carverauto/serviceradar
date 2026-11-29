defmodule ServiceRadar.External.TraceTableMigrationLiveTest do
  @moduledoc false

  # Runs schema version 0047 (TraceTableMigration), the trace summary builders
  # and the summary JSON:API index against a live StarRocks warehouse, on both
  # trace layouts, because which span lands in which summary row is StarRocks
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
  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.SchemaMigrator
  alias ServiceRadar.Analytics.StarRocks.TraceLayout
  alias ServiceRadar.Analytics.StarRocks.TraceSummaries
  alias ServiceRadar.Analytics.StarRocks.TraceTableMigration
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

  describe "the 0047 migration" do
    test "a warehouse with trace data is left on the legacy layout, without one write", ctx do
      old_warehouse!(ctx)
      spans!(ctx, [span("a001000000000000000000000000000a", "a1", at(-3, ~T[23:00:00]))])
      before = show_create(ctx)

      {recording, sent} = recording(ctx.query)
      assert TraceTableMigration.run(state(ctx, %{query: recording})) == :ok

      assert Enum.reject(sent.(), &read_only?/1) == []
      assert show_create(ctx) == before
      assert layout(ctx) == :legacy
    end

    test "empty trace tables become partitioned, with both rollups on their shipped schedule",
         ctx do
      old_warehouse!(ctx)

      {recording, sent} = recording(ctx.query)
      assert TraceTableMigration.run(state(ctx, %{query: recording})) == :ok

      # No history is copied and no rollup is refreshed a day at a time.
      refute Enum.any?(sent.(), &(&1 =~ ~r/^REFRESH|date_trunc\('hour'/))
      assert layout(ctx) == :partitioned
      assert migrated?(ctx)

      # A completed migration only reads.
      {recording, sent} = recording(ctx.query)
      assert TraceTableMigration.run(state(ctx, %{query: recording})) == :ok
      assert Enum.reject(sent.(), &read_only?/1) == []
    end

    test "a span written between the emptiness check and the swap is kept and summarized",
         ctx do
      old_warehouse!(ctx)
      trace = "b002000000000000000000000000000b"
      stamped = DateTime.utc_now() |> DateTime.shift(minute: -1) |> DateTime.truncate(:second)

      # The span lands in the legacy table right after the step finds it empty.
      racing =
        after_once(ctx.query, ~r/^SELECT 1 FROM \S+\.otel_trace_summaries LIMIT 1$/, fn ->
          spans!(ctx, [span(trace, "s1", stamped, created: stamped)])
        end)

      started = DateTime.truncate(DateTime.utc_now(), :second)
      assert TraceTableMigration.run(state(ctx, %{query: racing})) == :ok
      assert migrated?(ctx)
      assert span_ids(ctx, trace) == ["s1"]

      # Carried as just ingested, so the next refresh window summarizes it.
      {:ok, %{rows: [[created]]}} =
        ctx.query.(
          "SELECT created_at FROM #{ctx.database}.otel_traces WHERE trace_id = '#{trace}'"
        )

      assert DateTime.compare(to_utc(created), started) != :lt

      refresh!(
        ctx,
        DateTime.shift(started, second: -1),
        DateTime.shift(DateTime.utc_now(), second: 1)
      )

      assert [{^trace, _day, _ts, 1}] = rows_of(ctx, trace)
    end
  end

  describe "the legacy summary builder" do
    setup ctx do
      old_warehouse!(ctx)
      spans!(ctx, [span("0000000000000000000000000000000f", "seed", at(-9, ~T[00:00:00]))])
      assert TraceTableMigration.run(state(ctx)) == :ok
      assert layout(ctx) == :legacy
      :ok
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
      old_warehouse!(ctx)
      assert TraceTableMigration.run(state(ctx)) == :ok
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

      # A later span between the batch floor (19:58) and the Tuesday window's
      # start (20:00) rewrites the Monday row; the Tuesday span, in both
      # windows, stays with the Tuesday row created first.
      spans!(ctx, [span(trace, "m2", at(-3, ~T[19:59:30]), created: at(-3, ~T[23:57:30]))])

      assert {:ok, _} =
               TraceSummaries.upsert(
                 at(-3, ~T[23:56:00]),
                 at(-3, ~T[23:58:00]),
                 30,
                 stamp.(300_000)
               )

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

      # The outlier is written right after the builder reads the range of the
      # selection: ingested inside the window, stamped past its windows.
      outlier =
        span(late, "x2", at(-2, ~T[05:00:00]), parent: "x1", created: at(-3, ~T[10:00:40]))

      {:ok, written} = Agent.start_link(fn -> false end)

      query = fn sql ->
        result = ctx.query.(sql)

        if sql =~ ~r/MAX\(`timestamp`\), COUNT\(\*\)/ and not Agent.get(written, & &1) do
          Agent.update(written, fn _ -> true end)
          spans!(ctx, [outlier])
        end

        result
      end

      opts = Keyword.put(builder_opts(ctx), :query, query)

      assert {:error, {:trace_summaries_bounds_missed, 1}} =
               TraceSummaries.upsert(at(-3, ~T[10:00:00]), at(-3, ~T[10:01:00]), 30, opts)

      assert rows_of(ctx, selected) == [{selected, day(-3), at(-3, ~T[10:00:00]), 1}]
      assert rows_of(ctx, late) == []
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
      opts = builder_opts(ctx)
      from = at(-2, ~T[15:00:00])
      to = at(-2, ~T[15:01:00])
      old_watermark = at(-5, ~T[00:00:00])

      spans!(ctx, [
        span("e018000000000000000000000000000e", "early", at(-2, ~T[11:00:59]),
          created: at(-2, ~T[15:00:30])
        )
      ])

      # The floor is four hours before the window's end, 11:01, whatever the watermark.
      assert {:ok, false} = TraceSummaries.any_ingested?(from, to, opts)
      assert {:ok, false} = TraceSummaries.ingested_after?(old_watermark, to, opts)
      assert {:ok, nil} = TraceSummaries.max_ingested_at(from, to, opts)

      spans!(ctx, [
        span("e018000000000000000000000000000e", "edge", at(-2, ~T[11:01:00]),
          created: at(-2, ~T[15:00:40])
        )
      ])

      assert {:ok, true} = TraceSummaries.any_ingested?(from, to, opts)
      assert {:ok, true} = TraceSummaries.ingested_after?(old_watermark, to, opts)
      assert {:ok, newest} = TraceSummaries.max_ingested_at(from, to, opts)
      assert DateTime.compare(newest, at(-2, ~T[15:00:40])) == :eq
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
  test "the migrator puts an empty warehouse on the partitioned layout and retains both tables",
       ctx do
    assert {:ok, versions} = SchemaMigrator.migrate(migrator_opts(ctx))
    assert 47 in versions
    assert {:ok, []} = SchemaMigrator.migrate(migrator_opts(ctx))
    assert layout(ctx) == :partitioned
    assert retained(ctx) == %{"otel_traces" => "3", "otel_trace_summaries" => "3"}

    assert TraceSummaries.srql_options() == %{
             "trace_summary_horizon_seconds" => 14_400,
             "trace_layout" => "partitioned"
           }
  end

  @tag :trace_retention
  test "the migrator records 0047 on a warehouse with spans and leaves it legacy", ctx do
    before_0047 = Enum.reject(Schema.migrations(), &(&1.version == 47))
    assert {:ok, _} = SchemaMigrator.migrate(migrator_opts(ctx, migrations: before_0047))
    spans!(ctx, [span("e005000000000000000000000000000e", "s1", at(-1, ~T[10:00:00]))])

    assert {:ok, [47]} = SchemaMigrator.migrate(migrator_opts(ctx))
    assert layout(ctx) == :legacy
    # The unpartitioned summary table has no partitions to keep.
    assert retained(ctx) == %{"otel_traces" => "3", "otel_trace_summaries" => nil}
    assert TraceSummaries.srql_options()["trace_layout"] == "legacy"
  end

  describe "the summary JSON:API index" do
    setup ctx do
      old_warehouse!(ctx)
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
      spans!(ctx, [span("0000000000000000000000000000000f", "seed", at(-9, ~T[00:00:00]))])
      assert TraceTableMigration.run(state(ctx)) == :ok
      assert layout(ctx) == :legacy

      {:ok, _} =
        ctx.query.(
          "INSERT INTO #{ctx.database}.otel_trace_summaries " <>
            "(trace_id, `timestamp`, span_count, error_count, refreshed_at) VALUES " <>
            "('#{trace}', #{lit(at(-1, ~T[10:00:00]))}, 1, 0, #{lit(at(-1, ~T[10:00:00]))})"
        )

      actor = SystemActor.system(:trace_table_migration_live_test)

      assert {:ok, %Offset{results: [row], count: 1}} =
               OtelTraceSummary
               |> Ash.Query.for_read(:api_index, %{}, actor: actor)
               |> Ash.Query.set_context(%{starrocks_query: ctx.query})
               |> Ash.read(actor: actor, page: [limit: 10, count: true])

      assert row.trace_id == trace
      assert row.day == nil
    end

    test "serves each partitioned trace once, its newest row, under its trace id", ctx do
      assert TraceTableMigration.run(state(ctx)) == :ok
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
    end
  end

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
        retention_days: [{"otel_traces", 30}],
        sleep: fn _ms -> :ok end,
        still_locked: fn -> :ok end
      },
      extra
    )
  end

  # Both tables on the partitioned layout, no `__0047` table left, and both
  # rollups active on their shipped schedule.
  defp migrated?(ctx) do
    {:ok, tables} =
      TraceLayout.tables(ctx.query, ctx.database, [
        "otel_traces",
        "otel_trace_summaries",
        "otel_traces__0047",
        "otel_trace_summaries__0047"
      ])

    rollups_shipped? =
      Enum.all?(
        [
          {"traces_stats_5m", "EVERY(INTERVAL 1 MINUTE)"},
          {"spans_red_1h", "EVERY(INTERVAL 5 MINUTE)"}
        ],
        fn {view, cadence} ->
          {:ok, %{rows: [[_name, ddl | _]]}} =
            ctx.query.("SHOW CREATE MATERIALIZED VIEW #{ctx.database}.#{view}")

          {:ok, %{rows: [[active]]}} =
            ctx.query.(
              "SELECT IS_ACTIVE FROM information_schema.materialized_views " <>
                "WHERE TABLE_SCHEMA = '#{ctx.database}' AND TABLE_NAME = '#{view}'"
            )

          ddl =~ cadence and not (ddl =~ "MANUAL") and to_string(active) == "true"
        end
      )

    tables == %{"otel_traces" => :partitioned, "otel_trace_summaries" => :partitioned} and
      rollups_shipped?
  end

  defp layout(ctx) do
    {:ok, layout} = TraceLayout.current(query: ctx.query, database: ctx.database)
    layout
  end

  defp show_create(ctx) do
    for table <- ["otel_traces", "otel_trace_summaries"] do
      {:ok, %{rows: [[_name, ddl | _]]}} =
        ctx.query.("SHOW CREATE TABLE #{ctx.database}.#{table}")

      ddl
    end
  end

  defp migrator_opts(ctx, extra \\ []) do
    Keyword.merge(
      [
        query: ctx.query,
        database: ctx.database,
        replication_num: 1,
        retention_days:
          StarRocks.Retention.days_by_table(
            retention_days: StarRocks.Env.default_retention_days()
          ),
        try_lock: fn fun -> fun.(fn -> :ok end) end,
        workload_groups: fn _query -> :ok end
      ],
      extra
    )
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

  # Runs `fun` once, right after the first statement matching `pattern`.
  defp after_once(query, pattern, fun) do
    {:ok, done} = Agent.start_link(fn -> false end)

    fn sql ->
      result = query.(sql)
      if sql =~ pattern and not Agent.get_and_update(done, &{&1, true}), do: fun.()
      result
    end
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

  defp read_only?(sql), do: sql =~ ~r/^\s*(SELECT|SHOW)\b/i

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
