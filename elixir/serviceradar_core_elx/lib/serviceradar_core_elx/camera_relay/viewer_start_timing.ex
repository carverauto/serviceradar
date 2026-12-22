defmodule ServiceRadarCoreElx.CameraRelay.ViewerStartTiming do
  @moduledoc """
  How long each step of a WebRTC viewer start took on core.

  Every stage is a telemetry event measured from the create request. A start
  that connects later than a second, or never gets an offer, also writes one
  log line with all of its stages. The browser reports when a picture was
  actually painted; web-ng records that under the same event.
  """

  alias ServiceRadar.Telemetry

  require Logger

  @slow_ms 1_000

  def new(viewer), do: Map.put(Map.take(viewer, [:relay_session_id, :viewer_session_id, :started_at]), :stages, [])

  def mark(timing, stage) do
    elapsed_ms = System.monotonic_time(:millisecond) - timing.started_at
    :ok = Telemetry.emit_camera_viewer_start(stage, elapsed_ms, metadata(timing))
    %{timing | stages: [{stage, elapsed_ms} | timing.stages]}
  end

  def finished(%{stages: [{_stage, elapsed_ms} | _earlier]} = timing) when elapsed_ms > @slow_ms do
    log("Slow camera viewer start", timing)
  end

  def finished(_timing), do: :ok

  @doc "Records a start that ended before it connected; a viewer that already connected did not fail to start."
  def failed(timing, reason) do
    if List.keymember?(timing.stages, :connected, 0) do
      :ok
    else
      timing = mark(timing, :failed)
      log("Camera viewer start failed: reason=#{reason}", timing)
    end
  end

  defp log(message, timing) do
    stages = timing.stages |> Enum.reverse() |> Enum.map_join(" ", fn {stage, ms} -> "#{stage}_ms=#{ms}" end)

    Logger.warning(
      "#{message} transport=membrane_webrtc relay_session_id=#{timing.relay_session_id} " <>
        "viewer_session_id=#{timing.viewer_session_id} #{stages}"
    )
  end

  defp metadata(timing) do
    %{
      transport: "membrane_webrtc",
      relay_session_id: timing.relay_session_id,
      viewer_session_id: timing.viewer_session_id
    }
  end
end
