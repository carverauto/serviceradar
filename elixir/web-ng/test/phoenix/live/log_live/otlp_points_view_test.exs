defmodule ServiceRadarWebNGWeb.LogLive.OtlpPointsViewTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.LogLive.OtlpPointsView

  @moduletag :db_free

  test "an empty window says no metric points were found" do
    html = render_view(names: [], selected: nil, series: [])

    assert html =~ ~s(id="otlp-metric-names")
    assert html =~ "No OTLP metric points found in the active window."
    refute html =~ "otlp-metric-name-0"
  end

  test "no selected metric asks for one" do
    html =
      render_view(
        names: [metric("requests", "sum", "1", 4)],
        selected: nil,
        series: []
      )

    assert html =~ ~s(id="otlp-metric-name-0")
    assert html =~ "requests"
    assert html =~ "Select a metric to load its recent points."
    refute html =~ "otlp-series-0"
  end

  test "a selected gauge series shows its last value, unit, and name link" do
    html =
      render_view(
        names: [metric("requests", "gauge", "ms", 4)],
        selected: "requests",
        series: [
          %{
            attributes: "service=edge",
            attributes_hash: "abc",
            metric_type: "gauge",
            kind: :gauge,
            temporality: "cumulative",
            point_count: 4,
            unit: "ms",
            last_value: 42,
            values: [10, 20, 42]
          }
        ]
      )

    assert html =~
             ~r/id="otlp-metric-name-0"[\s\S]*href="\/observability\/metrics\?metric=requests&amp;mview=points&amp;q=in%3Ametrics"[\s\S]*requests/

    assert html =~
             ~r/id="otlp-series-0"[\s\S]*service=edge[\s\S]*gauge[\s\S]*cumulative[\s\S]*4 pts[\s\S]*42 ms/
  end

  defp render_view(opts) do
    render_component(&OtlpPointsView.otlp_points_view/1,
      names: Keyword.fetch!(opts, :names),
      selected: Keyword.fetch!(opts, :selected),
      series: Keyword.fetch!(opts, :series),
      srql: %{query: "in:metrics"},
      limit: 20
    )
  end

  defp metric(name, type, unit, points) do
    %{name: name, type: type, unit: unit, points: points}
  end
end
