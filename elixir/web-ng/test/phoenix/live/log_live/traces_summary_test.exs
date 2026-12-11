defmodule ServiceRadarWebNGWeb.LogLive.TracesSummaryTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.LogLive.TracesSummary

  @moduletag :db_free

  test "counted traces show totals, the error rate, and drill-down queries" do
    html =
      render_component(&TracesSummary.traces_summary/1,
        stats: %{total: 10, error_traces: 2, slow_traces: 1},
        latency: %{
          avg_duration_ms: 12.5,
          p95_duration_ms: 40.0,
          service_count: 3,
          sample_size: 8
        },
        service_scope: nil,
        time_window: "last_24h"
      )

    assert html =~ ~s(id="traces-card-total")
    assert html =~ "Total Traces"
    assert html =~ "10"
    assert html =~ "Successful"
    assert html =~ "8"
    assert html =~ "Errors"
    assert html =~ "20.0%"
    assert html =~ "12.5ms"
    assert html =~ "40.0ms"
    assert html =~ "sample (8)"
    assert html =~ "3 services"

    assert html =~
             "/observability/traces?q=in%3Aotel_trace_summaries+sort%3Atimestamp%3Adesc+time%3Alast_24h"

    assert html =~
             "/observability/traces?q=in%3Aotel_trace_summaries+error_count%3A0+sort%3Atimestamp%3Adesc+time%3Alast_24h"

    assert html =~
             "/observability/traces?q=in%3Aotel_trace_summaries+error_count%3A%3E0+sort%3Atimestamp%3Adesc+time%3Alast_24h"
  end

  test "uncounted stats leave the count cards blank" do
    html =
      render_component(&TracesSummary.traces_summary/1,
        stats: %{total: nil, error_traces: nil, slow_traces: nil},
        latency: %{},
        service_scope: nil,
        time_window: "last_1h"
      )

    assert html =~ "—"
    refute html =~ "sample ("
  end
end
