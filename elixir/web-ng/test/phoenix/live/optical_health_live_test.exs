defmodule ServiceRadarWebNGWeb.OpticalHealthLiveTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Devices.OpticalAndHardware
  alias ServiceRadarWebNG.Devices.OpticalAndHardware.Support
  alias ServiceRadarWebNGWeb.DeviceLive.HardwareHealthComponents
  alias ServiceRadarWebNGWeb.OpticalHealthLive.Components, as: OpticalComponents

  @moduletag :db_free

  defmodule FakeSRQL do
    @moduledoc false
    def query(query, opts) do
      pid = Process.get(:fake_srql_pid)
      if pid, do: send(pid, {:srql_query, query, opts})
      handler = Process.get(:fake_srql_handler)
      handler.(query, opts)
    end
  end

  defp authorized_scope do
    %{permissions: MapSet.new(["devices.view"])}
  end

  describe "OpticalAndHardware pure filtering, canonical params, and CVE deduplication" do
    test "separates health states from independent directional <3 dB flags and rejects non-canonical params" do
      rows = [
        %{
          device_uid: "sr:edge-par1",
          if_name: "Ethernet9",
          vendor: "Synthetic",
          part_number: "SFP-10G-27",
          serial_number: "SYN-001",
          form_factor: "SFP+",
          health: "alert",
          rx_power_dbm: -40.0,
          rx_margin_db: -19.0,
          rx_low_margin: true,
          rx_high_margin: false,
          tx_low_margin: false,
          tx_high_margin: false,
          margin_flags: ["RX low"]
        },
        %{
          device_uid: "sr:leaf-lon1-01",
          if_name: "Ethernet50/1",
          vendor: "Synthetic",
          part_number: "QSFP-100G-SWDM4",
          serial_number: "SYN-002",
          form_factor: "QSFP28",
          health: "ok",
          rx_power_dbm: -16.0,
          rx_margin_db: 2.0,
          rx_low_margin: true,
          rx_high_margin: false,
          tx_low_margin: false,
          tx_high_margin: false,
          margin_flags: ["RX low"]
        },
        %{
          device_uid: "sr:leaf-lon1-02",
          if_name: "Ethernet1/1",
          vendor: "Synthetic",
          part_number: "QSFP-100G-LR4",
          serial_number: "SYN-003",
          form_factor: "QSFP28",
          health: "alert",
          rx_power_dbm: -8.0,
          rx_margin_db: 8.0,
          rx_low_margin: false,
          rx_high_margin: false,
          tx_low_margin: true,
          tx_high_margin: false,
          margin_flags: ["TX low"]
        }
      ]

      summary = OpticalAndHardware.summarize_transceivers(rows)
      assert summary.total == 3
      assert summary.alert == 2
      assert summary.ok == 1
      assert summary.rx_low_margin == 2
      assert summary.tx_low_margin == 1

      rx_low = OpticalAndHardware.filter_transceivers(rows, %{"margin_flag" => "rx_low"})
      assert Enum.map(rx_low, & &1.if_name) == ["Ethernet9", "Ethernet50/1"]

      # Free-form margin label must NOT match (only canonical directional flags accepted)
      assert OpticalAndHardware.filter_transceivers(rows, %{"margin_flag" => "RX low"}) == []

      # Canonical device_uid and form_factor filter accurately; legacy aliases device/type are ignored
      assert Enum.map(
               OpticalAndHardware.filter_transceivers(rows, %{"device_uid" => "sr:edge-par1"}),
               & &1.if_name
             ) == ["Ethernet9"]

      assert length(OpticalAndHardware.filter_transceivers(rows, %{"device" => "sr:edge-par1"})) == 3
      assert length(OpticalAndHardware.filter_transceivers(rows, %{"type" => "SFP+"})) == 3
    end

    test "deduplicates CVEs by cve_id across multiple packages and tracks max EPSS" do
      assessments = [
        %{id: "1", cve_id: "CVE-2026-0001", severity: "high", kev: true, metadata: %{"epss_score" => 0.72}},
        %{id: "2", cve_id: "CVE-2026-0001", severity: "critical", kev: false, metadata: %{"epss_score" => 0.85}},
        %{id: "3", cve_id: "CVE-2026-0002", severity: "medium", kev: false, metadata: %{"epss_score" => 0.12}}
      ]

      summary = OpticalAndHardware.summarize_cve_assessments(assessments)
      assert summary.total == 2
      assert summary.critical == 1
      assert summary.high == 0
      assert summary.medium == 1
      assert summary.kev == 1
      assert summary.max_epss_score == 0.85
      assert summary.high_epss == 1
    end

    test "resolves device uptime with explicit uptime_seconds winning over metadata uptime fallback" do
      alias ServiceRadarWebNG.Devices.OpticalAndHardware.HardwareQueries

      discovery_time = ~U[2026-12-31 10:00:00Z]
      last_seen_time = ~U[2026-12-31 12:00:00Z]

      # Explicit uptime_seconds wins and uses last_seen_time for reboot derivation.
      assert HardwareQueries.resolve_device_uptime(%{
               uptime_seconds: 3600,
               last_reboot_at: nil,
               last_seen_time: last_seen_time,
               metadata: %{
                 "uptime" => "15701732",
                 "discovery_time" => DateTime.to_iso8601(discovery_time)
               }
             }) == {3600, ~U[2026-12-31 11:00:00Z]}

      # Fallback converts SNMP timeticks and prefers parseable metadata discovery_time.
      assert HardwareQueries.resolve_device_uptime(%{
               uptime_seconds: nil,
               last_reboot_at: nil,
               last_seen_time: last_seen_time,
               metadata: %{
                 "uptime" => "15701732",
                 "discovery_time" => DateTime.to_iso8601(discovery_time)
               }
             }) == {157_017, DateTime.shift(discovery_time, second: -157_017)}

      # Unparseable discovery_time falls back to last_seen_time.
      assert HardwareQueries.resolve_device_uptime(%{
               uptime_seconds: nil,
               last_reboot_at: nil,
               last_seen_time: last_seen_time,
               metadata: %{"uptime" => "9006100", "discovery_time" => "not-a-timestamp"}
             }) == {90_061, DateTime.shift(last_seen_time, second: -90_061)}

      # Invalid or negative metadata uptime returns {nil, nil}.
      assert HardwareQueries.resolve_device_uptime(%{
               uptime_seconds: nil,
               last_reboot_at: nil,
               last_seen_time: last_seen_time,
               metadata: %{"uptime" => "-100"}
             }) == {nil, nil}
    end
  end

  describe "Availability heatmap preceding transition, pagination, and error propagation" do
    test "carries state from preceding transition so 400-day continuous uptime yields 365 covered 100% days" do
      as_of = ~U[2026-12-31 23:59:59Z]
      prior_ts = ~U[2025-11-20 00:00:00Z]

      Process.put(:fake_srql_handler, fn query, _opts ->
        # Exercise the real SRQL range guard before supplying the synthetic row.
        with {:ok, _} <- ServiceRadarSRQL.Native.translate(query, 1_000, nil, nil, nil) do
          {:ok, %{"results" => [%{"changed_at" => DateTime.to_iso8601(prior_ts), "to_state" => "available"}]}}
        end
      end)

      assert {:ok, heatmap} =
               OpticalAndHardware.device_availability_heatmap(
                 authorized_scope(),
                 "sr:leaf-lon1-01",
                 days: 365,
                 as_of: as_of,
                 srql_module: FakeSRQL
               )

      assert heatmap.covered_days == 365
      assert heatmap.unknown_days == 0
      assert heatmap.aggregate_uptime_pct == 100.0
    end

    test "paginates across multiple cursor pages within the window" do
      as_of = ~U[2026-12-03 23:59:59Z]

      Process.put(:fake_srql_handler, fn _query, opts ->
        case Map.get(opts, :cursor) do
          "page-2" ->
            {:ok,
             %{
               "results" => [
                 %{"changed_at" => "2026-12-02T22:00:00Z", "to_state" => "unavailable"},
                 %{"changed_at" => "2026-11-01T00:00:00Z", "to_state" => "available"}
               ],
               "pagination" => %{"next_cursor" => "older-history"}
             }}

          nil ->
            {:ok,
             %{
               "results" => [%{"changed_at" => "2026-12-03T06:00:00Z", "to_state" => "available"}],
               "pagination" => %{"next_cursor" => "page-2"}
             }}
        end
      end)

      assert {:ok, heatmap} =
               OpticalAndHardware.device_availability_heatmap(
                 authorized_scope(),
                 "sr:leaf-lon1-01",
                 days: 3,
                 as_of: as_of,
                 srql_module: FakeSRQL
               )

      [day1, day2, day3] = heatmap.buckets
      assert day1.band == "100"
      assert day2.downtime_seconds == 2 * 3600
      assert day3.downtime_seconds == 6 * 3600
    end

    test "propagates SRQL reader errors instead of returning empty unknown history" do
      Process.put(:fake_srql_handler, fn _query, _opts -> {:error, :warehouse_unavailable} end)

      assert {:error, :warehouse_unavailable} =
               OpticalAndHardware.device_availability_heatmap(
                 authorized_scope(),
                 "sr:leaf-lon1-01",
                 days: 30,
                 srql_module: FakeSRQL
               )
    end

    test "returns bounded multi-month optical RX history from active telemetry reader" do
      Process.put(:fake_srql_handler, fn _query, _opts ->
        {:ok,
         %{
           "results" => [
             %{"timestamp" => "2026-11-01T00:00:00Z", "value" => -5.8, "series" => "Ethernet1/1"},
             %{"timestamp" => "2026-11-01T00:00:00Z", "value" => -19.0, "series" => "Ethernet1/2"},
             %{"timestamp" => "2026-12-01T00:00:00Z", "value" => -6.4, "series" => "Ethernet1/1"}
           ]
         }}
      end)

      assert {:ok, history} =
               OpticalAndHardware.transceiver_history(
                 authorized_scope(),
                 "sr:leaf-lon1-01",
                 "Ethernet1/1",
                 days: 90,
                 srql_module: FakeSRQL
               )

      assert history.points == [-5.8, -6.4]
      assert length(history.series) == 2
    end

    test "paginates multi-page optical history responses without truncating newest readings" do
      Process.put(:fake_srql_handler, fn query, opts ->
        with {:ok, _} <- ServiceRadarSRQL.Native.translate(query, 1_000, nil, nil, nil) do
          case Map.get(opts, :cursor) do
            nil ->
              {:ok,
               %{
                 "results" => [
                   %{"timestamp" => "2026-10-05T00:00:00Z", "value" => -5.1, "series" => "Ethernet1/1"},
                   %{"timestamp" => "2026-11-01T00:00:00Z", "value" => -5.9, "series" => "Ethernet1/1"}
                 ],
                 "pagination" => %{"next_cursor" => "page-2"}
               }}

            "page-2" ->
              {:ok,
               %{
                 "results" => [
                   %{"timestamp" => "2026-12-30T00:00:00Z", "value" => -7.4, "series" => "Ethernet1/1"}
                 ],
                 "pagination" => %{"next_cursor" => nil}
               }}
          end
        end
      end)

      assert {:ok, history} =
               OpticalAndHardware.transceiver_history(
                 authorized_scope(),
                 "sr:leaf-lon1-01",
                 "Ethernet1/1",
                 days: 90,
                 as_of: ~U[2026-12-31 00:00:00Z],
                 srql_module: FakeSRQL
               )

      assert history.points == [-5.1, -5.9, -7.4]
    end
  end

  describe "OpticalHealthLive.Components rendering" do
    test "renders -30..+10 dBm margin bar with accurate low and high breach labels and strict <3 dB color" do
      low_html =
        render_component(&OpticalComponents.power_margin_bar/1,
          value: -40.0,
          low_alarm: -21.0,
          low_warn: -18.0,
          margin_db: -19.0,
          low_margin: true,
          high_margin: false,
          label: "RX",
          health: "alert"
        )

      assert low_html =~ "-40.0 dBm"
      assert low_html =~ "-19.0 dB low"
      assert low_html =~ "+10 dBm"

      high_html =
        render_component(&OpticalComponents.power_margin_bar/1,
          value: 3.0,
          high_warn: -1.0,
          high_alarm: 2.0,
          margin_db: -1.0,
          low_margin: false,
          high_margin: true,
          label: "RX",
          health: "alert"
        )

      assert high_html =~ "3.0 dBm"
      assert high_html =~ "-1.0 dB high"

      exact_3_html =
        render_component(&OpticalComponents.power_margin_bar/1,
          value: -15.0,
          low_warn: -18.0,
          margin_db: 3.0,
          label: "RX",
          health: "ok"
        )

      assert exact_3_html =~ "text-emerald-400"
      refute exact_3_html =~ "text-amber-400"
    end

    test "renders inline DOM cell with mW, dBm, temp, voltage, bias, and per-lane readings" do
      html =
        render_component(&OpticalComponents.inline_dom_cell/1,
          transceiver: %{
            "form_factor" => "QSFP28",
            "part_number" => "QSFP-100G-SWDM4",
            "health" => "ok",
            "rx_power_dbm" => -6.0,
            "tx_power_dbm" => -2.0,
            "temp_c" => 25.1,
            "voltage_v" => 3.33,
            "bias_ma" => 31.4,
            "lane_readings" => %{
              "lanes" => [
                %{"lane" => 1, "rx_power_dbm" => -6.0, "tx_power_dbm" => -2.0, "health" => "ok"},
                %{"lane" => 2, "rx_power_dbm" => -6.4, "tx_power_dbm" => -2.2, "health" => "ok"}
              ]
            }
          }
        )

      assert html =~ "QSFP28"
      assert html =~ "QSFP-100G-SWDM4"
      assert html =~ "25.1C"
      assert html =~ "3.33V"
      assert html =~ "31.4mA"
      assert html =~ "L1 -6.0/-2.0"
      assert html =~ "L2 -6.4/-2.2"
    end
  end

  describe "HardwareHealthComponents rendering" do
    test "renders overview summary strip with EPSS, unavailable states, heatmap, stacked memory bar, and TCAM bars" do
      summary_html =
        render_component(&HardwareHealthComponents.overview_summary_strip/1,
          device_uid: "sr:leaf-lon1-01",
          uptime_seconds: 90_061,
          last_reboot_at: "2026-12-30T12:00:00Z",
          cve_summary: %{total: 3, critical: 1, high: 2, medium: 0, low: 0, kev: 1, max_epss_score: 0.85},
          open_alerts_count: 4
        )

      assert summary_html =~ "1d 1h 1m"
      assert summary_html =~ "Active CVEs, KEV &amp; EPSS"
      assert summary_html =~ "Active unique CVEs · click to filter assessments"
      assert summary_html =~ "KEV:1"
      assert summary_html =~ "EPSS 85.0%"
      assert summary_html =~ "4"
      assert summary_html =~ ~s[title="Active Critical CVEs (unique CVEs; Explorer lists affected packages)"]
      assert summary_html =~ ~s[title="Active High CVEs (unique CVEs; Explorer lists affected packages)"]
      assert summary_html =~ ~s[title="Active Medium CVEs (unique CVEs; Explorer lists affected packages)"]
      assert summary_html =~ ~s[title="Active Low CVEs (unique CVEs; Explorer lists affected packages)"]
      assert summary_html =~ ~s[title="Active CISA KEV CVEs (unique CVEs; Explorer lists affected packages)"]
      assert summary_html =~ "text-rose-700"
      assert summary_html =~ "dark:text-rose-300"
      assert summary_html =~ "text-amber-700"
      assert summary_html =~ "dark:text-amber-300"
      assert summary_html =~ "text-sky-700"
      assert summary_html =~ "dark:text-sky-300"
      assert summary_html =~ "text-rose-800"
      assert summary_html =~ "dark:text-rose-100"
      assert summary_html =~ "text-amber-800"
      assert summary_html =~ "dark:text-amber-200"

      assert summary_html =~
               ~s(/inventory/software?q=in%3Aendpoint_vulnerability_assessments+device_uid%3A%22sr%3Aleaf-lon1-01%22+status%3Aactive+severity%3Acritical)

      assert summary_html =~
               ~s(/inventory/software?q=in%3Aendpoint_vulnerability_assessments+device_uid%3A%22sr%3Aleaf-lon1-01%22+status%3Aactive+severity%3Ahigh)

      assert summary_html =~
               ~s(/inventory/software?q=in%3Aendpoint_vulnerability_assessments+device_uid%3A%22sr%3Aleaf-lon1-01%22+status%3Aactive+severity%3Amedium)

      assert summary_html =~
               ~s(/inventory/software?q=in%3Aendpoint_vulnerability_assessments+device_uid%3A%22sr%3Aleaf-lon1-01%22+status%3Aactive+severity%3Alow)

      assert summary_html =~
               ~s(/inventory/software?q=in%3Aendpoint_vulnerability_assessments+device_uid%3A%22sr%3Aleaf-lon1-01%22+status%3Aactive+kev%3Atrue)

      assert summary_html =~
               ~s(/inventory/software?q=in%3Aendpoint_vulnerability_assessments+device_uid%3A%22sr%3Aleaf-lon1-01%22+status%3Aactive+sort%3Aepss_score%3Adesc)

      no_epss_html =
        render_component(&HardwareHealthComponents.overview_summary_strip/1,
          device_uid: "sr:leaf-lon1-01",
          uptime_seconds: 90_061,
          last_reboot_at: "2026-12-30T12:00:00Z",
          cve_summary: %{total: 1, critical: 1, high: 0, medium: 0, low: 0, kev: 0, max_epss_score: nil},
          open_alerts_count: 0
        )

      assert no_epss_html =~ "Active CVEs &amp; KEV"
      refute no_epss_html =~ "EPSS"

      unavailable_html =
        render_component(&HardwareHealthComponents.overview_summary_strip/1,
          uptime_seconds: nil,
          last_reboot_at: nil,
          cve_summary: nil,
          open_alerts_count: nil
        )

      assert unavailable_html =~ "Active CVEs &amp; KEV"
      assert unavailable_html =~ "Unavailable"
      refute unavailable_html =~ "Active unique CVEs · click to filter assessments"

      heatmap_html =
        render_component(&HardwareHealthComponents.availability_heatmap_card/1,
          heatmap: %{
            aggregate_uptime_pct: 99.94,
            total_downtime_seconds: 3240,
            covered_days: 60,
            unknown_days: 305,
            buckets: [
              %{date: "2026-06-01", band: "unknown", uptime_pct: nil},
              %{date: "2026-12-01", band: "ge_95", uptime_pct: 96.25},
              %{date: "2026-12-30", band: "100", uptime_pct: 100.0}
            ]
          }
        )

      assert heatmap_html =~ "99.94%"
      assert heatmap_html =~ "54m"
      assert heatmap_html =~ ~s(data-band="unknown")
      assert heatmap_html =~ ~s(data-band="ge_95")
      assert heatmap_html =~ ~s(data-band="100")

      mem_html =
        render_component(&HardwareHealthComponents.stacked_memory_bar/1,
          used_pct: 40,
          buffers_pct: 5,
          cached_pct: 20,
          free_pct: 30,
          swap_pct: 5
        )

      assert mem_html =~ "Used 40%"
      assert mem_html =~ "Buffers 5%"
      assert mem_html =~ "Cached 20%"
      assert mem_html =~ "Free 30%"
      assert mem_html =~ "Swap 5%"

      health_html =
        render_component(&HardwareHealthComponents.health_tab_panel/1,
          resources: [
            %{
              name: "IPv6 LPM TCAM",
              utilization_pct: 1.0,
              used: 100,
              limit_value: 10_000,
              unit: "entries",
              status: "ok"
            },
            %{
              name: "Incomplete TCAM",
              utilization_pct: nil,
              used: nil,
              limit_value: 10_000,
              unit: "entries",
              status: "unknown"
            }
          ],
          sensors: [
            %{name: "Inlet Temp", sensor_class: "temperature", value: 28.5, unit: "Cel", status: "ok"}
          ]
        )

      assert health_html =~ "IPv6 LPM TCAM"
      assert health_html =~ "1.0% (100/10000 entries)"
      assert health_html =~ "Incomplete TCAM"
      assert health_html =~ "Unavailable (--/10000 entries)"
      assert health_html =~ "bg-sr-muted/40"
      assert health_html =~ "Inlet Temp"

      mem_grid_html =
        render_component(&HardwareHealthComponents.per_module_memory_grid/1,
          modules: [
            %{label: "Routing Engine 0 Memory", current_pct: 52.0, series: [48.0, 50.0, 52.0]}
          ]
        )

      assert mem_grid_html =~ "Routing Engine 0 Memory"
      assert mem_grid_html =~ "52.0%"
      assert mem_grid_html =~ "<polyline"
    end
  end

  describe "DeviceTabRuntime hardware tab resolution" do
    test "retains health and hardware_inventory tabs when supplemental flags are supplied" do
      alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime

      supp = %{has_hardware_health: true, has_hardware_inventory: true}

      assert DeviceTabRuntime.resolve_active_tab("health", false, false, false, false, false, false, supp) ==
               "health"

      assert DeviceTabRuntime.resolve_active_tab(
               "hardware_inventory",
               false,
               false,
               false,
               false,
               false,
               false,
               supp
             ) == "hardware_inventory"

      assert DeviceTabRuntime.resolve_active_tab("health", false, false, false, false, false, false, %{}) ==
               "details"
    end
  end

  describe "OpticalAndHardware ISO-8601 UTC machine-output timestamp contract" do
    test "serializes DateTime and NaiveDateTime with explicit UTC Z suffix across optical/hardware resources" do
      dt = ~U[2026-11-15 14:32:05Z]
      ndt = ~N[2026-11-15 14:32:05]
      expected = "2026-11-15T14:32:05Z"

      transceiver_base = %{
        id: "tr-1",
        device_uid: "sr:leaf-lon1-01",
        if_index: 10,
        if_name: "Ethernet1/1",
        component_name: nil,
        form_factor: "SFP+",
        vendor: "Synthetic",
        part_number: "SFP-10G-LR",
        serial_number: "SYN-001",
        wavelength_nm: 1310.0,
        health: "ok",
        rx_power_dbm: -6.2,
        tx_power_dbm: -2.1,
        bias_ma: 15.0,
        temp_c: 34.0,
        voltage_v: 3.31,
        pre_fec_ber: nil,
        post_fec_uncorrectable: nil,
        rx_low_alarm_dbm: -21.0,
        rx_low_warn_dbm: -18.0,
        rx_high_warn_dbm: -1.0,
        rx_high_alarm_dbm: 2.0,
        tx_low_alarm_dbm: nil,
        tx_low_warn_dbm: nil,
        tx_high_warn_dbm: nil,
        tx_high_alarm_dbm: nil,
        rx_margin_db: 11.8,
        tx_margin_db: nil,
        rx_low_margin: false,
        rx_high_margin: false,
        tx_low_margin: false,
        tx_high_margin: false,
        margin_flags: [],
        lane_readings: %{},
        source: "snmp"
      }

      sensor_base = %{
        id: "sen-1",
        device_uid: "sr:leaf-lon1-01",
        sensor_index: "101",
        entity_index: "101",
        name: "Inlet Temp",
        sensor_class: "temperature",
        value: 28.5,
        unit: "Cel",
        status: "ok",
        low_warn: nil,
        low_alarm: nil,
        high_warn: 65.0,
        high_alarm: 75.0,
        source: "snmp"
      }

      entity_base = %{
        id: "ent-1",
        device_uid: "sr:leaf-lon1-01",
        entity_index: "1",
        parent_index: nil,
        name: "Chassis",
        description: "Chassis",
        entity_class: "chassis",
        vendor: "Synthetic",
        model_name: "SW-48",
        serial_number: "SYN-CH-1",
        hardware_rev: "1.0",
        firmware_rev: "1.0",
        software_rev: "1.0",
        is_fru: true,
        status: "ok",
        metadata: %{}
      }

      resource_base = %{
        id: "res-1",
        device_uid: "sr:leaf-lon1-01",
        resource_key: "arista_hw_1",
        name: "IPv6 LPM",
        category: "tcam",
        used: 100.0,
        limit_value: 10_000.0,
        utilization_pct: 1.0,
        unit: "entries",
        status: "ok",
        metadata: %{},
        source: "snmp"
      }

      for input <- [dt, ndt] do
        outputs = [
          Support.serialize_transceiver(Map.put(transceiver_base, :last_observed_at, input), []).last_observed_at,
          Support.serialize_transceiver_string_keys(Map.put(transceiver_base, :last_observed_at, input))[
            "last_observed_at"
          ],
          Support.serialize_sensor(Map.put(sensor_base, :last_observed_at, input)).last_observed_at,
          Support.serialize_entity(Map.put(entity_base, :last_observed_at, input)).last_observed_at,
          Support.serialize_resource(Map.put(resource_base, :last_observed_at, input)).last_observed_at
        ]

        for serialized <- outputs do
          assert serialized == expected
          assert String.ends_with?(serialized, "Z")
          assert {:ok, ^dt, 0} = DateTime.from_iso8601(serialized)
        end
      end

      assert is_nil(Support.serialize_transceiver(Map.put(transceiver_base, :last_observed_at, nil), []).last_observed_at)
      assert is_nil(Support.serialize_sensor(Map.put(sensor_base, :last_observed_at, nil)).last_observed_at)
      assert is_nil(Support.serialize_entity(Map.put(entity_base, :last_observed_at, nil)).last_observed_at)
      assert is_nil(Support.serialize_resource(Map.put(resource_base, :last_observed_at, nil)).last_observed_at)
    end

    test "emits canonical ISO-8601 UTC range bounds in transceiver_history SRQL queries" do
      as_of = ~U[2026-12-31 00:00:00Z]
      expected_start = ~U[2026-10-02 00:00:00Z]
      Process.put(:fake_srql_pid, self())
      Process.put(:fake_srql_handler, fn _query, _opts -> {:ok, %{"results" => []}} end)

      assert {:ok, %{points: []}} =
               OpticalAndHardware.transceiver_history(
                 authorized_scope(),
                 "sr:leaf-lon1-01",
                 "Ethernet1/1",
                 days: 90,
                 as_of: as_of,
                 srql_module: FakeSRQL
               )

      assert_receive {:srql_query, query, _opts}
      assert [_, from_iso, to_iso] = Regex.run(~r/time:\[([^,\]]+),([^\]]+)\]/, query)
      assert String.ends_with?(from_iso, "Z")
      assert String.ends_with?(to_iso, "Z")
      assert {:ok, ^expected_start, 0} = DateTime.from_iso8601(from_iso)
      assert {:ok, ^as_of, 0} = DateTime.from_iso8601(to_iso)
    end
  end
end
