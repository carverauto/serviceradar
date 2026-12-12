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
