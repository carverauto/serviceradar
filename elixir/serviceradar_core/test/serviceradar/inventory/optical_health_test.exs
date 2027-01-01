defmodule ServiceRadar.Inventory.OpticalHealthTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.OpticalHealth

  @thresholds %{
    rx_low_alarm_dbm: -21.0,
    rx_low_warn_dbm: -18.0,
    rx_high_warn_dbm: -1.0,
    rx_high_alarm_dbm: 2.0,
    tx_low_alarm_dbm: -8.0,
    tx_low_warn_dbm: -6.0,
    tx_high_warn_dbm: 0.0,
    tx_high_alarm_dbm: 2.0,
    temp_high_warn_c: 65.0,
    temp_high_alarm_c: 75.0
  }

  describe "health state and directional margin evaluation" do
    test "classifies low RX optical alarm as alert with negative margin against low alarm" do
      eval =
        @thresholds
        |> Map.merge(%{rx_power_dbm: -40.0, tx_power_dbm: -3.0, bias_ma: 22.5, temp_c: 34.0})
        |> OpticalHealth.evaluate()

      assert eval.health == "alert"
      assert eval.rx_margin_db == -19.0
      assert eval.rx_low_margin == true
      assert eval.rx_high_margin == false
      assert eval.tx_low_margin == false
      assert eval.tx_high_margin == false
      assert "RX low" in eval.margin_flags
    end

    test "keeps optic within 3 dB of warning threshold as ok while setting independent flag" do
      eval =
        @thresholds
        |> Map.merge(%{rx_power_dbm: -16.0, tx_power_dbm: -3.0, temp_c: 32.0})
        |> OpticalHealth.evaluate()

      assert eval.health == "ok"
      assert eval.rx_margin_db == 2.0
      assert eval.rx_low_margin == true
      assert eval.rx_high_margin == false
      assert eval.margin_flags == ["RX low"]
    end

    test "TX-only alarm preserves healthy RX margin without setting RX low flag" do
      eval =
        @thresholds
        |> Map.merge(%{rx_power_dbm: -10.0, tx_power_dbm: -9.5, temp_c: 30.0})
        |> OpticalHealth.evaluate()

      assert eval.health == "alert"
      assert eval.rx_margin_db == 8.0
      assert eval.rx_low_margin == false
      assert eval.tx_margin_db == -1.5
      assert eval.tx_low_margin == true
      assert eval.margin_flags == ["TX low"]
    end

    test "classifies warning threshold breach strictly as warning" do
      eval =
        @thresholds
        |> Map.merge(%{rx_power_dbm: -19.5, tx_power_dbm: -2.5, temp_c: 35.0})
        |> OpticalHealth.evaluate()

      assert eval.health == "warning"
      assert eval.rx_margin_db == -1.5
      assert eval.rx_low_margin == true
    end

    test "returns no_readings when neither RX nor TX power is present" do
      eval = OpticalHealth.evaluate(@thresholds)

      assert eval.health == "no_readings"
      assert eval.rx_margin_db == nil
      assert eval.tx_margin_db == nil
      assert eval.margin_flags == []
    end

    test "aggregates multi-lane QSFP28 readings using worst-lane health and tightest margins" do
      eval =
        @thresholds
        |> Map.merge(%{
          temp_c: 38.0,
          lane_readings: [
            %{lane: 1, rx_power_dbm: -6.0, tx_power_dbm: -2.5, bias_ma: 30.0},
            %{lane: 2, rx_power_dbm: -6.5, tx_power_dbm: -2.8, bias_ma: 31.2},
            %{lane: 3, rx_power_dbm: -19.0, tx_power_dbm: -2.4, bias_ma: 33.4},
            %{lane: 4, rx_power_dbm: -6.2, tx_power_dbm: -2.6, bias_ma: 29.8}
          ]
        })
        |> OpticalHealth.evaluate()

      assert eval.health == "warning"
      assert eval.rx_margin_db == -1.0
      assert eval.rx_power_dbm == -19.0
      assert eval.bias_ma == 33.4
      assert eval.rx_low_margin == true
      assert length(eval.lane_readings) == 4
    end

    test "selects representative RX/TX power from the worst-margin lane even on high-power breach" do
      eval =
        @thresholds
        |> Map.merge(%{
          rx_power_dbm: -10.0,
          tx_power_dbm: -3.0,
          lane_readings: [
            %{lane: 1, rx_power_dbm: -10.0, tx_power_dbm: -3.0},
            %{lane: 2, rx_power_dbm: 3.0, tx_power_dbm: 2.5}
          ]
        })
        |> OpticalHealth.evaluate()

      assert eval.health == "alert"
      assert eval.rx_power_dbm == 3.0
      assert eval.rx_margin_db == -1.0
      assert eval.rx_high_margin == true
      assert eval.tx_power_dbm == 2.5
      assert eval.tx_margin_db == -0.5
      assert eval.tx_high_margin == true
    end

    test "ranks severity before margin when selecting worst RX and TX lanes" do
      eval =
        @thresholds
        |> Map.put(:lane_readings, [
          # RX warn=-18, alarm=-21: -20.9 is warning (-2.9 dB), -21.1 is alert (-0.1 dB)
          # TX warn=-6, alarm=-8: -7.9 is warning (-1.9 dB), -8.1 is alert (-0.1 dB)
          %{lane: 1, rx_power_dbm: -20.9, tx_power_dbm: -7.9},
          %{lane: 2, rx_power_dbm: -21.1, tx_power_dbm: -8.1}
        ])
        |> OpticalHealth.evaluate()

      assert eval.health == "alert"
      assert_in_delta eval.rx_power_dbm, -21.1, 0.0001
      assert_in_delta eval.rx_margin_db, -0.1, 0.0001
      assert_in_delta eval.tx_power_dbm, -8.1, 0.0001
      assert_in_delta eval.tx_margin_db, -0.1, 0.0001
    end

    test "preserves float precision before strict <3 dB comparison" do
      below_3 =
        @thresholds
        |> Map.merge(%{rx_power_dbm: -15.004, tx_power_dbm: -3.0})
        |> OpticalHealth.evaluate()

      assert below_3.health == "ok"
      assert below_3.rx_margin_db < 3.0
      assert_in_delta below_3.rx_margin_db, 2.996, 1.0e-6
      assert below_3.rx_low_margin == true
      assert "RX low" in below_3.margin_flags

      exact_3 =
        @thresholds
        |> Map.merge(%{rx_power_dbm: -15.0, tx_power_dbm: -3.0})
        |> OpticalHealth.evaluate()

      assert exact_3.health == "ok"
      assert exact_3.rx_margin_db == 3.0
      assert exact_3.rx_low_margin == false
      assert exact_3.margin_flags == []
    end

    test "flags high RX/TX power independently when approaching high warning threshold" do
      eval =
        @thresholds
        |> Map.merge(%{rx_power_dbm: -1.5, tx_power_dbm: -0.5, temp_c: 40.0})
        |> OpticalHealth.evaluate()

      assert eval.health == "ok"
      assert eval.rx_margin_db == 0.5
      assert eval.tx_margin_db == 0.5
      assert eval.rx_high_margin == true
      assert eval.tx_high_margin == true
      assert eval.margin_flags == ["RX high", "TX high"]
    end
  end

  describe "unit helpers" do
    test "converts dBm to mW" do
      assert OpticalHealth.dbm_to_mw(0.0) == 1.0
      assert OpticalHealth.dbm_to_mw(-10.0) == 0.1
      assert OpticalHealth.dbm_to_mw(nil) == nil
    end

    test "computes last_reboot_at from uptime_seconds" do
      now = ~U[2026-12-31 12:00:00Z]
      assert OpticalHealth.compute_last_reboot_at(3600, now) == ~U[2026-12-31 11:00:00Z]
      assert OpticalHealth.compute_last_reboot_at(nil, now) == nil
    end

    test "derives uptime_seconds from metadata uptime timeticks and respects mikrotik-api seconds" do
      assert OpticalHealth.uptime_seconds_from_metadata(%{"uptime" => "15701732"}) == 157_017
      assert OpticalHealth.uptime_seconds_from_metadata(%{uptime: 15_701_732}) == 157_017
      assert OpticalHealth.uptime_seconds_from_metadata(%{"uptime" => " 9006100 "}) == 90_061
      assert OpticalHealth.uptime_seconds_from_metadata(%{"uptime" => "0"}) == 0

      assert OpticalHealth.uptime_seconds_from_metadata(%{
               "source" => "mikrotik-api",
               "uptime" => "90061"
             }) == 90_061

      assert OpticalHealth.uptime_seconds_from_metadata(%{
               "source" => "mikrotik-api",
               "sys_object_id" => "1.3.6.1.4.1.14988.1",
               "uptime" => "15701732"
             }) == 157_017

      assert OpticalHealth.uptime_seconds_from_metadata(%{"uptime" => "-100"}) == nil
      assert OpticalHealth.uptime_seconds_from_metadata(%{"uptime" => "1d 2h"}) == nil
      assert OpticalHealth.uptime_seconds_from_metadata(%{"uptime" => ""}) == nil
      assert OpticalHealth.uptime_seconds_from_metadata(%{}) == nil
      assert OpticalHealth.uptime_seconds_from_metadata(nil) == nil
    end
  end
end
