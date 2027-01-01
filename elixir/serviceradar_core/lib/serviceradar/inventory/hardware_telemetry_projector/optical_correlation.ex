defmodule ServiceRadar.Inventory.HardwareTelemetryProjector.OpticalCorrelation do
  @moduledoc false

  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Common

  @form_factors [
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
  ]

  def correlate_cisco_optical_sensors(acc, entities, sensors, if_names, touched) do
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
          |> Map.put(
            :last_observed_at,
            Common.later_dt(cur.last_observed_at, sensor.last_observed_at)
          )
          |> Common.maybe_put_if_nil(:if_index, if_idx)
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
        optical_threshold_map(:rx, sensor)

      is_power? and is_tx? and is_number(sensor.value) ->
        optical_threshold_map(:tx, sensor)

      is_bias? and is_optical_port? and is_number(sensor.value) ->
        bias_ma = if sensor.unit == "A", do: sensor.value * 1000.0, else: sensor.value
        %{bias_ma: bias_ma}

      is_optical_port? and sensor.sensor_class == "temperature" and is_number(sensor.value) ->
        %{temp_c: sensor.value}
        |> Common.maybe_put_opt(:temp_high_warn_c, sensor.high_warn)
        |> Common.maybe_put_opt(:temp_high_alarm_c, sensor.high_alarm)

      is_optical_port? and sensor.sensor_class == "voltage" and is_number(sensor.value) ->
        %{voltage_v: sensor.value}

      true ->
        nil
    end
  end

  defp optical_threshold_map(:rx, sensor) do
    case optical_power_to_dbm(sensor.value, sensor.unit) do
      nil ->
        nil

      dbm ->
        %{rx_power_dbm: dbm}
        |> Common.maybe_put_opt(
          :rx_low_warn_dbm,
          optical_power_to_dbm(sensor.low_warn, sensor.unit)
        )
        |> Common.maybe_put_opt(
          :rx_low_alarm_dbm,
          optical_power_to_dbm(sensor.low_alarm, sensor.unit)
        )
        |> Common.maybe_put_opt(
          :rx_high_warn_dbm,
          optical_power_to_dbm(sensor.high_warn, sensor.unit)
        )
        |> Common.maybe_put_opt(
          :rx_high_alarm_dbm,
          optical_power_to_dbm(sensor.high_alarm, sensor.unit)
        )
    end
  end

  defp optical_threshold_map(:tx, sensor) do
    case optical_power_to_dbm(sensor.value, sensor.unit) do
      nil ->
        nil

      dbm ->
        %{tx_power_dbm: dbm}
        |> Common.maybe_put_opt(
          :tx_low_warn_dbm,
          optical_power_to_dbm(sensor.low_warn, sensor.unit)
        )
        |> Common.maybe_put_opt(
          :tx_low_alarm_dbm,
          optical_power_to_dbm(sensor.low_alarm, sensor.unit)
        )
        |> Common.maybe_put_opt(
          :tx_high_warn_dbm,
          optical_power_to_dbm(sensor.high_warn, sensor.unit)
        )
        |> Common.maybe_put_opt(
          :tx_high_alarm_dbm,
          optical_power_to_dbm(sensor.high_alarm, sensor.unit)
        )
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
    |> Common.maybe_put_if_nil(:vendor, Common.blank_to_nil(ent[:vendor]))
    |> Common.maybe_put_if_nil(
      :part_number,
      Common.blank_to_nil(ent[:model_name]) || Common.blank_to_nil(ent[:name])
    )
    |> Common.maybe_put_if_nil(:serial_number, Common.blank_to_nil(ent[:serial_number]))
    |> Common.maybe_put_if_nil(:form_factor, infer_form_factor(text))
  end

  defp infer_form_factor(text) when is_binary(text) do
    upper = String.upcase(text)
    Enum.find(@form_factors, &String.contains?(upper, &1))
  end

  defp infer_form_factor(_), do: nil
end
