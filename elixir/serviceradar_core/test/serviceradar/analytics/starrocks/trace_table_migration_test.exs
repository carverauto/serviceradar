defmodule ServiceRadar.Analytics.StarRocks.TraceTableMigrationTest do
  # Schema version 0047's decisions against an in-memory warehouse that keeps
  # just what the step reads: each table's layout and row count, and each
  # rollup's state. What the SQL does to real rows is
  # test/external/trace_table_migration_live_test.exs.
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.TraceLayout
  alias ServiceRadar.Analytics.StarRocks.TraceTableMigration

  @db "serviceradar"

  describe "a warehouse with trace rows" do
    test "is left on the legacy layout without a single write" do
      warehouse = warehouse(spans: 3, summaries: 1)

      assert TraceTableMigration.run(state(warehouse)) == :ok

      assert writes(warehouse) == []
      assert layouts(warehouse) == %{"otel_traces" => :legacy, "otel_trace_summaries" => :legacy}
      assert {:ok, :legacy} = TraceLayout.current(query: query(warehouse), database: @db)
    end

    test "a row in either table is enough" do
      warehouse = warehouse(spans: 0, summaries: 1)

      assert TraceTableMigration.run(state(warehouse)) == :ok
      assert writes(warehouse) == []
    end
  end

  describe "empty trace tables" do
    test "are swapped onto the partitioned layout with their rollups recreated, copying nothing" do
      warehouse = warehouse(spans: 0, summaries: 0)

      assert TraceTableMigration.run(state(warehouse)) == :ok

      assert layouts(warehouse) == %{
               "otel_traces" => :partitioned,
               "otel_trace_summaries" => :partitioned
             }

      assert {:ok, :partitioned} = TraceLayout.current(query: query(warehouse), database: @db)

      # The summary table goes first: it is what flips the layout.
      assert [summaries_swap, spans_swap] =
               Enum.filter(writes(warehouse), &(&1 =~ ~r/SWAP WITH/))

      assert summaries_swap =~ "otel_trace_summaries SWAP"
      assert spans_swap =~ "otel_traces SWAP"

      # Recreated on their shipped schedule without reading their status,
      # which a StarRocks 3.5 Frontend in its first minute does not report.
      for view <- ["traces_stats_5m", "spans_red_1h"] do
        assert %{active?: true, scheduled?: true} = rollup(warehouse, view)
      end

      refute Enum.any?(sent(warehouse), &(&1 =~ "information_schema.materialized_views"))

      # Nothing refreshes a day at a time or copies history; the only INSERT
      # carries the (empty) swapped-out span table.
      refute Enum.any?(writes(warehouse), &(&1 =~ ~r/^REFRESH/))
      carries = Enum.filter(writes(warehouse), &(&1 =~ ~r/^INSERT/))
      assert length(carries) == 2
      assert Enum.all?(carries, &(&1 =~ ~r/FROM serviceradar\.otel_traces__0047$/))
      assert tmp_tables(warehouse) == []
    end

    test "a span written between the emptiness check and the swap is carried in as just ingested" do
      warehouse =
        warehouse(
          spans: 0,
          summaries: 0,
          after_check: fn tables -> put_rows(tables, "otel_traces", 2) end
        )

      assert TraceTableMigration.run(state(warehouse)) == :ok

      assert layouts(warehouse)["otel_traces"] == :partitioned
      assert rows(warehouse, "otel_traces") == 2
      assert tmp_tables(warehouse) == []

      [carry | _] = Enum.filter(writes(warehouse), &(&1 =~ ~r/^INSERT/))
      assert carry =~ ~r/'\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{6}' AS `created_at`/
    end

    test "a run stopped after the summary swap is finished by the next, whatever arrived since" do
      warehouse = warehouse(spans: 0, summaries: 0, fail: ~r/otel_traces SWAP WITH/)

      assert {:error, :injected} = TraceTableMigration.run(state(warehouse))
      assert layouts(warehouse)["otel_trace_summaries"] == :partitioned
      # Only both swaps make the warehouse partitioned; until then the legacy
      # writer fails on the new summary table instead of writing to it.
      assert {:ok, :legacy} = TraceLayout.current(query: query(warehouse), database: @db)

      Agent.update(
        warehouse,
        &Map.merge(&1, %{fail: nil, tables: put_rows(&1.tables, "otel_traces", 4)})
      )

      assert TraceTableMigration.run(state(warehouse)) == :ok
      assert layouts(warehouse)["otel_traces"] == :partitioned
      assert rows(warehouse, "otel_traces") == 4
      assert tmp_tables(warehouse) == []
    end

    test "a run stopped before the summary swap decides again, and rows since keep the legacy layout" do
      warehouse = warehouse(spans: 0, summaries: 0, fail: ~r/otel_trace_summaries SWAP WITH/)

      assert {:error, :injected} = TraceTableMigration.run(state(warehouse))

      Agent.update(
        warehouse,
        &Map.merge(&1, %{fail: nil, tables: put_rows(&1.tables, "otel_traces", 1)})
      )

      assert TraceTableMigration.run(state(warehouse)) == :ok
      assert layouts(warehouse) == %{"otel_traces" => :legacy, "otel_trace_summaries" => :legacy}
      assert tmp_tables(warehouse) == []
    end
  end

  # -- the in-memory warehouse ------------------------------------------------

  defp warehouse(opts) do
    tables = %{
      "otel_traces" => %{layout: :legacy, rows: Keyword.fetch!(opts, :spans)},
      "otel_trace_summaries" => %{layout: :legacy, rows: Keyword.fetch!(opts, :summaries)}
    }

    views =
      Map.new(["traces_stats_5m", "spans_red_1h"], &{&1, %{active?: true, scheduled?: true}})

    {:ok, pid} =
      Agent.start_link(fn ->
        %{
          tables: tables,
          views: views,
          sent: [],
          fail: Keyword.get(opts, :fail),
          after_check: Keyword.get(opts, :after_check)
        }
      end)

    pid
  end

  defp state(warehouse) do
    %{
      query: query(warehouse),
      database: @db,
      replication_num: 1,
      migrations: Schema.migrations(),
      retention_days: [{"otel_traces", 30}],
      sleep: fn _ms -> :ok end,
      still_locked: fn -> :ok end
    }
  end

  defp query(warehouse), do: &Agent.get_and_update(warehouse, fn s -> answer(s, &1) end)

  defp answer(%{fail: fail} = s, sql) do
    s = %{s | sent: s.sent ++ [sql]}

    if fail && sql =~ fail do
      {{:error, :injected}, s}
    else
      execute(s, sql)
    end
  end

  defp execute(
         s,
         "SELECT TABLE_NAME, SORT_KEY, PRIMARY_KEY FROM information_schema.tables_config" <> where
       ) do
    names = ~r/'([a-z_0-9]+)'/ |> Regex.scan(where, capture: :all_but_first) |> List.flatten()

    rows =
      for {name, %{layout: layout}} <- s.tables, name in names do
        {sort, primary} = name |> String.split("__") |> hd() |> keys(layout)
        [name, sort, primary]
      end

    {{:ok, %{rows: rows}}, s}
  end

  defp execute(s, "SELECT 1 FROM serviceradar." <> rest) do
    [table, _] = String.split(rest, " ", parts: 2)
    rows = if rows_in(s, table) > 0, do: [[1]], else: []
    s = if table == "otel_trace_summaries" and s.after_check, do: after_check(s), else: s
    {{:ok, %{rows: rows}}, s}
  end

  defp execute(s, "SELECT COLUMN_NAME FROM information_schema.columns" <> _) do
    {{:ok, %{rows: [["trace_id"], ["span_id"], ["timestamp"], ["created_at"]]}}, s}
  end

  # A StarRocks 3.5 Frontend in its first minute lists no materialized view
  # here, even one it has just created.
  defp execute(s, "SELECT IS_ACTIVE FROM information_schema.materialized_views" <> _) do
    {{:ok, %{rows: []}}, s}
  end

  defp execute(s, sql) do
    {{:ok, %{rows: nil}}, write(s, sql)}
  end

  defp write(s, "DROP TABLE IF EXISTS serviceradar." <> rest) do
    [table | _] = String.split(rest, " ")
    %{s | tables: Map.delete(s.tables, table)}
  end

  defp write(s, "CREATE TABLE IF NOT EXISTS serviceradar." <> rest) do
    [table | _] = String.split(rest, " ")
    %{s | tables: Map.put_new(s.tables, table, %{layout: :partitioned, rows: 0})}
  end

  defp write(s, "ALTER TABLE serviceradar." <> rest) do
    [table, "SWAP", "WITH", other] = String.split(rest)
    tables = %{s.tables | table => s.tables[other], other => s.tables[table]}
    # A swap leaves the rollups over the span table inactive.
    views =
      if table == "otel_traces",
        do: Map.new(s.views, fn {view, v} -> {view, %{v | active?: false}} end),
        else: s.views

    %{s | tables: tables, views: views}
  end

  defp write(s, "INSERT INTO serviceradar.otel_traces " <> rest) do
    [_, from] = Regex.run(~r/FROM serviceradar\.(\S+)$/, rest)
    put_in(s.tables["otel_traces"].rows, max(s.tables["otel_traces"].rows, rows_in(s, from)))
  end

  defp write(s, "DROP MATERIALIZED VIEW IF EXISTS serviceradar." <> view) do
    %{s | views: Map.delete(s.views, view)}
  end

  defp write(s, "CREATE MATERIALIZED VIEW IF NOT EXISTS serviceradar." <> rest) do
    [view | _] = String.split(rest, ~r/\s/, parts: 2)
    %{s | views: Map.put(s.views, view, %{active?: true, scheduled?: false})}
  end

  defp write(s, "ALTER MATERIALIZED VIEW serviceradar." <> rest) do
    [view | _] = String.split(rest, " ", parts: 2)
    if rest =~ "EVERY", do: put_in(s.views[view].scheduled?, true), else: s
  end

  defp after_check(s), do: %{s | tables: s.after_check.(s.tables), after_check: nil}

  defp keys("otel_traces", :legacy), do: {"trace_id, timestamp", "trace_id, span_id, timestamp"}

  defp keys("otel_traces", :partitioned),
    do: {"timestamp, trace_id", "trace_id, span_id, timestamp"}

  defp keys("otel_trace_summaries", :legacy), do: {"timestamp", "trace_id"}
  defp keys("otel_trace_summaries", :partitioned), do: {"timestamp", "trace_id, day"}

  defp rows_in(s, table), do: get_in(s.tables, [table, :rows]) || 0
  defp put_rows(tables, table, n), do: put_in(tables[table].rows, n)

  defp writes(warehouse) do
    warehouse
    |> Agent.get(& &1.sent)
    |> Enum.reject(&(&1 =~ ~r/^\s*(SELECT|SHOW)\b/))
  end

  defp layouts(warehouse) do
    warehouse
    |> Agent.get(& &1.tables)
    |> Map.take(["otel_traces", "otel_trace_summaries"])
    |> Map.new(fn {table, %{layout: layout}} -> {table, layout} end)
  end

  defp rows(warehouse, table), do: Agent.get(warehouse, &rows_in(&1, table))
  defp sent(warehouse), do: Agent.get(warehouse, & &1.sent)
  defp rollup(warehouse, view), do: Agent.get(warehouse, & &1.views[view])

  defp tmp_tables(warehouse) do
    warehouse |> Agent.get(& &1.tables) |> Map.keys() |> Enum.filter(&String.contains?(&1, "__"))
  end
end
