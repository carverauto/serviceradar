defmodule ServiceRadar.Inventory.HardwareTelemetryProjector.Sensors do
  @moduledoc false

  alias ServiceRadar.Inventory.DeviceSensor
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Common
  alias ServiceRadar.Repo
  alias ServiceRadar.Telemetry.OpticalMetrics

  require Logger

  # ENTITY-SENSOR-MIB & CISCO-ENTITY-SENSOR-MIB
  @oid_sensor_type "1.3.6.1.2.1.99.1.1.1.1"
  @oid_sensor_scale "1.3.6.1.2.1.99.1.1.1.2"
  @oid_sensor_precision "1.3.6.1.2.1.99.1.1.1.3"
  @oid_sensor_value "1.3.6.1.2.1.99.1.1.1.4"
  @oid_sensor_status "1.3.6.1.2.1.99.1.1.1.5"
  @oid_sensor_units "1.3.6.1.2.1.99.1.1.1.6"
  @oid_cisco_sensor_type "1.3.6.1.4.1.9.9.91.1.1.1.1.1"
  @oid_cisco_sensor_scale "1.3.6.1.4.1.9.9.91.1.1.1.1.2"
  @oid_cisco_sensor_precision "1.3.6.1.4.1.9.9.91.1.1.1.1.3"
  @oid_cisco_sensor_value "1.3.6.1.4.1.9.9.91.1.1.1.1.4"
  @oid_cisco_sensor_status "1.3.6.1.4.1.9.9.91.1.1.1.1.5"
  @oid_cisco_sensor_thr_severity "1.3.6.1.4.1.9.9.91.1.2.1.1.2"
  @oid_cisco_sensor_thr_relation "1.3.6.1.4.1.9.9.91.1.2.1.1.3"
  @oid_cisco_sensor_thr_value "1.3.6.1.4.1.9.9.91.1.2.1.1.4"
  @oid_cisco_sensor_thr_eval "1.3.6.1.4.1.9.9.91.1.2.1.1.5"

  def extract_sensors(rows, entities) do
    sensor_prefix = OpticalMetrics.sensor_subject_prefix() <> ":"
    entity_names = Map.new(entities, fn e -> {{e.device_uid, e.entity_index}, e.name} end)

    {snmp_acc, env_list} =
      Enum.reduce(rows, {%{}, []}, fn row, {s_acc, e_acc} ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> Common.normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()

        cond do
          String.starts_with?(oid, sensor_prefix) ->
            m = Common.envelope_meta(meta)
            idx = m["sensor_index"] || meta["oid_index"]
            val = Common.parse_float(meta["raw_value"]) || Common.parse_float(row[:value])

            if is_binary(idx) and idx != "" and is_number(val) do
              thresholds = %{
                low_warn: Common.parse_float(m["low_warn"]),
                low_alarm: Common.parse_float(m["low_alarm"]),
                high_warn: Common.parse_float(m["high_warn"]),
                high_alarm: Common.parse_float(m["high_alarm"])
              }

              sensor = %{
                device_uid: device_uid,
                sensor_index: idx,
                entity_index: Common.blank_to_nil(m["entity_index"]),
                name: Common.blank_to_nil(m["name"]) || "sensor-#{idx}",
                sensor_class: Common.blank_to_nil(m["sensor_class"]) || "other",
                value: val,
                unit: Common.blank_to_nil(m["unit"]),
                status:
                  evaluate_sensor_status(
                    Common.normalize_sensor_status(m["status"]),
                    val,
                    thresholds,
                    {false, false}
                  ),
                low_warn: thresholds.low_warn,
                low_alarm: thresholds.low_alarm,
                high_warn: thresholds.high_warn,
                high_alarm: thresholds.high_alarm,
                source: Common.blank_to_nil(m["source"]) || "snmp",
                last_observed_at: ts
              }

              {s_acc, [sensor | e_acc]}
            else
              {s_acc, e_acc}
            end

          gnmi_sensor = build_gnmi_platform_sensor(device_uid, oid, meta, row[:value], ts) ->
            {s_acc, [gnmi_sensor | e_acc]}

          true ->
            {accumulate_snmp_sensor(s_acc, device_uid, oid, meta, row[:value], ts), e_acc}
        end
      end)

    snmp_sensors = finalize_snmp_sensors(snmp_acc, entity_names)
    Enum.uniq_by(snmp_sensors ++ Enum.reverse(env_list), &{&1.device_uid, &1.sensor_index})
  end

  def match_sensor_oid(oid) do
    match_sensor_value_oid(oid) || match_sensor_threshold_oid(oid)
  end

  def persist_sensors(sensors, actor) do
    Enum.each(sensors, fn attrs ->
      Repo.within_savepoint("hw_sensor_upsert", fn ->
        DeviceSensor
        |> Ash.Changeset.for_create(:upsert, attrs, actor: actor)
        |> Ash.create(actor: actor)
      end)
    end)
  rescue
    error ->
      Logger.debug("hardware sensor upsert skipped", error: inspect(error))
      :ok
  end

  defp accumulate_snmp_sensor(s_acc, device_uid, oid, meta, row_value, ts) do
    case match_sensor_oid(oid) do
      {:threshold, field, sensor_idx, thr_idx} ->
        raw_val = Common.raw_string(meta, row_value)
        base = base_snmp_sensor(device_uid, sensor_idx, ts)

        Map.update(
          s_acc,
          {device_uid, sensor_idx},
          put_sensor_threshold_field(base, thr_idx, field, raw_val),
          fn existing ->
            existing
            |> put_sensor_threshold_field(thr_idx, field, raw_val)
            |> Map.put(:last_observed_at, Common.later_dt(existing.last_observed_at, ts))
          end
        )

      {field, idx} ->
        raw_val = Common.raw_string(meta, row_value)
        base = base_snmp_sensor(device_uid, idx, ts)

        Map.update(s_acc, {device_uid, idx}, Map.put(base, field, raw_val), fn existing ->
          existing
          |> Map.put(field, raw_val)
          |> Map.put(:last_observed_at, Common.later_dt(existing.last_observed_at, ts))
        end)

      nil ->
        s_acc
    end
  end

  defp base_snmp_sensor(device_uid, sensor_idx, ts) do
    %{
      device_uid: device_uid,
      sensor_index: sensor_idx,
      scale: 9,
      precision: 0,
      status: "unknown",
      thresholds: %{},
      last_observed_at: ts
    }
  end

  defp finalize_snmp_sensors(snmp_acc, entity_names) do
    snmp_acc
    |> Map.values()
    |> Enum.flat_map(fn s ->
      case Common.parse_float(s[:raw_value]) do
        nil ->
          []

        raw ->
          scale = Common.parse_int(s[:scale]) || 9
          prec = Common.parse_int(s[:precision]) || 0
          {class, default_unit} = Common.sensor_class_from_code(Common.parse_int(s[:type]))
          unit = Common.blank_to_nil(s[:unit]) || default_unit
          val = Common.scale_entity_sensor(raw, scale, prec)

          {thresholds, eval_flags} =
            resolve_cisco_sensor_thresholds(s[:thresholds] || %{}, scale, prec)

          base_status = Common.sensor_status_from_code(Common.parse_int(s[:status]))

          sensor_name =
            Map.get(entity_names, {s.device_uid, s.sensor_index}) || "sensor-#{s.sensor_index}"

          [
            %{
              device_uid: s.device_uid,
              sensor_index: s.sensor_index,
              entity_index: s.sensor_index,
              name: sensor_name,
              sensor_class: class,
              value: val,
              unit: Common.blank_to_nil(unit),
              status: evaluate_sensor_status(base_status, val, thresholds, eval_flags),
              low_warn: thresholds.low_warn,
              low_alarm: thresholds.low_alarm,
              high_warn: thresholds.high_warn,
              high_alarm: thresholds.high_alarm,
              source: "snmp",
              last_observed_at: s.last_observed_at
            }
          ]
      end
    end)
  end

  defp build_gnmi_platform_sensor(device_uid, oid, meta, row_val, ts) do
    spec = Common.gnmi_platform_sensor_spec(oid)
    component = Common.blank_to_nil(meta["component"]) || Common.blank_to_nil(meta["oid_index"])
    val = Common.parse_float(meta["raw_value"]) || Common.parse_float(row_val)

    case {spec, component, val} do
      {{sensor_class, unit, suffix}, comp, num} when is_binary(comp) and is_number(num) ->
        %{
          device_uid: device_uid,
          sensor_index: "#{comp}:#{suffix}",
          entity_index: comp,
          name: "#{comp} #{suffix}",
          sensor_class: sensor_class,
          value: num,
          unit: unit,
          status: "ok",
          low_warn: nil,
          low_alarm: nil,
          high_warn: nil,
          high_alarm: nil,
          source: "gnmi",
          last_observed_at: ts
        }

      _ ->
        nil
    end
  end

  defp put_sensor_threshold_field(sensor, thr_idx, field, raw_val) do
    thresholds = Map.get(sensor, :thresholds, %{})
    updated_thr = thresholds |> Map.get(thr_idx, %{}) |> Map.put(field, raw_val)
    Map.put(sensor, :thresholds, Map.put(thresholds, thr_idx, updated_thr))
  end

  defp resolve_cisco_sensor_thresholds(thresholds_map, scale, prec) do
    init = {%{low_warn: nil, low_alarm: nil, high_warn: nil, high_alarm: nil}, {false, false}}

    Enum.reduce(Map.values(thresholds_map), init, fn thr, {acc, {eval_alert, eval_warn}} ->
      severity = Common.parse_int(thr[:severity])
      relation = Common.parse_int(thr[:relation])
      eval_code = Common.parse_int(thr[:evaluation])
      is_alarm = severity in [20, 30]
      is_warn = severity == 10

      eval_alert = eval_alert or (eval_code == 1 and is_alarm)
      eval_warn = eval_warn or (eval_code == 1 and is_warn)

      acc =
        case Common.parse_float(thr[:raw_value]) do
          nil ->
            acc

          raw_v ->
            scaled = Common.scale_entity_sensor(raw_v, scale, prec)
            is_low = relation in [1, 2]
            is_high = relation in [3, 4]

            cond do
              is_low and is_warn ->
                Map.update!(acc, :low_warn, &tighter_low(&1, scaled))

              is_low and is_alarm ->
                Map.update!(acc, :low_alarm, &tighter_low(&1, scaled))

              is_high and is_warn ->
                Map.update!(acc, :high_warn, &tighter_high(&1, scaled))

              is_high and is_alarm ->
                Map.update!(acc, :high_alarm, &tighter_high(&1, scaled))

              true ->
                acc
            end
        end

      {acc, {eval_alert, eval_warn}}
    end)
  end

  defp tighter_low(nil, v), do: v
  defp tighter_low(cur, v), do: max(cur, v)

  defp tighter_high(nil, v), do: v
  defp tighter_high(cur, v), do: min(cur, v)

  defp evaluate_sensor_status(base_status, val, thresholds, {eval_alert, eval_warn}) do
    alarm_breach? =
      base_status == "alert" or eval_alert or
        (is_number(thresholds.high_alarm) and val >= thresholds.high_alarm) or
        (is_number(thresholds.low_alarm) and val <= thresholds.low_alarm)

    warn_breach? =
      base_status == "warning" or eval_warn or
        (is_number(thresholds.high_warn) and val >= thresholds.high_warn) or
        (is_number(thresholds.low_warn) and val <= thresholds.low_warn)

    cond do
      alarm_breach? -> "alert"
      warn_breach? -> "warning"
      true -> base_status
    end
  end

  defp match_sensor_value_oid(oid) do
    Enum.find_value(
      [
        {@oid_sensor_type, :type},
        {@oid_cisco_sensor_type, :type},
        {@oid_sensor_scale, :scale},
        {@oid_cisco_sensor_scale, :scale},
        {@oid_sensor_precision, :precision},
        {@oid_cisco_sensor_precision, :precision},
        {@oid_sensor_value, :raw_value},
        {@oid_cisco_sensor_value, :raw_value},
        {@oid_sensor_status, :status},
        {@oid_cisco_sensor_status, :status},
        {@oid_sensor_units, :unit}
      ],
      fn {prefix, field} ->
        case Common.oid_suffix(oid, prefix) do
          nil -> nil
          idx -> {field, idx}
        end
      end
    )
  end

  defp match_sensor_threshold_oid(oid) do
    Enum.find_value(
      [
        {@oid_cisco_sensor_thr_severity, :severity},
        {@oid_cisco_sensor_thr_relation, :relation},
        {@oid_cisco_sensor_thr_value, :raw_value},
        {@oid_cisco_sensor_thr_eval, :evaluation}
      ],
      fn {prefix, field} ->
        with suffix when is_binary(suffix) <- Common.oid_suffix(oid, prefix),
             [sensor_idx, thr_idx] when sensor_idx != "" and thr_idx != "" <-
               String.split(suffix, ".", parts: 2) do
          {:threshold, field, sensor_idx, thr_idx}
        else
          _ -> nil
        end
      end
    )
  end
end
