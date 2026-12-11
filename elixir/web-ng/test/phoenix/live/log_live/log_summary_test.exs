defmodule ServiceRadarWebNGWeb.LogLive.LogSummaryTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.LogLive.LogSummary
  alias ServiceRadarWebNGWeb.Stats.Query, as: StatsQuery

  @moduletag :db_free

  test "level cards show counts, shares, and severity drill-downs" do
    html =
      render_component(&LogSummary.log_summary/1,
        summary: %{total: 10, fatal: 2, error: 3, warning: 1, info: 4, debug: 0},
        service_scope: nil
      )

    assert html =~ ~s(id="logs-level-summary")
    assert html =~ "Log Level Breakdown"
    assert html =~ "10"
    assert html =~ "total (24h)"
    assert html =~ "Fatal"
    assert html =~ "20%"
    assert html =~ "30%"
    assert html =~ "All Logs"

    errors =
      StatsQuery.logs_severity_data_query([:fatal, :error], service_name: nil)

    fatal = StatsQuery.logs_severity_data_query(:fatal, service_name: nil)

    assert html =~ "/observability/logs?" <> URI.encode_query(%{q: errors})
    assert html =~ "/observability/logs?" <> URI.encode_query(%{q: fatal})
  end

  test "an empty window shows zero shares" do
    html =
      render_component(&LogSummary.log_summary/1,
        summary: %{total: 0, fatal: 0, error: 0, warning: 0, info: 0, debug: 0},
        service_scope: nil
      )

    assert html =~ "0%"
    refute html =~ "100%"
  end
end
