defmodule ServiceRadarWebNGWeb.Channels.CameraRelayStreamHandler do
  @moduledoc """
  Browser-facing websocket that streams camera relay session state snapshots.

  This is the session-backed browser contract for camera viewers until the
  Membrane media fan-out path is attached to the same relay session.

  Media starts with everything since the last keyframe, so the browser can show
  it at once. A browser that then plays over WebRTC sends `media:stop`, and the
  socket carries only state from there on. The browser also reports when its
  picture appeared, which is the only measure of a start as the user saw it.

  The socket also carries the viewer's claim on their live camera budget: it
  takes the claim when it connects, renews it while it is open and releases it
  when it ends, so a tab that goes away stops counting. A viewer over budget is
  closed with code 1008 and the reason `live_budget_exhausted`.
  """

  @behaviour WebSock

  alias ServiceRadar.Camera.RelayPlayback
  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.RelaySourceFailure
  alias ServiceRadar.Telemetry
  alias ServiceRadarWebNG.CameraRelayWebRTC
  alias ServiceRadarWebNGWeb.CameraLiveBudget

  require Logger

  @default_poll_interval_ms 1_000
  # A third of the claim's 45 second life, so two failed renewals do not lose it.
  @budget_renew_interval_ms 15_000
  @budget_refusal {1008, "live_budget_exhausted"}
  @media_frame_magic "SRCM"
  @media_frame_version 1
  @media_frame_keyframe_flag 0x01
  @browser_transports ~w(membrane_webrtc websocket_h264_annexb_webcodecs websocket_h264_annexb_jmuxer_mse)
  @slow_start_ms 1_000
  @longest_start_ms 600_000

  @impl true
  def init(options) do
    relay_session_id = Keyword.fetch!(options, :relay_session_id)
    scope = Keyword.fetch!(options, :scope)
    viewer_id = Keyword.get_lazy(options, :viewer_id, &Ecto.UUID.generate/0)

    state = %{
      relay_session_id: relay_session_id,
      viewer_id: viewer_id,
      scope: scope,
      last_snapshot: nil,
      receiving_media?: true,
      pictured: [],
      fetcher:
        Keyword.get(
          options,
          :fetcher,
          fn session_id, ash_opts ->
            RelaySession.get_by_id(session_id, Keyword.put(ash_opts, :not_found_error?, false))
          end
        ),
      poll_interval_ms:
        Keyword.get(
          options,
          :poll_interval_ms,
          Application.get_env(
            :serviceradar_web_ng,
            :camera_relay_browser_stream_poll_interval_ms,
            @default_poll_interval_ms
          )
        ),
      budget_renew_interval_ms: Keyword.get(options, :budget_renew_interval_ms, @budget_renew_interval_ms),
      budget_renew_at: nil
    }

    with {:ok, snapshot} <- current_snapshot(state),
         {:ok, state} <- claim_budget(state, snapshot) do
      :ok = subscribe(relay_session_id)
      :ok = subscribe_viewer(relay_session_id, viewer_id)
      :ok = RelayPubSub.viewer_join(relay_session_id, viewer_id)
      schedule_poll(state.poll_interval_ms)
      {:push, {:text, Jason.encode!(snapshot)}, %{state | last_snapshot: snapshot}}
    else
      {:error, :not_found} ->
        {:stop, :normal, {1008, "relay session not found"}, state}

      {:error, :live_budget_exhausted} ->
        {:stop, :normal, @budget_refusal, state}

      {:error, reason} ->
        Logger.warning("Camera relay websocket init failed",
          relay_session_id: relay_session_id,
          reason: inspect(reason)
        )

        {:stop, :normal, {1011, "failed to load relay session"}, state}
    end
  end

  @impl true
  def handle_in({_data, [opcode: :binary]}, state), do: {:ok, state}

  def handle_in({data, [opcode: :text]}, state) do
    case String.trim(data) do
      "ping" ->
        {:push, {:text, Jason.encode!(%{type: "camera_relay_pong", relay_session_id: state.relay_session_id})}, state}

      "media:stop" ->
        {:ok, stop_media(state)}

      other ->
        {:ok, record_picture(Jason.decode(other), state)}
    end
  end

  @impl true
  def handle_info(:poll, state) do
    with {:ok, snapshot} <- current_snapshot(state),
         snapshot = prefer_snapshot(state.last_snapshot, snapshot),
         {:ok, state} <- renew_budget(state, snapshot) do
      schedule_poll(state.poll_interval_ms)

      cond do
        snapshot == state.last_snapshot ->
          {:ok, state}

        terminal_snapshot?(snapshot) ->
          {:stop, :normal, 1000, [{:text, Jason.encode!(snapshot)}], %{state | last_snapshot: snapshot}}

        true ->
          {:push, {:text, Jason.encode!(snapshot)}, %{state | last_snapshot: snapshot}}
      end
    else
      {:error, :not_found} ->
        {:stop, :normal, {1008, "relay session not found"}, state}

      {:error, :live_budget_exhausted} ->
        {:stop, :normal, @budget_refusal, state}

      {:error, reason} ->
        Logger.warning("Camera relay websocket refresh failed",
          relay_session_id: state.relay_session_id,
          reason: inspect(reason)
        )

        {:stop, :normal, {1011, "failed to refresh relay session"}, state}
    end
  end

  def handle_info({:camera_relay_state, payload}, state) when is_map(payload) do
    snapshot =
      payload
      |> normalize_snapshot(state)
      |> prefer_snapshot(state.last_snapshot)

    cond do
      is_nil(snapshot) ->
        {:ok, state}

      snapshot == state.last_snapshot ->
        {:ok, state}

      terminal_snapshot?(snapshot) ->
        {:stop, :normal, 1000, [{:text, Jason.encode!(snapshot)}], %{state | last_snapshot: snapshot}}

      true ->
        {:push, {:text, Jason.encode!(snapshot)}, %{state | last_snapshot: snapshot}}
    end
  end

  def handle_info({:camera_relay_webrtc_candidate, payload}, state) when is_map(payload) do
    if Map.get(payload, :relay_session_id) == state.relay_session_id do
      message = %{
        type: "webrtc_ice_candidate",
        relay_session_id: state.relay_session_id,
        viewer_session_id: Map.get(payload, :viewer_session_id),
        candidate: Map.get(payload, :candidate),
        ice_gathering_state: Map.get(payload, :ice_gathering_state)
      }

      {:push, {:text, Jason.encode!(message)}, state}
    else
      {:ok, state}
    end
  end

  def handle_info({:camera_relay_webrtc_closed, payload}, state) when is_map(payload) do
    if Map.get(payload, :relay_session_id) == state.relay_session_id do
      message = %{
        type: "camera_relay_webrtc_closed",
        relay_session_id: state.relay_session_id,
        viewer_session_id: Map.get(payload, :viewer_id),
        reason: Map.get(payload, :reason)
      }

      {:push, {:text, Jason.encode!(message)}, state}
    else
      {:ok, state}
    end
  end

  def handle_info({:camera_relay_chunk, payload}, state) when is_map(payload) do
    cond do
      Map.get(payload, :relay_session_id) != state.relay_session_id ->
        {:ok, state}

      Map.get(payload, :payload) in [nil, <<>>] ->
        {:ok, state}

      true ->
        {:push, {:binary, encode_media_frame(payload)}, state}
    end
  end

  def handle_info({:camera_relay_viewer_chunk, _payload}, %{receiving_media?: false} = state), do: {:ok, state}

  def handle_info({:camera_relay_viewer_chunk, payload}, state) when is_map(payload) do
    cond do
      Map.get(payload, :relay_session_id) != state.relay_session_id ->
        {:ok, state}

      Map.get(payload, :viewer_id) != state.viewer_id ->
        {:ok, state}

      Map.get(payload, :payload) in [nil, <<>>] ->
        {:ok, state}

      true ->
        {:push, {:binary, encode_media_frame(payload)}, state}
    end
  end

  def handle_info({:EXIT, _pid, :normal}, state), do: {:ok, state}
  def handle_info({:EXIT, _pid, :shutdown}, state), do: {:ok, state}

  def handle_info(message, state) do
    Logger.debug(
      "Ignoring unexpected camera relay websocket message relay_session_id=#{state.relay_session_id} message=#{inspect(message)}"
    )

    {:ok, state}
  end

  @impl true
  def terminate(reason, state) do
    state = stop_media(state)
    release_budget(state)

    Logger.info("Camera relay websocket closed",
      relay_session_id: state.relay_session_id,
      viewer_id: state.viewer_id,
      reason: inspect(reason)
    )

    :ok
  end

  defp renew_budget(state, snapshot) do
    if System.monotonic_time(:millisecond) >= state.budget_renew_at,
      do: claim_budget(state, snapshot),
      else: {:ok, state}
  end

  # Only a refusal ends the viewer. A claim that could not be written is tried
  # again at the next renewal: a database hiccup must not stop live video.
  defp claim_budget(state, snapshot) do
    renew_at = System.monotonic_time(:millisecond) + state.budget_renew_interval_ms
    state = %{state | budget_renew_at: renew_at}

    if terminal_snapshot?(snapshot) do
      {:ok, state}
    else
      case CameraLiveBudget.hold(state.scope, state.relay_session_id, state.viewer_id) do
        :ok ->
          {:ok, state}

        {:error, :live_budget_exhausted} = refused ->
          refused

        {:error, reason} ->
          Logger.warning("Camera live budget claim failed",
            relay_session_id: state.relay_session_id,
            reason: inspect(reason)
          )

          {:ok, state}
      end
    end
  end

  defp release_budget(state) do
    with {:error, reason} <- CameraLiveBudget.release(state.scope, state.relay_session_id, state.viewer_id) do
      Logger.warning("Camera live budget release failed; the claim expires on its own",
        relay_session_id: state.relay_session_id,
        reason: inspect(reason)
      )
    end
  end

  defp stop_media(%{receiving_media?: false} = state), do: state

  defp stop_media(state) do
    :ok = RelayPubSub.viewer_leave(state.relay_session_id, state.viewer_id)
    %{state | receiving_media?: false}
  end

  # Each transport counts once per socket, so a browser cannot flood the log.
  defp record_picture({:ok, %{"type" => "viewer_picture", "transport" => transport, "elapsed_ms" => elapsed_ms}}, state)
       when transport in @browser_transports and elapsed_ms in 0..@longest_start_ms do
    if transport in state.pictured do
      state
    else
      :ok =
        Telemetry.emit_camera_viewer_start(:picture, elapsed_ms, %{
          transport: transport,
          relay_session_id: state.relay_session_id
        })

      if state.pictured == [] and elapsed_ms > @slow_start_ms do
        Logger.warning(
          "Slow camera picture transport=#{transport} relay_session_id=#{state.relay_session_id} " <>
            "viewer_id=#{state.viewer_id} picture_ms=#{elapsed_ms}"
        )
      end

      %{state | pictured: [transport | state.pictured]}
    end
  end

  defp record_picture(_message, state), do: state

  defp current_snapshot(state) do
    case state.fetcher.(state.relay_session_id, scope: state.scope) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, session} ->
        {:ok, snapshot(session)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp snapshot(session) do
    session
    |> playback_metadata()
    |> Map.merge(%{
      type: "camera_relay_snapshot",
      relay_session_id: session.id,
      camera_source_id: session.camera_source_id,
      stream_profile_id: session.stream_profile_id,
      status: stringify(session.status),
      playback_state: playback_state(session),
      media_ingest_id: session.media_ingest_id,
      viewer_count: Map.get(session, :viewer_count, 0),
      lease_expires_at: iso8601(session.lease_expires_at),
      termination_kind: relay_termination_kind(session),
      close_reason: session.close_reason,
      failure_reason: session.failure_reason,
      updated_at: iso8601(session.updated_at)
    })
    |> put_failure_summary()
  end

  defp playback_metadata(session) when is_map(session) do
    session
    |> Map.merge(CameraRelayWebRTC.metadata(session))
    |> RelayPlayback.browser_metadata()
    |> Map.merge(CameraRelayWebRTC.metadata(session))
  end

  defp playback_metadata(_session) do
    %{}
    |> Map.merge(CameraRelayWebRTC.metadata(%{}))
    |> RelayPlayback.browser_metadata()
    |> Map.merge(CameraRelayWebRTC.metadata(%{}))
  end

  defp playback_state(%{status: status, media_ingest_id: media_ingest_id})
       when status in [:active, "active"] and is_binary(media_ingest_id) and media_ingest_id != "" do
    "ready"
  end

  defp playback_state(%{status: status}) when status in [:requested, :opening, "requested", "opening"], do: "pending"

  defp playback_state(%{status: status}) when status in [:closing, "closing"], do: "closing"
  defp playback_state(%{status: status}) when status in [:closed, "closed"], do: "closed"
  defp playback_state(%{status: status}) when status in [:failed, "failed"], do: "failed"
  defp playback_state(_session), do: "pending"

  defp terminal_snapshot?(%{playback_state: state}), do: state in ["closed", "failed"]

  defp prefer_snapshot(nil, snapshot), do: snapshot
  defp prefer_snapshot(snapshot, nil), do: snapshot

  defp prefer_snapshot(%{relay_session_id: relay_session_id} = current, %{relay_session_id: relay_session_id} = candidate) do
    if snapshot_regresses?(current, candidate) do
      current
    else
      candidate
    end
  end

  defp prefer_snapshot(_current, candidate), do: candidate

  defp snapshot_regresses?(current, candidate) do
    snapshot_state_rank(candidate) < snapshot_state_rank(current)
  end

  defp snapshot_state_rank(%{status: status}) do
    case status do
      value when value in [:requested, "requested"] -> 0
      value when value in [:opening, "opening"] -> 1
      value when value in [:active, "active"] -> 2
      value when value in [:closing, "closing"] -> 3
      value when value in [:closed, "closed"] -> 4
      value when value in [:failed, "failed"] -> 4
      _other -> 0
    end
  end

  defp subscribe(relay_session_id) do
    case RelayPubSub.subscribe(relay_session_id) do
      :ok -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp subscribe_viewer(relay_session_id, viewer_id) do
    case RelayPubSub.subscribe_viewer(relay_session_id, viewer_id) do
      :ok -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp schedule_poll(interval_ms) when is_integer(interval_ms) and interval_ms >= 0 do
    Process.send_after(self(), :poll, interval_ms)
  end

  defp schedule_poll(_interval_ms), do: schedule_poll(@default_poll_interval_ms)

  defp iso8601(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp iso8601(_value), do: nil

  defp stringify(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify(value) when is_binary(value), do: value
  defp stringify(_value), do: "requested"

  defp normalize_snapshot(%{relay_session_id: relay_session_id} = payload, state)
       when relay_session_id == state.relay_session_id do
    payload
    |> RelayPlayback.browser_metadata()
    |> Map.merge(%{
      type: "camera_relay_snapshot",
      relay_session_id: relay_session_id,
      camera_source_id: Map.get(payload, :camera_source_id),
      stream_profile_id: Map.get(payload, :stream_profile_id),
      status: stringify(Map.get(payload, :status)),
      playback_state: stringify(Map.get(payload, :playback_state)),
      media_ingest_id: Map.get(payload, :media_ingest_id),
      viewer_count: Map.get(payload, :viewer_count, 0),
      lease_expires_at: iso8601_from_unix(Map.get(payload, :lease_expires_at_unix)),
      termination_kind: Map.get(payload, :termination_kind),
      close_reason: Map.get(payload, :close_reason),
      failure_reason: Map.get(payload, :failure_reason),
      updated_at: iso8601_from_unix(Map.get(payload, :updated_at_unix))
    })
    |> put_failure_summary()
  end

  defp normalize_snapshot(%{"relay_session_id" => relay_session_id} = payload, state)
       when relay_session_id == state.relay_session_id do
    payload
    |> RelayPlayback.browser_metadata()
    |> Map.merge(%{
      type: "camera_relay_snapshot",
      relay_session_id: relay_session_id,
      camera_source_id: Map.get(payload, "camera_source_id"),
      stream_profile_id: Map.get(payload, "stream_profile_id"),
      status: stringify(Map.get(payload, "status")),
      playback_state: stringify(Map.get(payload, "playback_state")),
      media_ingest_id: Map.get(payload, "media_ingest_id"),
      viewer_count: Map.get(payload, "viewer_count", 0),
      lease_expires_at: iso8601_from_unix(Map.get(payload, "lease_expires_at_unix")),
      termination_kind: Map.get(payload, "termination_kind"),
      close_reason: Map.get(payload, "close_reason"),
      failure_reason: Map.get(payload, "failure_reason"),
      updated_at: iso8601_from_unix(Map.get(payload, "updated_at_unix"))
    })
    |> put_failure_summary()
  end

  defp normalize_snapshot(_payload, _state), do: nil

  # The operator sentence for an agent-reported source failure; nil for any
  # other failure text, which the viewer shows as-is.
  defp put_failure_summary(snapshot),
    do: Map.put(snapshot, :failure_summary, RelaySourceFailure.describe(snapshot.failure_reason))

  defp relay_termination_kind(session) when is_map(session) do
    Map.get(session, :termination_kind) || Map.get(session, "termination_kind")
  end

  defp iso8601_from_unix(value) when is_integer(value), do: value |> DateTime.from_unix!(:second) |> DateTime.to_iso8601()

  defp iso8601_from_unix(_value), do: nil

  defp encode_media_frame(payload) do
    codec = stringify_optional(Map.get(payload, :codec))
    payload_format = stringify_optional(Map.get(payload, :payload_format))
    track_id = stringify_optional(Map.get(payload, :track_id))
    media_payload = Map.get(payload, :payload, <<>>)

    flags =
      if Map.get(payload, :keyframe, false) == true do
        @media_frame_keyframe_flag
      else
        0
      end

    <<
      @media_frame_magic::binary,
      @media_frame_version,
      flags,
      normalize_uint64(Map.get(payload, :sequence))::unsigned-big-64,
      normalize_int64(Map.get(payload, :pts))::signed-big-64,
      normalize_int64(Map.get(payload, :dts))::signed-big-64,
      byte_size(codec)::unsigned-big-16,
      byte_size(payload_format)::unsigned-big-16,
      byte_size(track_id)::unsigned-big-16,
      codec::binary,
      payload_format::binary,
      track_id::binary,
      media_payload::binary
    >>
  end

  defp stringify_optional(nil), do: ""
  defp stringify_optional(value), do: to_string(value)

  defp normalize_uint64(value) when is_integer(value) and value >= 0, do: value
  defp normalize_uint64(_value), do: 0

  defp normalize_int64(value) when is_integer(value), do: value
  defp normalize_int64(_value), do: 0
end
