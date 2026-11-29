defmodule ServiceRadarWebNGWeb.StatsTraceRollupStarRocksTest do
  # With the warehouse enabled, spans, trace summaries and the trace rollup are
  # stored there only, so the rollup health card must read them there: the CNPG
  # relations stop receiving rows at the switch and would report a growing lag.
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadarWebNGWeb.Stats

  @moduletag :db_free

  setup do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])
    Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, true))
    on_exit(fn -> Application.put_env(:serviceradar_core, StarRocks, prev) end)
  end

  defp warehouse(marks) do
    test = self()

    fn sql ->
      send(test, {:sql, sql})

      Enum.find_value(marks, {:error, :unexpected_sql}, fn {table, reply} ->
        if sql =~ "serviceradar.#{table} ", do: reply
      end)
    end
  end

  test "reads the latest span, summary and rollup marks from the warehouse" do
    query =
      warehouse([
        {"otel_traces", {:ok, %{rows: [[~N[2026-01-15 10:00:00]]]}}},
        {"otel_trace_summaries", {:ok, %{rows: [["2026-01-15 09:59:30"]]}}},
        {"traces_stats_5m", {:ok, %{rows: [[~N[2026-01-15 09:55:00]]]}}}
      ])

    day_before = Date.add(Date.utc_today(), -1)
    status = Stats.trace_rollup_status(query: query)
    day_after = Date.add(Date.utc_today(), -1)

    assert status.healthy?
    assert status.raw_latest_timestamp == ~U[2026-01-15 10:00:00Z]
    assert status.summary_latest_timestamp == ~U[2026-01-15 09:59:30Z]
    assert status.rollup_latest_bucket == ~U[2026-01-15 09:55:00Z]

    probes =
      for _probe <- 1..3 do
        assert_received {:sql, sql}
        # A top-1 read, not MAX: MAX scans every row in the window.
        assert [_, column, table] =
                 Regex.run(
                   ~r/\ASELECT `(\w+)` FROM serviceradar\.(\w+) .* ORDER BY `\1` DESC LIMIT 1\z/s,
                   sql
                 )

        refute sql =~ "MAX("
        refute sql =~ "NOW()"
        refute sql =~ "platform."
        {table, column, sql}
      end

    assert probes |> Enum.map(&Tuple.delete_at(&1, 2)) |> Enum.sort() == [
             {"otel_trace_summaries", "timestamp"},
             {"otel_traces", "timestamp"},
             {"traces_stats_5m", "bucket"}
           ]

    probes = Enum.map(probes, &elem(&1, 2))

    # traces_stats_5m is partitioned on `day`; a `bucket`-only cutoff scans
    # every partition the view holds. The raw tables partition on `timestamp`.
    {rollup, raw} = Enum.split_with(probes, &(&1 =~ "traces_stats_5m"))
    assert [rollup_sql] = rollup
    assert [_, rollup_day] = Regex.run(~r/`day` >= '(\d{4}-\d{2}-\d{2}) 00:00:00'/, rollup_sql)
    assert rollup_day in Enum.map([day_before, day_after], &Date.to_iso8601/1)
    refute Enum.any?(raw, &(&1 =~ "`day`"))
  end

  test "reports a lagging summary table when all probes succeed" do
    query =
      warehouse([
        {"otel_traces", {:ok, %{rows: [[~N[2026-01-15 10:00:00]]]}}},
        {"otel_trace_summaries", {:ok, %{rows: [[~N[2026-01-15 08:00:00]]]}}},
        {"traces_stats_5m", {:ok, %{rows: [[~N[2026-01-15 09:55:00]]]}}}
      ])

    status = Stats.trace_rollup_status(query: query, stale_threshold_seconds: 1_800)

    refute status.healthy?
    assert status.traces_rollup_present?
    assert status.summary_lag_seconds == 7_200
    assert Enum.any?(status.messages, &(&1 =~ "Trace summaries lag raw traces"))
  end

  test "reports a probe error as unknown health, not a missing relation" do
    query =
      warehouse([
        {"otel_traces", {:ok, %{rows: [[~N[2026-01-15 10:00:00]]]}}},
        {"otel_trace_summaries", {:ok, %{rows: [[~N[2026-01-15 09:59:30]]]}}},
        {"traces_stats_5m", {:error, {:starrocks_mysql, "Unknown table"}}}
      ])

    status = Stats.trace_rollup_status(query: query)

    assert status == Stats.empty_trace_rollup_status()
    assert status.healthy?
    assert status.messages == []
  end
end
