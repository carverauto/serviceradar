defmodule ServiceRadar.Inventory.HardwareTelemetryProjector.Resources do
  @moduledoc false

  alias ServiceRadar.Inventory.HardwareResource
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Common
  alias ServiceRadar.Repo
  alias ServiceRadar.Telemetry.OpticalMetrics

  require Logger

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

  def oid_hr_cpu, do: @oid_hr_cpu

  def extract_resources(rows) do
    res_prefix = OpticalMetrics.resource_subject_prefix() <> ":"

    {arista_acc, storage_acc, gnmi_mem_acc, direct_list} =
      Enum.reduce(rows, {%{}, %{}, %{}, []}, fn row, acc ->
        accumulate_resource_row(row, res_prefix, acc)
      end)

    arista_resources = finalize_arista_resources(arista_acc)
    storage_memory_resources = finalize_storage_memory_resources(storage_acc)
    gnmi_memory_resources = finalize_gnmi_memory_resources(gnmi_mem_acc)

    Enum.uniq_by(
      arista_resources ++
        storage_memory_resources ++ gnmi_memory_resources ++ Enum.reverse(direct_list),
      &{&1.device_uid, &1.resource_key}
    )
  end

  def match_arista_oid(oid) do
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
        case Common.oid_suffix(oid, prefix) do
          nil -> nil
          idx -> {field, idx}
        end
      end
    )
  end

  def match_hr_storage_oid(oid) do
    Enum.find_value(
      [
        {@oid_hr_storage_descr, :descr},
        {@oid_hr_storage_units, :units},
        {@oid_hr_storage_size, :size},
        {@oid_hr_storage_used, :used}
      ],
      fn {prefix, field} ->
        case Common.oid_suffix(oid, prefix) do
          nil -> nil
          idx -> {field, idx}
        end
      end
    )
  end

  def persist_resources(resources, actor) do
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

  defp accumulate_resource_row(row, res_prefix, {a_acc, st_acc, gm_acc, d_acc}) do
    meta = row[:metadata] || %{}
    oid = meta |> Map.get("oid") |> Common.normalize_oid()
    device_uid = row[:device_id]
    ts = row[:timestamp] || DateTime.utc_now()

    cond do
      String.starts_with?(oid, res_prefix) and oid != res_prefix <> "hardware.entity.present" ->
        case build_envelope_resource(device_uid, meta, row[:value], ts) do
          nil -> {a_acc, st_acc, gm_acc, d_acc}
          res -> {a_acc, st_acc, gm_acc, [res | d_acc]}
        end

      oid == "gnmi.platform.cpu.utilization" ->
        case build_gnmi_cpu_resource(device_uid, meta, row[:value], ts) do
          nil -> {a_acc, st_acc, gm_acc, d_acc}
          res -> {a_acc, st_acc, gm_acc, [res | d_acc]}
        end

      oid in ["gnmi.platform.memory.used", "gnmi.platform.memory.available"] ->
        {a_acc, st_acc, accumulate_gnmi_memory(gm_acc, device_uid, oid, meta, row[:value], ts),
         d_acc}

      idx = Common.oid_suffix(oid, @oid_hr_cpu) ->
        case Common.parse_float(meta["raw_value"]) || Common.parse_float(row[:value]) do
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
        raw_val = Common.raw_string(meta, row[:value])
        {a_acc, update_indexed(st_acc, device_uid, idx, field, raw_val, ts), gm_acc, d_acc}

      true ->
        case match_arista_oid(oid) do
          {field, idx} ->
            raw_val = Common.raw_string(meta, row[:value])
            {update_indexed(a_acc, device_uid, idx, field, raw_val, ts), st_acc, gm_acc, d_acc}

          nil ->
            {a_acc, st_acc, gm_acc, d_acc}
        end
    end
  end

  defp build_envelope_resource(device_uid, meta, row_value, ts) do
    m = Common.envelope_meta(meta)
    rkey = Common.blank_to_nil(m["resource_key"]) || Common.blank_to_nil(meta["oid_index"])

    if is_binary(rkey) do
      used = Common.parse_float(m["used"])
      limit_value = Common.parse_float(m["limit_value"])
      known_util? = meta["non_numeric"] != "true" and m["utilization_known"] != "false"

      utilization_pct =
        if known_util? and is_number(used) and is_number(limit_value) and limit_value > 0 do
          Common.parse_float(meta["raw_value"]) || Common.parse_float(row_value)
        end

      %{
        device_uid: device_uid,
        resource_key: rkey,
        name: Common.blank_to_nil(m["name"]) || rkey,
        category: Common.blank_to_nil(m["category"]) || "tcam",
        used: used,
        limit_value: limit_value,
        utilization_pct: utilization_pct,
        unit: Common.blank_to_nil(m["unit"]),
        source: Common.blank_to_nil(m["source"]) || "snmp",
        last_observed_at: ts
      }
    end
  end

  defp build_gnmi_cpu_resource(device_uid, meta, row_value, ts) do
    comp = Common.blank_to_nil(meta["component"]) || Common.blank_to_nil(meta["oid_index"])
    val = Common.parse_float(meta["raw_value"]) || Common.parse_float(row_value)

    if is_binary(comp) and is_number(val) do
      %{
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
    end
  end

  defp accumulate_gnmi_memory(gm_acc, device_uid, oid, meta, row_value, ts) do
    comp = Common.blank_to_nil(meta["component"]) || Common.blank_to_nil(meta["oid_index"])
    val = Common.parse_float(meta["raw_value"]) || Common.parse_float(row_value)

    if is_binary(comp) and is_number(val) do
      field = if oid == "gnmi.platform.memory.used", do: :used, else: :available
      base = %{device_uid: device_uid, comp: comp, last_observed_at: ts}

      Map.update(gm_acc, {device_uid, comp}, Map.put(base, field, val), fn cur ->
        cur
        |> Map.put(field, val)
        |> Map.put(:last_observed_at, Common.later_dt(cur.last_observed_at, ts))
      end)
    else
      gm_acc
    end
  end

  defp update_indexed(acc, device_uid, idx, field, raw_val, ts) do
    base = %{device_uid: device_uid, idx: idx, last_observed_at: ts}

    Map.update(acc, {device_uid, idx}, Map.put(base, field, raw_val), fn cur ->
      cur
      |> Map.put(field, raw_val)
      |> Map.put(:last_observed_at, Common.later_dt(cur.last_observed_at, ts))
    end)
  end

  defp finalize_arista_resources(arista_acc) do
    arista_acc
    |> Map.values()
    |> Enum.map(fn r ->
      name =
        [r[:resource], r[:feature], r[:fwd_elem]]
        |> Enum.map(&Common.blank_to_nil/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" / ")
        |> case do
          "" -> "arista_hw_#{r.idx}"
          joined -> joined
        end

      used = Common.parse_float(r[:in_use])
      free = Common.parse_float(r[:free])
      max_entries = Common.parse_float(r[:max_entries])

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
  end

  defp finalize_storage_memory_resources(storage_acc) do
    storage_acc
    |> Map.values()
    |> Enum.flat_map(fn st ->
      descr = Common.blank_to_nil(st[:descr]) || ""

      if memory_storage_descr?(String.downcase(descr)) do
        units = Common.parse_float(st[:units]) || 1.0
        size = Common.parse_float(st[:size])
        used = Common.parse_float(st[:used])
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
  end

  defp finalize_gnmi_memory_resources(gnmi_mem_acc) do
    gnmi_mem_acc
    |> Map.values()
    |> Enum.map(fn m ->
      used = m[:used]
      avail = m[:available]
      limit_val = if is_number(used) and is_number(avail) and used + avail > 0, do: used + avail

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
  end

  defp memory_storage_descr?(lower) do
    String.contains?(lower, "memory") or String.contains?(lower, "ram") or
      String.contains?(lower, "swap") or String.contains?(lower, "buffer") or
      String.contains?(lower, "cache")
  end
end
