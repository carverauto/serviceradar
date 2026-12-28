defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignalsConfirmationTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals

  defp attach_unconfirmed_anomaly_telemetry(test_pid \\ self()) do
    handler_id = {__MODULE__, :unconfirmed_anomaly, make_ref()}

    :telemetry.attach(
      handler_id,
      [:serviceradar, :event_writer, :anomaly_detection, :unconfirmed_skipped],
      fn event, measurements, metadata, _config ->
        send(test_pid, {:unconfirmed_anomaly, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  describe "anomaly confirmation gate" do
    test "routes legacy causal-typed anomaly payloads through detection finding builder" do
      message =
        anomaly_gate_message(
          %{
            "state" => "anomaly_open",
            "detector_state" => "anomalous",
            "consecutive_anomalous" => 5,
            "confirm_slots" => 5
          },
          %{
            "signal_type" => "causal",
            "class_uid" => 1008
          }
        )

      row = AnalyticsSignals.parse_message(message)

      assert row
      assert row.class_uid == 2004
      assert row.type_uid == 200_401
      assert row.log_provider == "anomaly_detection"
      assert row.metadata["signal_type"] == "prediction"
      assert row.unmapped["signal_type"] == "causal"
      assert row.metadata["detection_finding"]["type"] == "anomaly"
    end

    test "does not let legacy causal pending anomaly breadcrumbs fall through to class 1008" do
      attach_unconfirmed_anomaly_telemetry()

      message =
        anomaly_gate_message(
          %{
            "state" => "pending_anomaly",
            "detector_state" => "pending_anomaly",
            "consecutive_anomalous" => 1,
            "confirm_slots" => 5
          },
          %{
            "signal_type" => "causal",
            "class_uid" => 1008
          }
        )

      assert AnalyticsSignals.parse_message(message) == nil

      assert_receive {:unconfirmed_anomaly,
                      [:serviceradar, :event_writer, :anomaly_detection, :unconfirmed_skipped],
                      %{count: 1}, %{state: "pending_anomaly"}}
    end

    test "withholds unconfirmed pending anomaly breadcrumbs" do
      attach_unconfirmed_anomaly_telemetry()

      message =
        anomaly_gate_message(%{
          "state" => "pending_anomaly",
          "detector_state" => "pending_anomaly",
          "consecutive_anomalous" => 1,
          "confirm_slots" => 5
        })

      assert AnalyticsSignals.parse_message(message) == nil

      assert_receive {:unconfirmed_anomaly,
                      [:serviceradar, :event_writer, :anomaly_detection, :unconfirmed_skipped],
                      %{count: 1},
                      %{
                        detector_state: "pending_anomaly",
                        state: "pending_anomaly",
                        consecutive_anomalous: 1,
                        metric_class: "sysmon.cpu"
                      }}
    end

    test "withholds breaching slots below confirm_slots even with an open lifecycle state" do
      message =
        anomaly_gate_message(%{
          "state" => "anomaly_open",
          "consecutive_anomalous" => 1,
          "confirm_slots" => 5
        })

      assert AnalyticsSignals.parse_message(message) == nil
    end

    test "withholds breach-pending reasons even when producer claims open state" do
      attach_unconfirmed_anomaly_telemetry()

      message =
        anomaly_gate_message(%{
          "state" => "anomaly_open",
          "detector_state" => "anomalous",
          "reason" => "breach pending: 1/5 slots",
          "consecutive_anomalous" => 5,
          "confirm_slots" => 5
        })

      assert AnalyticsSignals.parse_message(message) == nil

      assert_receive {:unconfirmed_anomaly,
                      [:serviceradar, :event_writer, :anomaly_detection, :unconfirmed_skipped],
                      %{count: 1}, %{state: "anomaly_open"}}
    end

    test "surfaces confirmed anomalies and keeps the producer severity" do
      message =
        anomaly_gate_message(%{
          "state" => "anomaly_open",
          "detector_state" => "anomalous",
          "consecutive_anomalous" => 5,
          "confirm_slots" => 5
        })

      row = AnalyticsSignals.parse_message(message)

      assert row
      assert row.class_uid == 2004
      assert row.severity_id == 4
      assert row.severity == "High"
      assert row.metadata["finding_info"]["dimensions"]["detector_state"] == "anomalous"
      assert row.raw_data == nil
      assert row.unmapped["anomaly"]["series_key"] == "sysmon:cpu:sr:anomaly-device"
    end

    test "surfaces a confirmed flap reopen as an anomaly update" do
      message =
        anomaly_gate_message(%{
          "state" => "anomaly_update",
          "detector_state" => "anomalous",
          "consecutive_anomalous" => 5,
          "confirm_slots" => 5
        })

      row = AnalyticsSignals.parse_message(message)

      assert row.class_uid == 2004
      assert row.unmapped["anomaly"]["state"] == "anomaly_update"
    end

    test "drift and spike on one series have independent finding identities" do
      row = fn method ->
        %{
          "state" => "anomaly_open",
          "detector_state" => "anomalous",
          "consecutive_anomalous" => 5,
          "confirm_slots" => 5,
          "detector_method" => method
        }
        |> anomaly_gate_message()
        |> AnalyticsSignals.parse_message()
        |> ServiceRadar.EventWriter.Processors.AnomalyEpisodeRegistry.episode_projection()
      end

      assert {:ok, spike} = row.("rolling_z")
      assert {:ok, drift} = row.("cusum_drift")
      assert spike.series_key == drift.series_key
      refute spike.finding_uid == drift.finding_uid
    end

    test "surfaces a confirmed drift heartbeat update" do
      message =
        anomaly_gate_message(%{
          "state" => "anomaly_drift_update",
          "detector_state" => "anomalous",
          "consecutive_anomalous" => 5,
          "confirm_slots" => 5,
          "detector_method" => "cusum_drift"
        })

      row = AnalyticsSignals.parse_message(message)

      assert row.class_uid == 2004
      assert row.unmapped["anomaly"]["state"] == "anomaly_drift_update"
    end

    test "surfaces anomaly_clear resolutions so confirmed findings can be closed" do
      message =
        anomaly_gate_message(
          %{
            "state" => "anomaly_clear",
            "detector_state" => "inactive"
          },
          %{"severity_id" => 2, "status" => "inactive"}
        )

      row = AnalyticsSignals.parse_message(message)

      assert row
      assert row.class_uid == 2004
      assert row.severity_id == 2
    end

    test "clamps unconfirmed severity to Low and preserves confirmed severity" do
      pending = %{
        "anomaly" => %{
          "metric_class" => "sysmon.cpu",
          "state" => "pending_anomaly",
          "detector_state" => "pending_anomaly",
          "consecutive_anomalous" => 1,
          "confirm_slots" => 5
        }
      }

      confirmed = %{
        "anomaly" => %{
          "metric_class" => "sysmon.cpu",
          "state" => "anomaly_open",
          "detector_state" => "anomalous",
          "consecutive_anomalous" => 5,
          "confirm_slots" => 5
        }
      }

      assert AnalyticsSignals.anomaly_detection_severity_id(%{"severity_id" => 4}, pending) == 2
      assert AnalyticsSignals.anomaly_detection_severity_id(%{"severity_id" => 5}, pending) == 2
      assert AnalyticsSignals.anomaly_detection_severity_id(%{"severity_id" => 4}, confirmed) == 4
    end

    test "caps edge drift below Critical and breach-pending severity to Low" do
      edge_drift =
        anomaly_payload(%{
          "state" => "anomaly_open",
          "detector_state" => "anomalous",
          "consecutive_anomalous" => 5,
          "confirm_slots" => 5,
          "detector_method" => "cusum_drift"
        })

      breach_pending =
        anomaly_payload(%{
          "state" => "anomaly_open",
          "detector_state" => "anomalous",
          "reason" => "breach pending: 1/5 slots",
          "consecutive_anomalous" => 5,
          "confirm_slots" => 5
        })

      assert AnalyticsSignals.anomaly_detection_severity_id(%{"severity_id" => 5}, edge_drift) ==
               4

      assert AnalyticsSignals.anomaly_detection_severity_id(
               %{"severity_id" => 5},
               breach_pending
             ) == 2

      row =
        AnalyticsSignals.parse_message(
          anomaly_gate_message(
            %{
              "state" => "anomaly_open",
              "detector_state" => "anomalous",
              "consecutive_anomalous" => 5,
              "confirm_slots" => 5,
              "detector_method" => "cusum_drift"
            },
            %{"severity_id" => 5, "verdict_source" => "edge-drift"}
          )
        )

      assert row.severity_id == 4
      assert row.severity == "High"
    end
  end

  defp anomaly_payload(anomaly, overrides \\ %{}) do
    Map.merge(
      %{
        "event_id" => "anomaly-gate-#{System.unique_integer([:positive])}",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "timestamp" => "2026-06-12T12:00:00Z",
        "severity_id" => 4,
        "device_uid" => "sr:anomaly-device",
        "verdict_source" => "edge-spike",
        "anomaly" =>
          Map.merge(
            %{
              "series_key" => "sysmon:cpu:sr:anomaly-device",
              "metric_class" => "sysmon.cpu",
              "score" => 4.82
            },
            anomaly
          )
      },
      overrides
    )
  end

  defp anomaly_gate_message(anomaly, overrides \\ %{}) do
    payload = anomaly_payload(anomaly, overrides)

    %{
      data: Jason.encode!(payload),
      metadata: %{
        subject: "signals.analytics.predictions.sysmon:cpu:sr:anomaly-device",
        received_at: DateTime.utc_now()
      }
    }
  end
end
