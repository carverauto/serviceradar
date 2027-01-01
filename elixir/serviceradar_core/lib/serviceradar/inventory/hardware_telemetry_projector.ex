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
  alias ServiceRadar.Inventory.DeviceSNMPFact
  alias ServiceRadar.Inventory.HardwareEntity
  alias ServiceRadar.Inventory.HardwareResource
  alias ServiceRadar.Inventory.Interface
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
  @oid_hr_storage_descr "1.3.6.1.2.1.25.2.3.1.3"
  @oid_hr_storage_units "1.3.6.1.2.1.25.2.3.1.4"
  @oid_hr_storage_size "1.3.6.1.2.1.25.2.3.1.5"
  @oid_hr_storage_used "1.3.6.1.2.1.25.2.3.1.6"

  @doc """
  Returns `true` when `row` is a synthetic telemetry-projection state input
  (gNMI transceiver/platform or optical/hardware JetStream envelope) that should
  NOT be inserted into `platform.device_snmp_facts`.
  """
  @spec synthetic_telemetry_row?(map()) :: boolean()
  def synthetic_telemetry_row?(row) when is_map(row) do
    meta = row[:metadata] || %{}
    oid = meta |> Map.get("oid") |> to_string() |> String.trim()
    data_type = meta |> Map.get("data_type") |> to_string() |> String.trim()

    data_type in ["gnmi_transceiver", "gnmi_platform"] or
      String.starts_with?(oid, OpticalMetrics.optical_subject_prefix() <> ":") or
      String.starts_with?(oid, OpticalMetrics.sensor_subject_prefix() <> ":") or
      String.starts_with?(oid, OpticalMetrics.resource_subject_prefix() <> ":") or
      String.starts_with?(oid, "gnmi.transceiver.") or
      String.starts_with?(oid, "gnmi.platform.")
  end

  def synthetic_telemetry_row?(_), do: false

  @doc """
  Extracts pure current-state projection batches from a list of telemetry/SNMP
  fact rows without touching the database.

  Optional `opts`:
    * `:persisted_facts` - list of previously persisted SNMP fact rows used to
      reconstruct multi-column SNMP rows when unchanged OIDs were deduplicated
    * `:if_names` - map of `{device_uid, if_index} => if_name` for resolving
      canonical port names on SNMP DOM rows
  """
  @spec build_projections([map()], keyword()) :: %{
          uptimes: [map()],
          entities: [map()],
          sensors: [map()],
          transceivers: [map()],
          resources: [map()]
        }
  def build_projections(rows, opts \\ [])

  def build_projections(rows, opts) when is_list(rows) do
    valid =
      Enum.filter(rows, fn row ->
        is_map(row) and is_binary(row[:device_id]) and row[:device_id] != ""
      end)

    persisted_facts = Keyword.get(opts, :persisted_facts, [])
    if_names = Keyword.get(opts, :if_names, %{})
    touched = collect_touched_identities(valid)
    hydrated = merge_persisted_and_incoming_rows(persisted_facts, valid)

    all_entities = extract_entities(hydrated)
    entities = filter_touched(all_entities, touched.entities, &{&1.device_uid, &1.entity_index})

    all_sensors = extract_sensors(hydrated, all_entities)
    sensors = filter_touched(all_sensors, touched.sensors, &{&1.device_uid, &1.sensor_index})

    transceivers =
      extract_transceivers(hydrated, all_entities, all_sensors, if_names, touched)

    all_resources = extract_resources(hydrated)

    resources =
      filter_touched(all_resources, touched.resources, &{&1.device_uid, &1.resource_key})

    %{
      uptimes: extract_uptimes(valid),
      entities: entities,
      sensors: sensors,
      transceivers: transceivers,
      resources: resources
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
    valid =
      Enum.filter(rows, fn row ->
        is_map(row) and is_binary(row[:device_id]) and row[:device_id] != ""
      end)

    persisted_facts = load_persisted_snmp_facts(valid)
    if_names = load_interface_names(valid)
    projections = build_projections(valid, persisted_facts: persisted_facts, if_names: if_names)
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
    {snmp_acc, gnmi_acc, env_list} =
      Enum.reduce(rows, {%{}, %{}, []}, fn row, {s_acc, g_acc, e_acc} ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()

        cond do
          oid == OpticalMetrics.resource_subject_prefix() <> ":hardware.entity.present" ->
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

              {s_acc, g_acc, [ent | e_acc]}
            else
              {s_acc, g_acc, e_acc}
            end

          String.starts_with?(oid, "gnmi.platform.component.") ->
            {s_acc,
             apply_gnmi_component(
               g_acc,
               device_uid,
               oid,
               raw_string(meta, row[:value]),
               meta,
               ts
             ), e_acc}

          true ->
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

                {updated, g_acc, e_acc}

              nil ->
                {s_acc, g_acc, e_acc}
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

    gnmi_entities = Map.values(gnmi_acc)

    Enum.uniq_by(
      snmp_entities ++ gnmi_entities ++ Enum.reverse(env_list),
      &{&1.device_uid, &1.entity_index}
    )
  end

  defp apply_gnmi_component(acc, device_uid, oid, raw_val, meta, ts) do
    component = blank_to_nil(meta["component"]) || blank_to_nil(meta["oid_index"])
    val = blank_to_nil(raw_val)

    field =
      case oid do
        "gnmi.platform.component.type" -> :entity_class
        "gnmi.platform.component.part_no" -> :model_name
        "gnmi.platform.component.serial_no" -> :serial_number
        "gnmi.platform.component.mfg_name" -> :vendor
        "gnmi.platform.component.description" -> :description
        "gnmi.platform.component.parent" -> :parent_index
        _ -> nil
      end

    if is_nil(component) or is_nil(field) or is_nil(val) do
      acc
    else
      base = %{
        device_uid: device_uid,
        entity_index: component,
        name: component,
        entity_class: "other",
        is_fru: false,
        status: "ok",
        last_observed_at: ts
      }

      apply_fn = fn ent ->
        case field do
          :entity_class ->
            class = openconfig_component_class(val)
            is_fru = class in ["chassis", "power_supply", "fan", "module"]
            ent |> Map.put(:entity_class, class) |> Map.put(:is_fru, is_fru)

          other ->
            Map.put(ent, other, val)
        end
      end

      Map.update(acc, {device_uid, component}, apply_fn.(base), fn existing ->
        existing
        |> apply_fn.()
        |> Map.put(:last_observed_at, later_dt(existing.last_observed_at, ts))
      end)
    end
  end

  defp openconfig_component_class(raw) when is_binary(raw) do
    upper = String.upcase(raw)

    cond do
      String.contains?(upper, "CHASSIS") ->
        "chassis"

      String.contains?(upper, "BACKPLANE") ->
        "backplane"

      String.contains?(upper, "POWER_SUPPLY") ->
        "power_supply"

      String.contains?(upper, "FAN") ->
        "fan"

      String.contains?(upper, "SENSOR") ->
        "sensor"

      String.contains?(upper, "CPU") ->
        "cpu"

      String.contains?(upper, "PORT") ->
        "port"

      String.contains?(upper, "TRANSCEIVER") or String.contains?(upper, "LINECARD") or
        String.contains?(upper, "CONTROLLER") or String.contains?(upper, "FABRIC") ->
        "module"

      true ->
        "other"
    end
  end

  defp openconfig_component_class(_), do: "other"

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

  defp extract_sensors(rows, entities) do
    sensor_prefix = OpticalMetrics.sensor_subject_prefix() <> ":"
    entity_names = Map.new(entities, fn e -> {{e.device_uid, e.entity_index}, e.name} end)

    {snmp_acc, env_list} =
      Enum.reduce(rows, {%{}, []}, fn row, {s_acc, e_acc} ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()

        cond do
          String.starts_with?(oid, sensor_prefix) ->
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

          gnmi_sensor = build_gnmi_platform_sensor(device_uid, oid, meta, row[:value], ts) ->
            {s_acc, [gnmi_sensor | e_acc]}

          true ->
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

  defp gnmi_platform_sensor_spec("gnmi.platform.fan.speed"), do: {"fan", "rpm", "fan"}

  defp gnmi_platform_sensor_spec("gnmi.platform.power_supply.input_voltage"),
    do: {"voltage", "V", "input_voltage"}

  defp gnmi_platform_sensor_spec("gnmi.platform.power_supply.output_power"),
    do: {"power", "W", "output_power"}

  defp gnmi_platform_sensor_spec("gnmi.platform.component.temperature"),
    do: {"temperature", "Cel", "temperature"}

  defp gnmi_platform_sensor_spec(_), do: nil

  defp build_gnmi_platform_sensor(device_uid, oid, meta, row_val, ts) do
    spec = gnmi_platform_sensor_spec(oid)
    component = blank_to_nil(meta["component"]) || blank_to_nil(meta["oid_index"])
    val = parse_float(meta["raw_value"]) || parse_float(row_val)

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

  defp extract_transceivers(rows, entities, sensors, if_names, touched) do
    optical_prefix = OpticalMetrics.optical_subject_prefix() <> ":"

    acc =
      Enum.reduce(rows, %{}, fn row, acc ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()
        val = parse_float(meta["raw_value"]) || parse_float(row[:value])

        cond do
          String.starts_with?(oid, "gnmi.transceiver.") and gnmi_transceiver_text_oid?(oid) ->
            apply_gnmi_transceiver_text(
              acc,
              device_uid,
              oid,
              raw_string(meta, row[:value]),
              meta,
              ts
            )

          String.starts_with?(oid, "gnmi.transceiver.") and is_number(val) ->
            apply_gnmi_transceiver(acc, device_uid, oid, val, meta, ts)

          String.starts_with?(oid, optical_prefix) and is_number(val) ->
            metric = String.trim_leading(oid, optical_prefix)
            apply_optical_envelope(acc, device_uid, metric, val, meta, ts, if_names)

          is_number(val) ->
            oid_name = blank_to_nil(row[:metric_name]) || blank_to_nil(meta["oid_name"])
            apply_juniper_dom_oid(acc, device_uid, oid, oid_name, val, ts, if_names)

          true ->
            acc
        end
      end)

    acc = correlate_cisco_optical_sensors(acc, entities, sensors, if_names, touched)

    acc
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
    component = blank_to_nil(meta["component"])
    if_name = blank_to_nil(meta["interface"]) || component || blank_to_nil(meta["oid_index"])
    text_val = blank_to_nil(raw_val)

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
        |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, ts))
        |> maybe_put_if_nil(:component_name, component)
        |> Map.put(field, text_val)
      end)
    end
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

  defp apply_optical_envelope(acc, device_uid, metric, val, meta, ts, if_names) do
    m = envelope_meta(meta)
    if_idx = parse_int(m["if_index"] || meta["oid_index"])

    if_name =
      blank_to_nil(m["if_name"]) ||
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
        source: blank_to_nil(m["source"]) || "snmp",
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
        |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, ts))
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
        case blank_to_nil(m[str_key]) do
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
        case parse_float(m[str_key]) do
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
           case oid_suffix(oid, prefix) do
             nil -> nil
             idx -> {field, scale, parse_int(idx)}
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
          |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, ts))
        end)

      _ ->
        acc
    end
  end

  defp persist_transceivers(transceivers, actor) do
    Enum.each(transceivers, fn incoming ->
      Repo.within_savepoint("hw_transceiver_upsert", fn ->
        {merged, synthetic_to_delete} = merge_with_existing_transceiver(incoming, actor)

        case Transceiver
             |> Ash.Changeset.for_create(:upsert, merged, actor: actor)
             |> Ash.create(actor: actor) do
          {:ok, _} ->
            if is_binary(synthetic_to_delete) do
              Repo.delete_all(
                from(t in Transceiver,
                  where: t.device_uid == ^merged.device_uid and t.if_name == ^synthetic_to_delete
                )
              )
            end

            :ok

          other ->
            other
        end
      end)
    end)
  rescue
    error ->
      Logger.debug("transceiver upsert skipped", error: inspect(error))
      :ok
  end

  defp merge_with_existing_transceiver(incoming, actor) do
    {lane_updates, attrs} = Map.pop(incoming, :lane_updates, %{})
    {attrs, existing, synthetic_to_delete} = resolve_existing_transceiver(attrs, actor)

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

    merged =
      base
      |> Map.merge(attrs, fn _k, prev, next -> if is_nil(next), do: prev, else: next end)
      |> Map.put(:lane_readings, %{"lanes" => merged_lanes})

    {merged, synthetic_to_delete}
  end

  defp resolve_existing_transceiver(attrs, actor) do
    if_index = attrs[:if_index]

    cond do
      is_integer(if_index) and synthetic_if_name?(attrs.if_name) ->
        by_idx =
          Transceiver
          |> Ash.Query.filter(device_uid == ^attrs.device_uid and if_index == ^if_index)
          |> Ash.read(actor: actor)
          |> case do
            {:ok, list} when is_list(list) -> list
            _ -> []
          end

        named = Enum.find(by_idx, &(not synthetic_if_name?(&1.if_name)))
        synthetic = Enum.find(by_idx, &(&1.if_name == attrs.if_name))

        case {named, synthetic} do
          {%Transceiver{} = existing, _} ->
            {Map.put(attrs, :if_name, existing.if_name), existing, nil}

          {nil, %Transceiver{} = existing} ->
            {attrs, existing, nil}

          {nil, nil} ->
            {attrs, nil, nil}
        end

      is_integer(if_index) ->
        synthetic_name = "ifindex:#{if_index}"

        exact =
          Transceiver
          |> Ash.Query.filter(device_uid == ^attrs.device_uid and if_name == ^attrs.if_name)
          |> Ash.read_one(actor: actor)
          |> case do
            {:ok, %Transceiver{} = t} -> t
            _ -> nil
          end

        synthetic =
          Transceiver
          |> Ash.Query.filter(device_uid == ^attrs.device_uid and if_name == ^synthetic_name)
          |> Ash.read_one(actor: actor)
          |> case do
            {:ok, %Transceiver{} = t} -> t
            _ -> nil
          end

        case {exact, synthetic} do
          {%Transceiver{} = cur, %Transceiver{}} -> {attrs, cur, synthetic_name}
          {%Transceiver{} = cur, nil} -> {attrs, cur, nil}
          {nil, %Transceiver{} = syn} -> {attrs, syn, synthetic_name}
          {nil, nil} -> {attrs, nil, nil}
        end

      true ->
        exact =
          Transceiver
          |> Ash.Query.filter(device_uid == ^attrs.device_uid and if_name == ^attrs.if_name)
          |> Ash.read_one(actor: actor)
          |> case do
            {:ok, %Transceiver{} = t} -> t
            _ -> nil
          end

        {attrs, exact, nil}
    end
  end

  defp synthetic_if_name?("ifindex:" <> _), do: true
  defp synthetic_if_name?(_), do: false

  defp coalesce_transceivers_by_if_index(list) do
    {with_idx, without_idx} = Enum.split_with(list, &is_integer(&1[:if_index]))

    merged_with_idx =
      with_idx
      |> Enum.group_by(&{&1.device_uid, &1.if_index})
      |> Enum.map(fn {_key, group} ->
        preferred =
          Enum.find(group, &(not synthetic_if_name?(&1.if_name))) || hd(group)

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
              if synthetic_if_name?(a) and not synthetic_if_name?(b), do: b, else: a

            :last_observed_at, a, b ->
              later_dt(a, b)

            _k, a, b ->
              if is_nil(b), do: a, else: b
          end)
          |> Map.put(:lane_updates, lanes)
        end)
      end)

    merged_with_idx ++ without_idx
  end

  defp correlate_cisco_optical_sensors(acc, entities, sensors, if_names, touched) do
    entities_by_dev =
      entities
      |> Enum.group_by(& &1.device_uid)
      |> Map.new(fn {uid, list} -> {uid, Map.new(list, &{&1.entity_index, &1})} end)

    if_idx_by_name =
      Map.new(if_names, fn {{uid, idx}, name} -> {{uid, name}, idx} end)

    Enum.reduce(sensors, acc, fn sensor, tx_acc ->
      if MapSet.member?(touched.sensors, {sensor.device_uid, sensor.sensor_index}) and
           sensor.source == "snmp" do
        dev_entities = Map.get(entities_by_dev, sensor.device_uid, %{})
        apply_cisco_optical_sensor(tx_acc, sensor, dev_entities, if_idx_by_name)
      else
        tx_acc
      end
    end)
  end

  defp apply_cisco_optical_sensor(tx_acc, sensor, dev_entities, if_idx_by_name) do
    ent = Map.get(dev_entities, sensor.entity_index)

    label =
      [sensor.name, ent && ent[:description]]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
      |> String.downcase()

    {port_name, module_ent} = resolve_optical_entity_context(sensor.entity_index, dev_entities)
    is_optical_port? = not is_nil(port_name) or not is_nil(module_ent)
    metric_update = classify_optical_sensor(sensor, label, is_optical_port?)

    case {metric_update, port_name || (module_ent && module_ent[:name])} do
      {nil, _} ->
        tx_acc

      {_, nil} ->
        tx_acc

      {updates, if_name} ->
        if_idx = Map.get(if_idx_by_name, {sensor.device_uid, if_name})
        key = {sensor.device_uid, if_name}

        base =
          apply_entity_optic_metadata(
            %{
              device_uid: sensor.device_uid,
              if_index: if_idx,
              if_name: if_name,
              source: "snmp",
              lane_updates: %{},
              last_observed_at: sensor.last_observed_at
            },
            module_ent
          )

        Map.update(tx_acc, key, Map.merge(base, updates), fn cur ->
          cur
          |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, sensor.last_observed_at))
          |> maybe_put_if_nil(:if_index, if_idx)
          |> apply_entity_optic_metadata(module_ent)
          |> Map.merge(updates)
        end)
    end
  end

  defp classify_optical_sensor(sensor, label, is_optical_port?) do
    is_rx? =
      String.contains?(label, "rx") or String.contains?(label, "receive") or
        String.contains?(label, "input")

    is_tx? =
      String.contains?(label, "tx") or String.contains?(label, "transmit") or
        String.contains?(label, "output")

    is_power? =
      sensor.unit == "dBm" or sensor.sensor_class == "power" or String.contains?(label, "power")

    is_bias? =
      String.contains?(label, "bias") or (is_optical_port? and sensor.sensor_class == "current")

    cond do
      is_power? and is_rx? and is_number(sensor.value) ->
        dbm = optical_power_to_dbm(sensor.value, sensor.unit)

        if is_number(dbm) do
          %{rx_power_dbm: dbm}
          |> maybe_put_opt(:rx_low_warn_dbm, optical_power_to_dbm(sensor.low_warn, sensor.unit))
          |> maybe_put_opt(:rx_low_alarm_dbm, optical_power_to_dbm(sensor.low_alarm, sensor.unit))
          |> maybe_put_opt(:rx_high_warn_dbm, optical_power_to_dbm(sensor.high_warn, sensor.unit))
          |> maybe_put_opt(
            :rx_high_alarm_dbm,
            optical_power_to_dbm(sensor.high_alarm, sensor.unit)
          )
        end

      is_power? and is_tx? and is_number(sensor.value) ->
        dbm = optical_power_to_dbm(sensor.value, sensor.unit)

        if is_number(dbm) do
          %{tx_power_dbm: dbm}
          |> maybe_put_opt(:tx_low_warn_dbm, optical_power_to_dbm(sensor.low_warn, sensor.unit))
          |> maybe_put_opt(:tx_low_alarm_dbm, optical_power_to_dbm(sensor.low_alarm, sensor.unit))
          |> maybe_put_opt(:tx_high_warn_dbm, optical_power_to_dbm(sensor.high_warn, sensor.unit))
          |> maybe_put_opt(
            :tx_high_alarm_dbm,
            optical_power_to_dbm(sensor.high_alarm, sensor.unit)
          )
        end

      is_bias? and is_optical_port? and is_number(sensor.value) ->
        bias_ma = if sensor.unit == "A", do: sensor.value * 1000.0, else: sensor.value
        %{bias_ma: bias_ma}

      is_optical_port? and sensor.sensor_class == "temperature" and is_number(sensor.value) ->
        %{temp_c: sensor.value}
        |> maybe_put_opt(:temp_high_warn_c, sensor.high_warn)
        |> maybe_put_opt(:temp_high_alarm_c, sensor.high_alarm)

      is_optical_port? and sensor.sensor_class == "voltage" and is_number(sensor.value) ->
        %{voltage_v: sensor.value}

      true ->
        nil
    end
  end

  defp optical_power_to_dbm(nil, _unit), do: nil
  defp optical_power_to_dbm(val, "dBm") when is_number(val), do: val * 1.0

  defp optical_power_to_dbm(val, "W") when is_number(val) and val > 0 do
    Float.round(10.0 * :math.log10(val * 1000.0), 4)
  end

  defp optical_power_to_dbm(_val, "W"), do: nil

  defp optical_power_to_dbm(val, "mW") when is_number(val) and val > 0 do
    Float.round(10.0 * :math.log10(val * 1.0), 4)
  end

  defp optical_power_to_dbm(_val, "mW"), do: nil
  defp optical_power_to_dbm(val, _unit) when is_number(val), do: val * 1.0
  defp optical_power_to_dbm(_, _), do: nil

  defp resolve_optical_entity_context(entity_index, dev_entities) do
    walk_entity_ancestors(entity_index, dev_entities, MapSet.new(), nil, nil)
  end

  defp walk_entity_ancestors(nil, _entities, _seen, port_name, module_ent),
    do: {port_name, module_ent}

  defp walk_entity_ancestors("0", _entities, _seen, port_name, module_ent),
    do: {port_name, module_ent}

  defp walk_entity_ancestors(idx, entities, seen, port_name, module_ent) do
    if MapSet.member?(seen, idx) do
      {port_name, module_ent}
    else
      case Map.get(entities, idx) do
        nil ->
          {port_name, module_ent}

        ent ->
          next_port =
            if is_nil(port_name) and ent.entity_class == "port", do: ent.name, else: port_name

          next_mod =
            if is_nil(module_ent) and transceiver_entity?(ent), do: ent, else: module_ent

          walk_entity_ancestors(
            ent[:parent_index],
            entities,
            MapSet.put(seen, idx),
            next_port,
            next_mod
          )
      end
    end
  end

  defp transceiver_entity?(ent) do
    text =
      [ent[:name], ent[:model_name], ent[:description]]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
      |> String.upcase()

    ent[:entity_class] == "module" and
      (not is_nil(infer_form_factor(text)) or String.contains?(text, "TRANSCEIVER") or
         String.contains?(text, "OPTIC"))
  end

  defp apply_entity_optic_metadata(tx, nil), do: tx

  defp apply_entity_optic_metadata(tx, ent) do
    text =
      [ent[:model_name], ent[:name], ent[:description]]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    tx
    |> maybe_put_if_nil(:vendor, blank_to_nil(ent[:vendor]))
    |> maybe_put_if_nil(:part_number, blank_to_nil(ent[:model_name]) || blank_to_nil(ent[:name]))
    |> maybe_put_if_nil(:serial_number, blank_to_nil(ent[:serial_number]))
    |> maybe_put_if_nil(:form_factor, infer_form_factor(text))
  end

  defp infer_form_factor(text) when is_binary(text) do
    upper = String.upcase(text)

    Enum.find(
      [
        "QSFP-DD",
        "QSFP28",
        "QSFP+",
        "QSFP",
        "SFP28",
        "SFP+",
        "SFP",
        "OSFP",
        "CFP4",
        "CFP2",
        "CFP",
        "XFP"
      ],
      &String.contains?(upper, &1)
    )
  end

  defp infer_form_factor(_), do: nil

  defp maybe_put_opt(map, _key, nil), do: map
  defp maybe_put_opt(map, key, val), do: Map.put(map, key, val)

  # ---------------------------------------------------------------------------
  # Hardware resource extraction (Arista TCAM cols 1..7, Host CPU, envelopes)
  # ---------------------------------------------------------------------------

  defp extract_resources(rows) do
    res_prefix = OpticalMetrics.resource_subject_prefix() <> ":"

    {arista_acc, storage_acc, gnmi_mem_acc, direct_list} =
      Enum.reduce(rows, {%{}, %{}, %{}, []}, fn row, {a_acc, st_acc, gm_acc, d_acc} ->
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

              {a_acc, st_acc, gm_acc, [res | d_acc]}
            else
              {a_acc, st_acc, gm_acc, d_acc}
            end

          oid == "gnmi.platform.cpu.utilization" ->
            comp = blank_to_nil(meta["component"]) || blank_to_nil(meta["oid_index"])
            val = parse_float(meta["raw_value"]) || parse_float(row[:value])

            if is_binary(comp) and is_number(val) do
              res = %{
                device_uid: device_uid,
                resource_key: "gnmi_cpu_#{comp}",
                name: "#{comp} CPU",
                category: "cpu",
                used: val,
                limit_value: 100.0,
                utilization_pct: val,
                unit: "%",
                source: "gnmi",
                last_observed_at: ts
              }

              {a_acc, st_acc, gm_acc, [res | d_acc]}
            else
              {a_acc, st_acc, gm_acc, d_acc}
            end

          oid in ["gnmi.platform.memory.used", "gnmi.platform.memory.available"] ->
            comp = blank_to_nil(meta["component"]) || blank_to_nil(meta["oid_index"])
            val = parse_float(meta["raw_value"]) || parse_float(row[:value])

            if is_binary(comp) and is_number(val) do
              field = if oid == "gnmi.platform.memory.used", do: :used, else: :available

              updated =
                Map.update(
                  gm_acc,
                  {device_uid, comp},
                  Map.put(
                    %{device_uid: device_uid, comp: comp, last_observed_at: ts},
                    field,
                    val
                  ),
                  fn cur ->
                    cur
                    |> Map.put(field, val)
                    |> Map.put(:last_observed_at, later_dt(cur.last_observed_at, ts))
                  end
                )

              {a_acc, st_acc, updated, d_acc}
            else
              {a_acc, st_acc, gm_acc, d_acc}
            end

          idx = oid_suffix(oid, @oid_hr_cpu) ->
            case parse_float(meta["raw_value"]) || parse_float(row[:value]) do
              nil ->
                {a_acc, st_acc, gm_acc, d_acc}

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

                {a_acc, st_acc, gm_acc, [res | d_acc]}
            end

          match_storage = match_hr_storage_oid(oid) ->
            {field, idx} = match_storage
            raw_val = raw_string(meta, row[:value])

            updated =
              Map.update(
                st_acc,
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

            {a_acc, updated, gm_acc, d_acc}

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

                {updated, st_acc, gm_acc, d_acc}

              nil ->
                {a_acc, st_acc, gm_acc, d_acc}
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

    storage_memory_resources =
      storage_acc
      |> Map.values()
      |> Enum.flat_map(fn st ->
        descr = blank_to_nil(st[:descr]) || ""
        lower = String.downcase(descr)

        if memory_storage_descr?(lower) do
          units = parse_float(st[:units]) || 1.0
          size = parse_float(st[:size])
          used = parse_float(st[:used])
          limit_bytes = if is_number(size) and size > 0, do: size * units
          used_bytes = if is_number(used), do: used * units

          [
            %{
              device_uid: st.device_uid,
              resource_key: "hr_memory_#{st.idx}",
              name: descr,
              category: "memory",
              used: used_bytes,
              limit_value: limit_bytes,
              utilization_pct: nil,
              unit: "By",
              source: "snmp",
              last_observed_at: st.last_observed_at
            }
          ]
        else
          []
        end
      end)

    gnmi_memory_resources =
      gnmi_mem_acc
      |> Map.values()
      |> Enum.map(fn m ->
        used = m[:used]
        avail = m[:available]

        limit_val =
          if is_number(used) and is_number(avail) and used + avail > 0,
            do: used + avail

        %{
          device_uid: m.device_uid,
          resource_key: "gnmi_memory_#{m.comp}",
          name: "#{m.comp} Memory",
          category: "memory",
          used: used,
          limit_value: limit_val,
          utilization_pct: nil,
          unit: "By",
          source: "gnmi",
          last_observed_at: m.last_observed_at
        }
      end)

    Enum.uniq_by(
      arista_resources ++
        storage_memory_resources ++ gnmi_memory_resources ++ Enum.reverse(direct_list),
      &{&1.device_uid, &1.resource_key}
    )
  end

  defp match_hr_storage_oid(oid) do
    Enum.find_value(
      [
        {@oid_hr_storage_descr, :descr},
        {@oid_hr_storage_units, :units},
        {@oid_hr_storage_size, :size},
        {@oid_hr_storage_used, :used}
      ],
      fn {prefix, field} ->
        case oid_suffix(oid, prefix) do
          nil -> nil
          idx -> {field, idx}
        end
      end
    )
  end

  defp memory_storage_descr?(lower) do
    String.contains?(lower, "memory") or String.contains?(lower, "ram") or
      String.contains?(lower, "swap") or String.contains?(lower, "buffer") or
      String.contains?(lower, "cache")
  end

  # ---------------------------------------------------------------------------
  # SNMP fact hydration & interface name resolution
  # ---------------------------------------------------------------------------

  defp collect_touched_identities(rows) do
    sensor_prefix = OpticalMetrics.sensor_subject_prefix() <> ":"
    res_prefix = OpticalMetrics.resource_subject_prefix() <> ":"

    Enum.reduce(
      rows,
      %{entities: MapSet.new(), sensors: MapSet.new(), resources: MapSet.new()},
      fn row, acc ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> normalize_oid()
        uid = row[:device_id]

        cond do
          oid == res_prefix <> "hardware.entity.present" ->
            m = envelope_meta(meta)
            idx = blank_to_nil(m["entity_index"] || meta["oid_index"])
            if idx, do: %{acc | entities: MapSet.put(acc.entities, {uid, idx})}, else: acc

          String.starts_with?(oid, "gnmi.platform.component.") ->
            comp = blank_to_nil(meta["component"]) || blank_to_nil(meta["oid_index"])

            cond do
              oid == "gnmi.platform.component.temperature" and is_binary(comp) ->
                %{acc | sensors: MapSet.put(acc.sensors, {uid, "#{comp}:temperature"})}

              is_binary(comp) ->
                %{acc | entities: MapSet.put(acc.entities, {uid, comp})}

              true ->
                acc
            end

          String.starts_with?(oid, sensor_prefix) ->
            m = envelope_meta(meta)
            idx = blank_to_nil(m["sensor_index"] || meta["oid_index"])
            if idx, do: %{acc | sensors: MapSet.put(acc.sensors, {uid, idx})}, else: acc

          spec = gnmi_platform_sensor_spec(oid) ->
            {_cls, _unit, suffix} = spec
            comp = blank_to_nil(meta["component"]) || blank_to_nil(meta["oid_index"])

            if comp,
              do: %{acc | sensors: MapSet.put(acc.sensors, {uid, "#{comp}:#{suffix}"})},
              else: acc

          String.starts_with?(oid, res_prefix) ->
            m = envelope_meta(meta)
            rkey = blank_to_nil(m["resource_key"] || meta["oid_index"])
            if rkey, do: %{acc | resources: MapSet.put(acc.resources, {uid, rkey})}, else: acc

          oid == "gnmi.platform.cpu.utilization" ->
            comp = blank_to_nil(meta["component"]) || blank_to_nil(meta["oid_index"])

            if comp,
              do: %{acc | resources: MapSet.put(acc.resources, {uid, "gnmi_cpu_#{comp}"})},
              else: acc

          oid in ["gnmi.platform.memory.used", "gnmi.platform.memory.available"] ->
            comp = blank_to_nil(meta["component"]) || blank_to_nil(meta["oid_index"])

            if comp,
              do: %{acc | resources: MapSet.put(acc.resources, {uid, "gnmi_memory_#{comp}"})},
              else: acc

          not is_nil(oid_suffix(oid, @oid_hr_cpu)) ->
            idx = oid_suffix(oid, @oid_hr_cpu)
            %{acc | resources: MapSet.put(acc.resources, {uid, "cpu_core_#{idx}"})}

          match_ent = match_entity_oid(oid) ->
            {_field, idx} = match_ent
            %{acc | entities: MapSet.put(acc.entities, {uid, idx})}

          match_sen = match_sensor_oid(oid) ->
            sensor_idx =
              case match_sen do
                {:threshold, _field, s_idx, _t_idx} -> s_idx
                {_field, s_idx} -> s_idx
              end

            %{acc | sensors: MapSet.put(acc.sensors, {uid, sensor_idx})}

          match_ar = match_arista_oid(oid) ->
            {_field, idx} = match_ar
            %{acc | resources: MapSet.put(acc.resources, {uid, "arista_hw_#{idx}"})}

          match_st = match_hr_storage_oid(oid) ->
            {_field, idx} = match_st
            %{acc | resources: MapSet.put(acc.resources, {uid, "hr_memory_#{idx}"})}

          true ->
            acc
        end
      end
    )
  end

  defp filter_touched(items, touched_set, key_fn) do
    if MapSet.size(touched_set) == 0 do
      []
    else
      Enum.filter(items, &MapSet.member?(touched_set, key_fn.(&1)))
    end
  end

  defp merge_persisted_and_incoming_rows([], incoming), do: incoming

  defp merge_persisted_and_incoming_rows(persisted, incoming) do
    incoming_keys =
      incoming
      |> Enum.reject(&synthetic_telemetry_row?/1)
      |> MapSet.new(fn row ->
        oid = row |> Map.get(:metadata, %{}) |> Map.get("oid") |> normalize_oid()
        {row[:device_id], oid}
      end)

    filtered_persisted =
      Enum.reject(persisted, fn row ->
        oid = row |> Map.get(:metadata, %{}) |> Map.get("oid") |> normalize_oid()
        MapSet.member?(incoming_keys, {row[:device_id], oid})
      end)

    filtered_persisted ++ incoming
  end

  defp load_persisted_snmp_facts(rows) do
    device_uids =
      rows
      |> Enum.reject(&synthetic_telemetry_row?/1)
      |> Enum.filter(fn row ->
        oid = row |> Map.get(:metadata, %{}) |> Map.get("oid") |> normalize_oid()

        not is_nil(match_entity_oid(oid)) or
          not is_nil(match_sensor_oid(oid)) or
          not is_nil(match_arista_oid(oid)) or
          not is_nil(match_hr_storage_oid(oid))
      end)
      |> Enum.map(& &1[:device_id])
      |> Enum.uniq()

    if device_uids == [] do
      []
    else
      Repo.within_savepoint("hw_projector_load_facts", fn ->
        Repo.all(
          from(f in DeviceSNMPFact,
            where:
              f.device_uid in ^device_uids and
                (like(f.oid, "1.3.6.1.2.1.47.1.1.1.1.%") or
                   like(f.oid, ".1.3.6.1.2.1.47.1.1.1.1.%") or
                   like(f.oid, "1.3.6.1.2.1.99.1.1.1.%") or like(f.oid, ".1.3.6.1.2.1.99.1.1.1.%") or
                   like(f.oid, "1.3.6.1.4.1.9.9.91.1.%") or like(f.oid, ".1.3.6.1.4.1.9.9.91.1.%") or
                   like(f.oid, "1.3.6.1.4.1.30065.3.22.1.1.1.%") or
                   like(f.oid, ".1.3.6.1.4.1.30065.3.22.1.1.1.%") or
                   like(f.oid, "1.3.6.1.2.1.25.2.3.1.%") or like(f.oid, ".1.3.6.1.2.1.25.2.3.1.%")),
            select: %{
              device_id: f.device_uid,
              metric_name: f.oid_name,
              timestamp: f.collected_at,
              metadata: %{
                "oid" => f.oid,
                "oid_index" => f.oid_index,
                "oid_name" => f.oid_name,
                "data_type" => f.data_type,
                "raw_value" => f.value
              }
            }
          )
        )
      end)
    end
  rescue
    _ -> []
  end

  defp load_interface_names(rows) do
    device_uids =
      rows
      |> Enum.map(& &1[:device_id])
      |> Enum.uniq()

    if device_uids == [] do
      %{}
    else
      Repo.within_savepoint("hw_projector_load_if_names", fn ->
        from(i in Interface,
          where:
            i.device_id in ^device_uids and not is_nil(i.if_index) and not is_nil(i.if_name) and
              i.if_name != "",
          select: {i.device_id, i.if_index, i.if_name}
        )
        |> Repo.all()
        |> Map.new(fn {uid, idx, name} -> {{uid, idx}, name} end)
      end)
    end
  rescue
    _ -> %{}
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
