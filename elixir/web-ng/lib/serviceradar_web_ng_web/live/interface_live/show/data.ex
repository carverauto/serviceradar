defmodule ServiceRadarWebNGWeb.InterfaceLive.Show.Data do
  @moduledoc false

  use ServiceRadarWebNGWeb, :verified_routes

  import ServiceRadarWebNGWeb.InterfaceLive.Show.Settings

  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsPanels
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.InterfaceLive.SnmpMetricNames

  require Logger

  @gnmi_panel_timeout_ms 15_000

  def load_interface(srql_module, device_uid, interface_uid, scope, opts \\ []) do
    if String.starts_with?(to_string(interface_uid), "gnmi:") do
      iface_name = String.trim_leading(to_string(interface_uid), "gnmi:")

      case InterfaceData.load_gnmi_interface_summaries(srql_module, device_uid, scope, interface: iface_name) do
        summaries when is_map(summaries) ->
          case Map.get(summaries, iface_name) do
            %{last_observed_at: observed_at, metrics: metrics} ->
              {%{
                 "device_id" => device_uid,
                 "interface_uid" => interface_uid,
                 "if_name" => iface_name,
                 "if_descr" => iface_name,
                 "gnmi_available" => true,
                 "gnmi_last_observed_at" => observed_at,
                 "gnmi_metrics_available" => Enum.reverse(metrics)
               }, nil}

            nil ->
              {nil, nil}
          end

        _ ->
          {nil, nil}
      end
    else
      query =
        "in:interfaces device_id:\"#{escape_value(device_uid)}\" " <>
          "interface_uid:\"#{escape_value(interface_uid)}\" latest:true limit:1"

      case srql_module.query(query, %{scope: scope}) do
        {:ok, %{"results" => [result | _]}} when is_map(result) ->
          merged =
            if Keyword.get(opts, :enrich_gnmi, true) do
              result
              |> enrich_interface_with_gnmi(srql_module, device_uid, scope)
              |> find_loaded_interface(result, interface_uid)
            else
              result
            end

          {merged, nil}

        {:ok, %{"results" => []}} ->
          {nil, nil}

        {:ok, _} ->
          {nil, nil}

        {:error, reason} ->
          {nil, "Failed to load interface: #{inspect(reason)}"}
      end
    end
  end

  defp enrich_interface_with_gnmi(result, srql_module, device_uid, scope) do
    iface_name =
      Enum.find([Map.get(result, "if_name"), Map.get(result, "if_descr")], fn candidate ->
        is_binary(candidate) and String.trim(candidate) != ""
      end)

    case iface_name do
      nil ->
        [result]

      name ->
        gnmi_by_name = InterfaceData.load_gnmi_interface_summaries(srql_module, device_uid, scope, interface: name)
        InterfaceData.merge_gnmi_interfaces([result], gnmi_by_name, device_uid)
    end
  end

  defp find_loaded_interface(interfaces, fallback, interface_uid) do
    Enum.find(interfaces, fn iface ->
      Map.get(iface, "interface_uid") == interface_uid or
        (is_binary(Map.get(fallback, "if_name")) and
           Map.get(iface, "if_name") == Map.get(fallback, "if_name"))
    end) || List.first(interfaces) || fallback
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

  def load_interface_metrics(srql_module, device_uid, interface, settings, scope, opts \\ [])

  def load_interface_metrics(_srql_module, _device_uid, nil, _settings, _scope, _opts) do
    %{panels: [], error: nil, message: nil}
  end

  def load_interface_metrics(srql_module, device_uid, interface, settings, scope, opts) do
    source = MetricsQuery.source(interface)

    cond do
      source == :sysmon and not MetricsQuery.enabled?(settings, source) ->
        %{panels: [], error: nil, message: "Select a Sysmon counter under Interface Charts to see its history."}

      source == :gnmi and not MetricsQuery.enabled?(settings, source) ->
        %{
          panels: [],
          error: nil,
          message: "gNMI charts are hidden for this interface. Enable charts to resume streaming."
        }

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

      source == :gnmi ->
        fetch_gnmi_interface_metrics(srql_module, device_uid, interface, settings, scope, opts)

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
        fetch_interface_metrics(srql_module, device_uid, interface, settings, scope, opts)
    end
  end

  defp fetch_gnmi_interface_metrics(srql_module, device_uid, interface, settings, scope, opts) do
    interface_name =
      Map.get(interface, "if_name") ||
        Map.get(interface, "if_descr") ||
        Map.get(interface, "name") ||
        ""

    query_opts =
      opts
      |> Keyword.take([:time_range, :bucket])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Keyword.put_new(:time_range, "last_1h")

    if String.trim(to_string(interface_name)) == "" do
      %{
        panels: [],
        error: nil,
        message: "This gNMI interface does not have an interface name for sample lookup."
      }
    else
      if_speed_bps = InterfaceMetrics.link_speed_bps(interface)
      if_speed_bytes_per_sec = if is_number(if_speed_bps), do: if_speed_bps / 8
      metric_groups = chart_groups(settings, :gnmi)
      reference_lines = metric_threshold_reference_lines(settings, if_speed_bytes_per_sec)

      counter_names = metric_query_names(settings, :gnmi)
      time_range = Keyword.get(query_opts, :time_range, "last_1h")

      counter_query =
        MetricsQuery.build_gnmi_counter_query(device_uid, interface_name, counter_names, query_opts)

      errors_query =
        MetricsQuery.build_gnmi_errors_query(
          device_uid,
          interface_name,
          Keyword.put(query_opts, :exclude, counter_names)
        )

      qos_query =
        MetricsQuery.build_gnmi_qos_query(
          device_uid,
          interface_name,
          Keyword.put(query_opts, :exclude, counter_names)
        )

      optics_query =
        MetricsQuery.build_gnmi_optics_query(device_uid, interface_name, query_opts)

      mtu_query =
        MetricsQuery.build_gnmi_gauge_query(device_uid, interface_name, ["gnmi.interface.mtu"], query_opts)

      panel_specs =
        Enum.reject(
          [
            {counter_query, if_speed_bytes_per_sec, metric_groups, reference_lines, "gnmi-counters", nil},
            {errors_query, nil, [], [], "gnmi-errors", "Errors & Discards"},
            {qos_query, nil, [], [], "gnmi-qos", "RoCEv2 / Lossless QoS"},
            {optics_query, nil, [], [], "gnmi-optics", "Optics / Transceiver DOM"},
            {mtu_query, nil, [], [], "gnmi-mtu", "Interface MTU"}
          ],
          fn {query, _speed, _groups, _refs, _prefix, _title} -> is_nil(query) end
        )

      panels =
        panel_specs
        |> Task.async_stream(
          fn {query, speed, groups, refs, id_prefix, title} ->
            try do
              run_gnmi_panel_query(srql_module, query, scope, speed, groups, refs, id_prefix, title)
            catch
              :exit, reason ->
                log_gnmi_panel_failure(device_uid, id_prefix, reason)
                []
            end
          end,
          max_concurrency: 5,
          ordered: true,
          timeout: @gnmi_panel_timeout_ms,
          on_timeout: :kill_task
        )
        |> Enum.zip(panel_specs)
        |> Enum.flat_map(fn
          {{:ok, panel_list}, _spec} ->
            panel_list

          {{:exit, reason}, {_query, _speed, _groups, _refs, id_prefix, _title}} ->
            log_gnmi_panel_failure(device_uid, id_prefix, reason)
            []
        end)

      if panels == [] do
        %{
          panels: [],
          error: nil,
          message: "No gNMI samples matched interface #{interface_name} in #{time_range_label(time_range)}."
        }
      else
        %{panels: panels, error: nil, message: nil}
      end
    end
  end

  defp run_gnmi_panel_query(srql_module, query, scope, speed, groups, refs, id_prefix, title) do
    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results} = response} when is_list(results) and results != [] ->
        panels = build_metrics_panels(response, speed, groups, refs)

        Enum.with_index(panels, fn panel, idx ->
          panel
          |> Map.put(:id, "#{id_prefix}-#{panel.id}-#{idx}")
          |> maybe_override_panel_title(title, idx)
        end)

      _ ->
        []
    end
  rescue
    FunctionClauseError -> []
  end

  defp log_gnmi_panel_failure(device_uid, id_prefix, reason) do
    Logger.warning("gNMI interface metrics panel #{id_prefix} failed",
      device_uid: device_uid,
      reason: inspect(reason)
    )
  end

  defp maybe_override_panel_title(panel, nil, _idx), do: panel
  defp maybe_override_panel_title(panel, title, 0), do: %{panel | title: title}
  defp maybe_override_panel_title(panel, title, idx), do: %{panel | title: "#{title} (#{idx + 1})"}

  defp fetch_interface_metrics(srql_module, device_uid, interface, settings, scope, opts) do
    if_index = Map.get(interface, "if_index")
    query_opts = opts |> Keyword.take([:time_range, :bucket]) |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    time_range = Keyword.get(query_opts, :time_range, "last_24h")

    # SRQL agg:rate returns per-second rates; Timeseries uses rate_mode :rate
    # below only for units/labels, never for a second client-side delta.
    source = MetricsQuery.source(interface)

    query =
      MetricsQuery.build_counter_query(device_uid, if_index, metric_query_names(settings, source), source, query_opts)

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
          message:
            "No Sysmon rates for this interface in #{time_range_label(time_range)}. Check the agent’s network metrics."
        }

      {:ok, %{"results" => []}} ->
        %{
          panels: [
            interface_metrics_empty_panel(
              :no_data,
              "No metrics data available yet",
              "SNMP metrics are enabled, but no samples matched this interface in #{time_range_label(time_range)}."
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
      "gnmi.interface.in_octets" -> "Inbound"
      "gnmi.interface.out_octets" -> "Outbound"
      "gnmi.interface.in_errors" -> "In Errors"
      "gnmi.interface.out_errors" -> "Out Errors"
      "gnmi.interface.in_discards" -> "In Discards"
      "gnmi.interface.out_discards" -> "Out Discards"
      "gnmi.interface.fcs_errors" -> "FCS Errors"
      "gnmi.interface.mtu" -> "MTU"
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

  defp metric_query_names(settings, :gnmi) do
    grouped_metrics = settings |> chart_groups(:gnmi) |> Enum.flat_map(&(&1["metrics"] || []))
    MetricsQuery.selection(settings, :gnmi) ++ MetricsQuery.selected_metrics(grouped_metrics, :gnmi)
  end

  defp time_range_label("last_15m"), do: "the last 15 minutes"
  defp time_range_label("last_1h"), do: "the last hour"
  defp time_range_label("last_6h"), do: "the last 6 hours"
  defp time_range_label("last_24h"), do: "the last 24 hours"
  defp time_range_label(_other), do: "the selected window"

  def escape_value(value) when is_binary(value) do
    String.replace(value, "\"", "\\\"")
  end
end
