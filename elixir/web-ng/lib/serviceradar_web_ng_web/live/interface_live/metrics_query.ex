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
  @default_max_gap_seconds 120
  @max_trustworthy_link_speed_bps 10_000_000_000_000

  @gnmi_counter_metrics ~w(
    gnmi.interface.in_octets
    gnmi.interface.out_octets
    gnmi.interface.in_errors
    gnmi.interface.out_errors
    gnmi.interface.in_discards
    gnmi.interface.out_discards
    gnmi.interface.fcs_errors
    gnmi.qos.ecn_marked
    gnmi.qos.pfc_rx
    gnmi.qos.pfc_tx
    gnmi.qos.cnp_rx
    gnmi.qos.cnp_tx
    gnmi.qos.queue_drops
    gnmi.transceiver.post_fec_uncorrectable
  )

  @gnmi_gauge_metrics ~w(
    gnmi.interface.mtu
    gnmi.qos.buffer_watermark
    gnmi.transceiver.tx_power
    gnmi.transceiver.rx_power
    gnmi.transceiver.temperature
    gnmi.transceiver.voltage
    gnmi.transceiver.pre_fec_ber
  )

  @gnmi_default_counters ~w(gnmi.interface.in_octets gnmi.interface.out_octets)

  @gnmi_error_metrics ~w(
    gnmi.interface.in_errors
    gnmi.interface.out_errors
    gnmi.interface.in_discards
    gnmi.interface.out_discards
    gnmi.interface.fcs_errors
  )

  @gnmi_qos_metrics ~w(
    gnmi.qos.ecn_marked
    gnmi.qos.pfc_rx
    gnmi.qos.pfc_tx
    gnmi.qos.cnp_rx
    gnmi.qos.cnp_tx
    gnmi.qos.queue_drops
  )

  @gnmi_optics_metrics ~w(
    gnmi.transceiver.tx_power
    gnmi.transceiver.rx_power
    gnmi.transceiver.temperature
    gnmi.transceiver.voltage
    gnmi.transceiver.pre_fec_ber
  )

  @doc "All supported gNMI counter metric names."
  def gnmi_counter_metrics, do: @gnmi_counter_metrics

  @doc "All supported gNMI gauge metric names."
  def gnmi_gauge_metrics, do: @gnmi_gauge_metrics

  @doc "Interface error and discard counter names."
  def gnmi_error_metrics, do: @gnmi_error_metrics

  @doc "RoCEv2 / Lossless QoS counter names."
  def gnmi_qos_metrics, do: @gnmi_qos_metrics

  @doc "Optics / Transceiver DOM gauge names."
  def gnmi_optics_metrics, do: @gnmi_optics_metrics

  @doc "Returns true when `interface` is backed by gNMI telemetry."
  def gnmi?(%{} = interface) do
    metadata = Map.get(interface, "metadata") || Map.get(interface, :metadata) || %{}
    sources = List.wrap(Map.get(interface, "sources") || Map.get(interface, :sources))

    Map.get(interface, "telemetry_source") in ["gnmi", :gnmi] or
      Map.get(interface, "gnmi_available") == true or
      Map.get(metadata, "source") == "gnmi" or
      "gnmi" in sources
  end

  def gnmi?(_), do: false

  def source(interface) do
    cond do
      gnmi?(interface) -> :gnmi
      InterfaceMetrics.sysmon?(interface) -> :sysmon
      true -> :snmp
    end
  end

  def available_metrics(_interface, :sysmon) do
    for name <- InterfaceMetrics.agent_counters() do
      %{"name" => name, "category" => if(name =~ "bytes", do: "traffic", else: "packets")}
    end
  end

  def available_metrics(interface, :gnmi) do
    observed =
      interface
      |> Map.get("gnmi_metrics_available")
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 == ""))

    names =
      if observed == [] do
        @gnmi_default_counters ++ ~w(gnmi.interface.mtu gnmi.interface.in_errors gnmi.interface.out_errors)
      else
        observed
      end

    Enum.map(names, fn name ->
      %{"name" => name, "category" => gnmi_metric_category(name)}
    end)
  end

  def available_metrics(interface, :snmp), do: InterfaceMetrics.catalog(interface["available_metrics"])

  @doc """
  The counters an operator charts for one source. An unset Sysmon selection inherits
  the stored SNMP choice; an empty one is explicitly off.
  """
  def selection(nil, :gnmi), do: @gnmi_default_counters
  def selection(nil, _source), do: []

  def selection(settings, :sysmon) do
    case {Map.get(settings, :sysmon_metrics_selected), Map.get(settings, :metrics_enabled), snmp_names(settings)} do
      {names, _enabled, _snmp} when is_list(names) -> Enum.uniq(names)
      {nil, true, []} -> default_metrics(:sysmon)
      {nil, true, names} -> selected_metrics(names, :sysmon)
      _ -> []
    end
  end

  def selection(settings, :gnmi) do
    case selected_metrics(snmp_names(settings), :gnmi) do
      [] -> if Map.get(settings, :metrics_enabled) == false, do: [], else: @gnmi_default_counters
      selected -> selected
    end
  end

  def selection(settings, :snmp), do: settings |> snmp_names() |> selected_metrics(:snmp)

  @doc "Whether the source charts anything, which for SNMP also needs collection on."
  def enabled?(settings, :gnmi), do: selection(settings, :gnmi) != []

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
  def selection_attrs([], :gnmi, _settings), do: %{metrics_selected: [], metrics_enabled: false}
  def selection_attrs(names, :gnmi, _settings), do: %{metrics_selected: names, metrics_enabled: true}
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

  def selected_metrics(names, :gnmi) do
    names
    |> Enum.map(fn
      name when name in ["ifInOctets", "ifHCInOctets", "in_octets"] -> "gnmi.interface.in_octets"
      name when name in ["ifOutOctets", "ifHCOutOctets", "out_octets"] -> "gnmi.interface.out_octets"
      name when name in ["ifInErrors", "in_errors"] -> "gnmi.interface.in_errors"
      name when name in ["ifOutErrors", "out_errors"] -> "gnmi.interface.out_errors"
      name when name in ["ifInDiscards", "in_discards"] -> "gnmi.interface.in_discards"
      name when name in ["ifOutDiscards", "out_discards"] -> "gnmi.interface.out_discards"
      "fcs_errors" -> "gnmi.interface.fcs_errors"
      "mtu" -> "gnmi.interface.mtu"
      name -> to_string(name)
    end)
    |> Enum.filter(&(&1 in @gnmi_counter_metrics or &1 in @gnmi_gauge_metrics))
    |> Enum.uniq()
  end

  def selected_metrics(names, :snmp) do
    Enum.reject(names, &(InterfaceMetrics.agent_counter?(&1) or gnmi_metric_name?(&1)))
  end

  def default_metrics(:gnmi), do: @gnmi_default_counters
  def default_metrics(source), do: selected_metrics(InterfaceMetrics.default_selected(), source)

  def build_counter_query(device_uid, interface_ref, metric_names, source, opts \\ [])

  def build_counter_query(device_uid, if_index, metric_names, :sysmon, opts) do
    case selected_metrics(metric_names, :sysmon) do
      [] ->
        nil

      counters ->
        counter_query("in:timeseries_metrics metric_type:sysmon.network", device_uid, if_index, Enum.sort(counters), opts)
    end
  end

  def build_counter_query(device_uid, interface_name, metric_names, :gnmi, opts) do
    build_gnmi_counter_query(device_uid, interface_name, metric_names, opts)
  end

  def build_counter_query(device_uid, if_index, metric_names, :snmp, opts),
    do: build_snmp_counter_query(device_uid, if_index, metric_names, opts)

  def build_snmp_counter_query(device_uid, if_index, metric_names, opts \\ []) do
    counter_query("in:snmp_metrics", device_uid, if_index, normalize_metric_names(metric_names), opts)
  end

  @doc """
  Builds an SRQL `in:gnmi_metrics` (`metric_type:gnmi`) counter rate query scoped
  strictly to `device_uid` and verbatim `interface_name` (preserving
  slash-containing interface keys like `"Ethernet1/1"` or `"port/1"`, never
  inventing `if_index`).
  """
  def build_gnmi_counter_query(device_uid, interface_name, metric_names, opts \\ [])

  def build_gnmi_counter_query(device_uid, interface_name, metric_names, opts)
      when is_binary(device_uid) and device_uid != "" and is_binary(interface_name) do
    trimmed_iface = String.trim(interface_name)

    counters =
      metric_names
      |> selected_metrics(:gnmi)
      |> Enum.reject(&(&1 in @gnmi_gauge_metrics))
      |> Enum.sort()

    if trimmed_iface == "" or counters == [] do
      nil
    else
      gnmi_query(device_uid, interface_name, counters, "rate", opts)
    end
  end

  def build_gnmi_counter_query(_device_uid, _interface_name, _metric_names, _opts), do: nil

  @doc """
  Builds an SRQL `in:gnmi_metrics` gauge query (`agg:avg`) for MTU, RoCE buffer
  watermarks, and Optics DOM gauges scoped to `device_uid` and verbatim
  `interface_name`.
  """
  def build_gnmi_gauge_query(device_uid, interface_name, metric_names, opts \\ [])

  def build_gnmi_gauge_query(device_uid, interface_name, metric_names, opts)
      when is_binary(device_uid) and device_uid != "" and is_binary(interface_name) do
    gauges =
      metric_names
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.filter(&(&1 in @gnmi_gauge_metrics))
      |> Enum.uniq()
      |> Enum.sort()

    if String.trim(interface_name) == "" or gauges == [] do
      nil
    else
      gnmi_query(device_uid, interface_name, gauges, "avg", opts)
    end
  end

  def build_gnmi_gauge_query(_device_uid, _interface_name, _metric_names, _opts), do: nil

  @doc "Builds an SRQL `in:gnmi_metrics` query for interface error and discard counters."
  def build_gnmi_errors_query(device_uid, interface_name, opts \\ []) do
    exclude = opts |> Keyword.get(:exclude, []) |> selected_metrics(:gnmi)
    build_gnmi_counter_query(device_uid, interface_name, @gnmi_error_metrics -- exclude, opts)
  end

  @doc "Builds an SRQL `in:gnmi_metrics` query for RoCEv2 / lossless QoS counters."
  def build_gnmi_qos_query(device_uid, interface_name, opts \\ []) do
    exclude = opts |> Keyword.get(:exclude, []) |> selected_metrics(:gnmi)
    build_gnmi_counter_query(device_uid, interface_name, @gnmi_qos_metrics -- exclude, opts)
  end

  @doc "Builds an SRQL `in:gnmi_metrics` query for Optics / Transceiver DOM gauges."
  def build_gnmi_optics_query(device_uid, interface_name, opts \\ []) do
    build_gnmi_gauge_query(device_uid, interface_name, @gnmi_optics_metrics, opts)
  end

  defp gnmi_query(device_uid, interface_name, names, agg, opts) do
    time_range = Keyword.get(opts, :time_range, @counter_window)
    bucket = Keyword.get(opts, :bucket) || Query.bucket_for_time_range(time_range)

    [
      "in:gnmi_metrics",
      ~s(device_id:"#{escape_value(device_uid)}"),
      ~s(interface:"#{escape_value(interface_name)}"),
      metric_filter(names),
      "time:#{time_range}",
      "bucket:#{bucket}",
      "agg:#{agg}",
      "series:metric_name",
      "limit:#{row_limit(names)}"
    ]
    |> Enum.reject(&blank?/1)
    |> Enum.join(" ")
  end

  defp counter_query(dataset, device_uid, if_index, names, opts) do
    time_range = Keyword.get(opts, :time_range, @counter_window)
    # A chart a few hundred pixels wide cannot draw a day of 1m buckets: that is
    # 1,440 points a series, most of them landing on a pixel already taken. The
    # window picks the bucket instead, as the sysmon charts do. agg:rate averages
    # the per-sample rates inside a bucket, so a coarser one stays a true rate.
    bucket = Keyword.get(opts, :bucket) || Query.bucket_for_time_range(time_range)

    [
      dataset,
      ~s(device_id:"#{escape_value(device_uid)}"),
      "if_index:#{if_index}",
      metric_filter(names),
      "time:#{time_range}",
      "bucket:#{bucket}",
      "agg:rate",
      "series:metric_name",
      "limit:#{row_limit(names)}"
    ]
    |> Enum.reject(&blank?/1)
    |> Enum.join(" ")
  end

  @doc """
  Computes positive-elapsed rates from chronological counter samples while
  suppressing counter resets (`value < previous_value`), staleness gaps
  (`elapsed > max_gap_seconds`), reconnect/gap markers, and `series_key`
  switches by emitting `nil` rate discontinuities.
  """
  @spec compute_counter_rates([map() | {term(), term()}], keyword()) ::
          [map() | {term(), float() | nil}]
  def compute_counter_rates(samples, opts \\ []) when is_list(samples) do
    max_gap_seconds = Keyword.get(opts, :max_gap_seconds, @default_max_gap_seconds)

    samples
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [prev, curr] ->
      ts = sample_timestamp(curr)
      prev_ts = sample_timestamp(prev)
      val = sample_value(curr)
      prev_val = sample_value(prev)
      prev_series = sample_series_key(prev)
      curr_series = sample_series_key(curr)
      gap_or_reset? = sample_reset_or_gap?(curr)

      rate =
        with false <- gap_or_reset?,
             true <- is_nil(prev_series) or is_nil(curr_series) or prev_series == curr_series,
             %DateTime{} = dt1 <- parse_datetime(prev_ts),
             %DateTime{} = dt2 <- parse_datetime(ts),
             elapsed when elapsed > 0 and elapsed <= max_gap_seconds <-
               DateTime.diff(dt2, dt1, :millisecond) / 1000.0,
             true <- is_number(prev_val) and is_number(val) and val >= prev_val do
          (val - prev_val) / elapsed
        else
          _ -> nil
        end

      wrap_sample(curr, ts, rate)
    end)
  end

  @doc """
  Inserts a `nil` discontinuity break whenever consecutive timestamps exceed
  `max_gap_seconds`, preventing charts from interpolating across collector/switch
  gaps.
  """
  @spec insert_gap_discontinuities([map() | {term(), term()}], pos_integer()) ::
          [map() | {term(), term()}]
  def insert_gap_discontinuities(points, max_gap_seconds \\ @default_max_gap_seconds)

  def insert_gap_discontinuities(points, max_gap_seconds) when is_list(points) do
    {acc, _prev} =
      Enum.reduce(points, {[], nil}, fn point, {list, prev} ->
        ts = sample_timestamp(point)

        gap_break =
          with %DateTime{} = dt1 <- parse_datetime(prev),
               %DateTime{} = dt2 <- parse_datetime(ts),
               elapsed when elapsed > max_gap_seconds <- DateTime.diff(dt2, dt1, :second) do
            [wrap_sample(point, DateTime.shift(dt1, second: 1), nil)]
          else
            _ -> []
          end

        {list ++ gap_break ++ [point], ts}
      end)

    acc
  end

  @doc """
  Computes link utilization percentage from `bytes_per_sec` when `interface`
  reports a trustworthy positive link speed (`0 < speed_bps <= 10 Tbps`).
  Returns `nil` when speed is missing, zero, or implausible.
  """
  @spec link_utilization_pct(number() | nil, map() | nil) :: float() | nil
  def link_utilization_pct(bytes_per_sec, interface)
      when is_number(bytes_per_sec) and bytes_per_sec >= 0 and is_map(interface) do
    case InterfaceMetrics.link_speed_bps(interface) do
      speed when is_number(speed) and speed > 0 and speed <= @max_trustworthy_link_speed_bps ->
        pct = bytes_per_sec * 8.0 / speed * 100.0
        Float.round(min(max(pct, 0.0), 100.0), 2)

      _ ->
        nil
    end
  end

  def link_utilization_pct(_bytes_per_sec, _interface), do: nil

  @doc "Extracts the latest non-nil `gnmi.interface.mtu` value from SRQL rows or `{ts, val}` samples."
  @spec extract_latest_mtu([map() | {term(), term()}]) :: integer() | nil
  def extract_latest_mtu(rows) when is_list(rows) do
    rows
    |> Enum.filter(fn
      {_ts, _val} -> true
      %{} = row -> row["metric_name"] == "gnmi.interface.mtu" or row["series"] == "gnmi.interface.mtu"
      _ -> false
    end)
    |> Enum.sort_by(&mtu_sort_key(sample_timestamp(&1)), :desc)
    |> Enum.find_value(fn row ->
      case sample_value(row) do
        v when is_integer(v) and v > 0 -> v
        v when is_float(v) and v > 0 -> round(v)
        _ -> nil
      end
    end)
  end

  def extract_latest_mtu(_), do: nil

  def row_limit(metric_names) do
    metric_count =
      metric_names
      |> normalize_metric_names()
      |> length()
      |> max(1)

    max(@minimum_limit, metric_count * @buckets_per_window)
  end

  defp gnmi_metric_name?(name) do
    s = to_string(name)
    s in @gnmi_counter_metrics or s in @gnmi_gauge_metrics or String.starts_with?(s, "gnmi.")
  end

  defp gnmi_metric_category(name) do
    cond do
      name in ~w(gnmi.interface.in_octets gnmi.interface.out_octets) ->
        "traffic"

      name in ~w(
        gnmi.interface.in_errors
        gnmi.interface.out_errors
        gnmi.interface.in_discards
        gnmi.interface.out_discards
        gnmi.interface.fcs_errors
      ) ->
        "errors"

      String.starts_with?(name, "gnmi.qos.") ->
        "qos"

      String.starts_with?(name, "gnmi.transceiver.") ->
        "optics"

      true ->
        "status"
    end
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

  defp sample_timestamp({ts, _val}), do: ts
  defp sample_timestamp(%{timestamp: ts}), do: ts
  defp sample_timestamp(%{"timestamp" => ts}), do: ts
  defp sample_timestamp(_), do: nil

  defp sample_value({_ts, val}), do: val
  defp sample_value(%{value: val}), do: val
  defp sample_value(%{"value" => val}), do: val
  defp sample_value(_), do: nil

  defp sample_series_key(%{} = sample), do: Map.get(sample, :series_key) || Map.get(sample, "series_key")
  defp sample_series_key(_), do: nil

  defp sample_reset_or_gap?(%{} = sample) do
    truthy?(
      Map.get(sample, :reset_marker) ||
        Map.get(sample, "reset_marker") ||
        Map.get(sample, :gap_marker) ||
        Map.get(sample, "gap_marker")
    )
  end

  defp sample_reset_or_gap?(_), do: false

  defp wrap_sample({_ts, _val}, ts, value), do: {ts, value}
  defp wrap_sample(_sample, ts, value), do: %{timestamp: ts, value: value}

  defp mtu_sort_key(ts) do
    case parse_datetime(ts) do
      %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
      _ -> to_string(ts || "")
    end
  end

  defp parse_datetime(%DateTime{} = dt), do: dt

  defp parse_datetime(val) when is_binary(val) do
    case DateTime.from_iso8601(val) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_), do: nil

  defp truthy?(val) when val in [true, "true", 1, "1"], do: true
  defp truthy?(_), do: false

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
