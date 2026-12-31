defmodule ServiceRadarWebNG.Devices.SNMPPresentation do
  @moduledoc """
  Qualify SNMP values by object and complete row index. Units, states and
  derived capacity come from the corresponding MIB only when observation-time
  provenance establishes native scale without transformation.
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

  @numeric_types ~w(gauge counter float bytes integer)
  @uptime_oids MapSet.new([
                 "1.3.6.1.2.1.1.3.0",
                 "1.3.6.1.2.1.25.1.1.0"
               ])
  # Cap derived uptime at 100 years to guard against overflow in DateTime.shift/2.
  @max_uptime_seconds 3_155_760_000
  @decimal_pattern ~r/\A(?<int>[0-9]+)(?:\.(?<frac>[0-9]+))?(?:[eE](?<exp>[+-]?[0-9]{1,3}))?\z/
  @exponent_range -30..30
  @max_integer_digits 30

  def readings(facts, profiles, companions, now, templates \\ []) do
    by_id = Map.new(profiles, &{&1.id, &1})
    templates_by_id = Map.new(templates, &{&1.id, &1})
    by_index = Map.new(companions, &{identity(&1), &1})
    groups = for group <- BuiltinTemplates.seeded(), oid <- group.oids, into: %{}, do: {normalize(oid.oid), group.name}

    Enum.map(facts, fn raw_fact ->
      key = base_oid(raw_fact)
      profile = by_id[raw_fact.snmp_profile_id]
      fact = enrich_from_templates(raw_fact, key, profile, templates_by_id)
      interval = profile && profile.poll_interval
      native? = native_observation?(fact)
      age = DateTime.diff(now, fact.collected_at, :second)
      uptime = format_uptime_reading(fact, key)

      %{
        oid: fact.oid,
        base_oid: key,
        oid_index: fact.oid_index,
        name: fact.oid_name,
        data_type: fact.data_type,
        value: fact.value,
        formatted_value: uptime && uptime.formatted_value,
        uptime_seconds: uptime && uptime.uptime_seconds,
        booted_at: uptime && uptime.booted_at,
        unit: if(uptime, do: nil, else: if(native?, do: unit(key))),
        state: if(native?, do: get_in(@states, [key, fact.value])),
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
    if native_observation?(fact) and fact.data_type == "gauge" and fact.oid_index != "" and
         base_oid(fact) in [@storage <> ".5", @storage <> ".6"] do
      @storage <> ".4." <> fact.oid_index
    end
  end

  # hrStorageSize and hrStorageUsed are counts. A different row, profile
  # or collection window can have an entirely different block size.
  defp capacity_bytes(fact, rows, profile, now) do
    with oid when is_binary(oid) <- allocation_oid(fact),
         %{data_type: "gauge"} = block <- companion(fact, rows, oid, profile, now),
         true <- native_observation?(block),
         {:ok, bytes} when bytes > 0 <- parse_non_neg_integer(block.value),
         {:ok, count} <- parse_non_neg_integer(fact.value) do
      Integer.to_string(bytes * count)
    else
      _ -> nil
    end
  end

  defp native_observation?(fact) do
    fact.data_type in @numeric_types and
      native_scale?(Map.get(fact, :scale)) and
      Map.get(fact, :delta) === false
  end

  defp native_scale?(scale) when is_number(scale), do: scale == 1
  defp native_scale?(_), do: false

  defp parse_non_neg_integer(value) when is_binary(value) and byte_size(value) in 1..64 do
    with %{"int" => int, "frac" => frac, "exp" => exp} <- Regex.named_captures(@decimal_pattern, value),
         exponent = parse_exponent(exp),
         true <- exponent in @exponent_range do
      digits = String.trim_leading(int <> frac, "0")
      exact_integer(digits, byte_size(frac), exponent)
    else
      _ -> :error
    end
  end

  defp parse_non_neg_integer(_), do: :error

  defp parse_exponent(""), do: 0
  defp parse_exponent(exp), do: String.to_integer(exp)

  defp exact_integer("", _frac_len, _exponent), do: {:ok, 0}

  defp exact_integer(digits, frac_len, exponent) do
    sig = String.trim_trailing(digits, "0")
    shift = exponent - frac_len + (byte_size(digits) - byte_size(sig))

    if shift >= 0 and byte_size(sig) + shift <= @max_integer_digits do
      {:ok, String.to_integer(sig) * Integer.pow(10, shift)}
    else
      :error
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

  defp enrich_from_templates(fact, key, profile, templates_by_id) when is_binary(key) and is_map(profile) do
    if is_nil(Map.get(fact, :scale)) or is_nil(Map.get(fact, :delta)) do
      template_ids = Map.get(profile, :oid_template_ids) || []

      matches =
        template_ids
        |> Enum.flat_map(fn id ->
          case Map.get(templates_by_id, id) do
            %{oids: oids} when is_list(oids) -> oids
            _ -> []
          end
        end)
        |> Enum.filter(fn entry ->
          oid = entry_value(entry, :oid, "oid")
          is_binary(oid) and normalize(oid) == key
        end)
        |> Enum.map(fn entry ->
          {entry_value(entry, :scale, "scale"), entry_value(entry, :delta, "delta")}
        end)
        |> Enum.filter(fn {scale, delta} ->
          is_number(scale) and scale > 0 and is_boolean(delta)
        end)
        |> Enum.uniq()

      case matches do
        [{scale, delta}] ->
          fact
          |> put_if_nil(:scale, scale)
          |> put_if_nil(:delta, delta)

        _ ->
          fact
      end
    else
      fact
    end
  end

  defp enrich_from_templates(fact, _key, _profile, _templates_by_id), do: fact

  defp entry_value(entry, atom_key, string_key) when is_map(entry) do
    case Map.fetch(entry, atom_key) do
      {:ok, value} -> value
      :error -> Map.get(entry, string_key)
    end
  end

  defp entry_value(_entry, _atom_key, _string_key), do: nil

  defp put_if_nil(map, key, value) do
    if is_nil(Map.get(map, key)), do: Map.put(map, key, value), else: map
  end

  defp format_uptime_reading(fact, key) do
    scale = Map.get(fact, :scale)

    with true <- MapSet.member?(@uptime_oids, key),
         true <- fact.data_type in @numeric_types,
         true <- Map.get(fact, :delta) === false,
         true <- is_number(scale) and scale > 0,
         {:ok, numeric_value} <- parse_non_neg_number(fact.value),
         seconds_float = numeric_value * (0.01 / scale),
         true <- seconds_float >= 0.0 and seconds_float <= @max_uptime_seconds do
      uptime_seconds = round(seconds_float)

      %{
        uptime_seconds: uptime_seconds,
        formatted_value: format_uptime(uptime_seconds),
        booted_at: derive_booted_at(Map.get(fact, :collected_at), uptime_seconds)
      }
    else
      _ -> nil
    end
  end

  defp parse_non_neg_number(value) when is_integer(value) and value >= 0, do: {:ok, value * 1.0}
  defp parse_non_neg_number(value) when is_float(value) and value >= 0.0, do: {:ok, value}

  defp parse_non_neg_number(value) when is_binary(value) do
    trimmed = String.trim(value)

    case Integer.parse(trimmed) do
      {int, ""} when int >= 0 ->
        {:ok, int * 1.0}

      _ ->
        case Float.parse(trimmed) do
          {float, ""} when float >= 0.0 -> {:ok, float}
          _ -> :error
        end
    end
  end

  defp parse_non_neg_number(_), do: :error

  defp format_uptime(seconds) when is_integer(seconds) and seconds >= 0 do
    days = div(seconds, 86_400)
    hours = div(rem(seconds, 86_400), 3_600)
    minutes = div(rem(seconds, 3_600), 60)
    secs = rem(seconds, 60)

    cond do
      days > 0 -> "#{days}d #{hours}h #{minutes}m"
      hours > 0 -> "#{hours}h #{minutes}m"
      minutes > 0 -> "#{minutes}m #{secs}s"
      true -> "#{secs}s"
    end
  end

  defp derive_booted_at(%DateTime{} = observed_at, uptime_seconds) do
    DateTime.shift(observed_at, second: -uptime_seconds)
  end

  defp derive_booted_at(observed_at, uptime_seconds) when is_binary(observed_at) do
    case DateTime.from_iso8601(observed_at) do
      {:ok, dt, _offset} -> DateTime.shift(dt, second: -uptime_seconds)
      _ -> nil
    end
  end

  defp derive_booted_at(_observed_at, _uptime_seconds), do: nil
end
