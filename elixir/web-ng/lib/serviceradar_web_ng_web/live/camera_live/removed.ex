defmodule ServiceRadarWebNGWeb.CameraLive.Removed do
  @moduledoc """
  Lists retired cameras with live or playback access, most recently removed first.
  Each recordings link requires playback access to that camera. Restore requires
  `devices.delete` and live access to the camera and is refused while its device
  is deleted.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Camera.Lifecycle
  alias ServiceRadarWebNGWeb.CameraAccess
  alias ServiceRadarWebNGWeb.CameraLifecycleView
  alias ServiceRadarWebNGWeb.CameraLive.CameraRemoval
  alias ServiceRadarWebNGWeb.CameraSensorComponents

  @per_page 50

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    socket =
      socket
      |> assign(:page_title, "Removed cameras")
      |> assign(:current_path, "/cameras/removed")
      |> assign(:srql, %{enabled: false, page_path: "/cameras/removed"})
      |> assign(:page, 1)
      |> assign(:total, 0)
      |> assign(:loaded?, false)
      |> assign(:load_error, nil)
      |> assign(:can_manage?, CameraRemoval.can_manage?(scope))
      |> assign(:recording_camera_ids, MapSet.new())
      |> assign(:restorable_camera_ids, MapSet.new())
      |> stream(:removed_cameras, [])

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = assign(socket, :page, parse_page(params["page"]))

    if connected?(socket), do: {:noreply, load_page(socket)}, else: {:noreply, socket}
  end

  @impl true
  def handle_event("restore_camera", %{"id" => source_id}, socket) when is_binary(source_id) do
    case CameraRemoval.restore(socket, source_id) do
      {:ok, socket} -> {:noreply, load_page(socket)}
      {:error, socket} -> {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :timezone, user_timezone(assigns.current_scope))

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} current_path={@current_path}>
      <div class="sr-camera-page space-y-4">
        <header class="sr-camera-toolbar">
          <div>
            <h2>Removed cameras</h2>
            <p>
              Removed cameras have no live view. Their recordings stay available until retention removes them.
            </p>
          </div>
          <.link href={~p"/cameras"} class="sr-ops-button">Back to Multiview</.link>
        </header>

        <div
          :if={@load_error}
          id="removed-cameras-error"
          role="alert"
          class="rounded-lg border border-rose-500/40 bg-rose-500/10 px-3 py-2.5 text-sm text-sr-ink"
        >
          {@load_error}
        </div>

        <p
          :if={@loaded? and @total == 0 and is_nil(@load_error)}
          id="removed-cameras-empty"
          class="rounded-lg border border-dashed border-sr-line px-4 py-6 text-center text-sm text-sr-muted"
        >
          No cameras have been removed.
        </p>

        <ul id="removed-cameras" phx-update="stream" class="space-y-2">
          <li
            :for={{dom_id, camera} <- @streams.removed_cameras}
            id={dom_id}
            class="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-sr-line bg-sr-surface px-4 py-3"
          >
            <div class="min-w-0 space-y-1">
              <div class="flex flex-wrap items-center gap-2">
                <span class="truncate text-sm font-semibold text-sr-ink">
                  {camera.display_name || camera.vendor_camera_id || "Camera"}
                </span>
                <CameraSensorComponents.radar_badge source={camera} />
                <span
                  :if={camera.still_reported_at}
                  id={"#{dom_id}-still-reported"}
                  title="The vendor still reports this camera; ingest keeps it removed"
                  class="rounded-md border border-sky-500/40 bg-sky-500/10 px-1.5 py-0.5 text-[11px] font-medium text-sky-700 dark:text-sky-200"
                >
                  Still reported by vendor
                </span>
              </div>
              <p class="text-xs text-sr-muted">
                Removed
                <.user_time
                  id={"#{dom_id}-retired-at"}
                  value={camera.retired_at}
                  timezone={@timezone}
                  style={:compact}
                /> because {CameraLifecycleView.reason_label(camera.retired_reason)}.
                <span :if={camera.vendor}>Vendor: {camera.vendor}.</span>
              </p>
            </div>
            <div class="flex items-center gap-2">
              <.link
                :if={MapSet.member?(@recording_camera_ids, camera.id)}
                id={"#{dom_id}-recordings"}
                navigate={~p"/cameras/#{camera.id}/recordings?mode=timeline"}
                class="sr-ops-button text-xs"
              >
                Recordings
              </.link>
              <button
                :if={MapSet.member?(@restorable_camera_ids, camera.id)}
                id={"#{dom_id}-restore"}
                type="button"
                phx-click="restore_camera"
                phx-value-id={camera.id}
                class="sr-ops-button text-xs"
              >
                Restore
              </button>
            </div>
          </li>
        </ul>

        <nav
          :if={@total > per_page()}
          id="removed-cameras-pages"
          class="flex items-center gap-2 text-xs"
        >
          <.link
            :if={@page > 1}
            id="removed-cameras-prev"
            patch={~p"/cameras/removed?page=#{@page - 1}"}
          >
            Previous
          </.link>
          <span>Page {@page} of {page_count(@total)}</span>
          <.link
            :if={@page < page_count(@total)}
            id="removed-cameras-next"
            patch={~p"/cameras/removed?page=#{@page + 1}"}
          >
            Next
          </.link>
        </nav>
      </div>
    </Layouts.app>
    """
  end

  defp load_page(socket) do
    opts = [
      scope: socket.assigns.current_scope,
      limit: @per_page,
      offset: (socket.assigns.page - 1) * @per_page
    ]

    case Lifecycle.list_removed(opts) do
      {:ok, %Ash.Page.Offset{results: results, count: count}} ->
        scope = socket.assigns.current_scope
        ids = Enum.map(results, & &1.id)

        socket
        |> assign(loaded?: true, total: count || length(results), load_error: nil)
        |> assign(:recording_camera_ids, CameraAccess.recording_camera_ids(scope, ids))
        |> assign(:restorable_camera_ids, restorable_ids(socket.assigns.can_manage?, scope, ids))
        |> stream(:removed_cameras, results, reset: true)

      {:error, %Ash.Error.Forbidden{}} ->
        load_failed(socket, "You are not authorized to view cameras.")

      {:error, _reason} ->
        load_failed(socket, "Removed cameras could not be loaded. Try refreshing.")
    end
  end

  defp restorable_ids(false, _scope, _ids), do: MapSet.new()

  defp restorable_ids(true, scope, ids) do
    case CameraAccess.fetch_viewable_ids(scope, ids) do
      {:ok, viewable} -> viewable
      {:error, _reason} -> MapSet.new()
    end
  end

  defp load_failed(socket, message) do
    socket
    |> assign(loaded?: true, total: 0, load_error: message)
    |> stream(:removed_cameras, [], reset: true)
  end

  defp per_page, do: @per_page

  defp page_count(total), do: max(div(total + @per_page - 1, @per_page), 1)

  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 0 -> page
      _ -> 1
    end
  end

  defp parse_page(_value), do: 1

  defp user_timezone(%{user: %{timezone: tz}}) when is_binary(tz) and tz != "", do: tz
  defp user_timezone(_scope), do: "Etc/UTC"
end
