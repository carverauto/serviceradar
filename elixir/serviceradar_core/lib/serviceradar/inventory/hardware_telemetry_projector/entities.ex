defmodule ServiceRadar.Inventory.HardwareTelemetryProjector.Entities do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.HardwareEntity
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Common
  alias ServiceRadar.Inventory.OpticalHealth
  alias ServiceRadar.Repo
  alias ServiceRadar.Telemetry.OpticalMetrics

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

  def extract_uptimes(rows) do
    rows
    |> Enum.reduce(%{}, fn row, acc ->
      meta = row[:metadata] || %{}
      oid = meta |> Map.get("oid") |> Common.normalize_oid()

      if oid == @sys_uptime_oid do
        observed_at = row[:timestamp] || DateTime.utc_now()
        data_type = meta |> Map.get("data_type") |> to_string() |> String.downcase()
        raw_val = Common.parse_float(meta["raw_value"]) || Common.parse_float(row[:value])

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

  def persist_uptimes([]), do: :ok

  def persist_uptimes(uptimes) do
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

  def extract_entities(rows) do
    {snmp_acc, gnmi_acc, env_list} =
      Enum.reduce(rows, {%{}, %{}, []}, fn row, {s_acc, g_acc, e_acc} ->
        meta = row[:metadata] || %{}
        oid = meta |> Map.get("oid") |> Common.normalize_oid()
        device_uid = row[:device_id]
        ts = row[:timestamp] || DateTime.utc_now()

        cond do
          oid == OpticalMetrics.resource_subject_prefix() <> ":hardware.entity.present" ->
            m = Common.envelope_meta(meta)
            idx = m["entity_index"] || meta["oid_index"]

            if is_binary(idx) and idx != "" do
              ent = %{
                device_uid: device_uid,
                entity_index: idx,
                parent_index: Common.blank_to_nil(m["parent_index"]),
                name: Common.blank_to_nil(m["name"]) || "entity-#{idx}",
                description: Common.blank_to_nil(m["description"]),
                entity_class: Common.blank_to_nil(m["entity_class"]) || "other",
                vendor: Common.blank_to_nil(m["vendor"]),
                model_name: Common.blank_to_nil(m["model_name"]),
                serial_number: Common.blank_to_nil(m["serial_number"]),
                hardware_rev: Common.blank_to_nil(m["hardware_rev"]),
                firmware_rev: Common.blank_to_nil(m["firmware_rev"]),
                software_rev: Common.blank_to_nil(m["software_rev"]),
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
               Common.raw_string(meta, row[:value]),
               meta,
               ts
             ), e_acc}

          true ->
            case match_entity_oid(oid) do
              {field, idx} ->
                val = Common.raw_string(meta, row[:value])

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
                      |> Map.put(
                        :last_observed_at,
                        Common.later_dt(existing.last_observed_at, ts)
                      )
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
          Common.blank_to_nil(ent[:name]) || Common.blank_to_nil(ent[:description]) ||
            "entity-#{ent.entity_index}"

        Map.put(ent, :name, name)
      end)

    gnmi_entities = Map.values(gnmi_acc)

    Enum.uniq_by(
      snmp_entities ++ gnmi_entities ++ Enum.reverse(env_list),
      &{&1.device_uid, &1.entity_index}
    )
  end

  def match_entity_oid(oid) do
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
        case Common.oid_suffix(oid, prefix) do
          nil -> nil
          idx -> {field, idx}
        end
      end
    )
  end

  def persist_entities(entities, actor) do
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

  defp apply_gnmi_component(acc, device_uid, oid, raw_val, meta, ts) do
    component = Common.blank_to_nil(meta["component"]) || Common.blank_to_nil(meta["oid_index"])
    val = Common.blank_to_nil(raw_val)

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
        |> Map.put(:last_observed_at, Common.later_dt(existing.last_observed_at, ts))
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

  defp apply_entity_field(ent, :entity_class, val) do
    Map.put(ent, :entity_class, Common.entity_class_from_code(Common.parse_int(val)))
  end

  defp apply_entity_field(ent, :is_fru, val) do
    Map.put(ent, :is_fru, Common.parse_int(val) == 1)
  end

  defp apply_entity_field(ent, field, val) do
    Map.put(ent, field, Common.blank_to_nil(val))
  end
end
