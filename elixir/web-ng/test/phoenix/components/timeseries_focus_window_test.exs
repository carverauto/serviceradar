defmodule ServiceRadarWebNGWeb.Components.TimeseriesFocusWindowTest do
  @moduledoc "The time axis of a chart that focuses on one moment, such as an anomaly."

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries

  @moduletag :unit
  @moduletag :db_free

  @side_seconds 7200

  test "a recent anomaly stays in the middle and the time still to come is marked" do
    loaded = DateTime.truncate(DateTime.utc_now(), :second)
    anomaly = DateTime.shift(loaded, minute: -20)
    points = samples(DateTime.shift(anomaly, second: -@side_seconds), loaded)

    chart = render_chart([{"cpu", points}], chart_focus: focus(anomaly))

    assert_centred(chart, anomaly)
    assert_not_yet_after_samples(chart, chart |> attribute("[data-points]", "data-points") |> Jason.decode!())
  end

  test "a combined chart centres the anomaly and marks the time still to come" do
    loaded = DateTime.truncate(DateTime.utc_now(), :second)
    anomaly = DateTime.shift(loaded, minute: -20)
    points = samples(DateTime.shift(anomaly, second: -@side_seconds), loaded)

    chart =
      render_chart([{"ifInOctets", points}, {"ifOutOctets", points}],
        chart_mode: :combined,
        chart_focus: focus(anomaly)
      )

    assert_centred(chart, anomaly)
    [%{"points" => drawn} | _] = chart |> attribute("[data-series]", "data-series") |> Jason.decode!()
    assert_not_yet_after_samples(chart, drawn)
  end

  test "a combined chart whose series have axis labels of different widths shows one centred marker" do
    anomaly = ~U[2025-01-01 12:00:00Z]
    first = DateTime.shift(anomaly, second: -@side_seconds)
    last = DateTime.shift(anomaly, second: @side_seconds)
    small = for {dt, _v} <- samples(first, last), do: {dt, 5.0}
    large = for {dt, _v} <- samples(first, last), do: {dt, 120_560_000.0}

    chart =
      render_chart([{"ifInOctets", small}, {"ifOutOctets", large}],
        chart_mode: :combined,
        chart_focus: focus(anomaly)
      )

    markers = chart |> LazyHTML.query("[data-testid=timeseries-annotation]") |> LazyHTML.attribute("x1")
    assert length(markers) == 1
    assert_centred(chart, anomaly)
  end

  test "a chart mounted without samples shows the empty state" do
    chart =
      Timeseries
      |> render_component(%{
        id: "empty",
        title: "Empty",
        panel_assigns: %{chart_mode: :single, rate_mode: :none, compact: true},
        series_points: nil
      })
      |> LazyHTML.from_fragment()

    assert LazyHTML.text(chart) =~ "No chart data"
    assert Enum.empty?(LazyHTML.query(chart, "[data-testid=timeseries-annotation]"))
  end

  test "missing samples leave their time empty instead of moving the anomaly" do
    anomaly = ~U[2025-01-01 12:00:00Z]
    points = samples(~U[2025-01-01 11:00:00Z], ~U[2025-01-01 12:30:00Z])

    chart = render_chart([{"cpu", points}], chart_focus: focus(anomaly))

    assert_centred(chart, anomaly)
    {left, right} = plot(chart)
    drawn = chart |> attribute("[data-points]", "data-points") |> Jason.decode!()
    assert_in_delta hd(drawn)["x"], left + (right - left) * 0.25, 0.1
    assert_in_delta List.last(drawn)["x"], left + (right - left) * 0.625, 0.1
    assert Enum.empty?(not_yet(chart))
  end

  test "without samples near the finding the marker keeps its place in the selected window" do
    points = samples(~U[2025-01-01 00:00:00Z], ~U[2025-01-01 00:20:00Z])

    chart =
      render_chart([{"cpu", points}],
        chart_focus: %{focus(~U[2025-01-01 00:45:00Z]) | before_seconds: 60, after_seconds: 60},
        time_window: {:ok, ~U[2025-01-01 00:00:00Z], ~U[2025-01-01 01:00:00Z]}
      )

    {left, right} = plot(chart)
    marker = "[data-testid=timeseries-annotation]"
    assert attribute(chart, marker, "data-annotation-window-position") == "in_window"
    assert_in_delta number(chart, marker, "x1"), left + (right - left) * 0.75, 0.1
  end

  test "a chart without a focus keeps its axis and marks no time to come" do
    loaded = DateTime.truncate(DateTime.utc_now(), :second)
    points = samples(DateTime.shift(loaded, minute: -20), loaded)

    by_samples = render_chart([{"cpu", points}], [])
    assert hd(axis(by_samples)) == DateTime.to_iso8601(DateTime.shift(loaded, minute: -20))
    assert List.last(axis(by_samples)) == DateTime.to_iso8601(loaded)
    assert Enum.empty?(not_yet(by_samples))

    finish = DateTime.shift(loaded, hour: 1)
    selected = render_chart([{"cpu", points}], time_window: {:ok, DateTime.shift(loaded, hour: -1), finish})
    assert List.last(axis(selected)) == DateTime.to_iso8601(finish)
    assert Enum.empty?(not_yet(selected))
  end

  defp focus(timestamp) do
    %{
      timestamp: timestamp,
      label: "Event recorded",
      severity: "high",
      before_seconds: @side_seconds,
      after_seconds: @side_seconds
    }
  end

  defp samples(first, last) do
    for second <- 0..DateTime.diff(last, first)//60, do: {DateTime.shift(first, second: second), 10.0 + rem(second, 7)}
  end

  defp render_chart(series_points, assigns) do
    panel_assigns = Map.merge(%{chart_mode: :single, rate_mode: :none, compact: true}, Map.new(assigns))

    Timeseries
    |> render_component(%{id: "focus", title: "Focus", panel_assigns: panel_assigns, series_points: series_points})
    |> LazyHTML.from_fragment()
  end

  defp assert_centred(chart, anomaly) do
    {left, right} = plot(chart)
    assert_in_delta number(chart, "[data-testid=timeseries-annotation]", "x1"), (left + right) / 2, 0.1

    assert axis(chart) ==
             for(
               offset <- [-@side_seconds, 0, @side_seconds],
               do: DateTime.to_iso8601(DateTime.shift(anomaly, second: offset))
             )
  end

  # The area starts where the samples end and runs to the end of the axis.
  defp assert_not_yet_after_samples(chart, drawn) do
    {_left, right} = plot(chart)
    area = "[data-testid=timeseries-not-yet] rect"
    start = number(chart, area, "x")

    assert chart |> not_yet() |> LazyHTML.text() =~ "Not yet"
    assert_in_delta start, List.last(drawn)["x"], 5
    assert start >= List.last(drawn)["x"]
    assert_in_delta start + number(chart, area, "width"), right, 0.1
  end

  defp not_yet(chart), do: LazyHTML.query(chart, "[data-testid=timeseries-not-yet]")

  defp axis(chart), do: chart |> LazyHTML.query("[data-time-axis-iso]") |> LazyHTML.attribute("data-time-axis-iso")

  defp plot(chart) do
    root = "[data-chart-width]"

    {number(chart, root, "data-chart-left-pad"),
     number(chart, root, "data-chart-width") - number(chart, root, "data-chart-right-pad")}
  end

  defp number(chart, selector, name) do
    {value, ""} = chart |> attribute(selector, name) |> Float.parse()
    value
  end

  defp attribute(chart, selector, name) do
    chart |> LazyHTML.query(selector) |> LazyHTML.attribute(name) |> hd()
  end
end
