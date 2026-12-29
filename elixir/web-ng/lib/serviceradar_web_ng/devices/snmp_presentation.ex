defmodule ServiceRadarWebNG.Devices.SNMPPresentation do
  @moduledoc """
  Qualify SNMP values by object and complete row index. Units and states come
  from the corresponding MIB, never from a configurable metric name.
  """
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates

  @syno "1.3.6.1.4.1.6574"
  @disk @syno <> ".2.1.1"
  @raid @syno <> ".3.1.1"
  @storage "1.3.6.1.2.1.25.2.3.1"

  @labels %{
    @disk => "12",
    @raid => "2",
    @storage => "3",
    (@syno <> ".5.1.1") => "3",
    (@syno <> ".6.1.1") => "2",
    (@syno <> ".101.1.1") => "2",
    (@syno <> ".102.1.1") => "2",
    (@syno <> ".103.1.1") => "2",
    (@syno <> ".104.1.1") => "3",
    (@syno <> ".105.1.1") => "2",
    (@syno <> ".107.1.1") => "2",
    (@syno <> ".111.1.1") => "2",
    (@syno <> ".111.2.1") => "2",
    (@syno <> ".111.3.1") => "2"
  }

  @normal %{"1" => "Normal", "2" => "Failed"}
  @ebox_power %{"1" => "Normal", "2" => "Poor", "3" => "Disconnected"}
  @states %{
    (@syno <> ".1.1.0") => @normal,
    (@syno <> ".1.3.0") => @normal,
    (@syno <> ".1.4.1.0") => @normal,
    (@syno <> ".1.4.2.0") => @normal,
    (@syno <> ".1.5.4.0") => %{
      "1" => "Available",
      "2" => "Unavailable",
      "3" => "Connecting",
      "4" => "Disconnected",
      "5" => "Others"
    },
    (@syno <> ".1.8.0") => @normal,
    (@disk <> ".5") => %{
      "1" => "Normal",
      "2" => "Initialized",
      "3" => "Not initialized",
      "4" => "System partition failed",
      "5" => "Crashed",
      "6" => "Disconnected"
    },
    (@disk <> ".13") => %{"1" => "Normal", "2" => "Warning", "3" => "Critical", "4" => "Failing"},
    (@raid <> ".3") => %{
      "1" => "Normal",
      "2" => "Repairing",
      "3" => "Migrating",
      "4" => "Expanding",
      "5" => "Deleting",
      "6" => "Creating",
      "7" => "Syncing",
      "8" => "Checking parity",
      "9" => "Assembling",
      "10" => "Canceling",
      "11" => "Degraded",
      "12" => "Crashed",
      "13" => "Data scrubbing",
      "14" => "Creating volume",
      "15" => "Removing volume",
      "16" => "Mounting SSD cache",
      "17" => "Unmounting SSD cache",
      "18" => "Resuming SHR expansion",
      "19" => "Converting SHR to pool",
      "20" => "Migrating SHR-1 to SHR-2",
      "21" => "Unknown"
    },
    (@raid <> ".7") => %{
      "0" => "Unknown",
      "1" => "Healthy",
      "2" => "Crashed",
      "3" => "Read only",
      "4" => "Degraded",
      "5" => "Abnormal",
      "6" => "Locked",
      "7" => "Repairing",
      "8" => "Processing",
      "9" => "Updating firmware"
    },
    (@syno <> ".105.1.1.3") => @ebox_power,
    (@syno <> ".105.1.1.4") => @ebox_power,
    (@syno <> ".106.3.0") => %{"1" => "Enabled", "2" => "Disabled"},
    (@syno <> ".106.5.0") => %{
      "0" => "Normal",
      "1" => "Warning",
      "2" => "Critical",
      "3" => "Upgrading",
      "4" => "Processing"
    },
    (@syno <> ".106.6.0") => %{
      "0" => "Normal",
      "1" => "Abnormal",
      "2" => "Disconnected",
      "3" => "Empty"
    },
    (@syno <> ".109.1.1.2") => %{"1" => "Unknown", "2" => "Up", "3" => "Down"}
  }

  @units %{
    (@syno <> ".1.2.0") => "°C",
    (@syno <> ".1.7.1.0") => "%",
    (@syno <> ".1.7.2.0") => "%",
    (@disk <> ".6") => "°C",
    (@raid <> ".4") => "bytes",
    (@raid <> ".5") => "bytes",
    (@syno <> ".4.2.11.0") => "°C",
    (@syno <> ".4.2.12.1.0") => "%",
    (@syno <> ".4.2.21.1.0") => "W",
    (@syno <> ".4.3.6.1.0") => "s",
    (@syno <> ".4.5.1.1.0") => "V",
    (@syno <> ".101.1.1.8") => "%",
    (@syno <> ".101.1.1.9") => "%",
    (@syno <> ".101.1.1.10") => "%",
    (@syno <> ".101.1.1.11") => "%",
    (@syno <> ".101.1.1.12") => "bytes",
    (@syno <> ".101.1.1.13") => "bytes",
    (@syno <> ".101.1.1.19") => "µs",
    (@syno <> ".101.1.1.20") => "µs",
    (@syno <> ".102.1.1.8") => "%",
    (@syno <> ".102.1.1.9") => "%",
    (@syno <> ".102.1.1.10") => "%",
    (@syno <> ".102.1.1.11") => "%",
    (@syno <> ".102.1.1.12") => "bytes",
    (@syno <> ".102.1.1.13") => "bytes",
    (@syno <> ".102.1.1.15") => "µs",
    (@syno <> ".102.1.1.16") => "µs",
    (@syno <> ".103.1.1.10") => "%",
    (@syno <> ".103.1.1.11") => "%",
    (@syno <> ".104.1.1.8") => "IOPS",
    (@syno <> ".104.1.1.9") => "IOPS",
    (@syno <> ".104.1.1.19") => "MB",
    (@syno <> ".106.7.0") => "kB/s",
    (@syno <> ".106.8.0") => "µs",
    (@syno <> ".109.1.1.3") => "Mbit/s",
    (@syno <> ".111.1.1.3") => "%",
    (@syno <> ".111.1.1.4") => "%",
    (@syno <> ".111.2.1.3") => "commands/s",
    (@syno <> ".111.2.1.4") => "µs",
    (@syno <> ".111.3.1.3") => "packets/s",
    (@syno <> ".111.3.1.4") => "µs",
    (@storage <> ".4") => "bytes",
    (@storage <> ".5") => "allocation units",
    (@storage <> ".6") => "allocation units"
  }

  def readings(facts, profiles, companions, now) do
    by_id = Map.new(profiles, &{&1.id, &1})
    by_index = Map.new(companions, &{identity(&1), &1})
    groups = for group <- BuiltinTemplates.seeded(), oid <- group.oids, into: %{}, do: {normalize(oid.oid), group.name}

    Enum.map(facts, fn fact ->
      key = base_oid(fact)
      profile = by_id[fact.snmp_profile_id]
      interval = profile && profile.poll_interval
      numeric? = fact.data_type != "string"
      age = DateTime.diff(now, fact.collected_at, :second)

      %{
        oid: fact.oid,
        base_oid: key,
        oid_index: fact.oid_index,
        name: fact.oid_name,
        data_type: fact.data_type,
        value: fact.value,
        unit: if(numeric?, do: unit(key)),
        state: if(numeric?, do: get_in(@states, [key, fact.value])),
        capacity_bytes: capacity_bytes(fact, by_index, profile, now),
        group: Map.get(groups, key, "Other"),
        table_oid: table_oid(fact),
        label: label(fact, by_index, profile, now),
        snmp_profile_id: fact.snmp_profile_id,
        profile_name: profile && profile.name,
        poll_interval_seconds: interval,
        observed_at: fact.collected_at,
        age_seconds: if(age >= 0, do: age),
        freshness: freshness(fact, profile, now)
      }
    end)
  end

  def companion_oids(fact) do
    [label_oid(fact), allocation_oid(fact)]
    |> Enum.reject(&is_nil/1)
    |> Enum.flat_map(&[&1, "." <> &1])
  end

  defp unit("1.3.6.1.4.1.2021.4." <> suffix) when suffix in ~w(3.0 4.0 5.0 6.0 14.0 15.0), do: "KiB"
  defp unit(oid), do: @units[oid]

  defp identity(row), do: {row.device_uid, row.snmp_profile_id, normalize(row.oid), row.oid_index}
  defp normalize(oid), do: String.trim_leading(oid, ".")

  # The writer stores the full instance, even for a composite walk. Strip the
  # suffix once and only at an arc boundary. Never guess an index for a GET.
  defp base_oid(%{oid_index: "", oid: oid}), do: normalize(oid)

  defp base_oid(%{oid_index: index, oid: oid}) do
    suffix = "." <> index
    if String.ends_with?(oid, suffix), do: String.replace_suffix(normalize(oid), suffix, "")
  end

  defp table_oid(%{oid_index: ""}), do: nil

  defp table_oid(row) do
    if oid = base_oid(row), do: oid |> String.split(".") |> Enum.drop(-1) |> Enum.join(".")
  end

  defp label_oid(fact) do
    table = table_oid(fact)
    if column = @labels[table], do: Enum.join([table, column, fact.oid_index], ".")
  end

  defp allocation_oid(fact) do
    if fact.oid_index != "" and base_oid(fact) in [@storage <> ".5", @storage <> ".6"] do
      @storage <> ".4." <> fact.oid_index
    end
  end

  # hrStorageSize and hrStorageUsed are counts. A different row, profile
  # or collection window can have an entirely different block size.
  defp capacity_bytes(fact, rows, profile, now) do
    with oid when is_binary(oid) <- allocation_oid(fact),
         %{data_type: "gauge"} = block <- companion(fact, rows, oid, profile, now),
         %{data_type: "gauge"} <- fact,
         {bytes, ""} when bytes > 0 <- Integer.parse(block.value || ""),
         {count, ""} when count >= 0 <- Integer.parse(fact.value || "") do
      Integer.to_string(bytes * count)
    else
      _ -> nil
    end
  end

  defp label(fact, rows, profile, now) do
    case companion(fact, rows, label_oid(fact), profile, now) do
      %{data_type: "string", value: label} -> label
      _ -> nil
    end
  end

  defp companion(fact, rows, oid, profile, now) do
    key = {fact.device_uid, fact.snmp_profile_id, oid, fact.oid_index}

    with %{collected_at: time} = row <- rows[key],
         :recent <- freshness(row, profile, now),
         :recent <- freshness(fact, profile, now),
         true <- abs(DateTime.diff(fact.collected_at, time, :second)) < min(profile.poll_interval, 30) do
      row
    else
      _ -> nil
    end
  end

  defp freshness(_, %{enabled: false}, _), do: :disabled

  defp freshness(fact, %{poll_interval: seconds}, now) when is_integer(seconds) and seconds > 0 do
    case DateTime.diff(now, fact.collected_at, :second) do
      n when n < 0 -> :unknown
      n when n > seconds * 2 -> :stale
      _ -> :recent
    end
  end

  defp freshness(_, _, _), do: :unknown
end
