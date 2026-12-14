defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceDataReferenceLinesTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData

  @moduletag :unit
  @moduletag :db_free

  defmodule RateSRQL do
    @moduledoc false

    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query(query, _opts) do
      assert query =~ "agg:rate"
      assert query =~ "bucket:1m"
      refute query =~ "bucket:5m"
      refute query =~ "agg:max"

      now = DateTime.to_iso8601(~U[2026-07-04 12:00:00Z])

      {:ok,
       %{
         "results" => [
           %{"timestamp" => now, "value" => 344_000.0, "metric_name" => "ifInOctets"}
         ],
         "viz" => %{
           "suggestions" => [
             %{"kind" => "timeseries", "x" => "timestamp", "y" => "value", "series" => "metric_name"}
           ]
         }
       }}
    end

    def query(query), do: query(query, %{})

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})
  end

  defmodule HighCapacitySRQL do
    @moduledoc false

    def query(_query, _opts) do
      rows =
        for {name, value} <- [{"ifInOctets", 0.0}, {"ifHCInOctets", 27.0}, {"ifHCOutOctets", 19.0}, {"ifInErrors", 3.0}] do
          %{"timestamp" => "2026-07-04T12:00:00Z", "value" => value, "metric_name" => name}
        end

      {:ok, %{"results" => rows}}
    end
  end

  test "favorite and section charts draw an octet threshold on its 64-bit series" do
    threshold = &%{"enabled" => true, "comparison" => "gt", "value" => &1}

    iface = %{
      "interface_uid" => "ifindex:82",
      "if_index" => 82,
      "metrics_enabled" => true,
      "metrics_selected" => ["ifInOctets", "ifOutOctets"],
      "metric_thresholds" => %{"ifInOctets" => threshold.(24), "ifOutOctets" => threshold.(11)}
    }

    favorites = MapSet.new(["ifindex:82"])

    %{panels: favorite} =
      InterfaceData.load_interface_metrics(HighCapacitySRQL, "node-e", favorites, favorites, [iface], :scope)

    {:ok, section} = InterfaceData.load_interface_metric_section(HighCapacitySRQL, "node-e", iface, [iface], :scope)

    for panels <- [favorite, section] do
      assert [panel] = panels
      lines = Enum.map(panel.assigns.reference_lines, &{&1.series, &1.value})
      assert Enum.sort(lines) == [{"ifHCInOctets", 24}, {"ifHCOutOctets", 11}]
    end
  end

  test "a threshold with an unsupported comparison draws no line and keeps the others" do
    threshold = %{"comparison" => "gt", "value" => 24}

    iface = %{
      "interface_uid" => "ifindex:86",
      "if_index" => 86,
      "metrics_enabled" => true,
      "metrics_selected" => ["ifInOctets", "ifInErrors"],
      "metric_thresholds" => %{
        "ifInOctets" => threshold,
        "ifInErrors" => %{threshold | "comparison" => %{"op" => "gt"}}
      }
    }

    favorites = MapSet.new(["ifindex:86"])

    %{panels: [favorite]} =
      InterfaceData.load_interface_metrics(HighCapacitySRQL, "node-j", favorites, favorites, [iface], :scope)

    {:ok, [section]} = InterfaceData.load_interface_metric_section(HighCapacitySRQL, "node-j", iface, [iface], :scope)

    for panel <- [favorite, section] do
      assert Enum.map(panel.assigns.reference_lines, &{&1.series, &1.value == 24}) == [{"ifHCInOctets", true}]
    end
  end

  test "a percentage threshold draws a line only on octets with a known link speed" do
    threshold = %{"enabled" => true, "threshold_type" => "percentage", "comparison" => "gt", "value" => 80}
    thresholds = Map.new(["ifInOctets", "ifHCOutOctets", "ifInErrors"], &{&1, threshold})
    favorites = MapSet.new(["ifindex:83"])

    lines = fn speed, fallback ->
      iface = %{
        "interface_uid" => "ifindex:83",
        "if_index" => 83,
        "speed_bps" => speed,
        "if_speed" => fallback,
        "metrics_enabled" => true,
        "metrics_selected" => Map.keys(thresholds),
        "metric_thresholds" => thresholds
      }

      %{panels: [favorite]} =
        InterfaceData.load_interface_metrics(HighCapacitySRQL, "node-g", favorites, favorites, [iface], :scope)

      {:ok, [section]} = InterfaceData.load_interface_metric_section(HighCapacitySRQL, "node-g", iface, [iface], :scope)

      for panel <- [favorite, section] do
        panel.assigns.reference_lines |> Enum.map(&{&1.series, &1.value}) |> Enum.sort()
      end
    end

    for speed <- [nil, 0], do: assert(lines.(speed, speed) == [[], []])

    known = [{"ifHCInOctets", 800.0}, {"ifHCOutOctets", 800.0}]
    for {speed, fallback} <- [{8_000, nil}, {0, 8_000}], do: assert(lines.(speed, fallback) == [known, known])
  end

  defmodule QuerySRQL do
    @moduledoc false

    def query(query, _opts) do
      send(self(), {:srql, query})
      {:ok, %{"results" => []}}
    end
  end

  test "section charts query the counters of the interface's own source" do
    section = fn iface ->
      InterfaceData.load_interface_metric_section(QuerySRQL, "node-f", %{"if_index" => 7}, [iface], :scope)
    end

    sysmon = %{
      "interface_uid" => "ifindex:7",
      "if_index" => 7,
      "metadata" => %{"source" => "sysmon"},
      "metrics_selected" => ["network.packets_recv"]
    }

    atom_keyed = %{
      if_index: 7,
      metadata: %{"source" => "sysmon"},
      available_metrics: [],
      metrics_selected: ["network.packets_recv"]
    }

    for iface <- [sysmon, atom_keyed] do
      assert {:empty, _query} = section.(iface)
      assert_received {:srql, query}
      assert query =~ "in:timeseries_metrics metric_type:sysmon.network"
      assert query =~ "network.packets_recv"
    end

    section.(%{sysmon | "metrics_selected" => []})
    refute_received {:srql, _query}

    unnamed = Map.delete(sysmon, "interface_uid")
    neighbor = Map.merge(unnamed, %{"if_index" => 6, "metrics_selected" => ["network.bytes_sent"]})
    ref = %{"if_index" => 7}

    assert {:empty, _query} =
             InterfaceData.load_interface_metric_section(QuerySRQL, "node-f", ref, [neighbor, unnamed], :scope)

    assert_received {:srql, query}
    assert query =~ "network.packets_recv"
    assert query =~ "if_index:7"

    catalog = [%{"name" => "ifInErrors", "oid" => ".1.3.6.1.2.1.2.2.1.14"}]
    section.(Map.merge(sysmon, %{"available_metrics" => catalog, "metrics_selected" => ["ifInErrors"]}))
    assert_received {:srql, "in:snmp_metrics" <> _rest}
  end

  test "converts per-metric interface thresholds to chart reference lines" do
    max_speed = 125_000_000.0

    interface = %{
      "metrics_selected" => ["ifInOctets", "ifInErrors", "ifOutErrors"],
      "metric_thresholds" => %{
        "ifInOctets" => %{
          "enabled" => true,
          "threshold_type" => "percentage",
          "comparison" => "gte",
          "value" => 80,
          "severity" => "critical"
        },
        "ifInErrors" => %{
          "enabled" => true,
          "threshold_type" => "absolute",
          "comparison" => "gt",
          "value" => 10,
          "severity" => "warning"
        },
        "ifOutErrors" => %{"enabled" => false, "comparison" => "gt", "value" => 1}
      }
    }

    lines = InterfaceData.interface_reference_lines(interface, max_speed)

    assert %{
             value: 100_000_000.0,
             label: "ifInOctets >= 80",
             severity: "critical",
             series: "ifInOctets"
           } in lines

    assert %{value: 10.0, label: "ifInErrors > 10", severity: "warning", series: "ifInErrors"} in lines
    refute Enum.any?(lines, &(&1.series == "ifOutErrors"))

    # The synthetic "Interface rate" capacity reference line is no longer
    # emitted: folding link capacity into the y-domain squashed real traffic to
    # ~0. Only user-defined thresholds render so the chart auto-scales to data.
    refute Enum.any?(lines, &(&1.label == "Interface rate"))
  end

  test "a threshold label shows its operator however the comparison is spelled" do
    for {comparison, symbol} <- [
          {"GT", ">"},
          {"Gte", ">="},
          {"LT", "<"},
          {"LTE", "<="},
          {"EQ", "="},
          {:gte, ">="}
        ] do
      threshold = %{"comparison" => comparison, "value" => 50}
      interface = %{"metrics_selected" => ["ifInErrors"], "metric_thresholds" => %{"ifInErrors" => threshold}}

      assert [%{label: label}] = InterfaceData.interface_reference_lines(interface, nil)
      assert label == "ifInErrors #{symbol} 50"
    end
  end

  test "favorite and section charts draw a threshold only while its own counter is collected" do
    threshold = %{"comparison" => "gt", "value" => 24}

    setting = %{
      metrics_enabled: true,
      metrics_selected: [],
      sysmon_metrics_selected: nil,
      favorited: true,
      metric_thresholds: %{"ifInOctets" => threshold, "ifHCOutOctets" => %{threshold | "value" => 11}},
      threshold_enabled: true,
      threshold_value: 2,
      threshold_comparison: :gt,
      threshold_metric: :errors,
      threshold_severity: :warning,
      internet_egress: false,
      egress_upstream_asn: nil,
      egress_vantage_id: nil,
      egress_port_speed_mbps: nil
    }

    favorites = MapSet.new(["ifindex:85"])
    row = %{"interface_uid" => "ifindex:85", "if_index" => 85}

    for {selected, drawn} <- [
          {["ifInOctets", "ifHCOutOctets", "ifInErrors"],
           [{"ifHCInOctets", 24}, {"ifHCOutOctets", 11}, {"ifInErrors", 2}]},
          {["ifInOctets"], [{"ifHCInOctets", 24}]},
          {["ifHCInOctets", "ifOutOctets"], []},
          {["ifHCOutOctets"], [{"ifHCOutOctets", 11}]},
          {[], []}
        ] do
      setting = %{setting | metrics_selected: selected, metrics_enabled: selected != []}
      [iface] = InterfaceData.apply_interface_settings([row], %{"ifindex:85" => setting})
      enabled = InterfaceData.metrics_enabled_uids([iface])

      %{panels: [favorite]} =
        InterfaceData.load_interface_metrics(HighCapacitySRQL, "node-i", favorites, enabled, [iface], :scope)

      {:ok, [section]} = InterfaceData.load_interface_metric_section(HighCapacitySRQL, "node-i", iface, [iface], :scope)

      for panel <- [favorite, section] do
        lines = Enum.map(panel.assigns.reference_lines, &{&1.series, &1.value})
        assert {selected, Enum.sort(lines)} == {selected, drawn}
      end
    end
  end

  test "a threshold line has the severity its events are raised with" do
    for {severity, drawn} <- [
          {%{}, "warning"},
          {%{"severity" => "info", "event" => %{"severity" => "critical"}}, "critical"},
          {%{"severity" => "critical", "event" => %{"severity" => "critical", "severity_id" => 1}}, "info"},
          {%{"event" => %{"severity" => "info", "severity_id" => 6}}, "critical"}
        ] do
      iface = %{
        "interface_uid" => "ifindex:84",
        "if_index" => 84,
        "metrics_selected" => ["ifInErrors"],
        "metric_thresholds" => %{"ifInErrors" => Map.merge(%{"comparison" => "gt", "value" => 2}, severity)}
      }

      {:ok, [panel]} = InterfaceData.load_interface_metric_section(HighCapacitySRQL, "node-h", iface, [iface], :scope)
      html = render_component(panel.plugin, %{id: "synthetic-panel", title: panel.title, panel_assigns: panel.assigns})

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[data-testid=timeseries-reference-line]")
             |> LazyHTML.attribute("data-reference-severity")
             |> Enum.uniq() == [drawn]
    end
  end

  test "interface metric section treats SRQL rate output as precomputed rates" do
    assert {:ok, [panel]} =
             InterfaceData.load_interface_metric_section(
               RateSRQL,
               "device-1",
               %{"if_index" => 9},
               [%{"if_index" => 9, "if_name" => "eth9"}],
               :scope,
               time_range: "last_1h",
               bucket: "1m",
               limit: 10
             )

    assert panel.assigns.rate_mode == :rate
    assert panel.assigns.chart_mode == :combined
  end
end
