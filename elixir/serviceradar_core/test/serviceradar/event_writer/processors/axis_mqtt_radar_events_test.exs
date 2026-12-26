defmodule ServiceRadar.EventWriter.Processors.AxisMqttRadarEventsTest do
  @moduledoc """
  Radar alarms and faults through `AxisMqttEvents`. Every payload is invented.
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.Processors.AxisMqttEvents

  @device_uid "sr:22222222-3333-4444-8555-666666666601"
  @alarm_topic "axis:RadarSource/MotionAlarm/Channel1Profile1"
  @fault_topic "onvif:Device/axis:HardwareFailure/RadarFailure"

  defmodule IdentityLoader do
    @moduledoc false

    def lookup_device_identities(pairs, _actor) do
      for {:integration_id, "axis:camera:RADARTEST01"} = pair <- pairs, into: %{} do
        {pair, "sr:22222222-3333-4444-8555-666666666601"}
      end
    end
  end

  defmodule RecordingLoader do
    @moduledoc false

    def lookup_device_identities(pairs, _actor) do
      send(self(), {:looked_up, pairs})
      %{}
    end
  end

  test "an alarm without a source is stored for the radar's device when it starts and ends" do
    started = event(@alarm_topic, %{"data" => %{"active" => "1"}}, 0)
    ended = event(@alarm_topic, %{"data" => %{"active" => "0"}}, 2)

    assert [first, last] = AxisMqttEvents.build_rows([started, ended], loader: IdentityLoader)

    for {row, value, state} <- [{first, "1", "active"}, {last, "0", "cleared"}] do
      assert row.device["uid"] == @device_uid
      assert row.message == "AXIS event: #{@alarm_topic} (#{state})"
      assert row.unmapped["notification"]["source"] == %{}
      assert row.unmapped["notification"]["data"] == %{"active" => value}
    end

    assert {first.severity, last.severity} == {"Low", "Informational"}
  end

  # PostgreSQL refuses NUL in a query parameter, and one lookup serves the batch.
  test "a serial that holds NUL is looked up and stored without it" do
    message = event(@alarm_topic, %{"data" => %{"active" => "1"}}, 0)
    payload = message.data |> Jason.decode!() |> Map.put("serial", "RADAR\0TEST02")

    assert [row] =
             AxisMqttEvents.build_rows([%{message | data: Jason.encode!(payload)}],
               loader: RecordingLoader
             )

    assert_received {:looked_up, pairs}
    assert {:integration_id, "axis:camera:RADAR\uFFFDTEST02"} in pairs
    assert row.device["serial"] == "RADAR\uFFFDTEST02"
    assert Jason.decode!(row.raw_data) == %{payload | "serial" => "RADAR\uFFFDTEST02"}
  end

  test "a radar fault is High only while its disruption is active" do
    for {disruption, severity} <- [
          {"1", "High"},
          {true, "High"},
          {"0", "Informational"},
          {false, "Informational"}
        ] do
      data = %{"disruption" => disruption, "reason" => "Interference"}
      message = event(@fault_topic, %{"data" => data}, 0)

      assert AxisMqttEvents.parse_message(message).severity == severity, inspect(disruption)
    end
  end

  test "a source that is present but not an object is refused and counted" do
    handler_id = {__MODULE__, make_ref()}
    parent = self()

    :telemetry.attach(
      handler_id,
      [:serviceradar, :event_writer, :axis_mqtt, :dropped],
      fn _event, measurements, metadata, _config ->
        if self() == parent, do: send(parent, {:dropped, measurements, metadata.reason})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    for source <- ["1", nil, []] do
      message = event(@alarm_topic, %{"source" => source, "data" => %{"active" => "1"}}, 0)

      assert AxisMqttEvents.parse_message(message) == nil, inspect(source)
      assert_received {:dropped, %{count: 1}, :invalid_message_envelope}
    end
  end

  test "a camera event keeps its source and severity" do
    source = %{"VideoSource" => "1"}

    message =
      event(
        "axis:CameraApplicationPlatform/VMD/Camera1Profile1",
        %{"source" => source, "data" => %{"active" => "1"}},
        0
      )

    row = AxisMqttEvents.parse_message(message)
    assert row.unmapped["notification"]["source"] == source
    assert row.severity == "Low"
  end

  defp event(topic, message, seconds) do
    %{
      data:
        Jason.encode!(%{
          "topic" => topic,
          "timestamp" => 1_767_225_600_000 + seconds * 1000,
          "serial" => "RADARTEST01",
          "message" => message
        }),
      metadata: %{subject: "mqtt.events.axis.site-alpha.radar-01.event"}
    }
  end
end
