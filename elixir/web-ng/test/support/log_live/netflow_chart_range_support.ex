defmodule ServiceRadarWebNGWeb.LogLive.NetflowChartRangeSupport do
  @moduledoc false

  import ExUnit.Assertions
  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.LogLive.Index.ActivityCards
  alias ServiceRadarWebNGWeb.LogLive.Index.TimeseriesChart

  def render_timeseries(mode, chart_points, timezone \\ "America/Chicago") do
    (&TimeseriesChart.netflow_timeseries_chart/1)
    |> render_component(%{
      points: chart_points,
      compare_points: [],
      bucket_seconds: 300,
      compare_mode: "off",
      mode: Atom.to_string(mode),
      timezone: timezone
    })
    |> LazyHTML.from_fragment()
  end

  def render_activity_cards(overrides) do
    (&ActivityCards.netflow_activity_cards/1)
    |> render_component(
      Map.merge(
        %{
          timeseries: %{bucket_seconds: 300, points: activity_base_points()},
          protocol_activity: protocol_activity(),
          app_activity: app_activity(),
          graph_mode: "stacked",
          timezone: "America/Chicago"
        },
        overrides
      )
    )
    |> LazyHTML.from_fragment()
  end

  def assert_activity_range_card(document, expected) do
    selector = LazyHTML.query(document, "##{expected.id}")

    assert LazyHTML.attribute(selector, "phx-hook") == ["NetflowStackedAreaChart"]
    assert LazyHTML.attribute(selector, "data-timezone") == ["America/Chicago"]
    assert LazyHTML.attribute(selector, "phx-update") == ["ignore"]
    assert LazyHTML.attribute(selector, "data-range-event") == ["netflow_range_selected"]
    assert LazyHTML.attribute(selector, "data-series-field") == [expected.series_field]
    assert decode_attribute(selector, "data-range-intervals") == canonical_intervals_json()
    assert decode_attribute(selector, "data-points") == expected.points
    assert decode_attribute(selector, "data-keys") == expected.keys
    assert decode_attribute(selector, "data-colors") == expected.colors
    assert LazyHTML.attribute(selector, "role") == ["group"]
    assert LazyHTML.attribute(selector, "tabindex") == ["0"]
    assert LazyHTML.attribute(selector, "aria-label") == [expected.accessible_name]

    assert LazyHTML.attribute(selector, "aria-describedby") == [
             "#{expected.id}-range-instructions"
           ]

    assert selector |> LazyHTML.attribute("class") |> Enum.any?(&String.contains?(&1, "touch-pan-y"))

    instructions = LazyHTML.query(selector, "##{expected.id}-range-instructions")
    assert one?(instructions)
    assert instructions |> LazyHTML.text() |> String.downcase() =~ expected.instructions
    assert one?(LazyHTML.query(selector, "[data-range-status][aria-live='polite']"))
  end

  def assert_bucket_clicks(svg) do
    circles = LazyHTML.query(svg, "circle[phx-click='netflow_bucket']")

    assert LazyHTML.attribute(circles, "phx-value-start") == [
             "2026-08-27T10:00:00Z",
             "2026-08-27T10:05:00Z",
             "2026-08-27T10:10:00Z"
           ]

    assert LazyHTML.attribute(circles, "phx-value-end") == [
             "2026-08-27T10:04:59.999999Z",
             "2026-08-27T10:09:59.999999Z",
             "2026-08-27T10:14:59.999999Z"
           ]
  end

  def decode_attribute(selector, name) do
    selector
    |> LazyHTML.attribute(name)
    |> List.first()
    |> Jason.decode!()
  end

  def assert_semantic_window_endpoint(root, id, instant) do
    time = LazyHTML.query(root, "##{id}")

    assert LazyHTML.tag(time) == ["time"]
    assert LazyHTML.attribute(time, "datetime") == [instant]
    assert LazyHTML.attribute(time, "data-user-time-iso") == [instant]
    assert LazyHTML.attribute(time, "data-user-time-zone") == ["America/Chicago"]
    assert LazyHTML.attribute(time, "data-user-time-style") == ["compact"]
  end

  def one?(enumerable), do: match?([_], Enum.take(enumerable, 2))

  def points do
    [
      point(~U[2026-08-27 10:00:00Z], ~U[2026-08-27 10:05:00Z], 100),
      point(~U[2026-08-27 10:05:00Z], ~U[2026-08-27 10:10:00Z], 200),
      point(~U[2026-08-27 10:10:00Z], ~U[2026-08-27 10:15:00Z], 300)
    ]
  end

  def point(start_time, end_time, bytes) do
    %{bucket_start: start_time, bucket_end: end_time, bytes: bytes}
  end

  def stacked_points do
    [
      %{"t" => "2026-08-27T10:00:00Z", "web" => 10, "db" => 20},
      %{"t" => "2026-08-27T10:05:00Z", "web" => 20, "db" => 10},
      %{"t" => "2026-08-27T10:10:00Z", "web" => 30, "db" => 15}
    ]
  end

  def canonical_intervals_json do
    [
      %{
        "start" => "2026-08-27T10:00:00Z",
        "end" => "2026-08-27T10:04:59.999999Z"
      },
      %{
        "start" => "2026-08-27T10:10:00Z",
        "end" => "2026-08-27T10:14:59.999999Z"
      },
      %{
        "start" => "2026-08-27T10:20:00Z",
        "end" => "2026-08-27T10:29:59.999999Z"
      }
    ]
  end

  def activity_base_points do
    [
      point(~U[2026-08-27 10:00:00Z], ~U[2026-08-27 10:05:00Z], 100),
      point(~U[2026-08-27 10:10:00Z], ~U[2026-08-27 10:15:00Z], 200),
      point(~U[2026-08-27 10:20:00Z], ~U[2026-08-27 10:30:00Z], 300)
    ]
  end

  def protocol_activity do
    %{
      bucket_seconds: 300,
      points: [
        %{"t" => "2026-08-27T10:00:00Z", "tcp" => 70, "udp" => 30},
        %{"t" => "2026-08-27T10:10:00Z", "tcp" => 60, "udp" => 40},
        %{"t" => "2026-08-27T10:20:00Z", "tcp" => 80, "udp" => 20}
      ],
      keys: ["tcp", "udp"],
      colors: %{"tcp" => "#2563EB", "udp" => "#F97316"}
    }
  end

  def app_activity do
    %{
      bucket_seconds: 300,
      points: [
        %{"t" => "2026-08-27T10:00:00Z", "dns" => 20, "https" => 80},
        %{"t" => "2026-08-27T10:10:00Z", "dns" => 25, "https" => 75},
        %{"t" => "2026-08-27T10:20:00Z", "dns" => 30, "https" => 70}
      ],
      keys: ["dns", "https"],
      colors: %{"dns" => "#7C3AED", "https" => "#059669"}
    }
  end

  def empty_activity, do: %{bucket_seconds: 300, points: [], keys: [], colors: %{}}
end
