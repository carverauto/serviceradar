defmodule ServiceRadar.Inventory.HardwareTelemetryProjector do
  @moduledoc """
  Projects JetStream-ingested SNMP and gNMI optical DOM, hardware sensor,
  ENTITY-MIB FRU inventory, TCAM/resource utilization, and `sysUpTime` readings
  into current-state CNPG resources (`Transceiver`, `DeviceSensor`,
  `HardwareEntity`, `HardwareResource`, and `Device` uptime/reboot fields).

  All time-series metrics stay on the NATS JetStream -> `telemetry-writer` ->
  StarRocks/CNPG path. This projector consumes only the state-input rows already
  delivered through `STATE_V1` under the device identity fence.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSensor
  alias ServiceRadar.Inventory.HardwareEntity
  alias ServiceRadar.Inventory.HardwareResource
  alias ServiceRadar.Inventory.OpticalHealth
  alias ServiceRadar.Inventory.Transceiver
  alias ServiceRadar.Repo
  alias ServiceRadar.Telemetry.OpticalMetrics

  require Ash.Query
  require Logger

  @sys_uptime_oid "1.3.6.1.2.1.1.3.0"

  # ENTITY-MIB (RFC 6933)
  @oid_ent_descr "1.3.6.1.2.1.47.1.1.1.1.2"
  @oid_ent_contained_in "1.3.6.1.2.1.47.1.1.1.1.4"
  @oid_ent_class "1.3.6.1.2.1.47.1.1.1.1.5"
  @oid_ent_name "1.3.6.1.2.1.47.1.1.1.1.7"
  @oid_ent_hw_rev "1.3.6.1.2.1.47.1.1.1.1.8"
  @oid_ent_fw_rev "1.3.6.1.2.1.47.1.1.1.1.9"
  @oid_ent_sw_rev "1.3.6.1.2.1.47.1.1.1.1.10"
  @oid_ent_serial "1.3.6.1.2.1.47.1.1.1.1.11"
  @oid_ent_mfg "1.3.6.1.2.1.47.1.1.1.1.12"
  @oid_ent_model "1.3.6.1.2.1.47.1.1.1.1.13"
  @oid_ent_is_fru "1.3.6.1.2.1.47.1.1.1.1.16"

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

  # ARISTA-HARDWARE-UTILIZATION-MIB (columns 1..7)
  @oid_arista_resource "1.3.6.1.4.1.30065.3.22.1.1.1.1"
  @oid_arista_feature "1.3.6.1.4.1.30065.3.22.1.1.1.2"
  @oid_arista_fwd_elem "1.3.6.1.4.1.30065.3.22.1.1.1.3"
  @oid_arista_in_use "1.3.6.1.4.1.30065.3.22.1.1.1.4"
  @oid_arista_free "1.3.6.1.4.1.30065.3.22.1.1.1.5"
  @oid_arista_max "1.3.6.1.4.1.30065.3.22.1.1.1.7"

  # HOST-RESOURCES-MIB
  @oid_hr_cpu "1.3.6.1.2.1.25.3.3.1.2"

  @doc """
  Returns `true` when `row` is a synthetic telemetry-projection state input
  (gNMI transceiver or optical/hardware JetStream envelope) that should NOT be
  inserted into `platform.device_snmp_facts`.
  """
  @spec synthetic_telemetry_row?(map()) :: boolean()
  def synthetic_telemetry_row?(row) when is_map(row) do
    meta = row[:metadata] || %{}
    oid = meta |> Map.get("oid") |> to_string() |> String.trim()
    data_type = meta |> Map.get("data_type") |> to_string() |> String.trim()

    data_type == "gnmi_transceiver" or
      String.starts_with?(oid, OpticalMetrics.optical_subject_prefix() <> ":") or
      String.starts_with?(oid, OpticalMetrics.sensor_subject_prefix() <> ":") or
      String.starts_with?(oid, OpticalMetrics.resource_subject_prefix() <> ":") or
      String.starts_with?(oid, "gnmi.transceiver.")
  end

  def synthetic_telemetry_row?(_), do: false

  @doc """
  Extracts pure current-state projection batches from a list of telemetry/SNMP
  fact rows without touching the database.
  """
  @spec build_projections([map()]) :: %{
          uptimes: [map()],
          entities: [map()],
          sensors: [map()],
          transceivers: [map()],
          resources: [map()]
        }
  def build_projections(rows) when is_list(rows) do
    valid =
      Enum.filter(rows, fn row ->
        is_map(row) and is_binary(row[:device_id]) and row[:device_id] != ""
      end)

    %{
      uptimes: extract_uptimes(valid),
      entities: extract_entities(valid),
      sensors: extract_sensors(valid),
      transceivers: extract_transceivers(valid),
      resources: extract_resources(valid)
    }
  end

  @doc """
  Projects a batch of SNMP/gNMI/hardware state-input rows into current-state
  CNPG tables under the system actor. Failures are logged and never fail the
  primary time-series write.
  """
  @spec project_rows([map()]) :: :ok
  def project_rows([]), do: :ok

  def project_rows(rows) when is_list(rows) do
    projections = build_projections(rows)
    actor = SystemActor.system(:hardware_telemetry_projector)

    persist_uptimes(projections.uptimes)
    persist_entities(projections.entities, actor)
    persist_sensors(projections.sensors, actor)
    persist_transceivers(projections.transceivers, actor)
    persist_resources(projections.resources, actor)
    :ok
  rescue
    error ->
      Logger.warning("hardware telemetry projection failed", error: inspect(error))
      :ok
  end

  def project_rows(_), do: :ok

  # ---------------------------------------------------------------------------
  # Uptime extraction & persistence
  # ---------------------------------------------------------------------------

  defp extract_uptimes(rows) do
    rows
    |> Enum.reduce(%{}, fn row, acc ->
      meta = row[:metadata] || %{}
      oid = meta |> Map.get("oid") |> normalize_oid()

      if oid == @sys_uptime_oid do
        observed_at = row[:timestamp] || DateTime.utc_now()
        data_type = meta |> Map.get("data_type") |> to_string() |> String.downcase()
        raw_val = parse_float(meta["raw_value"]) || parse_float(row[:value])

        secs =
          cond do
            is_nil(raw_val) or raw_val < 0 -> nil
            data_type in ["timeticks", "time_ticks"] -> trunc(raw_val / 100.0)
            true -> trunc(raw_val)
          end

        if is_integer(secs) do
          entry = %{
            device_uid: row[:device_id],
            uptime_seconds: secs,
            last_reboot_at: OpticalHealth.compute_last_reboot_at(secs, observed_at),
            observed_at: observed_at
          }

          Map.update(acc, entry.device_uid, entry, fn prev ->
            if DateTime.before?(entry.observed_at, prev.observed_at), do: prev, else: entry
          end)
        else
          acc
        end
      else
        acc
      end
    end)
    |> Map.values()
  end

  defp persist_uptimes([]), do: :ok

  defp persist_uptimes(uptimes) do
    Enum.each(uptimes, fn %{device_uid: uid, uptime_seconds: secs, last_reboot_at: reboot} ->
      Repo.within_savepoint("device_uptime_update", fn ->
        Repo.update_all(from(d in Device, where: d.uid == ^uid and is_nil(d.deleted_at)),
          set: [uptime_seconds: secs, last_reboot_at: reboot]
        )
      end)
    end)
  rescue
    error ->
      Logger.debug("device uptime update skipped", error: inspect(error))
      :ok
  end

  # ---------------------------------------------------------------------------
  # ENTITY-MIB & envelope entity extraction
  # ---------------------------------------------------------------------------

  defp extract_entities(rows) do
    {snmp_acc, env_list} =
      Enum.reduce(rows, {%{}, []}, fn row, {s_acc, e_acc} ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()

        if oid == OpticalMetrics.resource_subject_prefix() <> ":hardware.entity.present" do
          m = envelope_meta(meta)
          idx = m["entity_index"] || meta["oid_index"]

          if is_binary(idx) and idx != "" do
            ent = %{
              device_uid: device_uid,
              entity_index: idx,
              parent_index: blank_to_nil(m["parent_index"]),
              name: blank_to_nil(m["name"]) || "entity-#{idx}",
              description: blank_to_nil(m["description"]),
              entity_class: blank_to_nil(m["entity_class"]) || "other",
              vendor: blank_to_nil(m["vendor"]),
              model_name: blank_to_nil(m["model_name"]),
              serial_number: blank_to_nil(m["serial_number"]),
              hardware_rev: blank_to_nil(m["hardware_rev"]),
              firmware_rev: blank_to_nil(m["firmware_rev"]),
              software_rev: blank_to_nil(m["software_rev"]),
              is_fru: m["is_fru"] in [true, "true", "1"],
              status: "ok",
              last_observed_at: ts
            }

            {s_acc, [ent | e_acc]}
          else
            {s_acc, e_acc}
          end
        else
          case match_entity_oid(oid) do
            {field, idx} ->
              val = raw_string(meta, row[:value])

              updated =
                Map.update(
                  s_acc,
                  {device_uid, idx},
                  apply_entity_field(
                    %{
                      device_uid: device_uid,
                      entity_index: idx,
                      entity_class: "other",
                      is_fru: false,
                      status: "ok",
                      last_observed_at: ts
                    },
                    field,
                    val
                  ),
                  fn existing ->
                    existing
                    |> apply_entity_field(field, val)
                    |> Map.put(:last_observed_at, later_dt(existing.last_observed_at, ts))
                  end
                )

              {updated, e_acc}

            nil ->
              {s_acc, e_acc}
          end
        end
      end)

    snmp_entities =
      snmp_acc
      |> Map.values()
      |> Enum.map(fn ent ->
        name =
          blank_to_nil(ent[:name]) || blank_to_nil(ent[:description]) ||
            "entity-#{ent.entity_index}"

        Map.put(ent, :name, name)
      end)

    Enum.uniq_by(snmp_entities ++ Enum.reverse(env_list), &{&1.device_uid, &1.entity_index})
  end

  defp match_entity_oid(oid) do
    Enum.find_value(
      [
        {@oid_ent_descr, :description},
        {@oid_ent_contained_in, :parent_index},
        {@oid_ent_class, :entity_class},
        {@oid_ent_name, :name},
        {@oid_ent_hw_rev, :hardware_rev},
        {@oid_ent_fw_rev, :firmware_rev},
        {@oid_ent_sw_rev, :software_rev},
        {@oid_ent_serial, :serial_number},
        {@oid_ent_mfg, :vendor},
        {@oid_ent_model, :model_name},
        {@oid_ent_is_fru, :is_fru}
      ],
      fn {prefix, field} ->
        case oid_suffix(oid, prefix) do
          nil -> nil
          idx -> {field, idx}
        end
      end
    )
  end

  defp apply_entity_field(ent, :entity_class, val) do
    Map.put(ent, :entity_class, entity_class_from_code(parse_int(val)))
  end

  defp apply_entity_field(ent, :is_fru, val) do
    Map.put(ent, :is_fru, parse_int(val) == 1)
  end

  defp apply_entity_field(ent, field, val) do
    Map.put(ent, field, blank_to_nil(val))
  end

  defp persist_entities(entities, actor) do
    Enum.each(entities, fn attrs ->
      Repo.within_savepoint("hw_entity_upsert", fn ->
        HardwareEntity
        |> Ash.Changeset.for_create(:upsert, attrs, actor: actor)
        |> Ash.create(actor: actor)
      end)
    end)
  rescue
    error ->
      Logger.debug("hardware entity upsert skipped", error: inspect(error))
      :ok
  end

  # ---------------------------------------------------------------------------
  # Sensor extraction (ENTITY-SENSOR-MIB, Cisco, metrics.hardware.sensors)
  # ---------------------------------------------------------------------------

  defp extract_sensors(rows) do
    sensor_prefix = OpticalMetrics.sensor_subject_prefix() <> ":"

    {snmp_acc, env_list} =
      Enum.reduce(rows, {%{}, []}, fn row, {s_acc, e_acc} ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()

        if String.starts_with?(oid, sensor_prefix) do
          m = envelope_meta(meta)
          idx = m["sensor_index"] || meta["oid_index"]
          val = parse_float(meta["raw_value"]) || parse_float(row[:value])

          if is_binary(idx) and idx != "" and is_number(val) do
            thresholds = %{
              low_warn: parse_float(m["low_warn"]),
              low_alarm: parse_float(m["low_alarm"]),
              high_warn: parse_float(m["high_warn"]),
              high_alarm: parse_float(m["high_alarm"])
            }

            sensor = %{
              device_uid: device_uid,
              sensor_index: idx,
              entity_index: blank_to_nil(m["entity_index"]),
              name: blank_to_nil(m["name"]) || "sensor-#{idx}",
              sensor_class: blank_to_nil(m["sensor_class"]) || "other",
              value: val,
              unit: blank_to_nil(m["unit"]),
              status:
                evaluate_sensor_status(
                  normalize_sensor_status(m["status"]),
                  val,
                  thresholds,
                  {false, false}
                ),
              low_warn: thresholds.low_warn,
              low_alarm: thresholds.low_alarm,
              high_warn: thresholds.high_warn,
              high_alarm: thresholds.high_alarm,
              source: blank_to_nil(m["source"]) || "snmp",
              last_observed_at: ts
            }

            {s_acc, [sensor | e_acc]}
          else
            {s_acc, e_acc}
          end
        else
          case match_sensor_oid(oid) do
            {:threshold, field, sensor_idx, thr_idx} ->
              raw_val = raw_string(meta, row[:value])

              base_sensor = %{
                device_uid: device_uid,
                sensor_index: sensor_idx,
                scale: 9,
                precision: 0,
                status: "unknown",
                thresholds: %{},
                last_observed_at: ts
              }

              updated =
                Map.update(
                  s_acc,
                  {device_uid, sensor_idx},
                  put_sensor_threshold_field(base_sensor, thr_idx, field, raw_val),
                  fn existing ->
                    existing
                    |> put_sensor_threshold_field(thr_idx, field, raw_val)
                    |> Map.put(:last_observed_at, later_dt(existing.last_observed_at, ts))
                  end
                )

              {updated, e_acc}

            {field, idx} ->
              raw_val = raw_string(meta, row[:value])

              updated =
                Map.update(
                  s_acc,
                  {device_uid, idx},
                  Map.put(
                    %{
                      device_uid: device_uid,
                      sensor_index: idx,
                      scale: 9,
                      precision: 0,
                      status: "unknown",
                      thresholds: %{},
                      last_observed_at: ts
                    },
                    field,
                    raw_val
                  ),
                  fn existing ->
                    existing
                    |> Map.put(field, raw_val)
                    |> Map.put(:last_observed_at, later_dt(existing.last_observed_at, ts))
                  end
                )

              {updated, e_acc}

            nil ->
              {s_acc, e_acc}
          end
        end
      end)

    snmp_sensors =
      snmp_acc
      |> Map.values()
      |> Enum.flat_map(fn s ->
        case parse_float(s[:raw_value]) do
          nil ->
            []

          raw ->
            scale = parse_int(s[:scale]) || 9
            prec = parse_int(s[:precision]) || 0
            {class, default_unit} = sensor_class_from_code(parse_int(s[:type]))
            unit = blank_to_nil(s[:unit]) || default_unit
            val = scale_entity_sensor(raw, scale, prec)

            {thresholds, eval_flags} =
              resolve_cisco_sensor_thresholds(s[:thresholds] || %{}, scale, prec)

            base_status = sensor_status_from_code(parse_int(s[:status]))

            [
              %{
                device_uid: s.device_uid,
                sensor_index: s.sensor_index,
                entity_index: s.sensor_index,
                name: "sensor-#{s.sensor_index}",
                sensor_class: class,
                value: val,
                unit: blank_to_nil(unit),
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

    Enum.uniq_by(snmp_sensors ++ Enum.reverse(env_list), &{&1.device_uid, &1.sensor_index})
  end

  defp put_sensor_threshold_field(sensor, thr_idx, field, raw_val) do
    thresholds = Map.get(sensor, :thresholds, %{})
    updated_thr = thresholds |> Map.get(thr_idx, %{}) |> Map.put(field, raw_val)
    Map.put(sensor, :thresholds, Map.put(thresholds, thr_idx, updated_thr))
  end

  defp resolve_cisco_sensor_thresholds(thresholds_map, scale, prec) do
    init = {%{low_warn: nil, low_alarm: nil, high_warn: nil, high_alarm: nil}, {false, false}}

    Enum.reduce(Map.values(thresholds_map), init, fn thr, {acc, {eval_alert, eval_warn}} ->
      severity = parse_int(thr[:severity])
      relation = parse_int(thr[:relation])
      eval_code = parse_int(thr[:evaluation])
      is_alarm = severity in [20, 30]
      is_warn = severity == 10

      eval_alert = eval_alert or (eval_code == 1 and is_alarm)
      eval_warn = eval_warn or (eval_code == 1 and is_warn)

      acc =
        case parse_float(thr[:raw_value]) do
          nil ->
            acc

          raw_v ->
            scaled = scale_entity_sensor(raw_v, scale, prec)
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

  defp match_sensor_oid(oid) do
    match_sensor_value_oid(oid) || match_sensor_threshold_oid(oid)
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
        case oid_suffix(oid, prefix) do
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
        with suffix when is_binary(suffix) <- oid_suffix(oid, prefix),
             [sensor_idx, thr_idx] when sensor_idx != "" and thr_idx != "" <-
               String.split(suffix, ".", parts: 2) do
          {:threshold, field, sensor_idx, thr_idx}
        else
          _ -> nil
        end
      end
    )
  end

  defp persist_sensors(sensors, actor) do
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

  # ---------------------------------------------------------------------------
  # Transceiver extraction (Juniper DOM, metrics.optical.dom, gnmi.transceiver.*)
  # ---------------------------------------------------------------------------

  defp extract_transceivers(rows) do
    optical_prefix = OpticalMetrics.optical_subject_prefix() <> ":"

    rows
    |> Enum.reduce(%{}, fn row, acc ->
      meta = row[:metadata] || %{}
      oid = meta |> Map.get("oid") |> normalize_oid()
      device_uid = row[:device_id]
      ts = row[:timestamp] || DateTime.utc_now()
      val = parse_float(meta["raw_value"]) || parse_float(row[:value])

      cond do
        String.starts_with?(oid, "gnmi.transceiver.") and is_number(val) ->
          apply_gnmi_transceiver(acc, device_uid, oid, val, meta, ts)

        String.starts_with?(oid, optical_prefix) and is_number(val) ->
          metric = String.trim_leading(oid, optical_prefix)
          apply_optical_envelope(acc, device_uid, metric, val, meta, ts)

        is_number(val) ->
          apply_juniper_dom_oid(acc, device_uid, oid, val, ts)

        true ->
          acc
      end
    end)
    |> Map.values()
  end

  defp apply_gnmi_transceiver(acc, device_uid, metric, val, meta, ts) do
    component = blank_to_nil(meta["component"])
    if_name = blank_to_nil(meta["interface"]) || component || blank_to_nil(meta["oid_index"])

    if is_nil(if_name) do
      acc
    else
      channel = parse_int(meta["channel"])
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
        |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, ts))
        |> maybe_put_if_nil(:component_name, component)
        |> apply_gnmi_metric(metric, val, channel, severity)
      end)
    end
  end

  defp apply_gnmi_metric(tx, "gnmi.transceiver.rx_power", val, lane, _sev)
       when is_integer(lane) do
    put_lane_reading(tx, lane, "rx_power_dbm", val)
  end

  defp apply_gnmi_metric(tx, "gnmi.transceiver.tx_power", val, lane, _sev)
       when is_integer(lane) do
    put_lane_reading(tx, lane, "tx_power_dbm", val)
  end

  defp apply_gnmi_metric(tx, "gnmi.transceiver.bias_current", val, lane, _sev)
       when is_integer(lane) do
    put_lane_reading(tx, lane, "bias_ma", val)
  end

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

  defp apply_optical_envelope(acc, device_uid, metric, val, meta, ts) do
    m = envelope_meta(meta)
    if_idx = parse_int(m["if_index"] || meta["oid_index"])
    if_name = blank_to_nil(m["if_name"]) || (if_idx && "ifindex:#{if_idx}")

    if is_nil(if_name) do
      acc
    else
      key = {device_uid, if_name}

      base = %{
        device_uid: device_uid,
        if_index: if_idx,
        if_name: if_name,
        source: blank_to_nil(m["source"]) || "snmp",
        lane_updates: %{},
        last_observed_at: ts
      }

      apply_fn = fn tx ->
        tx
        |> apply_optical_metric_field(metric, val)
        |> apply_optional_thresholds(m)
      end

      Map.update(acc, key, apply_fn.(base), fn cur ->
        cur
        |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, ts))
        |> apply_fn.()
      end)
    end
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
        case parse_float(m[str_key]) do
          nil -> acc
          v -> Map.put(acc, atom_key, v)
        end
      end
    )
  end

  defp apply_juniper_dom_oid(acc, device_uid, oid, val, ts) do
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
           case oid_suffix(oid, prefix) do
             nil -> nil
             idx -> {field, scale, parse_int(idx)}
           end
         end) do
      {field, scale, if_idx} when is_integer(if_idx) and if_idx > 0 ->
        if_name = "ifindex:#{if_idx}"
        key = {device_uid, if_name}
        scaled = val * scale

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
          |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, ts))
        end)

      _ ->
        acc
    end
  end

  defp persist_transceivers(transceivers, actor) do
    Enum.each(transceivers, fn incoming ->
      Repo.within_savepoint("hw_transceiver_upsert", fn ->
        merged = merge_with_existing_transceiver(incoming, actor)

        Transceiver
        |> Ash.Changeset.for_create(:upsert, merged, actor: actor)
        |> Ash.create(actor: actor)
      end)
    end)
  rescue
    error ->
      Logger.debug("transceiver upsert skipped", error: inspect(error))
      :ok
  end

  defp merge_with_existing_transceiver(incoming, actor) do
    {lane_updates, attrs} = Map.pop(incoming, :lane_updates, %{})

    existing =
      Transceiver
      |> Ash.Query.filter(device_uid == ^attrs.device_uid and if_name == ^attrs.if_name)
      |> Ash.read_one(actor: actor)
      |> case do
        {:ok, %Transceiver{} = t} -> t
        _ -> nil
      end

    existing_lanes =
      case existing do
        %Transceiver{lane_readings: %{"lanes" => lanes}} when is_list(lanes) ->
          Map.new(lanes, fn l -> {l["lane"], l} end)

        _ ->
          %{}
      end

    merged_lanes =
      existing_lanes
      |> Map.merge(lane_updates, fn _k, prev, next -> Map.merge(prev, next) end)
      |> Map.values()
      |> Enum.sort_by(& &1["lane"])

    base =
      if existing do
        %{
          device_uid: existing.device_uid,
          if_index: existing.if_index,
          if_name: existing.if_name,
          component_name: existing.component_name,
          form_factor: existing.form_factor,
          vendor: existing.vendor,
          part_number: existing.part_number,
          serial_number: existing.serial_number,
          wavelength_nm: existing.wavelength_nm,
          rx_power_dbm: existing.rx_power_dbm,
          tx_power_dbm: existing.tx_power_dbm,
          bias_ma: existing.bias_ma,
          temp_c: existing.temp_c,
          voltage_v: existing.voltage_v,
          pre_fec_ber: existing.pre_fec_ber,
          post_fec_uncorrectable: existing.post_fec_uncorrectable,
          rx_low_alarm_dbm: existing.rx_low_alarm_dbm,
          rx_low_warn_dbm: existing.rx_low_warn_dbm,
          rx_high_warn_dbm: existing.rx_high_warn_dbm,
          rx_high_alarm_dbm: existing.rx_high_alarm_dbm,
          tx_low_alarm_dbm: existing.tx_low_alarm_dbm,
          tx_low_warn_dbm: existing.tx_low_warn_dbm,
          tx_high_warn_dbm: existing.tx_high_warn_dbm,
          tx_high_alarm_dbm: existing.tx_high_alarm_dbm,
          temp_high_warn_c: existing.temp_high_warn_c,
          temp_high_alarm_c: existing.temp_high_alarm_c,
          source: existing.source
        }
      else
        %{}
      end

    base
    |> Map.merge(attrs)
    |> Map.put(:lane_readings, %{"lanes" => merged_lanes})
  end

  # ---------------------------------------------------------------------------
  # Hardware resource extraction (Arista TCAM cols 1..7, Host CPU, envelopes)
  # ---------------------------------------------------------------------------

  defp extract_resources(rows) do
    res_prefix = OpticalMetrics.resource_subject_prefix() <> ":"

    {arista_acc, direct_list} =
      Enum.reduce(rows, {%{}, []}, fn row, {a_acc, d_acc} ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()

        cond do
          String.starts_with?(oid, res_prefix) and
              oid != res_prefix <> "hardware.entity.present" ->
            m = envelope_meta(meta)
            rkey = blank_to_nil(m["resource_key"]) || blank_to_nil(meta["oid_index"])

            if is_binary(rkey) do
              used = parse_float(m["used"])
              limit_value = parse_float(m["limit_value"])
              known_util? = meta["non_numeric"] != "true" and m["utilization_known"] != "false"

              utilization_pct =
                if known_util? and is_number(used) and is_number(limit_value) and limit_value > 0 do
                  parse_float(meta["raw_value"]) || parse_float(row[:value])
                end

              res = %{
                device_uid: device_uid,
                resource_key: rkey,
                name: blank_to_nil(m["name"]) || rkey,
                category: blank_to_nil(m["category"]) || "tcam",
                used: used,
                limit_value: limit_value,
                utilization_pct: utilization_pct,
                unit: blank_to_nil(m["unit"]),
                source: blank_to_nil(m["source"]) || "snmp",
                last_observed_at: ts
              }

              {a_acc, [res | d_acc]}
            else
              {a_acc, d_acc}
            end

          idx = oid_suffix(oid, @oid_hr_cpu) ->
            case parse_float(meta["raw_value"]) || parse_float(row[:value]) do
              nil ->
                {a_acc, d_acc}

              val ->
                res = %{
                  device_uid: device_uid,
                  resource_key: "cpu_core_#{idx}",
                  name: "CPU Core #{idx}",
                  category: "cpu",
                  used: val,
                  limit_value: 100.0,
                  utilization_pct: val,
                  unit: "%",
                  source: "snmp",
                  last_observed_at: ts
                }

                {a_acc, [res | d_acc]}
            end

          true ->
            case match_arista_oid(oid) do
              {field, idx} ->
                raw_val = raw_string(meta, row[:value])

                updated =
                  Map.update(
                    a_acc,
                    {device_uid, idx},
                    Map.put(
                      %{device_uid: device_uid, idx: idx, last_observed_at: ts},
                      field,
                      raw_val
                    ),
                    fn cur ->
                      cur
                      |> Map.put(field, raw_val)
                      |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, ts))
                    end
                  )

                {updated, d_acc}

              nil ->
                {a_acc, d_acc}
            end
        end
      end)

    arista_resources =
      arista_acc
      |> Map.values()
      |> Enum.map(fn r ->
        name =
          [r[:resource], r[:feature], r[:fwd_elem]]
          |> Enum.map(&blank_to_nil/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" / ")
          |> case do
            "" -> "arista_hw_#{r.idx}"
            joined -> joined
          end

        used = parse_float(r[:in_use])
        free = parse_float(r[:free])
        max_entries = parse_float(r[:max_entries])

        limit_val =
          cond do
            is_number(max_entries) and max_entries > 0 -> max_entries
            is_number(used) and is_number(free) and used + free > 0 -> used + free
            true -> nil
          end

        %{
          device_uid: r.device_uid,
          resource_key: "arista_hw_#{r.idx}",
          name: name,
          category: "tcam",
          used: used,
          limit_value: limit_val,
          utilization_pct: nil,
          unit: "entries",
          source: "snmp",
          last_observed_at: r.last_observed_at
        }
      end)

    Enum.uniq_by(arista_resources ++ Enum.reverse(direct_list), &{&1.device_uid, &1.resource_key})
  end

  defp match_arista_oid(oid) do
    Enum.find_value(
      [
        {@oid_arista_resource, :resource},
        {@oid_arista_feature, :feature},
        {@oid_arista_fwd_elem, :fwd_elem},
        {@oid_arista_in_use, :in_use},
        {@oid_arista_free, :free},
        {@oid_arista_max, :max_entries}
      ],
      fn {prefix, field} ->
        case oid_suffix(oid, prefix) do
          nil -> nil
          idx -> {field, idx}
        end
      end
    )
  end

  defp persist_resources(resources, actor) do
    Enum.each(resources, fn attrs ->
      Repo.within_savepoint("hw_resource_upsert", fn ->
        HardwareResource
        |> Ash.Changeset.for_create(:upsert, attrs, actor: actor)
        |> Ash.create(actor: actor)
      end)
    end)
  rescue
    error ->
      Logger.debug("hardware resource upsert skipped", error: inspect(error))
      :ok
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp envelope_meta(meta) do
    case Map.get(meta, "meta") do
      %{} = inner -> Map.merge(meta, inner)
      _ -> meta
    end
  end

  defp normalize_oid(nil), do: ""

  defp normalize_oid(oid) when is_binary(oid) do
    oid |> String.trim() |> String.trim_leading(".")
  end

  defp normalize_oid(other), do: other |> to_string() |> normalize_oid()

  defp oid_suffix(oid, prefix) do
    dotted = prefix <> "."

    if String.starts_with?(oid, dotted) do
      String.trim_leading(oid, dotted)
    end
  end

  defp raw_string(meta, fallback) do
    case blank_to_nil(meta["raw_value"]) do
      nil -> if is_nil(fallback), do: "", else: to_string(fallback)
      v -> v
    end
  end

  defp scale_entity_sensor(raw, scale_code, precision) do
    scale_pow =
      case scale_code do
        1 -> -24
        2 -> -21
        3 -> -18
        4 -> -15
        5 -> -12
        6 -> -9
        7 -> -6
        8 -> -3
        9 -> 0
        10 -> 3
        11 -> 6
        12 -> 9
        13 -> 12
        14 -> 18
        15 -> 15
        _ -> 0
      end

    raw * :math.pow(10.0, scale_pow - precision)
  end

  defp entity_class_from_code(3), do: "chassis"
  defp entity_class_from_code(4), do: "backplane"
  defp entity_class_from_code(6), do: "power_supply"
  defp entity_class_from_code(7), do: "fan"
  defp entity_class_from_code(8), do: "sensor"
  defp entity_class_from_code(9), do: "module"
  defp entity_class_from_code(10), do: "port"
  defp entity_class_from_code(11), do: "stack"
  defp entity_class_from_code(12), do: "cpu"
  defp entity_class_from_code(_), do: "other"

  defp sensor_class_from_code(c) when c in [3, 4], do: {"voltage", "V"}
  defp sensor_class_from_code(5), do: {"current", "A"}
  defp sensor_class_from_code(6), do: {"power", "W"}
  defp sensor_class_from_code(8), do: {"temperature", "Cel"}
  defp sensor_class_from_code(9), do: {"humidity", "%"}
  defp sensor_class_from_code(10), do: {"fan", "rpm"}
  defp sensor_class_from_code(14), do: {"power", "dBm"}
  defp sensor_class_from_code(_), do: {"other", ""}

  defp sensor_status_from_code(1), do: "ok"
  defp sensor_status_from_code(3), do: "alert"
  defp sensor_status_from_code(_), do: "unknown"

  defp normalize_sensor_status(s) when s in ["ok", "warning", "alert", "unknown"], do: s
  defp normalize_sensor_status(_), do: "unknown"

  defp parse_float(val) when is_float(val), do: val
  defp parse_float(val) when is_integer(val), do: val * 1.0

  defp parse_float(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {num, ""} -> num
      _ -> nil
    end
  end

  defp parse_float(_), do: nil

  defp parse_int(val) when is_integer(val), do: val

  defp parse_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {num, ""} -> num
      _ -> nil
    end
  end

  defp parse_int(_), do: nil

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(val), do: val

  defp maybe_put_if_nil(map, key, val) do
    if is_nil(Map.get(map, key)) and not is_nil(val), do: Map.put(map, key, val), else: map
  end

  defp later_dt(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.before?(a, b), do: b, else: a
  end

  defp later_dt(nil, b), do: b
  defp later_dt(a, _), do: a
end
