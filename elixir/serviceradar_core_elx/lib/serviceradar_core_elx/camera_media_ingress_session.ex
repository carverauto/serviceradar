defmodule ServiceRadarCoreElx.CameraMediaIngressSession do
  @moduledoc """
  Session-scoped camera relay ingress process.

  Each accepted relay session gets one process on a core-elx node. The gateway
  forwards chunk batches and lifecycle operations to that process over ERTS.

  Closing (or a lapsed lease) does not stop the process at once. An upload,
  heartbeat, or close already queued behind that close still receives this
  process's drain reply. The process stops after a short grace period.
  """

  use GenServer

  alias ServiceRadarCoreElx.CameraMediaSessionTracker

  require Logger

  @max_chunk_bytes 1_048_576
  @default_close_grace_ms 5_000
  @closed_message "core relay session closed; drain"
  @already_closed_message "core relay session already closed"

  def start_link(session, opts \\ []) when is_map(session) do
    GenServer.start_link(__MODULE__, {session, opts}, name: via(session.relay_session_id))
  end

  def upload_media(ingress_pid, chunks, timeout \\ 15_000) when is_list(chunks) do
    GenServer.call(ingress_pid, {:upload_media, chunks}, timeout)
  end

  def heartbeat(ingress_pid, %Camera.RelayHeartbeat{} = request, timeout \\ 15_000) do
    GenServer.call(ingress_pid, {:heartbeat, request}, timeout)
  end

  def close_relay_session(ingress_pid, %Camera.CloseRelaySessionRequest{} = request, timeout \\ 15_000) do
    GenServer.call(ingress_pid, {:close_relay_session, request}, timeout)
  end

  @doc """
  Tells the relay's ingress process that its lease expired. Safe to call when
  no such process runs on this node.
  """
  def notify_lease_expired(relay_session_id) when is_binary(relay_session_id) do
    case Registry.lookup(ServiceRadarCoreElx.CameraMediaIngressRegistry, relay_session_id) do
      [{pid, _value}] -> send(pid, :lease_expired)
      [] -> :ok
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init({session, opts}) do
    {:ok,
     %{
       session: session,
       closed: false,
       close_grace_ms:
         Keyword.get(
           opts,
           :close_grace_ms,
           Application.get_env(:serviceradar_core_elx, :camera_media_ingress_close_grace_ms, @default_close_grace_ms)
         ),
       tracker:
         Keyword.get(
           opts,
           :tracker,
           Application.get_env(
             :serviceradar_core_elx,
             :camera_media_session_tracker_module,
             CameraMediaSessionTracker
           )
         )
     }}
  end

  @impl true
  def handle_call({:upload_media, _chunks}, _from, %{closed: true} = state) do
    {:reply, {:ok, %Camera.UploadMediaResponse{received: false, message: @closed_message}}, state}
  end

  def handle_call({:heartbeat, _request}, _from, %{closed: true} = state) do
    {:reply, {:ok, %Camera.RelayHeartbeatAck{accepted: false, message: @closed_message}}, state}
  end

  def handle_call({:close_relay_session, _request}, _from, %{closed: true} = state) do
    {:reply, {:ok, %Camera.CloseRelaySessionResponse{closed: true, message: @already_closed_message}}, state}
  end

  def handle_call({:upload_media, []}, _from, state) do
    {:reply, {:error, :empty_upload}, state}
  end

  def handle_call({:upload_media, chunks}, _from, state) do
    case reduce_chunks(state, chunks) do
      {:ok, %{session: session, last_sequence: last_sequence, draining: draining}} ->
        {:reply,
         {:ok,
          %Camera.UploadMediaResponse{
            received: true,
            last_sequence: last_sequence,
            message: upload_message(draining)
          }}, %{state | session: session}}

      {:error, reason, next_state} ->
        {:reply, {:error, reason}, next_state}
    end
  end

  def handle_call({:heartbeat, request}, _from, state) do
    with :ok <- verify_relay_session(state.session, request.relay_session_id, request.media_ingest_id),
         {:ok, session} <- call_tracker_heartbeat(state, request) do
      {:reply,
       {:ok,
        %Camera.RelayHeartbeatAck{
          accepted: true,
          lease_expires_at_unix: session.lease_expires_at_unix,
          message: heartbeat_message(session)
        }}, %{state | session: session}}
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:close_relay_session, request}, _from, state) do
    with :ok <- verify_relay_session(state.session, request.relay_session_id, request.media_ingest_id),
         :ok <-
           state.tracker.close_session(request.relay_session_id, request.media_ingest_id, %{
             reason: request.reason,
             failure_reason: request.failure_reason
           }) do
      {:reply, {:ok, %Camera.CloseRelaySessionResponse{closed: true, message: "core relay session closed"}},
       close_after_grace(state)}
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_info(:lease_expired, state), do: {:noreply, close_after_grace(state)}
  def handle_info(:stop_after_close, state), do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  defp close_after_grace(%{closed: true} = state), do: state

  defp close_after_grace(state) do
    _ = Process.send_after(self(), :stop_after_close, state.close_grace_ms)
    %{state | closed: true}
  end

  defp reduce_chunks(state, chunks) do
    Enum.reduce_while(chunks, {:ok, %{session: state.session, last_sequence: 0, draining: false}}, fn
      %Camera.MediaChunk{} = chunk, {:ok, acc} ->
        case record_chunk(state, acc.session, chunk) do
          {:ok, session} ->
            {:cont,
             {:ok,
              %{
                session: session,
                last_sequence: chunk.sequence,
                draining: acc.draining || draining_session?(session)
              }}}

          {:tracker_unavailable, session} ->
            {:halt,
             {:ok,
              %{
                session: session,
                last_sequence: acc.last_sequence,
                draining: acc.draining || draining_session?(session)
              }}}

          {:error, reason} ->
            {:halt, {:error, reason, state}}
        end

      _other, {:ok, _acc} ->
        {:halt, {:error, :invalid_chunk, state}}
    end)
  end

  defp record_chunk(state, session, chunk) do
    with :ok <- verify_relay_session(session, chunk.relay_session_id, chunk.media_ingest_id),
         :ok <- validate_chunk_size(chunk.payload || <<>>) do
      call_tracker_record_chunk(state, session, chunk)
    end
  end

  defp call_tracker_heartbeat(state, request) do
    state.tracker.heartbeat(request.relay_session_id, request.media_ingest_id, %{
      last_sequence: request.last_sequence,
      sent_bytes: request.sent_bytes
    })
  catch
    :exit, {:timeout, _} ->
      Logger.warning(
        "Camera media ingress tracker heartbeat timed out; keeping session alive " <>
          "relay_session_id=#{request.relay_session_id} media_ingest_id=#{request.media_ingest_id} " <>
          "reason=tracker_heartbeat_timeout"
      )

      {:ok, state.session}

    :exit, reason when reason == :noproc or (is_tuple(reason) and elem(reason, 0) == :noproc) ->
      Logger.warning(
        "Camera media ingress tracker unavailable during heartbeat; keeping session alive " <>
          "relay_session_id=#{request.relay_session_id} media_ingest_id=#{request.media_ingest_id} " <>
          "reason=tracker_heartbeat_noproc"
      )

      {:ok, state.session}
  end

  defp call_tracker_record_chunk(state, session, chunk) do
    attrs =
      maybe_put_camera_utc(
        %{
          sequence: chunk.sequence,
          payload: chunk.payload || <<>>,
          pts: chunk.pts,
          dts: chunk.dts,
          keyframe: chunk.keyframe,
          codec: chunk.codec,
          payload_format: chunk.payload_format,
          track_id: chunk.track_id
        },
        chunk
      )

    state.tracker.record_chunk(chunk.relay_session_id, chunk.media_ingest_id, attrs)
  catch
    :exit, {:timeout, _} ->
      Logger.warning(
        "Camera media ingress tracker record_chunk timed out; keeping session alive " <>
          "relay_session_id=#{chunk.relay_session_id} media_ingest_id=#{chunk.media_ingest_id} " <>
          "reason=tracker_record_chunk_timeout"
      )

      {:tracker_unavailable, session}

    :exit, reason when reason == :noproc or (is_tuple(reason) and elem(reason, 0) == :noproc) ->
      Logger.warning(
        "Camera media ingress tracker unavailable during record_chunk; keeping session alive " <>
          "relay_session_id=#{chunk.relay_session_id} media_ingest_id=#{chunk.media_ingest_id} " <>
          "reason=tracker_record_chunk_noproc"
      )

      {:tracker_unavailable, session}
  end

  defp validate_chunk_size(payload) when byte_size(payload) <= @max_chunk_bytes, do: :ok
  defp validate_chunk_size(_payload), do: {:error, :chunk_too_large}

  defp maybe_put_camera_utc(attrs, %{has_camera_utc: true, camera_utc_usec: utc, camera_utc_uncertainty_usec: unc})
       when is_integer(utc) and is_integer(unc) and unc >= 0 do
    attrs
    |> Map.put(:has_camera_utc, true)
    |> Map.put(:camera_utc_usec, utc)
    |> Map.put(:camera_utc_uncertainty_usec, unc)
  end

  defp maybe_put_camera_utc(attrs, _chunk), do: attrs

  defp verify_relay_session(session, relay_session_id, media_ingest_id) do
    cond do
      session.relay_session_id != relay_session_id -> {:error, :not_found}
      session.media_ingest_id != media_ingest_id -> {:error, :media_ingest_mismatch}
      true -> :ok
    end
  end

  defp heartbeat_message(session) do
    if draining_session?(session) do
      "core heartbeat accepted during relay drain"
    else
      "core heartbeat accepted"
    end
  end

  defp upload_message(true), do: "media chunks accepted during relay drain"
  defp upload_message(false), do: "media chunks accepted by core-elx"

  defp draining_session?(%{status: status}), do: status in [:closing, "closing"]
  defp draining_session?(_session), do: false

  defp via(relay_session_id) do
    {:via, Registry, {ServiceRadarCoreElx.CameraMediaIngressRegistry, relay_session_id}}
  end
end
