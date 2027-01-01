defmodule ServiceRadar.Inventory.HardwareTelemetryProjector.Transceivers do
  @moduledoc false

  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Common
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.OpticalCorrelation
  alias ServiceRadar.Telemetry.OpticalMetrics

  # JUNIPER-DOM-MIB (jnxDomCurrentTable)
  @oid_jnx_rx_power "1.3.6.1.4.1.2636.3.60.1.1.1.1.5"
  @oid_jnx_tx_bias "1.3.6.1.4.1.2636.3.60.1.1.1.1.6"
  @oid_jnx_tx_power "1.3.6.1.4.1.2636.3.60.1.1.1.1.7"
  @oid_jnx_temp "1.3.6.1.4.1.2636.3.60.1.1.1.1.8"
  @oid_jnx_rx_hi_alarm "1.3.6.1.4.1.2636.3.60.1.1.1.1.9"
  @oid_jnx_rx_lo_alarm "1.3.6.1.4.1.2636.3.60.1.1.1.1.10"
  @oid_jnx_rx_hi_warn "1.3.6.1.4.1.2636.3.60.1.1.1.1.11"
  @oid_jnx_rx_lo_warn "1.3.6.1.4.1.2636.3.60.1.1.1.1.12"
  @oid_jnx_tx_hi_alarm "1.3.6.1.4.1.2636.3.60.1.1.1.1.13"
  @oid_jnx_tx_lo_alarm "1.3.6.1.4.1.2636.3.60.1.1.1.1.14"
  @oid_jnx_tx_hi_warn "1.3.6.1.4.1.2636.3.60.1.1.1.1.15"
  @oid_jnx_tx_lo_warn "1.3.6.1.4.1.2636.3.60.1.1.1.1.16"
  @oid_jnx_voltage "1.3.6.1.4.1.2636.3.60.1.1.1.1.25"

  def extract_transceivers(rows, entities, sensors, if_names, touched) do
    optical_prefix = OpticalMetrics.optical_subject_prefix() <> ":"

    acc =
      Enum.reduce(rows, %{}, fn row, acc ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> Common.normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()
        val = Common.parse_float(meta["raw_value"]) || Common.parse_float(row[:value])

        cond do
          String.starts_with?(oid, "gnmi.transceiver.") and gnmi_transceiver_text_oid?(oid) ->
            apply_gnmi_transceiver_text(
              acc,
              device_uid,
              oid,
              Common.raw_string(meta, row[:value]),
              meta,
              ts
            )

          String.starts_with?(oid, "gnmi.transceiver.") and is_number(val) ->
            apply_gnmi_transceiver(acc, device_uid, oid, val, meta, ts)

          String.starts_with?(oid, optical_prefix) and is_number(val) ->
            metric = String.trim_leading(oid, optical_prefix)
            apply_optical_envelope(acc, device_uid, metric, val, meta, ts, if_names)

          is_number(val) ->
            oid_name =
              Common.blank_to_nil(row[:metric_name]) || Common.blank_to_nil(meta["oid_name"])

            apply_juniper_dom_oid(acc, device_uid, oid, oid_name, val, ts, if_names)

          true ->
            acc
        end
      end)

    acc
    |> OpticalCorrelation.correlate_cisco_optical_sensors(entities, sensors, if_names, touched)
    |> Map.values()
    |> coalesce_transceivers_by_if_index()
  end

  defp gnmi_transceiver_text_oid?(oid) do
    oid in [
      "gnmi.transceiver.form_factor",
      "gnmi.transceiver.vendor",
      "gnmi.transceiver.part_number",
      "gnmi.transceiver.serial_number"
    ]
  end

  defp apply_gnmi_transceiver_text(acc, device_uid, metric, raw_val, meta, ts) do
    component = Common.blank_to_nil(meta["component"])

    if_name =
      Common.blank_to_nil(meta["interface"]) || component ||
        Common.blank_to_nil(meta["oid_index"])

    text_val = Common.blank_to_nil(raw_val)

    field =
      case metric do
        "gnmi.transceiver.form_factor" -> :form_factor
        "gnmi.transceiver.vendor" -> :vendor
        "gnmi.transceiver.part_number" -> :part_number
        "gnmi.transceiver.serial_number" -> :serial_number
        _ -> nil
      end

    if is_nil(if_name) or is_nil(field) or is_nil(text_val) do
      acc
    else
      key = {device_uid, if_name}

      base = %{
        device_uid: device_uid,
        if_name: if_name,
        component_name: component,
        source: "gnmi",
        lane_updates: %{},
        last_observed_at: ts
      }

      Map.update(acc, key, Map.put(base, field, text_val), fn cur ->
        cur
        |> Map.put(:last_observed_at, Common.later_dt(cur.last_observed_at, ts))
        |> Common.maybe_put_if_nil(:component_name, component)
        |> Map.put(field, text_val)
      end)
    end
  end

  defp apply_gnmi_transceiver(acc, device_uid, metric, val, meta, ts) do
    component = Common.blank_to_nil(meta["component"])

    if_name =
      Common.blank_to_nil(meta["interface"]) || component ||
        Common.blank_to_nil(meta["oid_index"])

    if is_nil(if_name) do
      acc
    else
      channel = Common.parse_int(meta["channel"])
      severity = meta |> Map.get("severity") |> to_string() |> String.upcase()
      key = {device_uid, if_name}

      base = %{
        device_uid: device_uid,
        if_name: if_name,
        component_name: component,
        source: "gnmi",
        lane_updates: %{},
        last_observed_at: ts
      }

      Map.update(acc, key, apply_gnmi_metric(base, metric, val, channel, severity), fn cur ->
        cur
        |> Map.put(:last_observed_at, Common.later_dt(cur.last_observed_at, ts))
        |> Common.maybe_put_if_nil(:component_name, component)
        |> apply_gnmi_metric(metric, val, channel, severity)
      end)
    end
  end

  defp apply_gnmi_metric(tx, "gnmi.transceiver.rx_power", val, lane, _sev) when is_integer(lane),
    do: put_lane_reading(tx, lane, "rx_power_dbm", val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.tx_power", val, lane, _sev) when is_integer(lane),
    do: put_lane_reading(tx, lane, "tx_power_dbm", val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.bias_current", val, lane, _sev)
       when is_integer(lane),
       do: put_lane_reading(tx, lane, "bias_ma", val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.rx_power", val, _, _),
    do: Map.put(tx, :rx_power_dbm, val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.tx_power", val, _, _),
    do: Map.put(tx, :tx_power_dbm, val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.bias_current", val, _, _),
    do: Map.put(tx, :bias_ma, val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.temperature", val, _, _),
    do: Map.put(tx, :temp_c, val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.voltage", val, _, _),
    do: Map.put(tx, :voltage_v, val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.pre_fec_ber", val, _, _),
    do: Map.put(tx, :pre_fec_ber, val)

  defp apply_gnmi_metric(tx, "gnmi.transceiver.post_fec_uncorrectable", val, _, _),
    do: Map.put(tx, :post_fec_uncorrectable, trunc(val))

  defp apply_gnmi_metric(tx, "gnmi.transceiver.rx_power_threshold_high", val, _, sev) do
    if String.contains?(sev, "WARN"),
      do: Map.put(tx, :rx_high_warn_dbm, val),
      else: Map.put(tx, :rx_high_alarm_dbm, val)
  end

  defp apply_gnmi_metric(tx, "gnmi.transceiver.rx_power_threshold_low", val, _, sev) do
    if String.contains?(sev, "WARN"),
      do: Map.put(tx, :rx_low_warn_dbm, val),
      else: Map.put(tx, :rx_low_alarm_dbm, val)
  end

  defp apply_gnmi_metric(tx, "gnmi.transceiver.tx_power_threshold_high", val, _, sev) do
    if String.contains?(sev, "WARN"),
      do: Map.put(tx, :tx_high_warn_dbm, val),
      else: Map.put(tx, :tx_high_alarm_dbm, val)
  end

  defp apply_gnmi_metric(tx, "gnmi.transceiver.tx_power_threshold_low", val, _, sev) do
    if String.contains?(sev, "WARN"),
      do: Map.put(tx, :tx_low_warn_dbm, val),
      else: Map.put(tx, :tx_low_alarm_dbm, val)
  end

  defp apply_gnmi_metric(tx, "gnmi.transceiver.temp_threshold_high", val, _, sev) do
    if String.contains?(sev, "WARN"),
      do: Map.put(tx, :temp_high_warn_c, val),
      else: Map.put(tx, :temp_high_alarm_c, val)
  end

  defp apply_gnmi_metric(tx, _, _, _, _), do: tx

  defp put_lane_reading(tx, lane, field, val) do
    lanes = Map.get(tx, :lane_updates, %{})
    lane_map = lanes |> Map.get(lane, %{"lane" => lane}) |> Map.put(field, val)
    Map.put(tx, :lane_updates, Map.put(lanes, lane, lane_map))
  end

  defp apply_optical_envelope(acc, device_uid, metric, val, meta, ts, if_names) do
    m = Common.envelope_meta(meta)
    if_idx = Common.parse_int(m["if_index"] || meta["oid_index"])

    if_name =
      Common.blank_to_nil(m["if_name"]) ||
        (if_idx && Map.get(if_names, {device_uid, if_idx})) ||
        (if_idx && "ifindex:#{if_idx}")

    if is_nil(if_name) do
      acc
    else
      key = {device_uid, if_name}

      base = %{
        device_uid: device_uid,
        if_index: if_idx,
        if_name: if_name,
        source: Common.blank_to_nil(m["source"]) || "snmp",
        lane_updates: %{},
        last_observed_at: ts
      }

      apply_fn = fn tx ->
        tx
        |> apply_optical_metric_field(metric, val)
        |> apply_optional_thresholds(m)
        |> apply_optional_optic_identity(m)
      end

      Map.update(acc, key, apply_fn.(base), fn cur ->
        cur
        |> Map.put(:last_observed_at, Common.later_dt(cur.last_observed_at, ts))
        |> apply_fn.()
      end)
    end
  end

  defp apply_optional_optic_identity(tx, m) do
    Enum.reduce(
      [
        {:form_factor, "form_factor"},
        {:vendor, "vendor"},
        {:part_number, "part_number"},
        {:serial_number, "serial_number"}
      ],
      tx,
      fn {atom_key, str_key}, acc ->
        case Common.blank_to_nil(m[str_key]) do
          nil -> acc
          v -> Map.put(acc, atom_key, v)
        end
      end
    )
  end

  defp apply_optical_metric_field(tx, "transceiver.rx_power_dbm", val),
    do: Map.put(tx, :rx_power_dbm, val)

  defp apply_optical_metric_field(tx, "transceiver.tx_power_dbm", val),
    do: Map.put(tx, :tx_power_dbm, val)

  defp apply_optical_metric_field(tx, "transceiver.bias_ma", val), do: Map.put(tx, :bias_ma, val)
  defp apply_optical_metric_field(tx, "transceiver.temp_c", val), do: Map.put(tx, :temp_c, val)

  defp apply_optical_metric_field(tx, "transceiver.voltage_v", val),
    do: Map.put(tx, :voltage_v, val)

  defp apply_optical_metric_field(tx, _, _), do: tx

  defp apply_optional_thresholds(tx, m) do
    Enum.reduce(
      [
        {:rx_low_alarm_dbm, "rx_low_alarm_dbm"},
        {:rx_low_warn_dbm, "rx_low_warn_dbm"},
        {:rx_high_warn_dbm, "rx_high_warn_dbm"},
        {:rx_high_alarm_dbm, "rx_high_alarm_dbm"},
        {:tx_low_alarm_dbm, "tx_low_alarm_dbm"},
        {:tx_low_warn_dbm, "tx_low_warn_dbm"},
        {:tx_high_warn_dbm, "tx_high_warn_dbm"},
        {:tx_high_alarm_dbm, "tx_high_alarm_dbm"}
      ],
      tx,
      fn {atom_key, str_key}, acc ->
        case Common.parse_float(m[str_key]) do
          nil -> acc
          v -> Map.put(acc, atom_key, v)
        end
      end
    )
  end

  defp apply_juniper_dom_oid(acc, device_uid, oid, oid_name, val, ts, if_names) do
    mapping = [
      {@oid_jnx_rx_power, :rx_power_dbm, 0.01},
      {@oid_jnx_tx_bias, :bias_ma, 0.001},
      {@oid_jnx_tx_power, :tx_power_dbm, 0.01},
      {@oid_jnx_temp, :temp_c, 1.0},
      {@oid_jnx_rx_hi_alarm, :rx_high_alarm_dbm, 0.01},
      {@oid_jnx_rx_lo_alarm, :rx_low_alarm_dbm, 0.01},
      {@oid_jnx_rx_hi_warn, :rx_high_warn_dbm, 0.01},
      {@oid_jnx_rx_lo_warn, :rx_low_warn_dbm, 0.01},
      {@oid_jnx_tx_hi_alarm, :tx_high_alarm_dbm, 0.01},
      {@oid_jnx_tx_lo_alarm, :tx_low_alarm_dbm, 0.01},
      {@oid_jnx_tx_hi_warn, :tx_high_warn_dbm, 0.01},
      {@oid_jnx_tx_lo_warn, :tx_low_warn_dbm, 0.01},
      {@oid_jnx_voltage, :voltage_v, 0.001}
    ]

    case Enum.find_value(mapping, fn {prefix, field, scale} ->
           case Common.oid_suffix(oid, prefix) do
             nil -> nil
             idx -> {field, scale, Common.parse_int(idx)}
           end
         end) do
      {field, scale, if_idx} when is_integer(if_idx) and if_idx > 0 ->
        if_name = Map.get(if_names, {device_uid, if_idx}) || "ifindex:#{if_idx}"
        key = {device_uid, if_name}
        already_scaled? = is_binary(oid_name) and String.starts_with?(oid_name, "transceiver.")
        scaled = if already_scaled?, do: val * 1.0, else: val * scale

        base = %{
          device_uid: device_uid,
          if_index: if_idx,
          if_name: if_name,
          source: "snmp",
          lane_updates: %{},
          last_observed_at: ts
        }

        Map.update(acc, key, Map.put(base, field, scaled), fn cur ->
          cur
          |> Map.put(field, scaled)
          |> Map.put(:last_observed_at, Common.later_dt(cur.last_observed_at, ts))
        end)

      _ ->
        acc
    end
  end

  defp coalesce_transceivers_by_if_index(list) do
    {with_idx, without_idx} = Enum.split_with(list, &is_integer(&1[:if_index]))

    merged_with_idx =
      with_idx
      |> Enum.group_by(&{&1.device_uid, &1.if_index})
      |> Enum.map(fn {_key, group} ->
        preferred =
          Enum.find(group, &(not Common.synthetic_if_name?(&1.if_name))) || hd(group)

        Enum.reduce(group, preferred, fn item, acc ->
          lanes =
            Map.merge(
              acc[:lane_updates] || %{},
              item[:lane_updates] || %{},
              fn _k, a, b -> Map.merge(a, b) end
            )

          acc
          |> Map.merge(item, fn
            :if_name, a, b ->
              if Common.synthetic_if_name?(a) and not Common.synthetic_if_name?(b),
                do: b,
                else: a

            :last_observed_at, a, b ->
              Common.later_dt(a, b)

            _k, a, b ->
              if is_nil(b), do: a, else: b
          end)
          |> Map.put(:lane_updates, lanes)
        end)
      end)

    merged_with_idx ++ without_idx
  end
end
