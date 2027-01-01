defmodule ServiceRadar.Inventory.HardwareTelemetryProjector.Hydration do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Inventory.DeviceSNMPFact
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Common
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Entities
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Resources
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Sensors
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Repo
  alias ServiceRadar.Telemetry.OpticalMetrics

  def collect_touched_identities(rows) do
    sensor_prefix = OpticalMetrics.sensor_subject_prefix() <> ":"
    res_prefix = OpticalMetrics.resource_subject_prefix() <> ":"

    Enum.reduce(
      rows,
      %{entities: MapSet.new(), sensors: MapSet.new(), resources: MapSet.new()},
      fn row, acc ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> Common.normalize_oid()
        uid = row[:device_id]

        cond do
          oid == res_prefix <> "hardware.entity.present" ->
            m = Common.envelope_meta(meta)
            idx = Common.blank_to_nil(m["entity_index"] || meta["oid_index"])
            if idx, do: %{acc | entities: MapSet.put(acc.entities, {uid, idx})}, else: acc

          String.starts_with?(oid, "gnmi.platform.component.") ->
            comp =
              Common.blank_to_nil(meta["component"]) || Common.blank_to_nil(meta["oid_index"])

            cond do
              oid == "gnmi.platform.component.temperature" and is_binary(comp) ->
                %{acc | sensors: MapSet.put(acc.sensors, {uid, "#{comp}:temperature"})}

              is_binary(comp) ->
                %{acc | entities: MapSet.put(acc.entities, {uid, comp})}

              true ->
                acc
            end

          String.starts_with?(oid, sensor_prefix) ->
            m = Common.envelope_meta(meta)
            idx = Common.blank_to_nil(m["sensor_index"] || meta["oid_index"])
            if idx, do: %{acc | sensors: MapSet.put(acc.sensors, {uid, idx})}, else: acc

          spec = Common.gnmi_platform_sensor_spec(oid) ->
            {_cls, _unit, suffix} = spec

            comp =
              Common.blank_to_nil(meta["component"]) || Common.blank_to_nil(meta["oid_index"])

            if comp,
              do: %{acc | sensors: MapSet.put(acc.sensors, {uid, "#{comp}:#{suffix}"})},
              else: acc

          String.starts_with?(oid, res_prefix) ->
            m = Common.envelope_meta(meta)
            rkey = Common.blank_to_nil(m["resource_key"] || meta["oid_index"])
            if rkey, do: %{acc | resources: MapSet.put(acc.resources, {uid, rkey})}, else: acc

          oid == "gnmi.platform.cpu.utilization" ->
            comp =
              Common.blank_to_nil(meta["component"]) || Common.blank_to_nil(meta["oid_index"])

            if comp,
              do: %{acc | resources: MapSet.put(acc.resources, {uid, "gnmi_cpu_#{comp}"})},
              else: acc

          oid in ["gnmi.platform.memory.used", "gnmi.platform.memory.available"] ->
            comp =
              Common.blank_to_nil(meta["component"]) || Common.blank_to_nil(meta["oid_index"])

            if comp,
              do: %{acc | resources: MapSet.put(acc.resources, {uid, "gnmi_memory_#{comp}"})},
              else: acc

          not is_nil(Common.oid_suffix(oid, Resources.oid_hr_cpu())) ->
            idx = Common.oid_suffix(oid, Resources.oid_hr_cpu())
            %{acc | resources: MapSet.put(acc.resources, {uid, "cpu_core_#{idx}"})}

          match_ent = Entities.match_entity_oid(oid) ->
            {_field, idx} = match_ent
            %{acc | entities: MapSet.put(acc.entities, {uid, idx})}

          match_sen = Sensors.match_sensor_oid(oid) ->
            sensor_idx =
              case match_sen do
                {:threshold, _field, s_idx, _t_idx} -> s_idx
                {_field, s_idx} -> s_idx
              end

            %{acc | sensors: MapSet.put(acc.sensors, {uid, sensor_idx})}

          match_ar = Resources.match_arista_oid(oid) ->
            {_field, idx} = match_ar
            %{acc | resources: MapSet.put(acc.resources, {uid, "arista_hw_#{idx}"})}

          match_st = Resources.match_hr_storage_oid(oid) ->
            {_field, idx} = match_st
            %{acc | resources: MapSet.put(acc.resources, {uid, "hr_memory_#{idx}"})}

          true ->
            acc
        end
      end
    )
  end

  def filter_touched(items, touched_set, key_fn) do
    if MapSet.size(touched_set) == 0 do
      []
    else
      Enum.filter(items, &MapSet.member?(touched_set, key_fn.(&1)))
    end
  end

  def merge_persisted_and_incoming_rows([], incoming), do: incoming

  def merge_persisted_and_incoming_rows(persisted, incoming) do
    incoming_keys =
      incoming
      |> Enum.reject(&Common.synthetic_telemetry_row?/1)
      |> MapSet.new(fn row ->
        oid = row |> Map.get(:metadata, %{}) |> Map.get("oid") |> Common.normalize_oid()
        {row[:device_id], oid}
      end)

    filtered_persisted =
      Enum.reject(persisted, fn row ->
        oid = row |> Map.get(:metadata, %{}) |> Map.get("oid") |> Common.normalize_oid()
        MapSet.member?(incoming_keys, {row[:device_id], oid})
      end)

    filtered_persisted ++ incoming
  end

  def load_persisted_snmp_facts(rows) do
    device_uids =
      rows
      |> Enum.reject(&Common.synthetic_telemetry_row?/1)
      |> Enum.filter(fn row ->
        oid = row |> Map.get(:metadata, %{}) |> Map.get("oid") |> Common.normalize_oid()

        not is_nil(Entities.match_entity_oid(oid)) or
          not is_nil(Sensors.match_sensor_oid(oid)) or
          not is_nil(Resources.match_arista_oid(oid)) or
          not is_nil(Resources.match_hr_storage_oid(oid))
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

  def load_interface_names(rows) do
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
end
