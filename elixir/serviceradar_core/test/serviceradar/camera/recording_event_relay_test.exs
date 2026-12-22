defmodule ServiceRadar.Camera.RecordingEventRelayTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.RecordingEventRelay

  @stream "CAMERA_RECORDING_EVENTS"

  # The stream as a release with the fixed seven-day retention created it.
  @seven_day_stream %{
    "name" => @stream,
    "subjects" => ["camera.recording.>"],
    "retention" => "limits",
    "storage" => "file",
    "max_age" => 604_800_000_000_000,
    "duplicate_window" => 120_000_000_000,
    "discard" => "old",
    "max_bytes" => 67_108_864,
    "num_replicas" => 1,
    "metadata" => %{"serviceradar.owner" => "core-elx"}
  }

  test "an existing stream takes the configured retention in place, keeping its other limits" do
    parent = self()

    request = fn
      "$JS.API.STREAM.INFO." <> @stream, "" ->
        {:ok, %{"config" => @seven_day_stream, "state" => %{"bytes" => 4096}}}

      "$JS.API.STREAM.UPDATE." <> @stream, body ->
        send(parent, {:update, Jason.decode!(body)})
        {:ok, %{"config" => Jason.decode!(body)}}
    end

    assert :ok =
             RecordingEventRelay.ensure_stream(
               api_request: request,
               max_bytes: 67_108_864,
               replicas: 1,
               max_age_seconds: 45 * 86_400
             )

    assert_received {:update, config}
    assert config == %{@seven_day_stream | "max_age" => 3_888_000_000_000_000}
  end
end
