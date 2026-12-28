defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignalsReplayTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.Observability.CapacityForecasting.VerdictEmitter
  alias ServiceRadar.Observability.StatefulAlertEngine.RuleMatcher

  describe "replay determinism via causal routing" do
    test "SIEM burst replay yields identical normalized causal overlay inputs" do
      burst = siem_burst_messages()

      first_projection =
        burst
        |> route_messages()
        |> parse_causal_rows()
        |> causal_overlay_projection()

      # Replay same logical events in different order to emulate JetStream redelivery.
      replay_projection =
        burst
        |> Enum.reverse()
        |> route_messages()
        |> parse_causal_rows()
        |> causal_overlay_projection()

      assert first_projection == replay_projection
      assert length(first_projection) == 4
    end

    test "grouped context replay yields deterministic precedence and explainability" do
      now = "2026-02-16T13:10:00Z"

      burst =
        Enum.map(
          [
            %{
              "event_id" => "ctx-a",
              "timestamp" => now,
              "severity" => "high",
              "signal_domains" => ["routing", "security"],
              "security_zones" => ["zone-a"],
              "bgp_prefix_groups" => ["as64512-core"]
            },
            %{
              "event_id" => "ctx-b",
              "timestamp" => now,
              "severity" => "medium",
              "signal_domain" => "routing",
              "bgp_prefix_group" => "as64512-edge"
            }
          ],
          fn payload ->
            %{
              data: Jason.encode!(payload),
              metadata: %{subject: "signals.analytics.overlay", received_at: DateTime.utc_now()},
              ack_data: %{}
            }
          end
        )

      first =
        burst
        |> route_messages()
        |> parse_causal_rows()
        |> grouped_projection()

      replay =
        burst
        |> Enum.reverse()
        |> route_messages()
        |> parse_causal_rows()
        |> grouped_projection()

      assert first == replay

      assert Enum.any?(first, fn {_id, primary_domain, _contexts} ->
               primary_domain == "security"
             end)
    end
  end

  describe "alert evaluation rows" do
    test "selects anomaly causal prediction findings for stateful alert evaluation" do
      payload = %{
        "event_id" => "anomaly-alert-1",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "timestamp" => "2026-06-12T12:00:00Z",
        "severity_id" => 4,
        "device_uid" => "sr:anomaly-device",
        "anomaly" => %{
          "series_key" => "sysmon:memory:sr:anomaly-device",
          "metric_class" => "sysmon.memory",
          "state" => "anomalous"
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.sysmon:memory:sr:anomaly-device",
            received_at: DateTime.utc_now()
          }
        })

      assert row.class_uid == 2004
      assert row.metadata["signal_type"] == "prediction"
      assert row.metadata["event_type"] == "anomaly"

      assert [alert_row] = AnalyticsSignals.alert_evaluation_rows([row])
      assert alert_row.id == row.metadata["event_identity"]
      assert alert_row.device == %{"uid" => "sr:anomaly-device"}
    end

    test "canonicalizes legacy causal anomaly findings before stateful alert matching" do
      match = %{
        "subject_prefix" => "signals.analytics.predictions",
        "attribute_equals" => %{
          "signal_type" => "prediction",
          "event_type" => ["anomaly", "anomaly_detection"],
          "anomaly.state" => ["anomaly_open", "anomaly_drift_open", "open", "anomalous"]
        },
        "recovery" => %{
          "subject_prefix" => "signals.analytics.predictions",
          "attribute_equals" => %{
            "signal_type" => "prediction",
            "event_type" => ["anomaly", "anomaly_detection"],
            "anomaly.state" => ["anomaly_clear", "anomaly_drift_clear", "clear", "cleared"]
          }
        }
      }

      open_row =
        legacy_anomaly_row("legacy-causal-open", "anomaly_drift_open")

      assert open_row.class_uid == 2004
      assert open_row.metadata["signal_type"] == "prediction"
      assert open_row.metadata["event_type"] == "anomaly"
      assert open_row.unmapped["signal_type"] == "causal"

      assert [open_alert_row] = AnalyticsSignals.alert_evaluation_rows([open_row])
      assert open_alert_row.unmapped["signal_type"] == "prediction"

      assert RuleMatcher.rule_matches_event?(
               open_alert_row,
               %{match: match}
             )

      clear_row =
        legacy_anomaly_row("legacy-causal-drift-clear", "anomaly_drift_clear")

      assert [clear_alert_row] = AnalyticsSignals.alert_evaluation_rows([clear_row])
      assert clear_alert_row.unmapped["signal_type"] == "prediction"

      assert RuleMatcher.rule_recovers_event?(
               clear_alert_row,
               %{match: match}
             )
    end

    test "carries the verdict_source label into service_radar metadata for the edge<->central join" do
      edge = %{
        "event_id" => "anomaly-edge-1",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "timestamp" => "2026-06-12T12:00:00Z",
        "severity_id" => 4,
        "device_uid" => "sr:anomaly-device",
        "verdict_source" => "edge-spike",
        "anomaly" => %{
          "series_key" => "sysmon:cpu:sr:anomaly-device",
          "metric_class" => "sysmon.cpu",
          "state" => "anomalous"
        }
      }

      meta = %{
        subject: "signals.analytics.predictions.sysmon:cpu:sr:anomaly-device",
        received_at: DateTime.utc_now()
      }

      row = AnalyticsSignals.parse_message(%{data: Jason.encode!(edge), metadata: meta})

      assert row.metadata["service_radar"]["verdict_source"] == "edge-spike"
      assert row.metadata["detection_finding"]["source"] == "edge-spike"

      # A central verdict (no label) defaults to "central".
      central_row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(Map.delete(edge, "verdict_source")),
          metadata: meta
        })

      assert central_row.metadata["service_radar"]["verdict_source"] == "central"
    end

    test "selects capacity causal prediction findings for stateful alert evaluation" do
      forecast = %{
        forecasted_at: ~U[2026-06-12 12:00:00Z],
        resource_key: "cpu_usage:device-a:host-a",
        resource_type: "cpu",
        resource_id: "device-a",
        resource_label: "host-a / device-a",
        metric_class: "cpu",
        metric_name: "usage_percent",
        horizon_seconds: 86_400,
        horizon_ends_at: ~U[2026-06-13 12:00:00Z],
        window_started_at: ~U[2026-06-01 00:00:00Z],
        window_ended_at: ~U[2026-06-02 23:00:00Z],
        sample_count: 48,
        model: "linear",
        status: "projected",
        current_value: 86.0,
        projected_value: 103.0,
        projected_exhaustion_at: ~U[2026-06-12 22:00:00Z],
        exhaustion_threshold: 100.0,
        confidence: 0.82
      }

      subject = VerdictEmitter.subject(forecast)

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(VerdictEmitter.payload(forecast, subject)),
          metadata: %{subject: subject, received_at: forecast.forecasted_at}
        })

      assert row.class_uid == 2004
      assert row.metadata["signal_type"] == "prediction"
      assert row.metadata["event_type"] == "capacity_forecast"
      assert row.metadata["security_signal"]["source"] == "capacity_forecasting"
      assert row.metadata["service_radar"]["source_type"] == "capacity_forecasting"
      assert row.metadata["service_radar"]["addon_id"] == "capacity-forecasting"
      assert row.metadata["detection_finding"]["type"] == "capacity_forecast"
      assert row.log_provider == "capacity_forecasting"

      assert [alert_row] = AnalyticsSignals.alert_evaluation_rows([row])
      assert alert_row.id == row.metadata["event_identity"]
    end

    test "does not select generic causal overlay events for stateful alert evaluation" do
      row = %{
        id: Ecto.UUID.generate(),
        class_uid: 1008,
        metadata: %{"signal_type" => "bmp", "event_type" => "route_update"},
        unmapped: %{}
      }

      assert [] = AnalyticsSignals.alert_evaluation_rows([row])
    end
  end

  defp legacy_anomaly_row(event_id, state) do
    payload = %{
      "event_id" => event_id,
      "signal_type" => "causal",
      "event_type" => "anomaly",
      "class_uid" => 2004,
      "timestamp" => "2026-06-12T12:00:00Z",
      "severity_id" => 4,
      "device_uid" => "sr:legacy-anomaly-device",
      "anomaly" => %{
        "series_key" => "sysmon:cpu:sr:legacy-anomaly-device",
        "metric_class" => "sysmon.cpu",
        "state" => state
      }
    }

    AnalyticsSignals.parse_message(%{
      data: Jason.encode!(payload),
      metadata: %{
        subject: "signals.analytics.predictions.sysmon:cpu:sr:legacy-anomaly-device",
        received_at: DateTime.utc_now()
      }
    })
  end

  defp siem_burst_messages do
    now = "2026-02-16T13:00:00Z"

    # Duplicate logical event id in same burst to assert deterministic projection contract.
    Enum.map(
      [
        %{
          "event_id" => "siem-a",
          "timestamp" => now,
          "severity" => "high",
          "device_id" => "router-a",
          "peer_ip" => "192.0.2.1",
          "message" => "peer down"
        },
        %{
          "event_id" => "siem-b",
          "timestamp" => now,
          "severity" => "critical",
          "device_id" => "router-b",
          "peer_ip" => "192.0.2.2",
          "message" => "withdraw storm"
        },
        %{
          "event_id" => "siem-c",
          "timestamp" => now,
          "severity" => "medium",
          "device_id" => "router-a",
          "peer_ip" => "192.0.2.1",
          "message" => "path change"
        },
        %{
          "event_id" => "siem-d",
          "timestamp" => now,
          "severity" => "low",
          "device_id" => "router-c",
          "peer_ip" => "192.0.2.3",
          "message" => "route flap"
        },
        %{
          "event_id" => "siem-a",
          "timestamp" => now,
          "severity" => "high",
          "device_id" => "router-a",
          "peer_ip" => "192.0.2.1",
          "message" => "peer down"
        }
      ],
      fn payload ->
        %{
          data: Jason.encode!(payload),
          metadata: %{subject: "siem.events.peer", received_at: DateTime.utc_now()},
          ack_data: %{}
        }
      end
    )
  end

  defp route_messages(events) do
    Enum.map(events, fn event ->
      %{
        data: event.data,
        metadata: event.metadata
      }
    end)
  end

  defp parse_causal_rows(messages) do
    messages
    |> Enum.map(fn message ->
      AnalyticsSignals.parse_message(%{data: message.data, metadata: message.metadata})
    end)
    |> Enum.reject(&is_nil/1)
  end

  # Deterministic projection used by topology causal overlays:
  # identity + signal attributes sorted independent of ingest/replay order.
  defp causal_overlay_projection(rows) do
    rows
    |> MapSet.new(fn row ->
      {
        row.metadata["event_identity"],
        row.metadata["signal_type"],
        row.severity_id,
        row.device["uid"],
        row.src_endpoint["ip"]
      }
    end)
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp grouped_projection(rows) do
    rows
    |> Enum.map(fn row ->
      context_ids =
        row.metadata["grouped_contexts"]
        |> Enum.map(&{"#{&1["type"]}", "#{&1["id"]}"})
        |> Enum.sort()

      {row.metadata["event_identity"], row.metadata["primary_domain"], context_ids}
    end)
    |> Enum.sort()
  end
end
