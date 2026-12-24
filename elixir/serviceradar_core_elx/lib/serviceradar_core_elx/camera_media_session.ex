defmodule ServiceRadarCoreElx.CameraMediaSession do
  @moduledoc """
  One live camera relay at the core-elx ingress boundary.

  Every relay owns its process, so its chunks stay ordered and never wait for
  another camera. Database work runs beside it (see
  `ServiceRadarCoreElx.CameraMediaSession.Persistence`), so chunks do not wait
  for that either. The session is published as this process's registry value;
  readers never call the process.

  An agent's heartbeat requests a renewal of the database lease at most once
  per `renew_interval_ms` (5 s), well inside the 30 second lease. The heartbeats between
  are answered from here. A renewal that finds the relay closing starts the
  drain; one that finds it closed, or that fails, is reported to the agent on
  its next upload or heartbeat.

  Two paths end a session without the agent asking:

    * The relay's media pipeline dies. The session moves to `closing`, so
      uploads and heartbeats answer with a drain message and the agent closes
      the relay cleanly instead of receiving an error.
    * Its lease lapses. An agent that vanished never sends a close, so a
      session whose lease expired more than a grace period ago releases its
      pipeline and ingress process, which would otherwise live until the node
      restarts.
  """

  use GenServer, restart: :temporary

  alias ServiceRadar.Camera.RelaySourceFailure
  alias ServiceRadarCoreElx.CameraMediaIngressSession
  alias ServiceRadarCoreElx.CameraMediaSession.Persistence
  alias ServiceRadarCoreElx.CameraMediaSession.Report
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry

  @registry ServiceRadarCoreElx.CameraMediaSession.Registry
  @lease_expired_reason "relay lease expired"
  @pipeline_lost_reason "relay media pipeline stopped"

  @default_timings [
    lease_seconds: 30,
    lease_grace_seconds: 30,
    lease_sweep_interval_ms: 15_000,
    renew_interval_ms: 5_000
  ]

  def registry, do: @registry

  def start_link(attrs) do
    GenServer.start_link(__MODULE__, attrs, name: {:via, Registry, {@registry, attrs.relay_session_id}})
  end

  @impl true
  def init(attrs) do
    timings = Keyword.merge(@default_timings, env(:camera_media_session_timings, []))

    state = %{
      session: nil,
      store: nil,
      persistence_error: nil,
      renewed_at_ms: nil,
      timings: Map.new(timings),
      ingress_notifier: env(:camera_media_ingress_notifier, CameraMediaIngressSession),
      pipeline_manager: env(:camera_relay_pipeline_manager, PipelineManager),
      viewer_registry: env(:camera_relay_viewer_registry, ViewerRegistry)
    }

    viewer_count = current_viewer_count(state, attrs.relay_session_id)
    session = build_session(attrs, viewer_count, state.timings.lease_seconds)
    store = Persistence.new(session.relay_session_id, session.media_ingest_id)
    {:ok, %{state | session: session, store: store}}
  end

  @impl true
  def handle_call(:open, _from, %{session: session} = state) do
    with {:ok, _pipeline} <- state.pipeline_manager.open_session(session),
         {:ok, _persisted_session} <- Persistence.activate(state.store, activation_attrs(state)) do
      Report.log(:info, "Core camera relay opened", session)
      Report.emit(:opened, session)
      :ok = state.viewer_registry.relay_started(session.relay_session_id)
      _ = schedule_lease_check(state)
      {:reply, {:ok, session}, state |> renewed_now() |> publish(session)}
    else
      {:error, reason} ->
        report_failure("Core camera relay open failed", session, reason, "open")
        finish(state, {:error, reason})
    end
  end

  def handle_call({_request, media_ingest_id, _attrs}, _from, %{session: %{media_ingest_id: current}} = state)
      when media_ingest_id != current do
    {:reply, {:error, :media_ingest_mismatch}, state}
  end

  def handle_call({:close_session, _media_ingest_id, attrs}, _from, state), do: close(state, attrs)

  def handle_call(_request, _from, %{persistence_error: reason} = state) when not is_nil(reason) do
    {:reply, {:error, reason}, state}
  end

  def handle_call({:heartbeat, _media_ingest_id, attrs}, _from, %{session: session} = state) do
    updated =
      Map.merge(session, %{
        last_sequence: normalize_uint(Map.get(attrs, :last_sequence, session.last_sequence)),
        sent_bytes: normalize_uint(Map.get(attrs, :sent_bytes, session.sent_bytes)),
        updated_at_unix: now_unix(),
        viewer_count: current_viewer_count(state, session.relay_session_id)
      })

    state = if closing?(session), do: extend_local_lease(state, updated), else: renew_when_due(state, updated)
    {:reply, {:ok, state.session}, state}
  end

  def handle_call({:record_chunk, media_ingest_id, attrs}, _from, %{session: session} = state) do
    payload = Map.get(attrs, :payload, <<>>)

    updated =
      Map.merge(session, %{
        last_sequence: normalize_uint(Map.get(attrs, :sequence, session.last_sequence)),
        sent_bytes: session.sent_bytes + byte_size(payload),
        updated_at_unix: now_unix(),
        viewer_count: current_viewer_count(state, session.relay_session_id)
      })

    case forward_chunk(state, updated, media_ingest_id, attrs, payload) do
      :ok ->
        {:reply, {:ok, updated}, put_session(state, updated)}

      # The pipeline died before its DOWN reached us: drain rather than fail
      # the upload, the same outcome a reported pipeline loss produces.
      {:error, :not_found} ->
        state = mark_pipeline_lost(state, updated, :pipeline_not_found)
        {:reply, {:ok, state.session}, state}

      {:error, reason} ->
        report_failure("Core camera relay chunk forward failed", updated, reason, "record_chunk")
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_cast({:sync_viewer_count, viewer_count, attrs}, %{session: session} = state) do
    viewer_count = normalize_uint(viewer_count)
    updated = Map.merge(session, %{viewer_count: viewer_count, updated_at_unix: now_unix()})

    if viewer_count != session.viewer_count do
      Report.emit(
        :viewer_count_changed,
        updated,
        %{previous_viewer_count: session.viewer_count},
        %{viewer_count: viewer_count}
      )
    end

    store = Persistence.sync_viewers(state.store, viewer_attrs(state, viewer_count), Map.get(attrs, :released_viewer_id))
    {:noreply, publish(%{state | store: store}, updated)}
  end

  def handle_cast({:pipeline_down, reason}, state), do: {:noreply, mark_pipeline_lost(state, state.session, reason)}

  def handle_cast({:mark_closing, attrs}, %{session: session} = state) do
    updated =
      session
      |> Map.merge(%{
        status: "closing",
        updated_at_unix: now_unix(),
        viewer_count: normalize_uint(Map.get(attrs, :viewer_count, session.viewer_count))
      })
      |> put_close_reason(Map.get(attrs, :close_reason))

    Report.log(:info, "Core camera relay closing", updated)
    Report.emit(:closing, updated)
    {:noreply, publish(state, updated)}
  end

  @impl true
  def handle_info(:check_lease, %{session: session, timings: timings} = state) do
    if session.lease_expires_at_unix < now_unix() - timings.lease_grace_seconds do
      expire(state)
    else
      _ = schedule_lease_check(state)
      {:noreply, state}
    end
  end

  def handle_info(message, state) do
    case Persistence.handle_message(state.store, message) do
      :unrelated -> {:noreply, state}
      {:renew, result, store} -> {:noreply, apply_renewal(%{state | store: store}, result)}
      # The viewer leases it renews expire on their own; the next one retries.
      {:sync_viewers, _result, store} -> {:noreply, %{state | store: store}}
    end
  end

  # A crash here must not leave a pipeline that nothing feeds or closes.
  @impl true
  def terminate(reason, _state) when reason in [:normal, :shutdown], do: :ok
  def terminate(_reason, state), do: state.pipeline_manager.close_session(state.session.relay_session_id)

  defp close(%{session: session} = state, attrs) do
    requested_reason = Map.get(attrs, :reason) || Map.get(attrs, :close_reason)
    source_failure = source_failure_reason(session, attrs)

    case persist_close(state.store, requested_reason, source_failure) do
      {:ok, persisted} ->
        closed =
          ended(session, %{
            status: if(source_failure, do: "failed", else: "closed"),
            close_reason: Map.get(persisted, :close_reason, requested_reason),
            failure_reason: Map.get(persisted, :failure_reason, source_failure)
          })

        log_closed(closed, source_failure)
        Report.emit(:closed, closed)
        Report.record_viewer_idle_termination(closed)
        :ok = Report.broadcast_state(closed)
        finish(state, :ok)

      {:error, reason} ->
        report_failure("Core camera relay close failed", session, reason, "close")
        {:reply, {:error, reason}, %{state | store: Persistence.new(session.relay_session_id, session.media_ingest_id)}}
    end
  end

  # Local resources first: the database row may already have been closed by the
  # relay reaper, and may be why the lease lapsed.
  defp expire(%{session: session} = state) do
    closed = ended(session, %{status: "closed", close_reason: @lease_expired_reason})
    release(state)
    _ = state.ingress_notifier.notify_lease_expired(session.relay_session_id)

    Report.log(:warning, "Core camera relay lease expired", closed)
    Report.emit(:closed, closed)
    :ok = Report.broadcast_state(closed)

    _ = Persistence.close(state.store, %{close_reason: @lease_expired_reason, viewer_count: 0})
    {:stop, :normal, state}
  end

  defp finish(state, reply) do
    release(state)
    {:stop, :normal, reply, state}
  end

  # Unregistered before the caller hears back, so a reader that follows the
  # reply finds no session and the relay can be opened again at once.
  defp release(%{session: session} = state) do
    _ = state.pipeline_manager.close_session(session.relay_session_id)
    :ok = Registry.unregister(@registry, session.relay_session_id)
  end

  defp renew_when_due(state, updated) do
    if now_ms() - state.renewed_at_ms >= state.timings.renew_interval_ms do
      store = Persistence.renew(state.store, viewer_attrs(state, updated.viewer_count))
      state |> renewed_now() |> Map.put(:store, store) |> put_session(updated)
    else
      put_session(state, updated)
    end
  end

  # A closing relay renews nothing in the database, but it stays here until the
  # agent has drained it.
  defp extend_local_lease(state, updated) do
    publish(state, %{updated | lease_expires_at_unix: now_unix() + state.timings.lease_seconds})
  end

  defp apply_renewal(%{session: session} = state, {:ok, persisted}) do
    session = %{session | lease_expires_at_unix: now_unix() + state.timings.lease_seconds}

    if closing?(persisted) and not closing?(session) do
      publish(state, put_close_reason(%{session | status: "closing"}, Map.get(persisted, :close_reason)))
    else
      publish(state, session)
    end
  end

  defp apply_renewal(%{session: session} = state, {:error, {:invalid_status, status}})
       when status in [:closing, "closing"] do
    publish(state, %{session | status: "closing"})
  end

  defp apply_renewal(state, {:error, {:invalid_status, status}}) when status in [:closed, "closed"] do
    %{state | persistence_error: :relay_closed}
  end

  defp apply_renewal(%{session: session} = state, {:error, reason}) do
    report_failure("Core camera relay heartbeat failed", session, reason, "heartbeat")
    %{state | persistence_error: reason}
  end

  defp forward_chunk(state, session, media_ingest_id, attrs, payload) do
    if closing?(session) do
      :ok
    else
      chunk =
        maybe_put_camera_utc(
          %{
            media_ingest_id: media_ingest_id,
            sequence: session.last_sequence,
            pts: Map.get(attrs, :pts),
            dts: Map.get(attrs, :dts),
            codec: optional_string(attrs, :codec),
            payload_format: optional_string(attrs, :payload_format),
            track_id: optional_string(attrs, :track_id),
            keyframe: Map.get(attrs, :keyframe, false) == true,
            payload: payload
          },
          attrs
        )

      state.pipeline_manager.record_chunk(session.relay_session_id, chunk)
    end
  end

  defp maybe_put_camera_utc(chunk, %{camera_utc_usec: utc, camera_utc_uncertainty_usec: unc} = attrs)
       when is_integer(utc) and is_integer(unc) and unc >= 0 do
    if Map.get(attrs, :has_camera_utc, true) == true do
      chunk
      |> Map.put(:camera_utc_usec, utc)
      |> Map.put(:camera_utc_uncertainty_usec, unc)
    else
      chunk
    end
  end

  defp maybe_put_camera_utc(chunk, _attrs), do: chunk

  defp mark_pipeline_lost(state, session, reason) do
    if closing?(session) do
      state
    else
      updated =
        Map.merge(session, %{
          status: "closing",
          close_reason: @pipeline_lost_reason,
          failure_reason: inspect(reason),
          updated_at_unix: now_unix()
        })

      report_failure("Core camera relay media pipeline lost; draining", updated, reason, "pipeline")
      publish(state, updated)
    end
  end

  # The agent reports why its camera source failed. That is edge input: only a
  # validated, sanitized reason is stored, and a malformed one is dropped.
  defp source_failure_reason(session, attrs) do
    case RelaySourceFailure.normalize(Map.get(attrs, :failure_reason)) do
      {:ok, reason} ->
        reason

      :none ->
        nil

      {:error, error} ->
        Report.log(:warning, "Core camera relay discarded a malformed source failure reason", session, %{error: error})
        nil
    end
  end

  defp persist_close(store, close_reason, nil) do
    Persistence.close(store, %{close_reason: close_reason, viewer_count: 0})
  end

  defp persist_close(store, close_reason, failure_reason) do
    Persistence.fail(store, %{close_reason: close_reason, failure_reason: failure_reason, viewer_count: 0})
  end

  # A source failure is the one close an operator has to act on, so it is the
  # one logged as a warning, with the agent's classification and detail.
  defp log_closed(session, nil), do: Report.log(:info, "Core camera relay closed", session)

  defp log_closed(session, _source_failure) do
    Report.log(:warning, "Core camera relay source failed", session)
    Report.record_failure(session, %{stage: "source"})
  end

  defp report_failure(message, session, reason, stage) do
    Report.log(:warning, message, session, %{reason: inspect(reason)})
    Report.emit(:failed, session, %{reason: inspect(reason), stage: stage})
    Report.record_failure(session, %{reason: inspect(reason), stage: stage})
  end

  defp publish(state, session) do
    state = put_session(state, session)
    :ok = Report.broadcast_state(session)
    state
  end

  defp put_session(state, session) do
    {_new, _old} = Registry.update_value(@registry, session.relay_session_id, fn _previous -> session end)
    %{state | session: session}
  end

  defp build_session(attrs, viewer_count, lease_seconds) do
    now = now_unix()

    %{
      relay_session_id: attrs.relay_session_id,
      media_ingest_id: present_string(attrs, :media_ingest_id) || random_id("core-media"),
      agent_id: required_string!(attrs, :agent_id),
      gateway_id: required_string!(attrs, :gateway_id),
      camera_source_id: required_string!(attrs, :camera_source_id),
      stream_profile_id: required_string!(attrs, :stream_profile_id),
      source_incarnation_id: Map.get(attrs, :source_incarnation_id),
      codec_hint: optional_string(attrs, :codec_hint),
      container_hint: optional_string(attrs, :container_hint),
      status: "active",
      close_reason: nil,
      failure_reason: nil,
      viewer_count: viewer_count,
      last_sequence: 0,
      sent_bytes: 0,
      created_at_unix: now,
      updated_at_unix: now,
      lease_expires_at_unix: now + lease_seconds
    }
  end

  defp activation_attrs(%{session: session} = state) do
    session
    |> Map.take([:agent_id, :gateway_id, :camera_source_id, :stream_profile_id, :source_incarnation_id])
    |> Map.merge(viewer_attrs(state, session.viewer_count))
  end

  defp viewer_attrs(state, viewer_count) do
    %{viewer_count: viewer_count, viewer_ids: current_viewer_ids(state, state.session.relay_session_id)}
  end

  defp ended(session, changes) do
    session
    |> Map.merge(%{viewer_count: 0, updated_at_unix: now_unix()})
    |> Map.merge(changes)
  end

  defp closing?(%{status: status}), do: status in [:closing, "closing"]
  defp closing?(_session), do: false

  defp put_close_reason(session, reason) do
    case reason |> to_string() |> String.trim() do
      "" -> session
      reason -> %{session | close_reason: reason}
    end
  end

  # A table read in ViewerRegistry, for every chunk. A source that raises or
  # exits must not take the relay down with it.
  defp current_viewer_ids(state, relay_session_id) do
    state.viewer_registry.viewer_ids(relay_session_id)
  rescue
    _error -> []
  catch
    :exit, _reason -> []
  end

  defp current_viewer_count(state, relay_session_id) do
    state.viewer_registry.viewer_count(relay_session_id)
  rescue
    _error -> 0
  catch
    :exit, _reason -> 0
  end

  defp schedule_lease_check(state), do: Process.send_after(self(), :check_lease, state.timings.lease_sweep_interval_ms)

  defp renewed_now(state), do: %{state | renewed_at_ms: now_ms()}
  defp now_ms, do: System.monotonic_time(:millisecond)
  defp now_unix, do: System.os_time(:second)
  defp env(key, default), do: Application.get_env(:serviceradar_core_elx, key, default)

  defp random_id(prefix), do: "#{prefix}-#{8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)}"

  defp required_string!(attrs, key), do: present_string(attrs, key) || raise(ArgumentError, "#{key} is required")

  defp optional_string(attrs, key), do: attrs |> Map.get(key, "") |> to_string() |> String.trim()

  defp present_string(attrs, key) do
    case optional_string(attrs, key) do
      "" -> nil
      value -> value
    end
  end

  defp normalize_uint(value) when is_integer(value) and value >= 0, do: value
  defp normalize_uint(_value), do: 0
end
