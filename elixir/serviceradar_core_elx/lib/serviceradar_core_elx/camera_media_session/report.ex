defmodule ServiceRadarCoreElx.CameraMediaSession.Report do
  @moduledoc """
  What a relay session tells the outside world: telemetry, logs, relay health
  events and the state broadcast browsers follow.

  Health events are database writes, so they run in a task. A relay's media
  must not wait for the record of something that already happened to it.
  """

  alias ServiceRadar.Camera.RelayHealthEventRouter
  alias ServiceRadar.Camera.RelayPlayback
  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Camera.RelayTermination
  alias ServiceRadar.Telemetry

  require Logger

  @task_supervisor ServiceRadarCoreElx.CameraMediaSession.TaskSupervisor

  def broadcast_state(session), do: RelayPubSub.broadcast_state(session.relay_session_id, relay_state_payload(session))

  def emit(event, session, extra_metadata \\ %{}, measurements \\ %{}) do
    Telemetry.emit_camera_relay_session_event(
      event,
      Map.merge(session_metadata(session), extra_metadata),
      Map.merge(
        %{
          sent_bytes: Map.get(session, :sent_bytes, 0),
          last_sequence: Map.get(session, :last_sequence, 0),
          viewer_count: Map.get(session, :viewer_count, 0)
        },
        measurements
      )
    )
  end

  def record_failure(session, extra_metadata) do
    metadata = Map.merge(session_metadata(session), extra_metadata)
    record_health_event("session failure", fn -> RelayHealthEventRouter.record_session_failure(metadata) end)
  end

  def record_viewer_idle_termination(session) do
    if RelayTermination.kind_string(session) == "viewer_idle" do
      metadata = session_metadata(session)
      record_health_event("viewer idle", fn -> RelayHealthEventRouter.record_viewer_idle_termination(metadata) end)
    else
      :ok
    end
  end

  defp record_health_event(label, record) do
    _ =
      Task.Supervisor.start_child(@task_supervisor, fn ->
        with {:error, reason} <- record.() do
          Logger.warning("Failed to record relay #{label} health event: #{inspect(reason)}")
        end
      end)

    :ok
  end

  defp session_metadata(session) do
    %{
      relay_boundary: "core_elx",
      relay_session_id: session.relay_session_id,
      media_ingest_id: Map.get(session, :media_ingest_id),
      agent_id: Map.get(session, :agent_id),
      gateway_id: Map.get(session, :gateway_id),
      camera_source_id: Map.get(session, :camera_source_id),
      stream_profile_id: Map.get(session, :stream_profile_id),
      relay_status: relay_status(session),
      playback_state: playback_state(session),
      termination_kind: RelayTermination.kind_string(session),
      viewer_count: Map.get(session, :viewer_count, 0),
      close_reason: Map.get(session, :close_reason),
      failure_reason: Map.get(session, :failure_reason)
    }
  end

  def log(level, message, session, extra \\ %{}) do
    details =
      extra
      |> Map.merge(%{
        relay_session_id: session.relay_session_id,
        media_ingest_id: Map.get(session, :media_ingest_id),
        agent_id: Map.get(session, :agent_id),
        gateway_id: Map.get(session, :gateway_id),
        camera_source_id: Map.get(session, :camera_source_id),
        stream_profile_id: Map.get(session, :stream_profile_id),
        status: relay_status(session),
        termination_kind: RelayTermination.kind_string(session),
        viewer_count: Map.get(session, :viewer_count, 0),
        close_reason: Map.get(session, :close_reason),
        failure_reason: Map.get(session, :failure_reason)
      })
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Enum.map_join(" ", fn {key, value} -> "#{key}=#{value}" end)

    case level do
      :warning -> Logger.warning("#{message}: #{details}")
      _ -> Logger.info("#{message}: #{details}")
    end
  end

  defp relay_state_payload(session) do
    session
    |> RelayPlayback.browser_metadata()
    |> Map.merge(%{
      relay_session_id: session.relay_session_id,
      camera_source_id: session.camera_source_id,
      stream_profile_id: session.stream_profile_id,
      status: relay_status(session),
      playback_state: playback_state(session),
      media_ingest_id: session.media_ingest_id,
      viewer_count: session.viewer_count,
      termination_kind: RelayTermination.kind_string(session),
      close_reason: Map.get(session, :close_reason),
      failure_reason: Map.get(session, :failure_reason),
      lease_expires_at_unix: session.lease_expires_at_unix,
      sent_bytes: session.sent_bytes,
      last_sequence: session.last_sequence,
      updated_at_unix: session.updated_at_unix
    })
  end

  defp relay_status(%{status: status}) when status in ["active", "closing", "closed", "failed"], do: status

  defp relay_status(%{media_ingest_id: media_ingest_id}) when is_binary(media_ingest_id) and media_ingest_id != "",
    do: "active"

  defp relay_status(_session), do: "opening"

  defp playback_state(%{status: "closing"}), do: "closing"
  defp playback_state(%{status: "closed"}), do: "closed"
  defp playback_state(%{status: "failed"}), do: "failed"

  defp playback_state(%{media_ingest_id: media_ingest_id}) when is_binary(media_ingest_id) and media_ingest_id != "" do
    "ready"
  end

  defp playback_state(_session), do: "pending"
end
