defmodule ServiceRadarWebNGWeb.OpticalHealthLiveTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Devices.OpticalAndHardware
  alias ServiceRadarWebNGWeb.DeviceLive.HardwareHealthComponents
  alias ServiceRadarWebNGWeb.OpticalHealthLive.Components, as: OpticalComponents

  @moduletag :db_free

  describe "OpticalAndHardware pure filtering & summaries" do
    test "separates health states from independent directional <3 dB flags" do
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

      alerts = OpticalAndHardware.filter_transceivers(rows, %{"health" => "alert"})
      assert Enum.map(alerts, & &1.if_name) == ["Ethernet9", "Ethernet1/1"]
    end
  end

  describe "OpticalHealthLive.Components rendering" do
    test "renders -30..+10 dBm margin bar with low headroom label" do
      html =
        render_component(&OpticalComponents.power_margin_bar/1,
          value: -40.0,
          low_alarm: -21.0,
          low_warn: -18.0,
          margin_db: -19.0,
          label: "RX",
          health: "alert"
        )

      assert html =~ "-40.0 dBm"
      assert html =~ "-19.0 dB low"
      assert html =~ "+10 dBm"
    end

    test "renders inline DOM cell with mW, dBm, temp, voltage, and bias" do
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
            "bias_ma" => 31.4
          }
        )

      assert html =~ "QSFP28"
      assert html =~ "QSFP-100G-SWDM4"
      assert html =~ "25.1C"
      assert html =~ "3.33V"
      assert html =~ "31.4mA"
    end
  end

  describe "HardwareHealthComponents rendering" do
    test "renders overview summary strip, 365-day heatmap, stacked memory bar, and TCAM bars" do
      summary_html =
        render_component(&HardwareHealthComponents.overview_summary_strip/1,
          uptime_seconds: 90_061,
          last_reboot_at: "2026-12-30T12:00:00Z",
          cve_summary: %{total: 3, critical: 1, high: 2, medium: 0, low: 0, kev: 1},
          open_alerts_count: 4
        )

      assert summary_html =~ "1d 1h 1m"
      assert summary_html =~ "KEV:1"
      assert summary_html =~ "4"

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
            %{name: "IPv6 LPM TCAM", utilization_pct: 1.0, used: 100, limit_value: 10_000, status: "ok"}
          ],
          sensors: [
            %{name: "Inlet Temp", sensor_class: "temperature", value: 28.5, unit: "Cel", status: "ok"}
          ]
        )

      assert health_html =~ "IPv6 LPM TCAM"
      assert health_html =~ "Inlet Temp"
    end
  end
end
