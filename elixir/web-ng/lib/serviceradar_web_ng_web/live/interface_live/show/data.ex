defmodule ServiceRadarWebNGWeb.InterfaceLive.Show.Data do
  @moduledoc false

  use ServiceRadarWebNGWeb, :verified_routes

  import ServiceRadarWebNGWeb.InterfaceLive.Show.Settings

  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsPanels
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.InterfaceLive.SnmpMetricNames

  require Logger

  def load_interface(srql_module, device_uid, interface_uid, scope) do
    query =
      "in:interfaces device_id:\"#{escape_value(device_uid)}\" " <>
        "interface_uid:\"#{escape_value(interface_uid)}\" latest:true limit:1"

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => [result | _]}} when is_map(result) ->
        {result, nil}

      {:ok, %{"results" => []}} ->
        {nil, nil}

      {:ok, _} ->
        {nil, nil}

      {:error, reason} ->
        {nil, "Failed to load interface: #{inspect(reason)}"}
    end
  end

  # include_retired:true: a device marked source_retired still has its detail pages.
  def load_device(srql_module, device_uid, scope) do
    query = "in:devices uid:\"#{escape_value(device_uid)}\" include_retired:true limit:1"

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => [result | _]}} when is_map(result) ->
        {result, nil}

      _ ->
        {nil, nil}
    end
  end

  def load_interface_metrics(_srql_module, _device_uid, nil, _settings, _scope) do
    %{panels: [], error: nil, message: nil}
  end

  def load_interface_metrics(srql_module, device_uid, interface, settings, scope) do
    source = MetricsQuery.source(interface)

    cond do
      source == :sysmon and not MetricsQuery.enabled?(settings, source) ->
        %{panels: [], error: nil, message: "Select a Sysmon counter under Interface Charts to see its history."}

      not MetricsQuery.enabled?(settings, source) ->
        %{
          panels: [
            interface_metrics_empty_panel(
              :disabled,
              "Metrics collection disabled",
              "Enable SNMP metrics collection and select at least one metric for this interface."
            )
          ],
          error: nil,
          message: nil
        }

      is_nil(Map.get(interface, "if_index")) ->
        %{
          panels: [
            interface_metrics_empty_panel(
              :disabled,
              "Missing SNMP interface index",
              "This interface has no ifIndex, so SNMP metric samples cannot be matched to it."
            )
          ],
          error: nil,
          message: nil
        }

      true ->
        fetch_interface_metrics(srql_module, device_uid, interface, settings, scope)
    end
  end

  defp fetch_interface_metrics(srql_module, device_uid, interface, settings, scope) do
    if_index = Map.get(interface, "if_index")

    # SRQL agg:rate returns per-second rates; Timeseries uses rate_mode :rate
    # below only for units/labels, never for a second client-side delta.
    source = MetricsQuery.source(interface)
    query = MetricsQuery.build_counter_query(device_uid, if_index, metric_query_names(settings, source), source)

    # Get interface speed for proper graph scaling (bps -> bytes per second)
    if_speed_bps = InterfaceMetrics.link_speed_bps(interface)
    if_speed_bytes_per_sec = if is_number(if_speed_bps), do: if_speed_bps / 8

    # Get user-defined metric groups for composite charts
    metric_groups = chart_groups(settings, source)

    reference_lines = metric_threshold_reference_lines(settings, if_speed_bytes_per_sec)

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results} = response} when is_list(results) and results != [] ->
        panels = build_metrics_panels(response, if_speed_bytes_per_sec, metric_groups, reference_lines)
        %{panels: panels, error: nil, message: nil}

      {:ok, %{"results" => []}} when source == :sysmon ->
        %{
          panels: [],
          error: nil,
          message: "No Sysmon rates for this interface in the last 24 hours. Check the agent’s network metrics."
        }

      {:ok, %{"results" => []}} ->
        %{
          panels: [
            interface_metrics_empty_panel(
              :no_data,
              "No metrics data available yet",
              "SNMP metrics are enabled, but no samples matched this interface in the last 24 hours."
            )
          ],
          error: nil,
          message: nil
        }

      {:error, reason} ->
        Logger.warning("Interface metrics failed to load",
          device_uid: device_uid,
          if_index: if_index,
          reason: inspect(reason)
        )

        if source == :sysmon do
          %{panels: [], error: "Could not load Sysmon rates for this interface.", message: nil}
        else
          %{
            panels: [
              interface_metrics_empty_panel(
                :query_error,
                "Metrics query failed",
                "SNMP metric samples could not be loaded for this interface. Check logs and SNMP settings."
              )
            ],
            error: nil,
            message: nil
          }
        end

      _ ->
        %{panels: [], error: nil, message: nil}
    end
  end

  defp interface_metrics_empty_panel(kind, title, detail) do
    %{
      id: "empty-state",
      plugin: Timeseries,
      title: "Metrics History",
      assigns: %{
        series_points: [],
        chart_mode: :single,
        rate_mode: :rate,
        empty_state: %{
          kind: kind,
          title: title,
          detail: detail,
          link_href: ~p"/settings/snmp",
          link_label: "SNMP settings"
        }
      }
    }
  end

  # Use the same SRQL decoder for grouped and individual charts. The renderer
  # needs the original counter names to distinguish packet rates from bytes.
  defp build_metrics_panels(response, speed, groups, reference_lines) do
    rows = Map.get(response, "results", [])
    opts = [max_speed_bytes_per_sec: speed, reference_lines: reference_lines]

    grouped =
      Enum.flat_map(groups, fn group ->
        names = group["metrics"] || []
        selected = Enum.filter(rows, &SnmpMetricNames.selected?(metric_result_name(&1), names))
        title = group["name"] || "Combined Chart"

        response
        |> Map.put("results", selected)
        |> MetricsPanels.from_srql(Keyword.merge(opts, id: "group-#{group["id"]}", title: title))
        |> Enum.map(fn panel ->
          assigns = Map.merge(panel.assigns, %{combine_all_series: true, combined_title: title, group_id: group["id"]})
          %{panel | assigns: assigns}
        end)
      end)

    grouped_names = Enum.flat_map(groups, &(&1["metrics"] || []))
    remaining = Enum.reject(rows, &SnmpMetricNames.selected?(metric_result_name(&1), grouped_names))
    individual = MetricsPanels.from_srql(Map.put(response, "results", remaining), opts)

    grouped ++ individual
  end

  defp metric_result_name(row), do: row["metric_name"] || row[:metric_name] || row["series"] || row[:series]

  defp metric_threshold_reference_lines(settings, max_speed_bytes_per_sec) do
    settings
    |> settings_map_value(:metric_thresholds)
    |> Enum.map(fn {metric_name, config} ->
      metric_threshold_reference_line(settings, to_string(metric_name), config, max_speed_bytes_per_sec)
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp metric_threshold_reference_line(settings, metric_name, config, max_speed_bytes_per_sec) do
    with true <- InterfaceMetrics.evaluated_threshold?(settings.metrics_selected, metric_name, config),
         threshold_value when is_number(threshold_value) <-
           threshold_chart_value(metric_name, config, max_speed_bytes_per_sec) do
      %{
        value: threshold_value,
        label: threshold_reference_label(metric_name, config),
        severity: InterfaceMetrics.event_severity(config),
        series: metric_name
      }
    else
      _ -> nil
    end
  end

  defp threshold_chart_value(metric_name, config, max_speed_bytes_per_sec) do
    value = InterfaceMetrics.threshold_number(config_value(config, :value))
    octets? = InterfaceMetrics.octet_counter?(metric_name)

    case {config_value(config, :threshold_type), octets?, max_speed_bytes_per_sec, value} do
      {"percentage", true, speed, percent} when is_number(speed) and speed > 0 and is_number(percent) ->
        speed * percent / 100.0

      {"percentage", _, _, _} ->
        nil

      {_, _, _, number} when is_number(number) ->
        number

      _ ->
        nil
    end
  end

  defp threshold_reference_label(metric_name, config) do
    comparison =
      config
      |> config_value(:comparison)
      |> to_string()
      |> String.downcase()
      |> comparison_symbol()

    value = config_value(config, :value)

    case config_value(config, :threshold_type) do
      "percentage" -> "#{format_metric_series_name(metric_name)} #{comparison} #{value}%"
      _ -> "#{format_metric_series_name(metric_name)} #{comparison} #{value}"
    end
  end

  defp comparison_symbol("gt"), do: ">"
  defp comparison_symbol("gte"), do: ">="
  defp comparison_symbol("lt"), do: "<"
  defp comparison_symbol("lte"), do: "<="
  defp comparison_symbol("eq"), do: "="
  defp comparison_symbol(_), do: "threshold"

  # Format metric name for display in chart legend
  defp format_metric_series_name(name) when is_binary(name) do
    case SnmpMetricNames.base_name(name) do
      "ifInOctets" -> "Inbound"
      "ifOutOctets" -> "Outbound"
      "ifHCInOctets" -> "Inbound"
      "ifHCOutOctets" -> "Outbound"
      "ifInErrors" -> "In Errors"
      "ifOutErrors" -> "Out Errors"
      "ifInDiscards" -> "In Discards"
      "ifOutDiscards" -> "Out Discards"
      "ifInUcastPkts" -> "In Packets"
      "ifOutUcastPkts" -> "Out Packets"
      "ifHCInUcastPkts" -> "In Packets"
      "ifHCOutUcastPkts" -> "Out Packets"
      other -> other
    end
  end

  defp format_metric_series_name(name), do: to_string(name)

  def chart_groups(settings, source) do
    settings
    |> settings_list_value(:metric_groups)
    |> Enum.filter(&(InterfaceMetrics.group_source(&1) == source))
  end

  # A hidden Sysmon counter stays hidden in its groups; SNMP groups chart every member.
  defp metric_query_names(settings, :sysmon), do: MetricsQuery.selection(settings, :sysmon)

  defp metric_query_names(settings, :snmp) do
    grouped_metrics = settings |> chart_groups(:snmp) |> Enum.flat_map(&(&1["metrics"] || []))
    MetricsQuery.selection(settings, :snmp) ++ MetricsQuery.selected_metrics(grouped_metrics, :snmp)
  end

  def escape_value(value) when is_binary(value) do
    String.replace(value, "\"", "\\\"")
  end
end
