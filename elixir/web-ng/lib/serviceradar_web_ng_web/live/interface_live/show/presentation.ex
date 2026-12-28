defmodule ServiceRadarWebNGWeb.InterfaceLive.Show.Presentation do
  @moduledoc false

  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries.Metrics
  alias ServiceRadarWebNGWeb.InterfaceLive.SnmpMetricNames

  def interface_name(iface) do
    Map.get(iface, "if_name") ||
      Map.get(iface, "if_descr") ||
      Map.get(iface, "if_alias") ||
      "Unknown Interface"
  end

  def interface_description(iface) do
    name = interface_name(iface)
    descr = Map.get(iface, "if_descr")

    if descr && descr != name, do: descr
  end

  def device_name(device) do
    Map.get(device, "name") ||
      Map.get(device, "hostname") ||
      Map.get(device, "ip") ||
      "Device"
  end

  def format_interface_id(iface) do
    case Map.get(iface, "if_index") do
      nil -> Map.get(iface, "interface_uid")
      idx when is_integer(idx) -> Integer.to_string(idx)
      idx -> idx
    end
  end

  def format_ip_list(iface) do
    case Map.get(iface, "ip_addresses", []) do
      list when is_list(list) and list != [] -> Enum.join(list, ", ")
      _ -> nil
    end
  end

  def format_speed(iface) do
    bps = Map.get(iface, "speed_bps") || Map.get(iface, "if_speed")
    format_bps(bps)
  end

  def format_bps(nil), do: nil

  def format_bps(bps) when is_number(bps) do
    cond do
      bps >= 1_000_000_000_000 -> "#{Float.round(bps / 1_000_000_000_000 * 1.0, 1)} Tbps"
      bps >= 1_000_000_000 -> "#{Float.round(bps / 1_000_000_000 * 1.0, 1)} Gbps"
      bps >= 1_000_000 -> "#{Float.round(bps / 1_000_000 * 1.0, 1)} Mbps"
      bps >= 1_000 -> "#{Float.round(bps / 1_000 * 1.0, 1)} Kbps"
      true -> "#{bps} bps"
    end
  end

  def format_value(nil), do: "—"
  def format_value(""), do: "—"
  def format_value(value) when is_list(value), do: Enum.join(value, ", ")
  def format_value(value), do: to_string(value)

  # Status styling functions
  def oper_status_variant(1), do: "success"
  def oper_status_variant(2), do: "error"
  def oper_status_variant(3), do: "warning"
  def oper_status_variant(_), do: "ghost"

  def oper_status_icon(1), do: "hero-arrow-up-circle"
  def oper_status_icon(2), do: "hero-arrow-down-circle"
  def oper_status_icon(3), do: "hero-beaker"
  def oper_status_icon(_), do: "hero-question-mark-circle"

  def oper_status_text(1), do: "Up"
  def oper_status_text(2), do: "Down"
  def oper_status_text(3), do: "Testing"
  def oper_status_text(_), do: "Unknown"

  def admin_status_variant(1), do: "success"
  def admin_status_variant(2), do: "warning"
  def admin_status_variant(3), do: "info"
  def admin_status_variant(_), do: "ghost"

  def admin_status_icon(1), do: "hero-check-circle"
  def admin_status_icon(2), do: "hero-pause-circle"
  def admin_status_icon(3), do: "hero-beaker"
  def admin_status_icon(_), do: "hero-question-mark-circle"

  def admin_status_text(1), do: "Enabled"
  def admin_status_text(2), do: "Disabled"
  def admin_status_text(3), do: "Testing"
  def admin_status_text(_), do: "Unknown"

  def egress_speed_placeholder(interface) do
    case InterfaceMetrics.link_speed_bps(interface) do
      bps when is_integer(bps) and bps >= 1_000_000 ->
        "Auto (#{div(bps, 1_000_000)} Mbps)"

      _ ->
        "e.g., 1000"
    end
  end

  def format_mbps(mbps) when is_integer(mbps) and mbps >= 1_000 do
    if rem(mbps, 1_000) == 0 do
      "#{div(mbps, 1_000)} Gbps"
    else
      "#{Float.round(mbps / 1_000, 1)} Gbps"
    end
  end

  def format_mbps(mbps) when is_integer(mbps), do: "#{mbps} Mbps"
  def format_mbps(_), do: nil

  def threshold_value_label("percentage"), do: "Threshold (%)"
  def threshold_value_label(_), do: "Threshold Value"

  def threshold_placeholder("%"), do: "e.g., 80"
  def threshold_placeholder("B/s"), do: "e.g., 10000000"
  def threshold_placeholder(_), do: "e.g., 100"

  def threshold_unit("percentage", _metric_name), do: "%"

  def threshold_unit(_threshold_type, metric_name) do
    case Metrics.unit_for_series(metric_name, %{}, :rate) do
      :bytes_per_sec -> "B/s"
      :count_per_sec -> "packets/s"
      :errors_per_sec -> "errors/s"
      _ -> "/s"
    end
  end

  # Available metrics helpers
  def metric_display_name(metric) when is_map(metric) do
    metric |> metric_raw_name() |> SnmpMetricNames.base_name() |> Metrics.humanize_series_name()
  end

  def metric_display_name(_), do: "Unknown"

  def metric_raw_name(metric) when is_map(metric) do
    Map.get(metric, "name") || Map.get(metric, :name) || "Unknown"
  end

  def metric_raw_name(_), do: "Unknown"

  def metric_supports_64bit?(metric) when is_map(metric) do
    Map.get(metric, "supports_64bit") || Map.get(metric, :supports_64bit) || false
  end

  def metric_supports_64bit?(_), do: false

  def metric_category_icon(metric) when is_map(metric) do
    category = Map.get(metric, "category") || Map.get(metric, :category) || "unknown"

    case category do
      "traffic" -> "hero-arrow-trending-up"
      "errors" -> "hero-exclamation-triangle"
      "packets" -> "hero-cube"
      "environmental" -> "hero-cpu-chip"
      "status" -> "hero-signal"
      _ -> "hero-chart-bar"
    end
  end

  def metric_category_icon(_), do: "hero-chart-bar"

  def metric_category_label(metric) when is_map(metric) do
    category = Map.get(metric, "category") || Map.get(metric, :category) || "unknown"

    case category do
      "traffic" -> "Traffic"
      "errors" -> "Errors"
      "packets" -> "Packets"
      "environmental" -> "Environmental"
      "status" -> "Status"
      _ -> "Metric"
    end
  end

  def metric_category_label(_), do: "Metric"

  def metric_selected?(metric, selected_metrics) when is_map(metric) do
    metric_name = metric_raw_name(metric)
    metric_name != "Unknown" and metric_name in selected_metrics
  end

  def metric_selected?(_metric, _selected_metrics), do: false
end
