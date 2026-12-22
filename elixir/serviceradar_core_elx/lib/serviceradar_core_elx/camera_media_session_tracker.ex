defmodule ServiceRadarCoreElx.CameraMediaSessionTracker do
  @moduledoc """
  Tracks authoritative camera relay sessions at the core-elx ingress boundary.

  Two paths end a session without the agent asking:

    * The relay's media pipeline dies (`pipeline_down/2`, or a chunk forward
      that finds no pipeline). The session moves to `closing`, so uploads and
      heartbeats answer with a drain message and the agent closes the relay
      cleanly instead of receiving an error.
    * Its lease lapses. Agents renew the lease with every heartbeat; an agent
      that vanished (crash, network loss, a dropped gateway connection) never
      sends a close. A periodic sweep closes sessions whose lease expired more
      than a grace period ago and releases their pipeline and ingress process,
      which would otherwise live until the node restarts.
  """

  use GenServer

  alias ServiceRadar.Camera.RelayHealthEventRouter
  alias ServiceRadar.Camera.RelayPlayback
  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Camera.RelaySessionLifecycle
  alias ServiceRadar.Camera.RelaySourceFailure
  alias ServiceRadar.Camera.RelayTermination
  alias ServiceRadar.Telemetry
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry

  require Logger

  @default_lease_seconds 30
  @default_lease_sweep_interval_ms 15_000
  @default_lease_grace_seconds 30
  @lease_expired_reason "relay lease expired"
  @pipeline_lost_reason "relay media pipeline stopped"

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def open_session(attrs) when is_map(attrs) do
    GenServer.call(__MODULE__, {:open_session, attrs})
  end

  def heartbeat(relay_session_id, media_ingest_id, attrs \\ %{}) do
    GenServer.call(__MODULE__, {:heartbeat, relay_session_id, media_ingest_id, attrs})
  end

  def record_chunk(relay_session_id, media_ingest_id, attrs) when is_map(attrs) do
    GenServer.call(__MODULE__, {:record_chunk, relay_session_id, media_ingest_id, attrs})
  end

  def mark_closing(relay_session_id, attrs \\ %{}) when is_binary(relay_session_id) and is_map(attrs) do
    GenServer.cast(__MODULE__, {:mark_closing, relay_session_id, attrs})
  end

  def sync_viewer_count(relay_session_id, viewer_count, attrs \\ %{}) when is_binary(relay_session_id) do
    GenServer.cast(__MODULE__, {:sync_viewer_count, relay_session_id, viewer_count, attrs})
  end

  @doc """
  Reports that the relay's media pipeline stopped. The session starts
  draining so the agent closes it.
  """
  def pipeline_down(relay_session_id, reason) when is_binary(relay_session_id) do
    GenServer.cast(__MODULE__, {:pipeline_down, relay_session_id, reason})
  end

  def fetch_session(relay_session_id) when is_binary(relay_session_id) do
    GenServer.call(__MODULE__, {:fetch_session, relay_session_id})
  end

  def close_session(relay_session_id, media_ingest_id, attrs \\ %{}) do
    GenServer.call(__MODULE__, {:close_session, relay_session_id, media_ingest_id, attrs})
  end

  @impl true
  def init(opts) do
    lease_sweep_interval_ms = Keyword.get(opts, :lease_sweep_interval_ms, @default_lease_sweep_interval_ms)
    _ = schedule_lease_sweep(lease_sweep_interval_ms)

    {:ok,
     %{
       sessions: %{},
       lease_sweep_interval_ms: lease_sweep_interval_ms,
       lease_grace_seconds: Keyword.get(opts, :lease_grace_seconds, @default_lease_grace_seconds),
       ingress_notifier:
         Keyword.get(
           opts,
           :ingress_notifier,
           Application.get_env(
             :serviceradar_core_elx,
             :camera_media_ingress_notifier,
             ServiceRadarCoreElx.CameraMediaIngressSession
           )
         ),
       sync_module:
         Keyword.get(
           opts,
           :sync_module,
           Application.get_env(
             :serviceradar_core_elx,
             :camera_relay_session_lifecycle,
             RelaySessionLifecycle
           )
         ),
       sync_opts:
         Keyword.get(
           opts,
           :sync_opts,
           Application.get_env(:serviceradar_core_elx, :camera_relay_session_lifecycle_opts, [])
         ),
       pipeline_manager:
         Keyword.get(
           opts,
           :pipeline_manager,
           Application.get_env(:serviceradar_core_elx, :camera_relay_pipeline_manager, PipelineManager)
         ),
       viewer_registry:
         Keyword.get(
           opts,
           :viewer_registry,
           Application.get_env(:serviceradar_core_elx, :camera_relay_viewer_registry, ViewerRegistry)
         )
     }}
  end

  @impl true
  def handle_call({:open_session, attrs}, _from, state) do
    relay_session_id = required_string!(attrs, :relay_session_id)

    case Map.get(state.sessions, relay_session_id) do
      nil ->
        session =
          build_session(Map.put(attrs, :viewer_count, current_viewer_count(state, relay_session_id)))

        with {:ok, _pipeline} <- pipeline_manager(state).open_session(session),
             {:ok, _persisted_session} <-
               sync_module(state).activate_session(
                 session.relay_session_id,
                 session.media_ingest_id,
                 session
                 |> Map.take([:agent_id, :gateway_id, :camera_source_id, :stream_profile_id, :source_incarnation_id])
                 |> Map.merge(%{
                   viewer_count: session.viewer_count,
                   viewer_ids: current_viewer_ids(state, relay_session_id)
                 }),
                 sync_opts(state)
               ) do
          log_session(:info, "Core camera relay opened", session)
          emit_session_event(:opened, session)
          :ok = RelayPubSub.broadcast_state(relay_session_id, relay_state_payload(session))
          {:reply, {:ok, session}, put_in(state, [:sessions, relay_session_id], session)}
        else
          {:error, reason} ->
            _ = pipeline_manager(state).close_session(session.relay_session_id)
            log_session(:warning, "Core camera relay open failed", session, %{reason: inspect(reason)})
            emit_session_event(:failed, session, %{reason: inspect(reason), stage: "open"})
            maybe_record_session_failure(session, %{reason: inspect(reason), stage: "open"})
            {:reply, {:error, reason}, state}
        end

      _existing ->
        {:reply, {:error, :already_exists}, state}
    end
  end

  def handle_call({:heartbeat, relay_session_id, media_ingest_id, attrs}, _from, state) do
    case fetch_and_verify_session(state, relay_session_id, media_ingest_id) do
      {:ok, session} ->
        updated =
          Map.merge(session, %{
            last_sequence: normalize_uint(Map.get(attrs, :last_sequence, session.last_sequence)),
            sent_bytes: normalize_uint(Map.get(attrs, :sent_bytes, session.sent_bytes)),
            updated_at_unix: now_unix(),
            lease_expires_at_unix: lease_expiry_unix(),
            viewer_count: current_viewer_count(state, relay_session_id)
          })

        persist_heartbeat(state, relay_session_id, media_ingest_id, session, updated)

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:record_chunk, relay_session_id, media_ingest_id, attrs}, _from, state) do
    case fetch_and_verify_session(state, relay_session_id, media_ingest_id) do
      {:ok, session} ->
        payload = Map.get(attrs, :payload, <<>>)

        updated =
          Map.merge(session, %{
            last_sequence: normalize_uint(Map.get(attrs, :sequence, session.last_sequence)),
            sent_bytes: session.sent_bytes + byte_size(payload),
            updated_at_unix: now_unix(),
            viewer_count: current_viewer_count(state, relay_session_id)
          })

        record_pipeline_chunk(state, relay_session_id, media_ingest_id, attrs, session, updated, payload)

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:close_session, relay_session_id, media_ingest_id, attrs}, _from, state) do
    case fetch_and_verify_session(state, relay_session_id, media_ingest_id) do
      {:ok, session} -> close_tracked_session(state, session, media_ingest_id, attrs)
      error -> {:reply, error, state}
    end
  end

  def handle_call({:fetch_session, relay_session_id}, _from, state) do
    {:reply, Map.get(state.sessions, relay_session_id), state}
  end

  @impl true
  def handle_cast({:sync_viewer_count, relay_session_id, viewer_count, attrs}, state) do
    case Map.get(state.sessions, relay_session_id) do
      nil ->
        {:noreply, state}

      session ->
        normalized_viewer_count = normalize_uint(viewer_count)

        updated =
          Map.merge(session, %{
            viewer_count: normalized_viewer_count,
            updated_at_unix: now_unix()
          })

        if normalized_viewer_count != session.viewer_count do
          emit_session_event(
            :viewer_count_changed,
            updated,
            %{previous_viewer_count: session.viewer_count},
            %{viewer_count: normalized_viewer_count}
          )
        end

        _ =
          sync_module(state).heartbeat_session(
            relay_session_id,
            session.media_ingest_id,
            %{
              renew_ingest?: false,
              viewer_ids: current_viewer_ids(state, relay_session_id),
              released_viewer_id: Map.get(attrs, :released_viewer_id),
              viewer_count: normalized_viewer_count
            },
            sync_opts(state)
          )

        :ok = RelayPubSub.broadcast_state(relay_session_id, relay_state_payload(updated))

        {:noreply, put_in(state, [:sessions, relay_session_id], updated)}
    end
  end

  def handle_cast({:pipeline_down, relay_session_id, reason}, state) do
    case Map.get(state.sessions, relay_session_id) do
      nil -> {:noreply, state}
      session -> {:noreply, mark_pipeline_lost(state, session, reason)}
    end
  end

  def handle_cast({:mark_closing, relay_session_id, attrs}, state) do
    case Map.get(state.sessions, relay_session_id) do
      nil ->
        {:noreply, state}

      session ->
        updated =
          session
          |> Map.put(:status, "closing")
          |> Map.put(:updated_at_unix, now_unix())
          |> put_optional_reason(:close_reason, Map.get(attrs, :close_reason))
          |> Map.put(:viewer_count, normalize_uint(Map.get(attrs, :viewer_count, session.viewer_count)))

        log_session(:info, "Core camera relay closing", updated)
        emit_session_event(:closing, updated)
        :ok = RelayPubSub.broadcast_state(relay_session_id, relay_state_payload(updated))

        {:noreply, put_in(state, [:sessions, relay_session_id], updated)}
    end
  end

  @impl true
  def handle_info(:sweep_expired_leases, state) do
    cutoff = now_unix() - state.lease_grace_seconds

    expired =
      Enum.filter(state.sessions, fn {_relay_session_id, session} ->
        is_integer(session.lease_expires_at_unix) and session.lease_expires_at_unix < cutoff
      end)

    state = Enum.reduce(expired, state, fn {_relay_session_id, session}, acc -> expire_session(acc, session) end)

    _ = schedule_lease_sweep(state.lease_sweep_interval_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Best effort throughout: the database row may already have been closed by
  # the relay reaper, and the local entry, pipeline and ingress process must
  # be released regardless.
  defp expire_session(state, session) do
    relay_session_id = session.relay_session_id

    _ =
      sync_module(state).close_session(
        relay_session_id,
        session.media_ingest_id,
        %{close_reason: @lease_expired_reason, viewer_count: 0},
        sync_opts(state)
      )

    _ = pipeline_manager(state).close_session(relay_session_id)
    _ = state.ingress_notifier.notify_lease_expired(relay_session_id)

    closed_session =
      session
      |> Map.put(:status, "closed")
      |> Map.put(:viewer_count, 0)
      |> Map.put(:close_reason, @lease_expired_reason)
      |> Map.put(:updated_at_unix, now_unix())

    log_session(:warning, "Core camera relay lease expired", closed_session)
    emit_session_event(:closed, closed_session)
    :ok = RelayPubSub.broadcast_state(relay_session_id, relay_state_payload(closed_session))

    update_in(state, [:sessions], &Map.delete(&1, relay_session_id))
  end

  defp schedule_lease_sweep(interval_ms) when is_integer(interval_ms) and interval_ms > 0 do
    Process.send_after(self(), :sweep_expired_leases, interval_ms)
  end

  defp schedule_lease_sweep(_disabled), do: nil

  defp mark_pipeline_lost(state, session, reason) do
    if closing_session?(session) do
      state
    else
      updated =
        session
        |> Map.put(:status, "closing")
        |> Map.put(:close_reason, @pipeline_lost_reason)
        |> Map.put(:failure_reason, inspect(reason))
        |> Map.put(:updated_at_unix, now_unix())

      log_session(:warning, "Core camera relay media pipeline lost; draining", updated)
      emit_session_event(:failed, updated, %{reason: inspect(reason), stage: "pipeline"})
      maybe_record_session_failure(updated, %{reason: inspect(reason), stage: "pipeline"})
      :ok = RelayPubSub.broadcast_state(updated.relay_session_id, relay_state_payload(updated))

      put_in(state, [:sessions, updated.relay_session_id], updated)
    end
  end

  defp build_session(attrs) do
    now = now_unix()

    %{
      relay_session_id: required_string!(attrs, :relay_session_id),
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
      viewer_count: normalize_uint(Map.get(attrs, :viewer_count)),
      last_sequence: 0,
      sent_bytes: 0,
      created_at_unix: now,
      updated_at_unix: now,
      lease_expires_at_unix: lease_expiry_unix()
    }
  end

  defp fetch_and_verify_session(state, relay_session_id, media_ingest_id) do
    case Map.get(state.sessions, relay_session_id) do
      nil ->
        {:error, :not_found}

      %{media_ingest_id: ^media_ingest_id} = session ->
        {:ok, session}

      _session ->
        {:error, :media_ingest_mismatch}
    end
  end

  defp sync_module(state), do: state.sync_module
  defp sync_opts(state), do: state.sync_opts
  defp pipeline_manager(state), do: state.pipeline_manager
  defp viewer_registry(state), do: state.viewer_registry

  defp persist_heartbeat(state, relay_session_id, media_ingest_id, session, updated) do
    if closing_session?(session) do
      persist_local_heartbeat(state, relay_session_id, updated)
    else
      sync_heartbeat(state, relay_session_id, media_ingest_id, updated)
    end
  end

  defp persist_local_heartbeat(state, relay_session_id, updated) do
    :ok = RelayPubSub.broadcast_state(relay_session_id, relay_state_payload(updated))
    {:reply, {:ok, updated}, put_in(state, [:sessions, relay_session_id], updated)}
  end

  defp sync_heartbeat(state, relay_session_id, media_ingest_id, updated) do
    case sync_module(state).heartbeat_session(
           relay_session_id,
           media_ingest_id,
           %{
             renew_ingest?: true,
             viewer_ids: current_viewer_ids(state, relay_session_id),
             viewer_count: updated.viewer_count
           },
           sync_opts(state)
         ) do
      {:ok, persisted_session} ->
        next_updated =
          if closing_session?(persisted_session) do
            updated
            |> Map.put(:status, "closing")
            |> put_optional_reason(
              :close_reason,
              persisted_value(persisted_session, :close_reason, Map.get(updated, :close_reason))
            )
          else
            updated
          end

        persist_local_heartbeat(state, relay_session_id, next_updated)

      {:error, {:invalid_status, status}} when status in [:closing, "closing"] ->
        persist_local_heartbeat(state, relay_session_id, Map.put(updated, :status, "closing"))

      {:error, {:invalid_status, status}} when status in [:closed, "closed"] ->
        {:reply, {:error, :relay_closed}, state}

      {:error, reason} ->
        log_session(:warning, "Core camera relay heartbeat failed", updated, %{reason: inspect(reason)})
        emit_session_event(:failed, updated, %{reason: inspect(reason), stage: "heartbeat"})
        maybe_record_session_failure(updated, %{reason: inspect(reason), stage: "heartbeat"})
        {:reply, {:error, reason}, state}
    end
  end

  defp record_pipeline_chunk(state, relay_session_id, media_ingest_id, attrs, session, updated, payload) do
    if closing_session?(session) do
      {:reply, {:ok, updated}, put_in(state, [:sessions, relay_session_id], updated)}
    else
      do_record_pipeline_chunk(state, relay_session_id, media_ingest_id, attrs, updated, payload)
    end
  end

  defp do_record_pipeline_chunk(state, relay_session_id, media_ingest_id, attrs, updated, payload) do
    chunk =
      maybe_put_camera_utc(
        %{
          media_ingest_id: media_ingest_id,
          sequence: updated.last_sequence,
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

    case pipeline_manager(state).record_chunk(relay_session_id, chunk) do
      :ok ->
        {:reply, {:ok, updated}, put_in(state, [:sessions, relay_session_id], updated)}

      # The pipeline died before its DOWN reached us: drain rather than fail
      # the upload, the same outcome pipeline_down/2 produces.
      {:error, :not_found} ->
        next_state = mark_pipeline_lost(state, updated, :pipeline_not_found)
        {:reply, {:ok, get_in(next_state, [:sessions, relay_session_id])}, next_state}

      {:error, reason} ->
        log_session(:warning, "Core camera relay chunk forward failed", updated, %{reason: inspect(reason)})
        emit_session_event(:failed, updated, %{reason: inspect(reason), stage: "record_chunk"})
        maybe_record_session_failure(updated, %{reason: inspect(reason), stage: "record_chunk"})
        {:reply, {:error, reason}, state}
    end
  end

  defp now_unix, do: System.os_time(:second)
  defp lease_expiry_unix, do: now_unix() + @default_lease_seconds

  defp random_id(prefix) do
    suffix =
      8
      |> :crypto.strong_rand_bytes()
      |> Base.encode16(case: :lower)

    "#{prefix}-#{suffix}"
  end

  defp required_string!(attrs, key) do
    case optional_string(attrs, key) do
      "" -> raise ArgumentError, "#{key} is required"
      value -> value
    end
  end

  defp optional_string(attrs, key) do
    attrs
    |> Map.get(key, "")
    |> to_string()
    |> String.trim()
  end

  defp present_string(attrs, key) do
    case optional_string(attrs, key) do
      "" -> nil
      value -> value
    end
  end

  defp normalize_uint(value) when is_integer(value) and value >= 0, do: value
  defp normalize_uint(_value), do: 0

  defp closing_session?(%{status: status}), do: status in [:closing, "closing"]
  defp closing_session?(_session), do: false

  defp close_tracked_session(state, session, media_ingest_id, attrs) do
    relay_session_id = session.relay_session_id
    requested_close_reason = Map.get(attrs, :reason) || Map.get(attrs, :close_reason)
    source_failure = source_failure_reason(session, attrs)

    case finish_persisted_session(state, relay_session_id, media_ingest_id, requested_close_reason, source_failure) do
      {:ok, persisted_session} ->
        _ = pipeline_manager(state).close_session(relay_session_id)

        closed_session =
          session
          |> Map.put(:status, if(source_failure, do: "failed", else: "closed"))
          |> Map.put(:media_ingest_id, media_ingest_id)
          |> Map.put(:viewer_count, 0)
          |> Map.put(:close_reason, persisted_value(persisted_session, :close_reason, requested_close_reason))
          |> Map.put(:failure_reason, persisted_value(persisted_session, :failure_reason, source_failure))
          |> Map.put(:updated_at_unix, now_unix())

        log_closed_session(closed_session, source_failure)
        emit_session_event(:closed, closed_session)
        maybe_record_viewer_idle_termination(closed_session)

        :ok = RelayPubSub.broadcast_state(relay_session_id, relay_state_payload(closed_session))

        {:reply, :ok, update_in(state, [:sessions], &Map.delete(&1, relay_session_id))}

      {:error, reason} ->
        log_session(:warning, "Core camera relay close failed", session, %{reason: inspect(reason)})
        emit_session_event(:failed, session, %{reason: inspect(reason), stage: "close"})
        maybe_record_session_failure(session, %{reason: inspect(reason), stage: "close"})
        {:reply, {:error, reason}, state}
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
        log_session(:warning, "Core camera relay discarded a malformed source failure reason", session, %{
          error: error
        })

        nil
    end
  end

  defp finish_persisted_session(state, relay_session_id, media_ingest_id, close_reason, nil) do
    sync_module(state).close_session(
      relay_session_id,
      media_ingest_id,
      %{close_reason: close_reason, viewer_count: 0},
      sync_opts(state)
    )
  end

  defp finish_persisted_session(state, relay_session_id, media_ingest_id, close_reason, failure_reason) do
    sync_module(state).fail_session(
      relay_session_id,
      media_ingest_id,
      %{close_reason: close_reason, failure_reason: failure_reason, viewer_count: 0},
      sync_opts(state)
    )
  end

  # A source failure is the one close an operator has to act on, so it is the
  # one logged as a warning, with the agent's classification and detail.
  defp log_closed_session(session, nil), do: log_session(:info, "Core camera relay closed", session)

  defp log_closed_session(session, _source_failure) do
    log_session(:warning, "Core camera relay source failed", session)
    maybe_record_session_failure(session, %{stage: "source"})
  end

  defp put_optional_reason(session, _key, nil), do: session

  defp put_optional_reason(session, key, value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: session, else: Map.put(session, key, trimmed)
  end

  defp put_optional_reason(session, key, value), do: Map.put(session, key, to_string(value))

  defp persisted_value(%{} = session, key, default) do
    Map.get(session, key, default)
  end

  defp persisted_value(_session, _key, default), do: default

  defp emit_session_event(event, session, extra_metadata \\ %{}, measurements \\ %{}) do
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

  defp maybe_record_session_failure(session, extra_metadata) do
    session
    |> session_metadata()
    |> Map.merge(extra_metadata)
    |> RelayHealthEventRouter.record_session_failure()
    |> case do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Failed to record relay health session failure event: #{inspect(reason)}")
    end
  end

  defp maybe_record_viewer_idle_termination(session) do
    if RelayTermination.kind_string(session) == "viewer_idle" do
      session
      |> session_metadata()
      |> RelayHealthEventRouter.record_viewer_idle_termination()
      |> case do
        :ok -> :ok
        {:error, reason} -> Logger.warning("Failed to record relay viewer idle health event: #{inspect(reason)}")
      end
    else
      :ok
    end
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

  defp log_session(level, message, session, extra \\ %{}) do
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

  # Called for every chunk inside this tracker's handle_call. The viewer count
  # is a table read in ViewerRegistry; still, a source that raises or exits
  # must not take the tracker (and every relay session it holds) down with it.
  defp current_viewer_ids(state, relay_session_id) do
    viewer_registry(state).viewer_ids(relay_session_id)
  rescue
    _error -> []
  catch
    :exit, _reason -> []
  end

  defp current_viewer_count(state, relay_session_id) do
    viewer_registry(state).viewer_count(relay_session_id)
  rescue
    _error -> 0
  catch
    :exit, _reason -> 0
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
end
