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

    doc = LazyHTML.from_fragment(html)

    [link] = doc |> LazyHTML.query("#otlp-metric-name-0 a") |> Enum.to_list()
    assert squish(LazyHTML.text(link)) == "requests"

    [href] = LazyHTML.attribute(link, "href")
    uri = URI.parse(href)
    assert uri.path == "/observability/metrics"

    assert URI.decode_query(uri.query) == %{
             "metric" => "requests",
             "mview" => "points",
             "q" => "in:metrics"
           }

    card = LazyHTML.query(doc, "#otlp-series-0")
    assert Enum.count(card) == 1

    labels =
      card
      |> LazyHTML.query("div.mt-1 > span:not(.sr-ui-badge)")
      |> Enum.map(&squish(LazyHTML.text(&1)))

    assert labels == ["gauge", "temporality: cumulative", "4 pts"]

    assert squish(LazyHTML.text(card)) =~ "service=edge"
    assert squish(LazyHTML.text(card)) =~ "last value 42 ms"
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

  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  defp metric(name, type, unit, points) do
    %{name: name, type: type, unit: unit, points: points}
  end
end
