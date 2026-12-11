defmodule ServiceRadarWebNGWeb.LogLive.TracesSummaryTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.LogLive.TracesSummary

  @moduletag :db_free

  test "counted traces show totals, the error rate, and drill-down queries" do
    document =
      (&TracesSummary.traces_summary/1)
      |> render_component(
        stats: %{total: 10, error_traces: 2},
        latency: %{
          avg_duration_ms: 12.5,
          p95_duration_ms: 40.0,
          service_count: 3,
          sample_size: 8
        },
        service_scope: nil,
        time_window: "last_24h"
      )
      |> LazyHTML.from_fragment()

    assert card_text(document, "traces-card-total") =~ ~r/Total Traces\s+10\b/
    assert card_text(document, "traces-card-successful") =~ ~r/Successful\s+8\b/
    assert card_text(document, "traces-card-errors") =~ ~r/Errors\s+2\b/
    assert card_text(document, "traces-card-error-rate") =~ ~r/Error Rate\s+20\.0%/

    assert card_text(document, "traces-card-avg-duration") =~
             ~r/Avg Duration\s+12\.5ms\s+sample \(8\)/

    assert card_text(document, "traces-card-p95-duration") =~
             ~r/P95 Duration\s+40\.0ms\s+3 services/

    all = "in%3Aotel_trace_summaries+sort%3Atimestamp%3Adesc+time%3Alast_24h"
    ok = "in%3Aotel_trace_summaries+error_count%3A0+sort%3Atimestamp%3Adesc+time%3Alast_24h"
    error = "in%3Aotel_trace_summaries+error_count%3A%3E0+sort%3Atimestamp%3Adesc+time%3Alast_24h"

    assert card_href(document, "traces-card-total") == "/observability/traces?q=#{all}"
    assert card_href(document, "traces-card-successful") == "/observability/traces?q=#{ok}"
    assert card_href(document, "traces-card-errors") == "/observability/traces?q=#{error}"
    assert card_href(document, "traces-card-error-rate") == "/observability/traces?q=#{error}"
  end

  test "uncounted stats leave the count cards blank" do
    document =
      (&TracesSummary.traces_summary/1)
      |> render_component(
        stats: %{total: nil, error_traces: nil},
        latency: %{},
        service_scope: nil,
        time_window: "last_1h"
      )
      |> LazyHTML.from_fragment()

    for {id, title} <- [
          {"traces-card-total", "Total Traces"},
          {"traces-card-successful", "Successful"},
          {"traces-card-errors", "Errors"},
          {"traces-card-error-rate", "Error Rate"}
        ] do
      assert card_text(document, id) =~ ~r/^#{title}\s+—$/
    end

    refute card_text(document, "traces-card-avg-duration") =~ "sample ("
  end

  defp card_text(document, id) do
    document
    |> LazyHTML.query("##{id}")
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp card_href(document, id) do
    [href] = document |> LazyHTML.query("##{id}") |> LazyHTML.attribute("href")
    href
  end
end
