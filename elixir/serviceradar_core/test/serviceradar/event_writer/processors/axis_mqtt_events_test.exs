defmodule ServiceRadar.EventWriter.Processors.AxisMqttEventsTest do
  @moduledoc """
  Unit tests for EventWriter `AxisMqttEvents` normalization, `PluginDeviceAttribution`
  canonical device resolution (serial/MAC/IP), malformed payload handling,
  JetStream `MQTT_EVENTS` stream configuration, and Pipeline routing.

  All fixtures use synthetic RFC 5737 IPs, locally administered MACs, and
  invented serial numbers.
  """

  use ExUnit.Case, async: false

  alias Broadway.Message
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.JetStreamAck
  alias ServiceRadar.EventWriter.Pipeline
  alias ServiceRadar.EventWriter.Processors.AxisMqttEvents

  @serial_uid "sr:11111111-2222-4333-8444-555555555501"
  @mac_uid "sr:11111111-2222-4333-8444-555555555502"
  @ip_uid "sr:11111111-2222-4333-8444-555555555503"
  @hardware_serial_uid "sr:11111111-2222-4333-8444-555555555504"

  defmodule IdentityLoader do
    @moduledoc false

    def lookup_device_identities(pairs, _actor) do
      known = %{
        # Camera.InventoryIngestor registers "<vendor>:camera:<vendor_camera_id>",
        # and the AXIS plugin reports the serial as the vendor camera id.
        {:integration_id, "axis:camera:02005E100001"} =>
          "sr:11111111-2222-4333-8444-555555555501",
        # HardwareSerial stores "<vendor namespace>:<uppercased alphanumerics>".
        {:hardware_serial, "axis:AXCAM0007"} => "sr:11111111-2222-4333-8444-555555555504",
        {:mac, "02005E100002"} => "sr:11111111-2222-4333-8444-555555555502",
        {:ip, "192.0.2.53"} => "sr:11111111-2222-4333-8444-555555555503"
      }

      pairs
      |> Enum.filter(&Map.has_key?(known, &1))
      |> Map.new(&{&1, Map.fetch!(known, &1)})
    end
  end

  describe "OCSF Event Log Activity normalization" do
    test "parses a synthetic AXIS motion detection MQTT event and resolves canonical device.uid by serial" do
      payload = %{
        "topic" => "tnsaxis:CameraApplicationPlatform/VMD/Camera1Profile1",
        "timestamp" => 1_767_225_600_123,
        "serial" => "02005E100001",
        "mac" => "02:00:5E:10:00:01",
        "ip" => "192.0.2.50",
        "message" => %{
          "source" => %{"VideoSource" => "1", "Rule" => "Camera1Profile1"},
          "key" => %{},
          "data" => %{"active" => "1"}
        }
      }

      message = %{
        data: Jason.encode!(payload),
        metadata: %{
          subject: "mqtt.events.axis.site-alpha.cam-001.tnsaxis_CameraApplicationPlatform"
        }
      }

      assert [row] = AxisMqttEvents.build_rows([message], loader: IdentityLoader)

      assert byte_size(row.id) == 16
      assert row.time == DateTime.from_unix!(1_767_225_600_123, :millisecond)
      assert row.class_uid == 1008
      assert row.category_uid == 1
      assert row.activity_id == 1
      assert row.type_uid == 100_801
      assert row.activity_name == "Create"
      assert row.severity_id == 2
      assert row.severity == "Low"
      assert row.log_provider == "axis-camera"
      assert row.log_name == "mqtt_events"

      assert row.message ==
               "AXIS event: tnsaxis:CameraApplicationPlatform/VMD/Camera1Profile1 (active)"

      assert row.device["uid"] == @serial_uid
      assert row.device["serial"] == "02005E100001"
      assert row.device["mac"] == "02005E100001"
      assert row.device["ip"] == "192.0.2.50"
      assert row.metadata["event_type"] == "ip_camera"
      assert row.metadata["site"] == "site-alpha"
      assert row.metadata["camera_id"] == "cam-001"
      assert row.metadata["service_radar"]["event_type"] == "ip_camera"
      assert row.metadata["service_radar"]["ingest_transport"] == "nats_mqtt"
      assert row.unmapped["axis_mqtt_payload"] == payload
      assert row.unmapped["notification"]["source"] == payload["message"]["source"]
      assert row.unmapped["notification"]["data"] == payload["message"]["data"]
    end

    test "classifies active tampering as High severity and cleared tampering as Informational" do
      active_tamper = %{
        data:
          Jason.encode!(%{
            "topic" => "tns1:VideoSource/tnsaxis:Tampering",
            "timestamp" => "2026-06-01T12:00:00Z",
            "serial" => "02005E100001",
            "message" => %{
              "source" => %{"VideoSourceConfigurationToken" => "1"},
              "data" => %{"tampering" => "1"}
            }
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.tampering"}
      }

      cleared_tamper = %{
        data:
          Jason.encode!(%{
            "topic" => "tns1:VideoSource/tnsaxis:Tampering",
            "timestamp" => "2026-06-01T12:05:00Z",
            "serial" => "02005E100001",
            "message" => %{
              "source" => %{"VideoSourceConfigurationToken" => "1"},
              "data" => %{"tampering" => "0"}
            }
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.tampering"}
      }

      cleared_boolean = %{
        data:
          Jason.encode!(%{
            "topic" => "tns1:VideoSource/tnsaxis:Tampering",
            "timestamp" => "2026-06-01T12:10:00Z",
            "serial" => "02005E100001",
            "message" => %{
              "source" => %{"VideoSourceConfigurationToken" => "1"},
              "data" => %{"tampering" => false}
            }
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.tampering"}
      }

      assert [first, second, third] =
               AxisMqttEvents.build_rows([active_tamper, cleared_tamper, cleared_boolean],
                 loader: IdentityLoader
               )

      assert first.severity_id == 4
      assert first.severity == "High"
      assert second.severity_id == 1
      assert second.severity == "Informational"
      assert third.severity_id == 1
      assert third.severity == "Informational"
    end

    test "uses the JetStream publication time when the payload has no usable timestamp, so a redelivery keeps its identity" do
      publish_ns = 1_767_225_600_123_000_000

      ack =
        JetStreamAck.parse("$JS.ACK.MQTT_EVENTS.event-writer.1.10.10.#{publish_ns}.0")

      payload = fn timestamp ->
        Jason.encode!(%{
          "topic" => "tns1:Device/Trigger/DigitalInput",
          "timestamp" => timestamp,
          "serial" => "02005E109999",
          "message" => %{"source" => %{}, "data" => %{"logical_state" => true}}
        })
      end

      delivery = fn timestamp, received_at, delivery_count ->
        %{
          data: payload.(timestamp),
          metadata: %{
            subject: "mqtt.events.axis.site-alpha.cam-999.trigger",
            jetstream_ack: %{ack | delivery_count: delivery_count},
            received_at: received_at
          }
        }
      end

      # A string that is no time, and a microsecond epoch beyond the millisecond range.
      for timestamp <- ["not-a-time", 1_767_225_600_123_000] do
        first = AxisMqttEvents.parse_message(delivery.(timestamp, ~U[2026-01-01 00:00:01Z], 1))

        redelivered =
          AxisMqttEvents.parse_message(delivery.(timestamp, ~U[2026-01-01 00:05:00Z], 2))

        assert first.time == DateTime.from_unix!(publish_ns, :nanosecond)
        assert redelivered.time == first.time
        assert redelivered.id == first.id
      end

      assert AxisMqttEvents.parse_message(%{
               data: payload.("not-a-time"),
               metadata: %{subject: "mqtt.events.axis.site-alpha.cam-999.trigger"}
             }) == nil
    end

    test "resolves device.uid by the manufacturer-scoped hardware serial inventory stores" do
      message = %{
        data:
          Jason.encode!(%{
            "topic" => "tns1:Device/Trigger/DigitalInput",
            "timestamp" => 1_767_225_604_000,
            "serial" => "axcam-0007",
            "message" => %{"source" => %{}, "data" => %{"logical_state" => true}}
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-007.trigger"}
      }

      assert [row] = AxisMqttEvents.build_rows([message], loader: IdentityLoader)
      assert row.device["uid"] == @hardware_serial_uid
    end

    test "resolves device.uid via MAC and IP when serial is absent, with serial > MAC > IP precedence" do
      mac_only = %{
        data:
          Jason.encode!(%{
            "topic" => "tns1:Device/Trigger/DigitalInput",
            "timestamp" => 1_767_225_601_000,
            "mac" => "02-00-5e-10-00-02",
            "ip" => "192.0.2.53",
            "message" => %{"source" => %{}, "data" => %{"logical_state" => true}}
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-002.trigger"}
      }

      ip_only = %{
        data:
          Jason.encode!(%{
            "topic" => "tns1:Device/Trigger/DigitalInput",
            "timestamp" => 1_767_225_602_000,
            "ip" => "192.0.2.53",
            "message" => %{"source" => %{}, "data" => %{"logical_state" => true}}
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-003.trigger"}
      }

      unknown = %{
        data:
          Jason.encode!(%{
            "topic" => "tns1:Device/Trigger/DigitalInput",
            "timestamp" => 1_767_225_603_000,
            "serial" => "02005E109999",
            "message" => %{"source" => %{}, "data" => %{"logical_state" => true}}
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-999.trigger"}
      }

      assert [r1, r2, r3] =
               AxisMqttEvents.build_rows([mac_only, ip_only, unknown], loader: IdentityLoader)

      assert r1.device["uid"] == @mac_uid
      assert r2.device["uid"] == @ip_uid
      assert r3.device["uid"] == "axis:02005E109999"
    end
  end

  describe "malformed payload isolation" do
    test "drops invalid payloads with telemetry without crashing or dropping valid sibling events" do
      handler_id = {:axis_mqtt_drop_test, make_ref()}
      parent = self()

      :telemetry.attach(
        handler_id,
        [:serviceradar, :event_writer, :axis_mqtt, :dropped],
        fn _event, measurements, metadata, _config ->
          send(parent, {:dropped, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      malformed_json = %{
        data: "{not-json",
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.bad"}
      }

      malformed_array = %{
        data: "[1, 2, 3]",
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.array"}
      }

      malformed_envelope = %{
        data: Jason.encode!(%{"topic" => "tns1:VideoSource/Motion", "message" => "not-a-map"}),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.envelope"}
      }

      topic_only = %{
        data: Jason.encode!(%{"topic" => "tampering", "timestamp" => 1_767_225_610_000}),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.tampering"}
      }

      invalid_data = %{
        data:
          Jason.encode!(%{
            "topic" => "tampering",
            "timestamp" => 1_767_225_610_000,
            "message" => %{"source" => %{}, "data" => "invalid"}
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.tampering"}
      }

      missing_topic_segment = %{
        data:
          Jason.encode!(%{
            "topic" => "tampering",
            "timestamp" => 1_767_225_610_000,
            "message" => %{"source" => %{}, "data" => %{"tampering" => "1"}}
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha"}
      }

      valid_sibling = %{
        data:
          Jason.encode!(%{
            "topic" => "tnsaxis:CameraApplicationPlatform/VMD/Camera1Profile1",
            "timestamp" => 1_767_225_610_000,
            "serial" => "02005E100001",
            "message" => %{"source" => %{}, "data" => %{"active" => "1"}}
          }),
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.vmd"}
      }

      assert [row] =
               AxisMqttEvents.build_rows(
                 [
                   malformed_json,
                   malformed_array,
                   malformed_envelope,
                   topic_only,
                   invalid_data,
                   missing_topic_segment,
                   valid_sibling
                 ],
                 loader: IdentityLoader
               )

      assert row.device["uid"] == @serial_uid

      assert_receive {:dropped, %{count: 1}, %{reason: :invalid_json}}
      assert_receive {:dropped, %{count: 1}, %{reason: :payload_not_object}}
      assert_receive {:dropped, %{count: 1}, %{reason: :invalid_message_envelope}}
      assert_receive {:dropped, %{count: 1}, %{reason: :invalid_message_envelope}}
      assert_receive {:dropped, %{count: 1}, %{reason: :invalid_message_envelope}}
      assert_receive {:dropped, %{count: 1}, %{reason: :invalid_subject}}
    end
  end

  describe "JetStream MQTT_EVENTS stream config and Pipeline routing" do
    test "Config.mqtt_events_stream/0 defines bounded MQTT_EVENTS stream and gates on :nats_mqtt_enabled" do
      stream = Config.mqtt_events_stream()
      assert stream.name == "MQTT_EVENTS"
      assert stream.stream_name == "MQTT_EVENTS"
      assert stream.subject == "mqtt.events.>"
      assert stream.processor == AxisMqttEvents
      assert stream.stream_max_bytes == 268_435_456
      assert stream.stream_max_age == 86_400_000_000_000
      assert stream.stream_discard == "old"

      sizes =
        Config.jetstream_sizes_from_env!(fn
          "SERVICERADAR_JS_MQTT_EVENTS_MAX_BYTES" -> "134217728"
          "SERVICERADAR_JS_MQTT_EVENTS_REPLICAS" -> "3"
          _ -> nil
        end)

      assert sizes.max_bytes["MQTT_EVENTS"] == 134_217_728
      assert sizes.replicas["MQTT_EVENTS"] == 3

      prev = Application.get_env(:serviceradar, :nats_mqtt_enabled)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:serviceradar, :nats_mqtt_enabled),
          else: Application.put_env(:serviceradar, :nats_mqtt_enabled, prev)
      end)

      Application.put_env(:serviceradar, :nats_mqtt_enabled, false)
      refute Enum.any?(Config.load().streams, &(&1.name == "MQTT_EVENTS"))

      Application.put_env(:serviceradar, :nats_mqtt_enabled, true)
      assert Enum.any?(Config.load().streams, &(&1.name == "MQTT_EVENTS"))
    end

    test "Pipeline routes mqtt.events.axis.> messages to :axis_mqtt_events batcher and AxisMqttEvents processor" do
      prev = Application.get_env(:serviceradar, :nats_mqtt_enabled)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:serviceradar, :nats_mqtt_enabled),
          else: Application.put_env(:serviceradar, :nats_mqtt_enabled, prev)
      end)

      Application.put_env(:serviceradar, :nats_mqtt_enabled, true)
      home = Pipeline.home_batcher(Config.mqtt_events_stream())

      assert [%{name: "MQTT_EVENTS"}] =
               Enum.filter(Config.load().streams, &(Pipeline.home_batcher(&1) == home))

      assert Pipeline.processor_for_batcher(:axis_mqtt_events) == AxisMqttEvents
      assert :axis_mqtt_events in Pipeline.warehouse_batchers()

      msg = %Message{
        data: "{}",
        metadata: %{subject: "mqtt.events.axis.site-alpha.cam-001.motion"},
        acknowledger: {Pipeline, :ack_ref, %{}}
      }

      routed = Pipeline.handle_message(:default, msg, %{})
      assert routed.batcher == :axis_mqtt_events
    end
  end
end
