defmodule ServiceRadarWebNGWeb.InterfaceLive.MetricsPanelsTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsPanels

  @moduletag :unit
  @moduletag :db_free

  test "Sysmon rates render with byte and total packet units without taking another delta" do
    alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries.Metrics

    rows =
      for name <- ~w(network.bytes_recv network.bytes_sent network.packets_recv network.packets_sent) do
        %{"series" => name, "timestamp" => "2025-04-03T00:30:00Z", "value" => 37.0}
      end

    assert [panel] = MetricsPanels.from_srql(%{"results" => rows})
    assert panel.assigns.rate_mode == :rate
    assert length(panel.assigns.series_points) == 4

    for {name, points} <- panel.assigns.series_points do
      assert [{_time, 37.0}] = points
      unit = if String.starts_with?(name, "network.bytes_"), do: :bytes_per_sec, else: :count_per_sec
      assert Metrics.unit_for_series(name, panel.assigns.spec, :rate) == unit
      assert Metrics.humanize_series_name(name) != name
    end
  end

  test "a mixed IF-MIB group charts octets, packets and errors apart" do
    import Phoenix.LiveViewTest, only: [render_component: 2]

    alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries

    names = ~w(
      ifHCInOctets ifHCOutOctets ifHCInUcastPkts ifHCOutUcastPkts ifInMulticastPkts ifHCOutBroadcastPkts
      ifInDiscards ifOutDiscards ifInErrors ifOutErrors
    )

    rows =
      for name <- names, minute <- [10, 20] do
        %{"series" => name, "timestamp" => "2025-04-03T00:#{minute}:00Z", "value" => 37.0}
      end

    [panel] = MetricsPanels.from_srql(%{"results" => rows}, id: "group-mixed")
    grouped = Map.merge(panel.assigns, %{combine_all_series: true, combined_title: "Port"})

    charts =
      Timeseries
      |> render_component(%{id: "group-mixed", title: "Port", panel_assigns: grouped})
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[phx-hook=TimeseriesCombinedChart]")

    units =
      charts
      |> LazyHTML.attribute("data-series")
      |> Enum.map(fn data -> data |> Jason.decode!() |> Enum.frequencies_by(& &1["unit"]) end)

    assert Enum.sort(units) ==
             Enum.sort([%{"bytes_per_sec" => 2}, %{"count_per_sec" => 6}, %{"errors_per_sec" => 2}])

    assert charts |> LazyHTML.attribute("id") |> Enum.uniq() |> length() == 3
  end

  test "prefers 64-bit packet series and keeps more than six IF-MIB charts" do
    results =
      for {name, value} <- [
            {"ifInUcastPkts", 0.0},
            {"ifHCInUcastPkts", 42.0},
            {"ifOutUcastPkts", 0.0},
            {"ifHCOutUcastPkts", 17.0},
            {"ifInOctets", 1.0},
            {"ifHCInOctets", 9_000.0},
            {"ifOutOctets", 1.0},
            {"ifHCOutOctets", 8_000.0},
            {"ifInErrors", 0.1},
            {"ifOutErrors", 0.2}
          ] do
        %{
          "timestamp" => "2026-01-01T00:00:00Z",
          "value" => value,
          "metric_name" => name
        }
      end

    [panel] =
      MetricsPanels.from_srql(
        %{
          "results" => results,
          "viz" => %{
            "suggestions" => [
              %{"kind" => "timeseries", "x" => "timestamp", "y" => "value", "series" => "metric_name"}
            ]
          }
        },
        chart_mode: :combined
      )

    series_names = Enum.map(panel.assigns.series_points, &elem(&1, 0))

    assert "ifHCInUcastPkts" in series_names
    assert "ifHCOutUcastPkts" in series_names
    refute "ifInUcastPkts" in series_names
    refute "ifOutUcastPkts" in series_names
    assert length(series_names) == 6
    assert panel.assigns.chart_mode == :combined
    assert panel.assigns.rate_mode == :rate
  end
end
