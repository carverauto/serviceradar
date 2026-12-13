defmodule ServiceRadarWebNGWeb.LogLive.NetflowActivityCardsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import ServiceRadarWebNGWeb.LogLive.NetflowChartRangeSupport

  alias ServiceRadarWebNGWeb.LogLive.Index.ActivityCards
  alias ServiceRadarWebNGWeb.Netflow.RangeSelection

  @moduletag :db_free

  test "Stacked Traffic carries exact canonical intervals and accessibility state" do
    intervals = RangeSelection.canonical_intervals(points())

    document =
      (&ActivityCards.netflow_timeseries_stacked_area_chart/1)
      |> render_component(%{
        id: "netflow-top-stacked",
        points: stacked_points(),
        keys: ["web", "db"],
        colors: %{},
        mode: "ports",
        series_field: nil,
        range_intervals: intervals,
        range_event: "netflow_range_selected",
        timezone: "America/Chicago"
      })
      |> LazyHTML.from_fragment()

    selector = LazyHTML.query(document, "#netflow-top-stacked")

    assert LazyHTML.attribute(selector, "phx-hook") == ["NetflowStackedAreaChart"]
    assert LazyHTML.attribute(selector, "data-timezone") == ["America/Chicago"]
    assert LazyHTML.attribute(selector, "phx-update") == ["ignore"]
    assert LazyHTML.attribute(selector, "data-range-event") == ["netflow_range_selected"]
    assert selector |> LazyHTML.attribute("class") |> Enum.any?(&String.contains?(&1, "touch-pan-y"))

    assert decode_attribute(selector, "data-range-intervals") == [
             %{
               "start" => "2026-08-27T10:00:00Z",
               "end" => "2026-08-27T10:04:59.999999Z"
             },
             %{
               "start" => "2026-08-27T10:05:00Z",
               "end" => "2026-08-27T10:09:59.999999Z"
             },
             %{
               "start" => "2026-08-27T10:10:00Z",
               "end" => "2026-08-27T10:14:59.999999Z"
             }
           ]

    assert LazyHTML.attribute(selector, "role") == ["group"]
    assert LazyHTML.attribute(selector, "tabindex") == ["0"]
    assert LazyHTML.attribute(selector, "aria-describedby") == ["netflow-top-stacked-range-instructions"]
    assert one?(LazyHTML.query(selector, "#netflow-top-stacked-range-instructions"))
    assert one?(LazyHTML.query(selector, "[data-range-status][aria-live='polite']"))
  end

  test "Stacked Traffic without a range opt-in retains the existing chart contract" do
    document =
      (&ActivityCards.netflow_timeseries_stacked_area_chart/1)
      |> render_component(%{
        id: "netflow-protocol-stacked",
        points: stacked_points(),
        keys: ["web", "db"],
        colors: %{},
        mode: "protocols",
        series_field: "protocol_group",
        timezone: "America/Chicago"
      })
      |> LazyHTML.from_fragment()

    selector = LazyHTML.query(document, "#netflow-protocol-stacked")

    assert LazyHTML.attribute(selector, "phx-hook") == ["NetflowStackedAreaChart"]
    assert LazyHTML.attribute(selector, "data-timezone") == ["America/Chicago"]
    assert LazyHTML.attribute(selector, "data-series-field") == ["protocol_group"]
    assert LazyHTML.attribute(selector, "data-range-event") == []
    assert LazyHTML.attribute(selector, "data-range-intervals") == []
    assert LazyHTML.attribute(selector, "tabindex") == []
    refute selector |> LazyHTML.attribute("class") |> Enum.any?(&String.contains?(&1, "touch-pan-y"))
    assert Enum.empty?(LazyHTML.query(selector, "[data-range-status]"))
  end

  test "Protocol activity uses canonical Traffic intervals without losing its series contract" do
    document =
      render_activity_cards(%{
        protocol_activity: protocol_activity(),
        app_activity: empty_activity()
      })

    assert_activity_range_card(document, %{
      id: "netflow-protocol-stacked",
      series_field: "protocol_group",
      accessible_name: "Select an Activity by Protocol time range",
      instructions: "protocol activity buckets",
      points: protocol_activity().points,
      keys: protocol_activity().keys,
      colors: protocol_activity().colors
    })

    assert one?(LazyHTML.query(document, "[phx-hook='NetflowStackedAreaChart']"))
    assert LazyHTML.text(document) =~ "No apps samples in this window."
  end

  test "Application activity uses canonical Traffic intervals without losing its series contract" do
    document =
      render_activity_cards(%{
        protocol_activity: empty_activity(),
        app_activity: app_activity()
      })

    assert_activity_range_card(document, %{
      id: "netflow-app-stacked",
      series_field: "app",
      accessible_name: "Select an Activity by Application time range",
      instructions: "application activity buckets",
      points: app_activity().points,
      keys: app_activity().keys,
      colors: app_activity().colors
    })

    assert one?(LazyHTML.query(document, "[phx-hook='NetflowStackedAreaChart']"))
    assert LazyHTML.text(document) =~ "No protocols samples in this window."
  end

  test "all temporal Traffic graph modes opt both activity cards into range selection" do
    for graph_mode <- ["lines", "grid", "stacked", "stacked100"] do
      document = render_activity_cards(%{graph_mode: graph_mode})

      for id <- ["netflow-protocol-stacked", "netflow-app-stacked"] do
        selector = LazyHTML.query(document, "##{id}")

        assert LazyHTML.attribute(selector, "data-range-event") == ["netflow_range_selected"]
        assert decode_attribute(selector, "data-range-intervals") == canonical_intervals_json()
        assert LazyHTML.attribute(selector, "role") == ["group"]
        assert LazyHTML.attribute(selector, "tabindex") == ["0"]
        assert one?(LazyHTML.query(selector, "[data-range-status][aria-live='polite']"))
      end
    end
  end

  test "Sankey Traffic keeps both activity series charts rendered but range-inert" do
    document = render_activity_cards(%{graph_mode: "sankey"})

    for {id, field, activity} <- [
          {"netflow-protocol-stacked", "protocol_group", protocol_activity()},
          {"netflow-app-stacked", "app", app_activity()}
        ] do
      selector = LazyHTML.query(document, "##{id}")

      assert LazyHTML.attribute(selector, "phx-hook") == ["NetflowStackedAreaChart"]
      assert LazyHTML.attribute(selector, "phx-update") == ["ignore"]
      assert LazyHTML.attribute(selector, "data-series-field") == [field]
      assert decode_attribute(selector, "data-points") == activity.points
      assert decode_attribute(selector, "data-keys") == activity.keys
      assert decode_attribute(selector, "data-colors") == activity.colors
      assert LazyHTML.attribute(selector, "data-range-event") == []
      assert LazyHTML.attribute(selector, "data-range-intervals") == []
      assert LazyHTML.attribute(selector, "role") == []
      assert LazyHTML.attribute(selector, "tabindex") == []
      assert LazyHTML.attribute(selector, "aria-describedby") == []
      refute selector |> LazyHTML.attribute("class") |> Enum.any?(&String.contains?(&1, "touch-pan-y"))
      assert Enum.empty?(LazyHTML.query(selector, "[id$='-range-instructions']"))
      assert Enum.empty?(LazyHTML.query(selector, "[data-range-status]"))
    end
  end

  test "empty activity cards retain mode-specific messages and expose no interaction surface" do
    document =
      render_activity_cards(%{
        protocol_activity: empty_activity(),
        app_activity: empty_activity()
      })

    assert LazyHTML.text(document) =~ "No protocols samples in this window."
    assert LazyHTML.text(document) =~ "No apps samples in this window."
    assert Enum.empty?(LazyHTML.query(document, "[phx-hook='NetflowStackedAreaChart']"))
    assert Enum.empty?(LazyHTML.query(document, "[data-range-event]"))
    assert Enum.empty?(LazyHTML.query(document, "[data-range-intervals]"))
    assert Enum.empty?(LazyHTML.query(document, "[tabindex='0']"))
    assert Enum.empty?(LazyHTML.query(document, "[data-range-status]"))
  end

  test "each activity card is inert when either points or keys are independently empty" do
    cases = [
      {:protocol_activity, "netflow-protocol-stacked", "netflow-app-stacked", "protocols"},
      {:app_activity, "netflow-app-stacked", "netflow-protocol-stacked", "apps"}
    ]

    for {activity_key, empty_id, populated_id, mode} <- cases,
        empty_activity <- [
          %{bucket_seconds: 300, points: [], keys: ["present"], colors: %{}},
          %{
            bucket_seconds: 300,
            points: [%{"t" => "2026-08-27T10:00:00Z", "present" => 1}],
            keys: [],
            colors: %{}
          }
        ] do
      document = render_activity_cards(%{activity_key => empty_activity})

      assert Enum.empty?(LazyHTML.query(document, "##{empty_id}"))
      assert one?(LazyHTML.query(document, "##{populated_id}"))
      assert LazyHTML.text(document) =~ "No #{mode} samples in this window."
      assert one?(LazyHTML.query(document, "[phx-hook='NetflowStackedAreaChart']"))
      assert one?(LazyHTML.query(document, "[data-range-event='netflow_range_selected']"))
      assert one?(LazyHTML.query(document, "[data-range-intervals]"))
      assert one?(LazyHTML.query(document, "[tabindex='0']"))
      assert one?(LazyHTML.query(document, "[role='group']"))
      assert one?(LazyHTML.query(document, "[data-range-status]"))
    end
  end
end
