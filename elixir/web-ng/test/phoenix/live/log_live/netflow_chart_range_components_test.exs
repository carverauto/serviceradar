defmodule ServiceRadarWebNGWeb.LogLive.NetflowChartRangeComponentsTest do
  use ExUnit.Case, async: true

  import ServiceRadarWebNGWeb.LogLive.NetflowChartRangeSupport

  @moduletag :db_free

  test "Lines exposes canonical selection geometry without replacing tooltip or bucket clicks" do
    document = render_timeseries(:lines, points())
    selector = LazyHTML.query(document, "#netflow-traffic-timeseries")
    svg = LazyHTML.query(selector, "svg[data-range-svg]")

    assert LazyHTML.attribute(selector, "phx-hook") == ["NetflowTrafficTooltip"]
    assert LazyHTML.attribute(selector, "data-timezone") == ["America/Chicago"]
    assert LazyHTML.attribute(selector, "data-range-event") == ["netflow_range_selected"]
    assert LazyHTML.attribute(selector, "role") == ["group"]
    assert LazyHTML.attribute(selector, "tabindex") == ["0"]
    assert LazyHTML.attribute(selector, "aria-describedby") == ["netflow-traffic-range-instructions"]
    assert selector |> LazyHTML.attribute("class") |> Enum.any?(&String.contains?(&1, "touch-pan-y"))
    assert one?(LazyHTML.query(selector, "#netflow-traffic-range-instructions"))
    assert one?(LazyHTML.query(selector, "[data-range-status][aria-live='polite']"))
    assert one?(LazyHTML.query(svg, "[data-range-surface]"))

    overlay = LazyHTML.query(svg, "[data-range-overlay]")
    assert overlay |> LazyHTML.attribute("class") |> Enum.any?(&String.contains?(&1, "hidden"))
    assert LazyHTML.attribute(overlay, "pointer-events") == ["none"]
    assert LazyHTML.attribute(overlay, "y") == ["10"]
    assert LazyHTML.attribute(overlay, "height") == ["140"]

    assert decode_attribute(selector, "data-range-buckets") == [
             %{
               "x" => 0.0,
               "start" => "2026-08-27T10:00:00Z",
               "end" => "2026-08-27T10:04:59.999999Z"
             },
             %{
               "x" => 500.0,
               "start" => "2026-08-27T10:05:00Z",
               "end" => "2026-08-27T10:09:59.999999Z"
             },
             %{
               "x" => 1000.0,
               "start" => "2026-08-27T10:10:00Z",
               "end" => "2026-08-27T10:14:59.999999Z"
             }
           ]

    assert LazyHTML.attribute(LazyHTML.query(svg, "polyline:not([stroke-dasharray])"), "points") == [
             "0.0,103.3 500.0,56.7 1.0e3,10.0"
           ]

    assert LazyHTML.attribute(LazyHTML.query(svg, "circle"), "cx") == ["0.0", "500.0", "1.0e3"]
    assert_bucket_clicks(svg)

    assert LazyHTML.text(LazyHTML.query(svg, "circle title")) =~
             "window: 2026-08-27T10:00:00Z → 2026-08-27T10:04:59.999999Z"

    axis_times = LazyHTML.query(svg, "text[data-netflow-time='axis']")

    assert LazyHTML.attribute(axis_times, "data-time-iso") == [
             "2026-08-27T10:00:00Z",
             "2026-08-27T10:05:00Z",
             "2026-08-27T10:15:00Z"
           ]

    assert LazyHTML.attribute(axis_times, "data-time-fallback") == [
             "2026-08-27T10:00:00Z",
             "2026-08-27T10:05:00Z",
             "2026-08-27T10:15:00Z"
           ]

    titles = LazyHTML.query(svg, "title[data-netflow-time='range-title']")

    assert LazyHTML.attribute(titles, "data-time-start") == [
             "2026-08-27T10:00:00Z",
             "2026-08-27T10:05:00Z",
             "2026-08-27T10:10:00Z"
           ]

    assert LazyHTML.attribute(titles, "data-time-end") == [
             "2026-08-27T10:04:59.999999Z",
             "2026-08-27T10:09:59.999999Z",
             "2026-08-27T10:14:59.999999Z"
           ]

    assert LazyHTML.attribute(titles, "data-time-fallback") == [
             "window: 2026-08-27T10:00:00Z → 2026-08-27T10:04:59.999999Z\nbytes: 100 B\navg rate: 3.0 bps",
             "window: 2026-08-27T10:05:00Z → 2026-08-27T10:09:59.999999Z\nbytes: 200 B\navg rate: 5.0 bps",
             "window: 2026-08-27T10:10:00Z → 2026-08-27T10:14:59.999999Z\nbytes: 300 B\navg rate: 8.0 bps"
           ]

    assert_semantic_window_endpoint(
      selector,
      "netflow-chart-window-start",
      "2026-08-27T10:00:00Z"
    )

    assert_semantic_window_endpoint(
      selector,
      "netflow-chart-window-end",
      "2026-08-27T10:15:00Z"
    )

    assert decode_attribute(selector, "data-points") == [
             %{
               "bucket_seconds" => 300,
               "bytes" => 100,
               "start" => "2026-08-27T10:00:00Z",
               "end" => "2026-08-27T10:04:59.999999Z"
             },
             %{
               "bucket_seconds" => 300,
               "bytes" => 200,
               "start" => "2026-08-27T10:05:00Z",
               "end" => "2026-08-27T10:09:59.999999Z"
             },
             %{
               "bucket_seconds" => 300,
               "bytes" => 300,
               "start" => "2026-08-27T10:10:00Z",
               "end" => "2026-08-27T10:14:59.999999Z"
             }
           ]
  end

  test "changing only the saved zone changes display metadata without changing canonical chart inputs" do
    chicago = render_timeseries(:lines, points(), "America/Chicago")
    utc = render_timeseries(:lines, points(), "Etc/UTC")
    chicago_root = LazyHTML.query(chicago, "#netflow-traffic-timeseries")
    utc_root = LazyHTML.query(utc, "#netflow-traffic-timeseries")

    assert LazyHTML.attribute(chicago_root, "data-timezone") == ["America/Chicago"]
    assert LazyHTML.attribute(utc_root, "data-timezone") == ["Etc/UTC"]

    for attribute <- ["data-points", "data-range-buckets", "data-range-event"] do
      assert LazyHTML.attribute(chicago_root, attribute) == LazyHTML.attribute(utc_root, attribute)
    end

    chicago_svg = LazyHTML.query(chicago_root, "svg")
    utc_svg = LazyHTML.query(utc_root, "svg")

    for attribute <- ["phx-value-start", "phx-value-end"] do
      assert LazyHTML.attribute(LazyHTML.query(chicago_svg, "circle"), attribute) ==
               LazyHTML.attribute(LazyHTML.query(utc_svg, "circle"), attribute)
    end

    assert LazyHTML.attribute(
             LazyHTML.query(chicago_root, "#netflow-chart-window-start"),
             "datetime"
           ) == ["2026-08-27T10:00:00Z"]

    assert LazyHTML.attribute(
             LazyHTML.query(utc_root, "#netflow-chart-window-start"),
             "datetime"
           ) == ["2026-08-27T10:00:00Z"]
  end

  test "Lines centers a singleton in both metadata and rendered geometry" do
    document = render_timeseries(:lines, [hd(points())])
    selector = LazyHTML.query(document, "#netflow-traffic-timeseries")

    assert [%{"x" => 500.0}] = decode_attribute(selector, "data-range-buckets")
    assert LazyHTML.attribute(LazyHTML.query(selector, "circle"), "cx") == ["500.0"]
    assert LazyHTML.attribute(LazyHTML.query(selector, "polyline"), "points") == ["500.0,10.0"]
  end

  test "Grid metadata and marks share fitted band centers" do
    document = render_timeseries(:grid, points())
    selector = LazyHTML.query(document, "#netflow-traffic-timeseries")
    svg = LazyHTML.query(selector, "svg")

    assert Enum.map(decode_attribute(selector, "data-range-buckets"), & &1["x"]) == [
             166.66666666666666,
             500.0,
             833.3333333333333
           ]

    assert LazyHTML.attribute(LazyHTML.query(svg, "circle"), "cx") == [
             "166.66666666666666",
             "500.0",
             "833.3333333333333"
           ]

    assert LazyHTML.attribute(LazyHTML.query(svg, "rect[phx-click='netflow_bucket']"), "x") == [
             "0.0",
             "333.33333333333337",
             "666.6666666666666"
           ]

    assert_bucket_clicks(svg)

    assert LazyHTML.text(LazyHTML.query(svg, "rect[phx-click='netflow_bucket'] title")) =~
             "window: 2026-08-27T10:00:00Z → 2026-08-27T10:04:59.999999Z"
  end

  test "empty and invalid Traffic Over Time input remains inert" do
    for input <- [[], [%{bucket_start: "bad", bucket_end: "bad", bytes: 1}]] do
      document = render_timeseries(:lines, input)

      assert Enum.empty?(LazyHTML.query(document, "#netflow-traffic-timeseries"))
      assert Enum.empty?(LazyHTML.query(document, "[phx-hook='NetflowTrafficTooltip']"))
      assert Enum.empty?(LazyHTML.query(document, "[data-range-buckets]"))
      assert Enum.empty?(LazyHTML.query(document, "[data-range-overlay]"))
      assert Enum.empty?(LazyHTML.query(document, "[data-range-status]"))
      assert Enum.empty?(LazyHTML.query(document, "[tabindex='0']"))
      assert one?(LazyHTML.query(document, "div.py-8"))
    end
  end
end
