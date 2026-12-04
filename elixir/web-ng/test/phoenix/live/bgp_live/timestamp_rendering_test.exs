defmodule ServiceRadarWebNGWeb.BGPLive.TimestampRenderingTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.BGPLive.Components
  alias ServiceRadarWebNGWeb.BGPLive.Index

  @moduletag :db_free

  @canonical "2026-01-15T18:30:00Z"
  @timezone "America/Chicago"

  test "chart component carries the saved zone separately from canonical payload instants" do
    html =
      render_component(&Components.traffic_timeseries_chart/1,
        timezone: @timezone,
        timeseries: timeseries()
      )

    chart = html |> LazyHTML.from_fragment() |> LazyHTML.query("#timeseries-chart")

    assert LazyHTML.attribute(chart, "phx-hook") == ["BGPTimeSeriesChart"]
    assert LazyHTML.attribute(chart, "data-timezone") == [@timezone]

    assert chart |> LazyHTML.attribute("data-data") |> List.first() |> Jason.decode!() ==
             timeseries().data
  end

  test "authenticated BGP page threads the persisted user zone into the chart" do
    html = render_component(&Index.render/1, page_assigns())
    chart = html |> LazyHTML.from_fragment() |> LazyHTML.query("#timeseries-chart")

    assert LazyHTML.attribute(chart, "data-timezone") == [@timezone]

    assert chart |> LazyHTML.attribute("data-data") |> List.first() |> Jason.decode!() ==
             timeseries().data
  end

  test "Horizon BGP Events link is gated by StarRocks enablement and observability.events.view" do
    prev = Application.get_env(:serviceradar_core, StarRocks)

    on_exit(fn ->
      if is_nil(prev) do
        Application.delete_env(:serviceradar_core, StarRocks)
      else
        Application.put_env(:serviceradar_core, StarRocks, prev)
      end
    end)

    Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev || [], :enabled, true))

    unauthorized_html = render_component(&Index.render/1, page_assigns())
    refute unauthorized_html =~ "bgp-horizon-events-link"
    refute unauthorized_html =~ "bgp-horizon-pathsense-summary"

    authorized_scope = %Scope{
      user: %{email: "operator@example.com", role: :operator, timezone: @timezone},
      permissions: MapSet.new(["observability.events.view"])
    }

    horizon_events = [
      %{
        "prefix" => "198.51.100.0/24",
        "kind" => "hijack",
        "origin_asn" => 64_512,
        "pathsense_band" => "unusual",
        "pathsense_score" => 0.91,
        "pathsense_model_date" => "20261203"
      },
      %{
        "prefix" => "203.0.113.0/24",
        "kind" => "flap",
        "origin_asn" => 64_515,
        "pathsense_band" => "reference",
        "pathsense_score" => 0.0,
        "pathsense_model_date" => "20261203"
      }
    ]

    authorized_html =
      render_component(
        &Index.render/1,
        page_assigns()
        |> Map.put(:current_scope, authorized_scope)
        |> Map.put(:horizon_bgp_events, horizon_events)
      )

    assert authorized_html =~ "bgp-horizon-events-link"
    assert authorized_html =~ "in%3Ahorizon_bgp"
    assert authorized_html =~ "bgp-horizon-pathsense-summary"
    assert authorized_html =~ "Horizon PathSense Plausibility"
    assert authorized_html =~ "198.51.100.0/24"
    assert authorized_html =~ "AS64512"
    assert authorized_html =~ "sr-ui-badge-warning"
    assert authorized_html =~ "sr-ui-badge-success"
    assert authorized_html =~ "0.91"
    assert authorized_html =~ "20261203"

    Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev || [], :enabled, false))

    disabled_html =
      render_component(
        &Index.render/1,
        page_assigns()
        |> Map.put(:current_scope, authorized_scope)
        |> Map.put(:horizon_bgp_events, horizon_events)
      )

    refute disabled_html =~ "bgp-horizon-events-link"
    refute disabled_html =~ "bgp-horizon-pathsense-summary"
  end

  defp timeseries do
    %{
      series: ["64512"],
      data: [%{"time" => @canonical, "values" => %{"64512" => 10}}]
    }
  end

  defp page_assigns do
    %{
      flash: %{},
      current_scope: %{
        user: %{email: "operator@example.com", role: :operator, timezone: @timezone}
      },
      srql: %{enabled: false, page_path: "/observability/bgp"},
      bgp_live?: false,
      has_data: true,
      time_range: "last_1h",
      source_protocol: nil,
      selected_as: nil,
      selected_community: nil,
      data_sources: [],
      traffic_timeseries: timeseries(),
      traffic_data: [],
      max_bytes: 1,
      communities: [],
      path_diversity: %{unique_paths: 0, avg_path_length: 0.0, hop_distribution: %{}},
      topology: [],
      as_path_details: [],
      prefix_analysis: []
    }
  end
end
