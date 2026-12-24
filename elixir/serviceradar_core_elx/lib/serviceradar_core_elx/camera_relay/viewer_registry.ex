defmodule ServiceRadarCoreElx.CameraRelay.ViewerRegistry do
  @moduledoc """
  Tracks active browser viewers for each relay session and fans Membrane output
  only to registered viewers.

  Membership changes go through this process, which must stay quick because
  viewers of every camera join through it: closing an idle relay runs in a task.
  The per-chunk path never enters it. Viewers are mirrored into a protected ETS
  table, so fan-out runs in the calling pipeline sink and `viewer_count/1` is a
  table read.

  A relay is closed once its last viewer has been gone for `idle_close_ms`. A
  relay that opened on this node and that no viewer ever joined is closed the
  same way after `first_viewer_ms`, which outlasts a page's open and its
  browser's join: the page that asked for it may have left before joining. The
  close keeps a relay another consumer holds; such a relay is asked again only
  every `first_viewer_ms`.
  """

  use GenServer

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Camera.RelaySessionManager
  alias ServiceRadarCoreElx.CameraMediaSessionTracker
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager

  require Logger

  @default_idle_close_ms 5_000
  @default_first_viewer_ms 60_000
  @viewers_table :camera_relay_viewers
  @task_supervisor ServiceRadarCoreElx.CameraRelay.ViewerRegistry.TaskSupervisor

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Fans one media chunk to the session's websocket viewers, from the calling process."
  def broadcast_chunk(relay_session_id, payload) when is_binary(relay_session_id) and is_map(payload) do
    relay_session_id
    |> media_viewers()
    |> Enum.each(&send_chunk(relay_session_id, &1, payload))
  end

  @doc """
  The viewers that take media from this fan-out, as `{viewer_id, node}`. A
  WebRTC viewer counts as a viewer but gets its media from its own sink.
  """
  def media_viewers(relay_session_id) do
    for {viewer_id, {:websocket, node}} <- viewers(relay_session_id), do: {viewer_id, node}
  end

  @doc "Sends one media chunk to one of `media_viewers/1`."
  def send_chunk(relay_session_id, {viewer_id, node}, payload) do
    :ok =
      RelayPubSub.send_viewer_chunk(
        node,
        relay_session_id,
        viewer_id,
        viewer_chunk(relay_session_id, viewer_id, payload)
      )
  end

  @doc "Starts the wait for the first viewer of a relay that opened on this node. Never blocks."
  def relay_started(relay_session_id) when is_binary(relay_session_id),
    do: GenServer.cast(__MODULE__, {:relay_started, relay_session_id})

  @doc "Current viewer count for a relay session; a table read, never a call."
  def viewer_count(relay_session_id) when is_binary(relay_session_id) do
    relay_session_id |> viewers() |> map_size()
  end

  @doc "Current viewer identities for independent lease renewal; reads ETS."
  def viewer_ids(relay_session_id), do: relay_session_id |> viewers() |> Map.keys()

  defp viewers(relay_session_id) do
    case :ets.lookup(@viewers_table, relay_session_id) do
      [{^relay_session_id, viewers}] -> viewers
      [] -> %{}
    end
  rescue
    # The table is owned by this process; before it starts (or while it
    # restarts) there are no viewers to fan out to.
    ArgumentError -> %{}
  end

  defp viewer_chunk(relay_session_id, viewer_id, payload) do
    %{
      relay_session_id: relay_session_id,
      viewer_id: viewer_id,
      payload: Map.get(payload, :payload, <<>>),
      media_ingest_id: Map.get(payload, :media_ingest_id),
      sequence: Map.get(payload, :sequence),
      pts: Map.get(payload, :pts),
      dts: Map.get(payload, :dts),
      codec: Map.get(payload, :codec),
      payload_format: Map.get(payload, :payload_format),
      track_id: Map.get(payload, :track_id),
      keyframe: Map.get(payload, :keyframe, false) == true
    }
  end

  @impl true
  def init(opts) do
    :ok = RelayPubSub.subscribe_viewer_control()
    _ = :ets.new(@viewers_table, [:named_table, :protected, :set, read_concurrency: true])

    {:ok,
     %{
       viewers: %{},
       close_timers: %{},
       closing: %{},
       unwatched: MapSet.new(),
       first_viewer_ms:
         Keyword.get(
           opts,
           :first_viewer_ms,
           Application.get_env(:serviceradar_core_elx, :camera_relay_first_viewer_ms, @default_first_viewer_ms)
         ),
       idle_close_ms:
         Keyword.get(
           opts,
           :idle_close_ms,
           Application.get_env(:serviceradar_core_elx, :camera_relay_idle_close_ms, @default_idle_close_ms)
         ),
       session_closer:
         Keyword.get(
           opts,
           :session_closer,
           Application.get_env(:serviceradar_core_elx, :camera_relay_session_closer, RelaySessionManager)
         ),
       session_closer_opts:
         Keyword.get(
           opts,
           :session_closer_opts,
           Application.get_env(:serviceradar_core_elx, :camera_relay_session_closer_opts, [])
         ),
       session_tracker:
         Keyword.get(
           opts,
           :session_tracker,
           Application.get_env(:serviceradar_core_elx, :camera_relay_session_tracker, CameraMediaSessionTracker)
         )
     }}
  end

  @impl true
  def handle_cast({:relay_started, relay_session_id}, state) do
    if viewer_count_from_state(state, relay_session_id) == 0 do
      {:noreply, state |> put_unwatched(relay_session_id, true) |> maybe_schedule_idle_close(relay_session_id)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:camera_relay_viewer_join, %{relay_session_id: relay_session_id, viewer_id: viewer_id} = join}, state) do
    updated =
      state
      |> cancel_close_timer(relay_session_id)
      |> put_unwatched(relay_session_id, false)
      |> update_viewers(relay_session_id, &Map.put(&1, viewer_id, media_path(join)))

    if media_path(join) != :webrtc, do: PipelineManager.websocket_viewer_joined(relay_session_id)

    :ok =
      session_tracker(state).sync_viewer_count(
        relay_session_id,
        viewer_count_from_state(updated, relay_session_id)
      )

    {:noreply, updated}
  end

  def handle_info({:camera_relay_viewer_leave, %{relay_session_id: relay_session_id, viewer_id: viewer_id}}, state) do
    updated = update_viewers(state, relay_session_id, &Map.delete(&1, viewer_id))

    :ok =
      session_tracker(state).sync_viewer_count(
        relay_session_id,
        viewer_count_from_state(updated, relay_session_id),
        %{released_viewer_id: viewer_id}
      )

    {:noreply, maybe_schedule_idle_close(updated, relay_session_id)}
  end

  def handle_info({:idle_close_relay, relay_session_id}, state) do
    state = pop_close_timer(state, relay_session_id)

    if viewer_count_from_state(state, relay_session_id) == 0 and
         owns_relay_session?(state, relay_session_id) do
      # The close reaches the database and the agent. Run beside this process:
      # viewers of every other camera join through it.
      task = Task.Supervisor.async_nolink(@task_supervisor, fn -> close_relay_session(state, relay_session_id) end)
      {:noreply, put_in(state, [:closing, task.ref], relay_session_id)}
    else
      {:noreply, put_unwatched(state, relay_session_id, false)}
    end
  end

  def handle_info({ref, result}, %{closing: closing} = state) when is_map_key(closing, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, idle_close_finished(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{closing: closing} = state) when is_map_key(closing, ref) do
    {:noreply, idle_close_finished(state, ref, :retained)}
  end

  defp idle_close_finished(state, ref, result) do
    {relay_session_id, closing} = Map.pop!(state.closing, ref)
    state = %{state | closing: closing}

    if result == :retained,
      do: maybe_schedule_idle_close(state, relay_session_id),
      else: put_unwatched(state, relay_session_id, false)
  end

  defp put_unwatched(state, relay_session_id, true),
    do: Map.update(state, :unwatched, MapSet.new([relay_session_id]), &MapSet.put(&1, relay_session_id))

  defp put_unwatched(state, relay_session_id, false),
    do: Map.update(state, :unwatched, MapSet.new(), &MapSet.delete(&1, relay_session_id))

  defp close_delay(state, relay_session_id) do
    if MapSet.member?(Map.get(state, :unwatched, MapSet.new()), relay_session_id),
      do: Map.get(state, :first_viewer_ms, @default_first_viewer_ms),
      else: state.idle_close_ms
  end

  defp viewers_for(state, relay_session_id) do
    state
    |> Map.get(:viewers, %{})
    |> Map.get(relay_session_id, %{})
  end

  # The join names the node that holds the viewer, so its media goes to that
  # node only instead of to the whole cluster.
  defp media_path(%{transport: "membrane_webrtc"}), do: :webrtc
  defp media_path(join), do: {:websocket, Map.get(join, :node)}

  defp update_viewers(state, relay_session_id, updater) do
    updated_set =
      state
      |> viewers_for(relay_session_id)
      |> updater.()

    viewers =
      if map_size(updated_set) == 0 do
        true = :ets.delete(@viewers_table, relay_session_id)
        Map.delete(state.viewers, relay_session_id)
      else
        true = :ets.insert(@viewers_table, {relay_session_id, updated_set})
        Map.put(state.viewers, relay_session_id, updated_set)
      end

    %{state | viewers: viewers}
  end

  defp viewer_count_from_state(state, relay_session_id) do
    state
    |> viewers_for(relay_session_id)
    |> map_size()
  end

  defp maybe_schedule_idle_close(state, relay_session_id) do
    if viewer_count_from_state(state, relay_session_id) == 0 do
      if Map.has_key?(state.close_timers, relay_session_id) do
        state
      else
        timer_ref =
          Process.send_after(self(), {:idle_close_relay, relay_session_id}, close_delay(state, relay_session_id))

        put_in(state, [:close_timers, relay_session_id], timer_ref)
      end
    else
      cancel_close_timer(state, relay_session_id)
    end
  end

  defp cancel_close_timer(state, relay_session_id) do
    case Map.pop(state.close_timers, relay_session_id) do
      {nil, _timers} ->
        state

      {timer_ref, timers} ->
        _ = Process.cancel_timer(timer_ref)
        %{state | close_timers: timers}
    end
  end

  defp pop_close_timer(state, relay_session_id) do
    {_timer_ref, timers} = Map.pop(state.close_timers, relay_session_id)
    %{state | close_timers: timers}
  end

  defp session_tracker(state), do: Map.get(state, :session_tracker, CameraMediaSessionTracker)

  defp owns_relay_session?(state, relay_session_id) do
    case session_tracker(state).fetch_session(relay_session_id) do
      nil -> false
      {:error, _reason} -> false
      _session -> true
    end
  end

  defp close_relay_session(state, relay_session_id) do
    reason = "viewer idle timeout"
    closer_opts = Keyword.put(state.session_closer_opts, :reason, reason)

    try do
      case state.session_closer.request_close(relay_session_id, closer_opts) do
        {:ok, %{status: status} = session} when status in [:closing, "closing"] ->
          :ok =
            session_tracker(state).mark_closing(relay_session_id, %{
              close_reason: Map.get(session, :close_reason) || reason,
              viewer_count: 0
            })

          :ok

        {:ok, %{status: status}} when status in [:requested, :opening, :active] ->
          :retained

        {:ok, _session} ->
          :ok

        {:error, :not_found} ->
          :ok

        {:error, {:invalid_status, _status}} ->
          :ok

        {:error, _reason} ->
          :retained
      end
    rescue
      error ->
        Logger.warning("Ignored camera relay idle close failure for #{relay_session_id}: #{format_close_error(error)}")

        :retained
    catch
      kind, reason ->
        Logger.warning("Ignored camera relay idle close failure for #{relay_session_id}: #{kind}: #{inspect(reason)}")

        :retained
    end
  end

  defp format_close_error(%{__struct__: module}) do
    module
    |> inspect()
    |> String.trim_leading("Elixir.")
  end
end
