defmodule ServiceRadarWebNGWeb.CameraGridLive do
  @moduledoc """
  A `camera_grid` dashboard panel: one page of live camera tiles.

  Each grid is a nested LiveView, so its timers, relay messages and opens stay
  out of the dashboard's process. `grid/1` puts a hash of the query and options
  in the element id: a changed variable or option replaces the grid, and
  replacing it releases its relay sessions.

  The page is read again after every tour interval (the next page) or, without a
  tour, every minute (the same page), which picks up new cameras, changed states
  and relays that failed. Live tiles keep their session through that, and so do
  tiles that `CameraRelayRecovery` is asking a relay for again. The panel's
  Refresh reads the current page again at once, through `refresh/1`, and asks
  again for those tiles at once.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Dashboards.CameraGrid
  alias ServiceRadarWebNGWeb.CameraAccess
  alias ServiceRadarWebNGWeb.CameraAccessRecheck
  alias ServiceRadarWebNGWeb.CameraGrid.Pager
  alias ServiceRadarWebNGWeb.CameraGrid.Tiles
  alias ServiceRadarWebNGWeb.CameraLive.LayoutOpening
  alias ServiceRadarWebNGWeb.CameraMultiview
  alias ServiceRadarWebNGWeb.CameraRelayRecovery
  alias ServiceRadarWebNGWeb.CameraSensorComponents
  alias ServiceRadarWebNGWeb.CameraStillComponents

  require Logger

  on_mount {ServiceRadarWebNGWeb.UserAuth, :require_authenticated}

  @refresh_ms 60_000

  attr :socket, :any, required: true
  attr :panel_id, :string, required: true
  attr :query, :string, required: true, doc: "the panel's query with its variables filled in"
  attr :config, :map, required: true, doc: "the panel's `visual_config`"
  attr :timezone, :string, required: true

  @doc "Renders a panel's grid inside a dashboard LiveView."
  def grid(assigns) do
    settings = CameraGrid.settings(assigns.config)
    assigns = assign(assigns, :dom_id, "camera-grid-#{assigns.panel_id}-#{:erlang.phash2({assigns.query, settings})}")

    ~H"""
    {live_render(@socket, __MODULE__,
      id: @dom_id,
      container: {:div, class: "h-full"},
      session: %{
        "dom_id" => @dom_id,
        "panel_id" => @panel_id,
        "query" => @query,
        "config" => @config,
        "timezone" => @timezone
      }
    )}
    """
  end

  @doc "Reads the current page of a panel's grid again. Called by the dashboard LiveView that renders it."
  @spec refresh(String.t()) :: :ok | {:error, term()}
  def refresh(panel_id),
    do: Phoenix.PubSub.local_broadcast(ServiceRadar.PubSub, refresh_topic(self(), panel_id), :refresh_camera_grid)

  # A nested LiveView runs on its parent's node, so the pid names one open dashboard.
  defp refresh_topic(dashboard, panel_id), do: "camera_grid:#{inspect(dashboard)}:#{panel_id}"

  @impl true
  def mount(_params, %{"dom_id" => dom_id, "query" => query, "config" => config} = session, socket) do
    settings = CameraGrid.settings(config)

    socket =
      assign(socket,
        dom_id: dom_id,
        timezone: session["timezone"],
        settings: settings,
        pager: Pager.new(query, settings),
        page: nil,
        tiles: [],
        visible: MapSet.new(),
        recording_ids: MapSet.new(),
        subscribed: MapSet.new(),
        refresh_timers: %{},
        page_timer: nil,
        notice: nil
      )

    if connected?(socket) do
      CameraAccessRecheck.schedule()
      :ok = Phoenix.PubSub.subscribe(ServiceRadar.PubSub, refresh_topic(socket.parent_pid, session["panel_id"]))
      {:ok, socket |> load_page(0) |> CameraRelayRecovery.attach(& &1.assigns.tiles, &show_recovered_tile/3)}
    else
      {:ok, socket}
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :columns, columns(assigns.settings.page_size))

    ~H"""
    <section id={"#{@dom_id}-view"} class="sr-camera-grid" phx-hook="CameraGridViewport">
      <p :if={@notice} class="text-xs text-warning" role="status">{@notice}</p>
      <p :if={is_nil(@page) and is_nil(@notice)} class="text-sm text-sr-muted">Loading cameras...</p>
      <p :if={@page && @tiles == []} class="text-sm text-sr-muted">No cameras to show.</p>

      <div
        :if={@tiles != []}
        class="sr-camera-grid-tiles"
        style={"--sr-camera-grid-columns: #{@columns}"}
      >
        <article
          :for={tile <- @tiles}
          id={"#{@dom_id}-tile-#{tile.camera_source_id}"}
          class="sr-camera-cell"
          data-camera-id={tile.camera_source_id}
        >
          <header>
            <div class="flex min-w-0 items-center gap-2">
              <span>
                <.link
                  id={"#{@dom_id}-name-#{tile.camera_source_id}"}
                  navigate={camera_path(tile.camera_source_id, @recording_ids)}
                >
                  {tile.label}
                </.link>
              </span>
              <CameraSensorComponents.radar_badge source={tile} />
            </div>
            <small>{tile.detail}</small>
          </header>
          <div class="sr-camera-grid-view">
            <CameraStillComponents.camera_stage
              id_prefix={@dom_id}
              tile={tile}
              timezone={@timezone}
              show_fallback={false}
            />
            <%!-- The tile's name is the same link for keyboards and screen readers. --%>
            <.link
              id={"#{@dom_id}-picture-#{tile.camera_source_id}"}
              navigate={camera_path(tile.camera_source_id, @recording_ids)}
              title={"Open #{tile.label}"}
              tabindex="-1"
              aria-hidden="true"
              class="sr-camera-grid-link"
            >
              <span class="sr-only">Open {tile.label}</span>
            </.link>
          </div>
        </article>
      </div>

      <nav
        :if={@page && (@page.index > 0 || @page.more?)}
        class="flex items-center justify-end gap-2 text-xs text-sr-muted"
        aria-label="Camera pages"
      >
        <span>Page {@page.index + 1}</span>
        <.ui_button
          id={"#{@dom_id}-previous"}
          type="button"
          size="xs"
          variant="neutral"
          phx-click="previous_page"
          disabled={@page.index == 0}
        >
          Previous
        </.ui_button>
        <.ui_button
          id={"#{@dom_id}-next"}
          type="button"
          size="xs"
          variant="neutral"
          phx-click="next_page"
          disabled={not @page.more?}
        >
          Next
        </.ui_button>
      </nav>
    </section>
    """
  end

  @impl true
  def handle_event("next_page", _params, %{assigns: %{page: %{more?: true}}} = socket),
    do: {:noreply, load_page(socket, socket.assigns.page.index + 1)}

  def handle_event("previous_page", _params, %{assigns: %{page: %{index: index}}} = socket) when index > 0,
    do: {:noreply, load_page(socket, index - 1)}

  def handle_event(event, _params, socket) when event in ["next_page", "previous_page"], do: {:noreply, socket}

  # The browser reports every tile in view each time that changes, and reports a
  # tile as gone only after the grace period.
  def handle_event("visible_cameras", %{"ids" => ids}, socket) when is_list(ids),
    do: {:noreply, socket |> assign(:visible, MapSet.new(ids)) |> update_relays()}

  @impl true
  def handle_async(:load_page, {:ok, {:ok, pager, page, tiles, recording_ids}}, socket) do
    socket =
      socket
      |> assign(pager: pager, page: page, recording_ids: recording_ids, notice: nil)
      |> update(:tiles, &Tiles.show(&1, tiles))
      |> update_relays()

    {:noreply, schedule_page(socket)}
  end

  def handle_async(:load_page, result, socket) do
    Logger.warning("Camera grid page could not be read: #{inspect(result, limit: 20, printable_limit: 200)}")
    {:noreply, socket |> assign(:notice, "The cameras could not be read. Trying again shortly.") |> schedule_page()}
  end

  def handle_async({:open_relays, _batch}, {:ok, _tiles}, socket), do: {:noreply, socket}

  def handle_async({:open_relays, batch}, {:exit, reason}, socket) do
    Logger.warning("Camera grid relays could not be opened: #{inspect(reason, limit: 20, printable_limit: 200)}")
    {:noreply, update(socket, :tiles, &Tiles.batch_failed(&1, batch))}
  end

  @impl true
  def handle_info({:camera_grid_relay, batch, tile}, socket),
    do: {:noreply, socket |> update(:tiles, &Tiles.opened(&1, batch, tile)) |> follow_sessions()}

  def handle_info({:camera_grid_page_due, timer}, %{assigns: %{page_timer: timer, page: page}} = socket) do
    if socket.assigns.settings.tour_interval_seconds && page,
      do: {:noreply, load_page(socket, page.index + 1)},
      else: {:noreply, reload_page(socket)}
  end

  def handle_info({:camera_grid_page_due, _superseded}, socket), do: {:noreply, socket}

  def handle_info(:refresh_camera_grid, socket),
    do:
      {:noreply,
       socket
       |> update(:tiles, &Tiles.retry_now(&1, fn tile -> CameraRelayRecovery.opening?(socket, tile) end))
       |> update_relays()
       |> reload_page()}

  def handle_info({:refresh_camera_multiview_relay_session, session_id}, socket) do
    socket = update(socket, :refresh_timers, &LayoutOpening.refresh_fired(&1, session_id))
    {:noreply, refresh_session(socket, session_id)}
  end

  def handle_info({:camera_relay_state, %{relay_session_id: session_id}}, socket) when is_binary(session_id),
    do: {:noreply, refresh_session(socket, session_id)}

  def handle_info(:recheck_camera_access, socket) do
    CameraAccessRecheck.schedule()

    case CameraAccessRecheck.check(socket.assigns.current_scope, Tiles.camera_ids(socket.assigns.tiles)) do
      {:ok, %{viewable: viewable, recordings: recordings}} ->
        {:noreply,
         socket
         |> assign(:recording_ids, recordings)
         |> update(:tiles, fn tiles -> Enum.reject(tiles, &CameraAccessRecheck.lost?(&1, viewable)) end)
         |> follow_sessions()}

      :error ->
        {:noreply, socket}
    end
  end

  # The relay topic also carries media and signalling for the players' channels.
  def handle_info(_message, socket), do: {:noreply, socket}

  defp reload_page(%{assigns: %{page: page}} = socket), do: load_page(socket, if(page, do: page.index, else: 0))

  # A later request replaces one still running, whose answer is then dropped.
  defp load_page(socket, index) do
    %{current_scope: scope, pager: pager, settings: settings} = socket.assigns

    socket
    |> assign(:page_timer, nil)
    |> start_async(:load_page, fn -> read_page(pager, index, scope, settings.page_size) end)
  end

  defp read_page(pager, index, scope, page_size) do
    with {:ok, pager, page} <- Pager.load(pager, index, scope) do
      quality = if page_size == 1, do: "high", else: "auto"
      tiles = CameraMultiview.camera_tiles(scope, page.camera_ids, quality: quality, layout_count: page_size)
      {:ok, pager, page, tiles, CameraAccess.recording_camera_ids(scope, page.camera_ids)}
    end
  end

  defp schedule_page(socket) do
    timer = make_ref()
    seconds = socket.assigns.settings.tour_interval_seconds
    Process.send_after(self(), {:camera_grid_page_due, timer}, if(seconds, do: seconds * 1000, else: @refresh_ms))
    assign(socket, :page_timer, timer)
  end

  defp update_relays(socket) do
    %{tiles: tiles, visible: visible, current_scope: scope} = socket.assigns
    batch = make_ref()
    {needed, tiles} = tiles |> Tiles.release_hidden(visible) |> Tiles.start_opening(visible, batch)
    socket = socket |> assign(:tiles, tiles) |> follow_sessions()

    if needed == [] do
      socket
    else
      grid = self()

      start_async(socket, {:open_relays, batch}, fn ->
        CameraMultiview.open_camera_tiles(scope, needed, &send(grid, {:camera_grid_relay, batch, &1}))
      end)
    end
  end

  defp show_recovered_tile(socket, shown, tile) do
    tile = Map.put(tile, :failed, is_nil(tile.session))

    socket
    |> update(:tiles, fn tiles -> Enum.map(tiles, &if(&1 == shown, do: tile, else: &1)) end)
    |> follow_sessions()
  end

  defp refresh_session(socket, session_id) do
    socket
    |> update(:tiles, &Tiles.refresh(&1, session_id, fn tile -> CameraRelayRecovery.refresh_tile(socket, tile) end))
    |> follow_sessions()
  end

  # A relay topic carries the session's media chunks, so a grid that tours all
  # day must leave the topics of the sessions it no longer shows.
  defp follow_sessions(socket) do
    %{tiles: tiles, subscribed: subscribed, refresh_timers: timers} = socket.assigns
    shown = Tiles.session_ids(tiles)
    subscribed |> MapSet.difference(shown) |> Enum.each(&RelayPubSub.unsubscribe/1)
    kept = MapSet.intersection(subscribed, shown)

    assign(socket,
      subscribed: Enum.reduce(tiles, kept, &CameraMultiview.subscribe_relay_state(&2, &1)),
      refresh_timers: LayoutOpening.schedule_refreshes(timers, tiles)
    )
  end

  defp columns(2), do: 2
  defp columns(8), do: 4
  defp columns(32), do: 8
  defp columns(page_size), do: page_size |> :math.sqrt() |> round()

  defp camera_path(camera_id, recording_ids) do
    if MapSet.member?(recording_ids, camera_id),
      do: ~p"/cameras/#{camera_id}/recordings?mode=live",
      else: ~p"/cameras/#{camera_id}"
  end
end
