defmodule ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery do
  @moduledoc false

  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics.Query
  alias ServiceRadarWebNGWeb.InterfaceLive.SnmpMetricNames

  @counter_window "last_24h"

  # The row limit is a guard, not a page size, so it is sized for the finest
  # bucket a caller may ask for (1m over a day) rather than for the default.
  @buckets_per_window 24 * 60
  @minimum_limit 3_600

  def source(interface), do: if(InterfaceMetrics.sysmon?(interface), do: :sysmon, else: :snmp)

  def available_metrics(_interface, :sysmon) do
    for name <- InterfaceMetrics.agent_counters() do
      %{"name" => name, "category" => if(name =~ "bytes", do: "traffic", else: "packets")}
    end
  end

  def available_metrics(interface, :snmp), do: InterfaceMetrics.catalog(interface["available_metrics"])

  @doc """
  The counters an operator charts for one source. An unset Sysmon selection inherits
  the stored SNMP choice; an empty one is explicitly off.
  """
  def selection(nil, _source), do: []

  def selection(settings, :sysmon) do
    case {Map.get(settings, :sysmon_metrics_selected), Map.get(settings, :metrics_enabled), snmp_names(settings)} do
      {names, _enabled, _snmp} when is_list(names) -> Enum.uniq(names)
      {nil, true, []} -> default_metrics(:sysmon)
      {nil, true, names} -> selected_metrics(names, :sysmon)
      _ -> []
    end
  end

  def selection(settings, :snmp), do: settings |> snmp_names() |> selected_metrics(:snmp)

  @doc "Whether the source charts anything, which for SNMP also needs collection on."
  def enabled?(settings, source) do
    selection(settings, source) != [] and (source == :sysmon or Map.get(settings, :metrics_enabled) == true)
  end

  @doc """
  The settings fields that store an edited selection for one source. Sysmon counters
  stored among the SNMP ones are not shown for SNMP, so an edit keeps them until
  collection is turned off.
  """
  def selection_attrs(names, source, settings \\ %{})
  def selection_attrs(names, :sysmon, _settings), do: %{sysmon_metrics_selected: names}
  def selection_attrs([], :snmp, _settings), do: %{metrics_selected: [], metrics_enabled: false}

  def selection_attrs(names, :snmp, settings) do
    hidden = Enum.filter(snmp_names(settings), &InterfaceMetrics.agent_counter?/1)
    %{metrics_selected: names ++ hidden, metrics_enabled: true}
  end

  defp snmp_names(nil), do: []
  defp snmp_names(settings), do: Map.get(settings, :metrics_selected) || []

  # Enabling from the device table saves the historical octet defaults. Total
  # packets are different from IF-MIB unicast, so keep the native packet names.
  def selected_metrics(names, :sysmon) do
    names
    |> Enum.map(fn
      name when name in ["ifInOctets", "ifHCInOctets"] -> "network.bytes_recv"
      name when name in ["ifOutOctets", "ifHCOutOctets"] -> "network.bytes_sent"
      name -> name
    end)
    |> Enum.filter(&InterfaceMetrics.agent_counter?/1)
    |> Enum.uniq()
  end

  def selected_metrics(names, :snmp), do: Enum.reject(names, &InterfaceMetrics.agent_counter?/1)

  def default_metrics(source), do: selected_metrics(InterfaceMetrics.default_selected(), source)

  def build_counter_query(device_uid, if_index, metric_names, source, opts \\ [])

  def build_counter_query(device_uid, if_index, metric_names, :sysmon, opts) do
    case selected_metrics(metric_names, :sysmon) do
      [] ->
        nil

      counters ->
        counter_query("in:timeseries_metrics metric_type:sysmon.network", device_uid, if_index, Enum.sort(counters), opts)
    end
  end

  def build_counter_query(device_uid, if_index, metric_names, :snmp, opts),
    do: build_snmp_counter_query(device_uid, if_index, metric_names, opts)

  def build_snmp_counter_query(device_uid, if_index, metric_names, opts \\ []) do
    counter_query("in:snmp_metrics", device_uid, if_index, normalize_metric_names(metric_names), opts)
  end

  defp counter_query(dataset, device_uid, if_index, names, opts) do
    time_range = Keyword.get(opts, :time_range, @counter_window)
    # A chart a few hundred pixels wide cannot draw a day of 1m buckets: that is
    # 1,440 points a series, most of them landing on a pixel already taken. The
    # window picks the bucket instead, as the sysmon charts do. agg:rate averages
    # the per-sample rates inside a bucket, so a coarser one stays a true rate.
    bucket = Keyword.get(opts, :bucket) || Query.bucket_for_time_range(time_range)
    limit = Keyword.get(opts, :limit, row_limit(names))

    [
      dataset,
      ~s(device_id:"#{escape_value(device_uid)}"),
      "if_index:#{if_index}",
      metric_filter(names),
      "time:#{time_range}",
      "bucket:#{bucket}",
      "agg:rate",
      "series:metric_name",
      "limit:#{limit}"
    ]
    |> Enum.reject(&blank?/1)
    |> Enum.join(" ")
  end

  def row_limit(metric_names) do
    metric_count =
      metric_names
      |> normalize_metric_names()
      |> length()
      |> max(1)

    max(@minimum_limit, metric_count * @buckets_per_window)
  end

  defp metric_filter([]), do: nil

  defp metric_filter(metric_names) do
    values = Enum.map_join(metric_names, ",", &~s("#{escape_value(&1)}"))

    "metric_name:[#{values}]"
  end

  defp normalize_metric_names(metric_names) when is_list(metric_names) do
    metric_names
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or &1 == "Unknown"))
    |> SnmpMetricNames.expand()
  end

  defp normalize_metric_names(_metric_names), do: []

  defp escape_value(value) do
    value
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
