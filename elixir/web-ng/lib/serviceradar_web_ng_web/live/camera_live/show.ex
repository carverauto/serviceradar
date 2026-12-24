defmodule ServiceRadarWebNGWeb.CameraLive.Show do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.CameraAccess
  alias ServiceRadarWebNGWeb.CameraAccessRecheck
  alias ServiceRadarWebNGWeb.CameraLive.LifecycleComponents
  alias ServiceRadarWebNGWeb.CameraMultiview
  alias ServiceRadarWebNGWeb.CameraRelayRecovery
  alias ServiceRadarWebNGWeb.CameraSensorComponents
  alias ServiceRadarWebNGWeb.CameraStillComponents
  alias ServiceRadarWebNGWeb.LogLive.EventSummary

  require Logger

  @recording_settings_permissions [
    "settings.recording.view",
    "settings.recording.manage",
    "settings.recording.operate"
  ]

  @impl true
  def mount(%{"camera_source_id" => camera_source_id}, _session, socket) do
    socket =
      socket
      |> assign(:camera_source_id, camera_source_id)
      |> assign(:page_title, "Vantage")
      |> assign(:current_path, "/cameras/#{camera_source_id}")
      |> assign(:srql, %{enabled: false, page_path: "/cameras/#{camera_source_id}"})
      |> assign(:camera_tile, nil)
      |> assign(:camera_relay_subscriptions, MapSet.new())
      |> assign(:can_view_recordings?, false)

    socket =
      if connected?(socket) do
        CameraAccessRecheck.schedule()

        socket
        |> assign(
          :can_view_recordings?,
          CameraAccess.can_view_recordings?(socket.assigns.current_scope, camera_source_id)
        )
        |> open_camera_source(camera_source_id)
      else
        socket
      end

    {:ok, CameraRelayRecovery.attach(socket, &List.wrap(&1.assigns.camera_tile), &show_recovered_tile/3)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} current_path={@current_path}>
      <div class="sr-camera-page sr-camera-detail-page">
        <header class="sr-camera-toolbar">
          <div class="flex items-center gap-3">
            <.vantage_logo id="vantage-show-logo" class="size-7 shrink-0" />
            <div>
              <div class="flex flex-wrap items-center gap-2">
                <h2>{(@camera_tile && @camera_tile.label) || "ServiceRadar Vantage"}</h2>
                <CameraSensorComponents.radar_badge :if={@camera_tile} source={@camera_tile} />
                <.ui_badge
                  :if={@camera_tile && @camera_tile[:event_ingestion]}
                  id="camera-event-ingestion-badge"
                  variant={@camera_tile.event_ingestion.variant}
                  size="xs"
                  title={@camera_tile.event_ingestion.detail}
                >
                  {@camera_tile.event_ingestion.label}
                </.ui_badge>
              </div>
              <p>{(@camera_tile && @camera_tile.detail) || "Opening live camera relay."}</p>
            </div>
          </div>
          <.link
            id="camera-events-link"
            navigate={
              ~p"/observability/events?#{%{q: EventSummary.device_events_query(@camera_tile && @camera_tile[:device_uid], "last_24h")}}"
            }
            class="sr-ops-button"
          >Events</.link>
          <.link
            :if={@can_view_recordings?}
            navigate={~p"/cameras/#{@camera_source_id}/recordings"}
            class="sr-ops-button"
          >Recordings</.link>
          <.link
            :if={can_view_recording_settings?(@current_scope)}
            id="camera-recording-settings-link"
            navigate={~p"/settings/recording"}
            class="sr-ops-button"
          >Recording &amp; storage</.link>
          <.link href={~p"/cameras"} class="sr-ops-button">Back to Multiview</.link>
        </header>

        <section class="sr-camera-detail">
          <LifecycleComponents.removed_notice
            :if={@camera_tile && @camera_tile[:retired]}
            id="camera-detail-removed"
            retired={@camera_tile.retired}
            timezone={(@current_scope.user && @current_scope.user.timezone) || "Etc/UTC"}
            recordings_path={
              if(@can_view_recordings?,
                do: ~p"/cameras/#{@camera_source_id}/recordings?mode=timeline"
              )
            }
            class="m-auto max-w-xl"
          />
          <CameraStillComponents.camera_stage
            :if={!(@camera_tile && @camera_tile[:retired])}
            id_prefix="camera-detail"
            tile={@camera_tile || %{session: nil, error: nil}}
            timezone={(@current_scope.user && @current_scope.user.timezone) || "Etc/UTC"}
            fullscreen={true}
            pausable={true}
          />
        </section>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  # Fallback timer: re-read the session and re-arm.
  def handle_info({:refresh_camera_detail_relay_session, relay_session_id}, socket) do
    {:noreply, refresh_camera_tile(socket, relay_session_id, rearm: true)}
  end

  # The relay published a state change for this page's session.
  def handle_info({:camera_relay_state, %{relay_session_id: relay_session_id}}, socket)
      when is_binary(relay_session_id) do
    {:noreply, refresh_camera_tile(socket, relay_session_id, rearm: false)}
  end

  def handle_info({:camera_relay_state, _payload}, socket), do: {:noreply, socket}

  # The camera is read and its relay is being requested: name it, with its still.
  def handle_info({:camera_source_read, tile}, socket) do
    if socket.assigns.camera_tile[:opening] do
      opening = Map.merge(tile, %{session: nil, error: "Opening camera relay", opening: true})
      {:noreply, assign(socket, :camera_tile, opening)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:recheck_camera_access, socket) do
    CameraAccessRecheck.schedule()
    %{current_scope: scope, camera_source_id: camera_source_id} = socket.assigns

    case CameraAccessRecheck.check(scope, [camera_source_id]) do
      {:ok, %{viewable: viewable, recordings: recordings}} ->
        socket = assign(socket, :can_view_recordings?, MapSet.member?(recordings, camera_source_id))

        if MapSet.member?(viewable, camera_source_id),
          do: {:noreply, socket},
          else: {:noreply, assign(socket, :camera_tile, CameraMultiview.unreadable_tile())}

      :error ->
        {:noreply, socket}
    end
  end

  # Player channels consume these events from the shared relay topic.
  def handle_info({:camera_relay_webrtc_candidate, _payload}, socket), do: {:noreply, socket}
  def handle_info({:camera_relay_webrtc_closed, _payload}, socket), do: {:noreply, socket}
  def handle_info({:camera_relay_chunk, _payload}, socket), do: {:noreply, socket}
  def handle_info({:camera_relay_viewer_chunk, _payload}, socket), do: {:noreply, socket}

  def handle_info(message, socket) do
    Logger.debug("Ignoring unexpected camera detail message: #{inspect(message, limit: 20, printable_limit: 200)}")
    {:noreply, socket}
  end

  @impl true
  # Access lost while the camera opened: its result does not bring it back.
  def handle_async(:camera_source_open, _result, %{assigns: %{camera_tile: tile}} = socket)
      when not is_map_key(tile, :opening), do: {:noreply, socket}

  def handle_async(:camera_source_open, {:ok, tile}, socket) do
    schedule_camera_refresh(tile)
    {:noreply, socket |> assign(:camera_tile, tile) |> subscribe_camera_tile(tile)}
  end

  def handle_async(:camera_source_open, {:exit, reason}, socket) do
    Logger.warning("Camera relay open failed: #{inspect(reason, limit: 20, printable_limit: 200)}")

    tile = Map.delete(socket.assigns.camera_tile, :opening)
    shown = if tile[:camera_source_id], do: tile, else: %{label: "Camera", detail: "Primary stream"}

    {:noreply,
     assign(socket, :camera_tile, Map.merge(shown, %{session: nil, error: "Camera relay session could not be opened"}))}
  end

  # Opening the relay session runs in a task, as on the multiview, so the page
  # renders before the session is requested from the agent.
  defp open_camera_source(socket, camera_source_id) do
    if CameraAccess.can_view?(socket.assigns.current_scope) do
      scope = socket.assigns.current_scope
      live_view = self()
      on_source = fn tile -> send(live_view, {:camera_source_read, tile}) end

      socket
      |> assign(:camera_tile, %{
        label: "Camera Feed",
        detail: "Opening live camera relay.",
        session: nil,
        error: "Opening camera relay",
        opening: true
      })
      |> start_async(:camera_source_open, fn ->
        CameraMultiview.open_source_preview(scope, camera_source_id, on_source: on_source)
      end)
    else
      assign(socket, :camera_tile, %{label: "Camera", detail: "Primary stream", session: nil, error: "Not authorized"})
    end
  end

  # The page follows relay state broadcasts. The timer is only a fallback for
  # a missed broadcast and for a session stuck opening; it used to re-read the
  # session from the database every second.
  defp refresh_camera_tile(socket, relay_session_id, rearm: rearm?) do
    tile = socket.assigns.camera_tile

    if CameraMultiview.session_id(tile) == relay_session_id do
      refreshed =
        CameraRelayRecovery.refresh_tile(socket, tile) ||
          CameraMultiview.unreadable_tile()

      if rearm? or CameraMultiview.session_id(refreshed) != relay_session_id,
        do: schedule_camera_refresh(refreshed)

      socket
      |> assign(:camera_tile, refreshed)
      |> subscribe_camera_tile(refreshed)
    else
      socket
    end
  end

  defp show_recovered_tile(socket, shown, tile) do
    if CameraMultiview.session_id(tile) != CameraMultiview.session_id(shown), do: schedule_camera_refresh(tile)
    socket |> assign(:camera_tile, tile) |> subscribe_camera_tile(tile)
  end

  defp subscribe_camera_tile(socket, tile) do
    subscribed = CameraMultiview.subscribe_relay_state(socket.assigns.camera_relay_subscriptions, tile)
    assign(socket, :camera_relay_subscriptions, subscribed)
  end

  defp schedule_camera_refresh(tile) do
    case CameraMultiview.session_id(tile) do
      session_id when is_binary(session_id) ->
        Process.send_after(
          self(),
          {:refresh_camera_detail_relay_session, session_id},
          CameraMultiview.fallback_refresh_ms()
        )

      _ ->
        :ok
    end
  end

  defp can_view_recording_settings?(scope) do
    RBAC.can_any?(scope, @recording_settings_permissions)
  end
end
