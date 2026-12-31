defmodule ServiceRadarWebNG.Devices.SNMPPresentationTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Devices.SNMPPresentation
  alias ServiceRadarWebNG.Devices.SNMPReadings

  @moduletag :db_free

  @time ~U[2026-01-01 12:00:00Z]
  @profile %{id: "example", name: "Storage", enabled: true, poll_interval: 60}
  @storage "1.3.6.1.2.1.25.2.3.1"
  @used %{
    device_uid: "sr:example",
    snmp_profile_id: @profile.id,
    oid_index: "4.7",
    oid_name: "usage",
    oid: @storage <> ".6.4.7",
    data_type: "gauge",
    value: "12345",
    scale: 1.0,
    delta: false,
    collected_at: @time
  }
  @allocation %{@used | oid: "." <> @storage <> ".4.4.7", value: "4096"}

  test "device and metrics grants are both required before any query" do
    for permissions <- [[], ["devices.view"], ["observability.metrics.view"]] do
      scope = %Scope{permissions: MapSet.new(permissions)}
      assert {:error, :forbidden} = SNMPReadings.fetch(scope, @used.device_uid, %{})
    end

    assert {:error, :forbidden} = SNMPReadings.authorize(nil)
    scope = %Scope{permissions: MapSet.new(["devices.view", "observability.metrics.view"])}
    assert :ok = SNMPReadings.authorize(scope)
  end

  test "capacity requires a matching allocation unit and keeps the raw counts and exact instance" do
    assert %{
             capacity_bytes: "50565120",
             base_oid: @storage <> ".6",
             oid: @storage <> ".6.4.7",
             value: "12345",
             unit: "allocation units",
             group: "Volume Capacity"
           } = reading(@used, [@allocation])

    assert %{capacity_bytes: "0"} = reading(%{@used | value: "0"}, [@allocation])

    for col <- [".5", ".6"] do
      fact = %{@used | oid: @storage <> col <> ".4.7", value: "1.048576e+06"}
      assert %{capacity_bytes: "4294967296", value: "1.048576e+06"} = reading(fact, [@allocation])

      assert %{capacity_bytes: "4294967296", value: "1.048576e+06"} =
               reading(fact, [%{@allocation | value: "4.096e+03"}])

      assert %{capacity_bytes: "61440", value: "150e-1"} =
               reading(%{fact | value: "150e-1"}, [%{@allocation | value: "4096.0"}])
    end

    assert %{capacity_bytes: "0", value: "0.0"} = reading(%{@used | value: "0.0"}, [@allocation])

    invalid_numbers = [
      "1.5",
      "1.048576e+05",
      "15e-1",
      "-1",
      "-0",
      "-4096",
      "-1e+06",
      "+4096",
      "NaN",
      "Inf",
      "+Inf",
      "-Inf",
      "Infinity",
      "",
      " 4096",
      "4096\n",
      "1.",
      ".5",
      "1e",
      "1e+",
      "1_000",
      "1e+31",
      "1e+308",
      "1e+99999999",
      "0e+999",
      "1e-31",
      String.duplicate("9", 31),
      String.duplicate("9", 100),
      nil
    ]

    for bad <- invalid_numbers do
      assert %{capacity_bytes: nil, value: ^bad} = reading(%{@used | value: bad}, [@allocation])
      assert %{capacity_bytes: nil} = reading(@used, [%{@allocation | value: bad}])
    end

    for mismatch <- [
          %{oid_index: "4.70"},
          %{device_uid: "sr:other"},
          %{snmp_profile_id: "other"},
          %{collected_at: DateTime.shift(@time, second: -32)},
          %{value: "0"},
          %{data_type: "string"}
        ] do
      assert %{capacity_bytes: nil} = reading(@used, [Map.merge(@allocation, mismatch)])
    end
  end

  test "unproven, scaled and delta observations withhold numeric metadata while preserving labels" do
    snapshot = Map.drop(@used, [:scale, :delta])
    disk_name = %{snapshot | oid: ".1.3.6.1.4.1.6574.2.1.1.12.2.1", oid_index: "2.1", data_type: "string", value: "Bay A"}
    vol_name = %{snapshot | oid: "." <> @storage <> ".3.4.7", oid_index: "4.7", data_type: "string", value: "/volume1"}

    unproven_variants = [
      %{},
      %{scale: nil, delta: false},
      %{scale: 1.0, delta: nil},
      %{scale: 0.1, delta: false},
      %{scale: 0, delta: false},
      %{scale: 10.0, delta: false},
      %{scale: 1.0, delta: true}
    ]

    for attrs <- unproven_variants do
      temp = Map.merge(%{snapshot | oid: "1.3.6.1.4.1.6574.1.2.0", oid_index: "", value: "4.1"}, attrs)
      assert %{value: "4.1", unit: nil, state: nil} = reading(temp, [])

      health = Map.merge(%{snapshot | oid: "1.3.6.1.4.1.6574.2.1.1.13.2.1", oid_index: "2.1", value: "3"}, attrs)
      assert %{value: "3", unit: nil, state: nil, label: "Bay A"} = reading(health, [disk_name])

      used = Map.merge(snapshot, attrs)
      alloc = Map.merge(%{snapshot | oid: "." <> @storage <> ".4.4.7", value: "4096"}, attrs)

      assert SNMPPresentation.companion_oids(used) == [@storage <> ".3.4.7", "." <> @storage <> ".3.4.7"]
      assert %{value: "12345", unit: nil, capacity_bytes: nil, label: "/volume1"} = reading(used, [vol_name, alloc])
      assert %{capacity_bytes: nil} = reading(used, [@allocation])
      assert %{unit: "allocation units", capacity_bytes: nil} = reading(@used, [alloc])
    end

    assert SNMPPresentation.companion_oids(@used) == [
             @storage <> ".3.4.7",
             "." <> @storage <> ".3.4.7",
             @storage <> ".4.4.7",
             "." <> @storage <> ".4.4.7"
           ]

    assert %{capacity_bytes: "50565120", unit: "allocation units"} =
             reading(%{@used | scale: 1}, [%{@allocation | scale: 1}])
  end

  test "unknown profiles and malformed index evidence cannot imply freshness or a table" do
    assert %{base_oid: nil, group: "Other", table_oid: nil, capacity_bytes: nil} =
             reading(%{@used | oid_index: "14.7"}, [@allocation])

    assert %{freshness: :unknown, capacity_bytes: nil} = reading(@used, [@allocation], [])

    assert %{freshness: :disabled, capacity_bytes: nil} =
             reading(@used, [@allocation], [%{@profile | enabled: false}])

    assert %{freshness: :stale, age_seconds: 121} =
             reading(%{@used | collected_at: DateTime.shift(@time, second: -121)}, [])
  end

  test "explicitly textual sensors preserve numeric-looking strings without a state or unit" do
    sensor = %{@used | data_type: "string", oid: "1.3.6.1.4.1.6574.1.1.0", oid_index: "", value: "2"}
    assert %{value: "2", state: nil} = reading(sensor, [])
    assert %{value: "2", state: "Failed"} = reading(%{sensor | data_type: "gauge"}, [])
    assert %{value: "2", unit: nil} = reading(%{sensor | oid: "1.3.6.1.4.1.6574.1.2.0"}, [])
  end

  test "raid summary decodes zero as unknown and preserves unrecognized codes" do
    summary = %{@used | oid: "1.3.6.1.4.1.6574.3.1.1.7.1", oid_index: "1", oid_name: "synoRaidSummary"}

    assert %{value: "0", state: "Unknown"} = reading(%{summary | value: "0"}, [])
    assert %{value: "10", state: nil} = reading(%{summary | value: "10"}, [])
    assert %{value: "11", state: nil} = reading(%{summary | value: "11"}, [])
  end

  # Synology MIB Guide, System, Disk, RAID, Ebox and SHA status tables.
  test "Synology states depend on the object and preserve even unrecognized codes" do
    cases = [
      {"1.5.4.0", "", 1, ~w(Available Unavailable Connecting Disconnected Others)},
      {"1.8.0", "", 1, ~w(Normal Failed)},
      {"2.1.1.5.7", "7", 6, ["Disconnected"]},
      {"3.1.1.3.7", "7", 13,
       [
         "Data scrubbing",
         "Creating volume",
         "Removing volume",
         "Mounting SSD cache",
         "Unmounting SSD cache",
         "Resuming SHR expansion",
         "Converting SHR to pool",
         "Migrating SHR-1 to SHR-2",
         "Unknown"
       ]},
      {"105.1.1.3.7", "7", 1, ~w(Normal Poor Disconnected)},
      {"105.1.1.4.7", "7", 1, ~w(Normal Poor Disconnected)},
      {"106.3.0", "", 1, ~w(Enabled Disabled)},
      {"106.5.0", "", 0, ~w(Normal Warning Critical Upgrading Processing)},
      {"106.6.0", "", 0, ~w(Normal Abnormal Disconnected Empty)},
      {"109.1.1.2.7", "7", 1, ~w(Unknown Up Down)}
    ]

    for {suffix, index, first, labels} <- cases,
        {state, code} <- Enum.with_index(labels ++ [nil], first) do
      value = Integer.to_string(code)
      fact = %{@used | oid: ".1.3.6.1.4.1.6574." <> suffix, oid_index: index, value: value}
      assert %{value: ^value, state: ^state, unit: nil} = reading(fact, [])
      assert %{value: ^value, state: nil, unit: nil} = reading(%{fact | data_type: "string"}, [])
    end
  end

  test "Synology storage and space I/O distinguish load, bytes and unrelated columns" do
    for table <- ["101", "102"], column <- 8..14 do
      oid = "1.3.6.1.4.1.6574.#{table}.1.1.#{column}.4.7"
      result = reading(%{@used | oid: oid}, [])
      assert result.value == "12345"

      case column do
        load when load in 8..11 -> assert result.unit == "%"
        bytes when bytes in 12..13 -> assert result.unit == "bytes"
        14 -> assert is_nil(result.unit)
      end
    end
  end

  test "Synology documented measurements retain their native scale and preserve undocumented ones" do
    cases = [
      {"4.2.11.0", "", "float", "°C"},
      {"4.2.12.1.0", "", "float", "%"},
      {"4.2.21.1.0", "", "float", "W"},
      {"4.3.6.1.0", "", "gauge", "s"},
      {"4.5.1.1.0", "", "float", "V"},
      {"4.3.1.1.0", "", "float", nil},
      {"101.1.1.17.3", "3", "counter", nil},
      {"101.1.1.18.3", "3", "counter", nil},
      {"101.1.1.19.3", "3", "gauge", "µs"},
      {"101.1.1.20.3", "3", "gauge", "µs"},
      {"102.1.1.15.3", "3", "gauge", "µs"},
      {"102.1.1.16.3", "3", "gauge", "µs"},
      {"103.1.1.10.3", "3", "gauge", "%"},
      {"103.1.1.11.3", "3", "gauge", "%"},
      {"104.1.1.8.3", "3", "gauge", "IOPS"},
      {"104.1.1.9.3", "3", "gauge", "IOPS"},
      {"104.1.1.10.3", "3", "gauge", nil},
      {"104.1.1.19.3", "3", "gauge", "MB"},
      {"106.7.0", "", "gauge", "kB/s"},
      {"106.8.0", "", "gauge", "µs"},
      {"107.1.1.3.3", "3", "gauge", nil},
      {"109.1.1.3.3", "3", "gauge", "Mbit/s"},
      {"111.1.1.3.3", "3", "gauge", "%"},
      {"111.1.1.4.3", "3", "gauge", "%"},
      {"111.2.1.3.3", "3", "gauge", "commands/s"},
      {"111.2.1.4.3", "3", "gauge", "µs"},
      {"111.3.1.3.3", "3", "gauge", "packets/s"},
      {"111.3.1.4.3", "3", "gauge", "µs"}
    ]

    for {suffix, index, type, unit} <- cases do
      fact = %{@used | oid: "1.3.6.1.4.1.6574." <> suffix, oid_index: index, data_type: type, value: "0"}
      assert %{unit: ^unit, value: "0", state: nil} = reading(fact, [])
      assert %{unit: nil, value: "0", state: nil} = reading(%{fact | data_type: "string"}, [])
    end
  end

  test "smb performance tables resolve companion labels only from their own table" do
    tables = [
      {"1.3.6.1.4.1.6574.111.1.1", "cpu0"},
      {"1.3.6.1.4.1.6574.111.2.1", "CREATE"},
      {"1.3.6.1.4.1.6574.111.3.1", "read"}
    ]

    for {table, name} <- tables do
      metric = %{@used | oid: table <> ".3.3", oid_index: "3", oid_name: "metric"}
      companion = %{@used | oid: "." <> table <> ".2.3", oid_index: "3", data_type: "string", value: name}

      assert SNMPPresentation.companion_oids(metric) == [table <> ".2.3", "." <> table <> ".2.3"]
      assert %{label: ^name, group: "SMB Performance", table_oid: ^table} = reading(metric, [companion])

      mismatched =
        for {other_table, other_name} <- tables,
            other_table != table,
            do: %{companion | oid: "." <> other_table <> ".2.3", value: other_name}

      assert %{label: nil} = reading(metric, mismatched)
    end
  end

  test "formats sysUpTime and hrSystemUptime using scale provenance and derives booted_at" do
    # scale: 0.01 means the stored value is already in seconds (matches BuiltinTemplates.Standard)
    for oid <- [".1.3.6.1.2.1.1.3.0", "1.3.6.1.2.1.1.3.0"] do
      fact = %{
        @used
        | oid: oid,
          oid_index: "",
          oid_name: "sysUpTime",
          data_type: "gauge",
          value: "1.234567e+06",
          scale: 0.01,
          delta: false
      }

      assert %{
               value: "1.234567e+06",
               formatted_value: "14d 6h 56m",
               uptime_seconds: 1_234_567,
               booted_at: expected_boot,
               unit: nil
             } = reading(fact, [])

      assert expected_boot == DateTime.shift(@time, second: -1_234_567)
    end

    # Hours-only, minutes/seconds, and seconds-only durations with scale: 0.01
    assert %{formatted_value: "10h 15m", uptime_seconds: 36_900} =
             reading(
               %{@used | oid: ".1.3.6.1.2.1.1.3.0", oid_index: "", value: "36900.4", scale: 0.01},
               []
             )

    assert %{formatted_value: "4m 5s", uptime_seconds: 245} =
             reading(
               %{@used | oid: ".1.3.6.1.2.1.1.3.0", oid_index: "", value: "245.1", scale: 0.01},
               []
             )

    assert %{formatted_value: "42s", uptime_seconds: 42} =
             reading(
               %{@used | oid: ".1.3.6.1.2.1.1.3.0", oid_index: "", value: 42, scale: 0.01},
               []
             )

    # scale: 1.0 means raw centisecond TimeTicks (1/100s)
    assert %{
             value: "10000",
             formatted_value: "1m 40s",
             uptime_seconds: 100,
             booted_at: ~U[2026-01-01 11:58:20Z]
           } =
             reading(
               %{@used | oid: ".1.3.6.1.2.1.1.3.0", oid_index: "", value: "10000", scale: 1.0},
               []
             )

    # hrSystemUptime with and without leading dot
    for oid <- [".1.3.6.1.2.1.25.1.1.0", "1.3.6.1.2.1.25.1.1.0"] do
      fact = %{
        @used
        | oid: oid,
          oid_index: "",
          oid_name: "hrSystemUptime",
          data_type: "gauge",
          value: "9000",
          scale: 0.01,
          delta: false
      }

      assert %{formatted_value: "2h 30m", uptime_seconds: 9_000, booted_at: ~U[2026-01-01 09:30:00Z]} =
               reading(fact, [])
    end

    # Template provenance fills missing scale/delta when unambiguous (string-keyed DB template)
    template_id = "tpl-uptime-1"
    profile_with_tpl = Map.put(@profile, :oid_template_ids, [template_id])

    template = %{
      id: template_id,
      oids: [
        %{
          "oid" => ".1.3.6.1.2.1.1.3.0",
          "name" => "sysUpTime",
          "scale" => 0.01,
          "delta" => false
        }
      ]
    }

    snapshot =
      @used
      |> Map.drop([:scale, :delta])
      |> Map.merge(%{oid: ".1.3.6.1.2.1.1.3.0", oid_index: "", value: "7200.25"})

    assert [%{formatted_value: "2h 0m", uptime_seconds: 7_200, booted_at: ~U[2026-01-01 10:00:00Z]}] =
             SNMPPresentation.readings([snapshot], [profile_with_tpl], [], @time, [template])

    # Missing or ambiguous template provenance withholds formatting and booted_at
    assert [%{formatted_value: nil, uptime_seconds: nil, booted_at: nil}] =
             SNMPPresentation.readings([snapshot], [@profile], [], @time, [])

    conflicting_tpl = %{
      id: "tpl-uptime-2",
      oids: [
        %{
          "oid" => ".1.3.6.1.2.1.1.3.0",
          "name" => "sysUpTime",
          "scale" => 1.0,
          "delta" => false
        }
      ]
    }

    ambiguous_profile = Map.put(@profile, :oid_template_ids, [template_id, "tpl-uptime-2"])

    assert [%{formatted_value: nil, uptime_seconds: nil, booted_at: nil}] =
             SNMPPresentation.readings([snapshot], [ambiguous_profile], [], @time, [template, conflicting_tpl])

    # Unknown OIDs, delta observations, negative/invalid values, and textual sysUpTime stay untouched
    unknown = %{@used | oid: "1.3.6.1.4.1.32473.99.0", oid_index: "", value: "1.234567e+06", scale: 0.01}

    assert %{value: "1.234567e+06", formatted_value: nil, booted_at: nil, uptime_seconds: nil, unit: nil} =
             reading(unknown, [])

    assert %{formatted_value: nil, booted_at: nil} =
             reading(%{@used | oid: ".1.3.6.1.2.1.1.3.0", oid_index: "", value: "9000", scale: 0.01, delta: true}, [])

    for bad <- ["-100", "not-a-number", "", nil] do
      fact = %{@used | oid: ".1.3.6.1.2.1.1.3.0", oid_index: "", value: bad, scale: 0.01}
      assert %{value: ^bad, formatted_value: nil, booted_at: nil, uptime_seconds: nil} = reading(fact, [])
    end

    textual = %{@used | oid: ".1.3.6.1.2.1.1.3.0", oid_index: "", data_type: "string", value: "9000", scale: 0.01}
    assert %{value: "9000", formatted_value: nil, booted_at: nil, uptime_seconds: nil} = reading(textual, [])
  end

  defp reading(fact, companions, profiles \\ [@profile]) do
    [result] = SNMPPresentation.readings([fact], profiles, companions, @time)
    result
  end
end
