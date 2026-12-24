defmodule ServiceRadarWebNGWeb.CameraGridLiveTest do
  @moduledoc """
  A camera grid inside a dashboard, without a database: SRQL, the camera reads
  and the relay manager answer from the test. Which cameras a user may view is
  covered with a database by `CameraGridAccessLiveTest`.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.TestSupport.CameraCatalogSRQLStub, only: [camera_id: 1, cameras: 1, install: 1]

  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelRefresh
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.RuntimeData

  @moduletag :db_free
  @endpoint ServiceRadarWebNGWeb.Endpoint
  @user_id "00000000-0000-4000-8000-0000000008a1"
  @permissions MapSet.new(["devices.cameras.view", "devices.cameras.recordings.view"])

  defmodule Dashboard do
    @moduledoc false
    use Phoenix.LiveView

    alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelRefresh
    alias ServiceRadarWebNGWeb.AuthoredDashboardLive.Show
    alias ServiceRadarWebNGWeb.CameraGridLive

    def mount(_params, %{"scope" => scope, "config" => config, "test" => test}, socket) do
      wall = %{id: "wall", visual_type: :camera_grid, srql_query: "in:cameras", visual_config: config}
      events = %{id: "events", visual_type: :table, srql_query: "in:events"}

      load = fn _scope, _dashboard, panel, _values ->
        send(test, {:reloaded, panel.id})
        {:ok, {:ok, %{rows: [%{"message" => "Door opened"}]}}, nil}
      end

      {:ok,
       socket
       |> assign(
         current_scope: scope,
         config: config,
         dashboard: %{panels: Enum.map([wall, events], &Map.put(&1, :refresh_interval_seconds, 5))},
         editing_panel_id: nil,
         variable_values: %{},
         panel_results: %{},
         trend_results: %{}
       )
       |> PanelRefresh.attach(load)
       |> PanelRefresh.start()}
    end

    defdelegate handle_event(event, params, socket), to: Show

    def render(assigns) do
      ~H"""
      <button phx-click="refresh_panel" phx-value-id="wall">Refresh</button>
      <p>{inspect(@panel_results["events"])}</p>
      <CameraGridLive.grid
        socket={@socket}
        panel_id="wall"
        query="in:cameras"
        config={@config}
        timezone="Etc/UTC"
      />
      """
    end
  end

  setup_all do
    {:ok, _apps} = Application.ensure_all_started([:phoenix_pubsub, :phoenix_live_view])
    :ok
  end

  setup do
    if !Process.whereis(ServiceRadar.PubSub), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    if !Process.whereis(Cache), do: start_supervised!(Cache)
    Cache.put(@user_id, %AuthorizationContext{permissions: @permissions})
    on_exit(fn -> if Process.whereis(Cache), do: Cache.invalidate(@user_id) end)

    test = self()

    put_env(:srql_module, nil)
    put_env(:camera_catalog_srql_stub, nil)
    put_env(:camera_relay_session_manager, CameraRelaySessionManagerStub)

    put_env(:camera_relay_candidate_loader, fn _scope, _limit, opts ->
      Enum.map(opts[:camera_source_ids], fn id ->
        %{
          camera_source_id: id,
          stream_profile_id: "profile-#{id}",
          agent_id: "agent-invented",
          label: "Camera #{id}",
          detail: "low",
          session: nil,
          error: nil
        }
      end)
    end)

    put_env(:camera_relay_session_manager_open_result, fn id, _profile, _opts ->
      send(test, {:opened, id})
      {:ok, %{id: "session-#{id}", status: :active, media_ingest_id: "ingest-invented"}}
    end)

    :ok
  end

  test "a page shows every camera at once and holds sessions only for the tiles in view" do
    install(cameras(6))
    grid = open_wall(%{"page_size" => 4})

    assert tiles(grid) == Enum.map(1..4, &camera_id/1)
    assert has_element?(grid, "figure[data-src='/api/cameras/#{camera_id(4)}/snapshot']")
    refute has_element?(grid, ".sr-camera-cell-empty")
    refute_received {:opened, _id}

    show(grid, [1, 2])
    assert live_tiles(grid) == Enum.map(1..2, &camera_id/1)

    show(grid, [2, 3])
    assert live_tiles(grid) == Enum.map(2..3, &camera_id/1)
    # A tile out of view shows its still, without a caption.
    refute has_element?(grid, "[data-camera-id='#{camera_id(1)}'] .sr-camera-cell-empty")
  end

  test "only a radar's tile is labelled Radar, whether or not it plays" do
    install(cameras(2))
    radar = camera_id(1)
    load = Application.fetch_env!(:serviceradar_web_ng, :camera_relay_candidate_loader)

    put_env(:camera_relay_candidate_loader, fn scope, limit, opts ->
      for tile <- load.(scope, limit, opts),
          do: Map.put(tile, :sensor_kind, if(tile.camera_source_id == radar, do: :radar, else: :camera))
    end)

    grid = open_wall(%{"page_size" => 2})
    assert radar_tiles(grid) == [radar]

    show(grid, [1, 2])
    assert radar in live_tiles(grid)
    assert radar_tiles(grid) == [radar]
  end

  test "changing page releases the sessions of the page before" do
    install(cameras(6))
    grid = open_wall(%{"page_size" => 4})
    show(grid, [1, 2, 3, 4])
    assert length(live_tiles(grid)) == 4

    grid |> element("button", "Next") |> render_click()
    render_async(grid)

    assert tiles(grid) == Enum.map(5..6, &camera_id/1)
    assert live_tiles(grid) == []

    grid |> element("button", "Previous") |> render_click()
    render_async(grid)
    assert tiles(grid) == Enum.map(1..4, &camera_id/1)
  end

  test "a tour shows each page in turn and starts over after the last" do
    install(cameras(64))
    grid = open_wall(%{"page_size" => 16, "tour_interval_seconds" => 20})

    first_tiles =
      for _step <- 1..5 do
        first = grid |> tiles() |> hd()
        page_due(grid)
        first
      end

    assert first_tiles == Enum.map([1, 17, 33, 49, 1], &camera_id/1)
  end

  test "without a tour the same page is read again, keeping its live tiles" do
    install(cameras(3))
    grid = open_wall(%{"page_size" => 2})
    show(grid, [1, 2])
    assert_received {:opened, _}
    assert_received {:opened, _}

    page_due(grid)

    assert tiles(grid) == Enum.map(1..2, &camera_id/1)
    assert length(live_tiles(grid)) == 2
    refute_received {:opened, _id}
  end

  test "a camera whose relay is refused keeps its own tile, still and reason" do
    install(cameras(3))

    put_env(:camera_relay_session_manager_open_result, fn id, _profile, _opts ->
      if id == camera_id(1),
        do: {:error, {:agent_offline, "agent-invented"}},
        else: {:ok, %{id: "session-#{id}", status: :active, media_ingest_id: "ingest-invented"}}
    end)

    grid = open_wall(%{"page_size" => 2})
    show(grid, [1, 2])

    assert tiles(grid) == Enum.map(1..2, &camera_id/1)
    assert live_tiles(grid) == [camera_id(2)]
    assert has_element?(grid, "[data-camera-id='#{camera_id(1)}'] figure")
    assert has_element?(grid, "[data-camera-id='#{camera_id(1)}']", "Assigned agent agent-invented is offline")

    # Out of view and read again, it still gives its reason until it is tried again.
    show(grid, [2])
    page_due(grid)
    assert has_element?(grid, "[data-camera-id='#{camera_id(1)}']", "Assigned agent agent-invented is offline")
  end

  test "a refused camera is opened once when tried again, and leaves no reason behind" do
    install(cameras(1))
    opens = Application.fetch_env!(:serviceradar_web_ng, :camera_relay_session_manager_open_result)

    put_env(:camera_relay_session_manager_open_result, fn _id, _profile, _opts ->
      {:error, {:agent_offline, "agent-invented"}}
    end)

    grid = open_wall(%{"page_size" => 1})
    show(grid, [1])
    assert has_element?(grid, ".sr-camera-cell-empty", "Assigned agent agent-invented is offline")

    put_env(:camera_relay_session_manager_open_result, opens)
    show(grid, [])
    show(grid, [1])
    assert live_tiles(grid) == [camera_id(1)]
    assert_received {:opened, _id}
    refute_received {:opened, _id}

    show(grid, [])
    refute has_element?(grid, ".sr-camera-cell-empty")
  end

  test "a camera refused while its agent was away waits through a page read, and opens once the agent is back" do
    install(cameras(1))
    id = camera_id(1)
    test = self()
    opens = Application.fetch_env!(:serviceradar_web_ng, :camera_relay_session_manager_open_result)

    put_env(:camera_relay_session_manager_open_result, fn id, _profile, _opts ->
      send(test, {:refused, id})
      {:error, {:agent_offline, "agent-invented"}}
    end)

    grid = open_wall(%{"page_size" => 1})
    show(grid, [1])
    assert_received {:refused, ^id}

    page_due(grid)
    assert has_element?(grid, ".sr-camera-cell-empty", "Assigned agent agent-invented is offline")
    refute_received {:refused, _id}

    put_env(:camera_relay_session_manager_open_result, opens)
    registered = {:agent_registered, %{agent_id: "agent-invented", status: :connected}}
    Phoenix.PubSub.broadcast(ServiceRadar.PubSub, "agent:registrations", registered)

    assert_receive {:opened, ^id}, 5_000
    render_async(grid)
    assert live_tiles(grid) == [id]
    refute_received {:opened, _id}
  end

  test "Refresh on the panel reads the page being shown again and retries only its failed cameras" do
    install(cameras(4))
    opens = Application.fetch_env!(:serviceradar_web_ng, :camera_relay_session_manager_open_result)
    failing = camera_id(3)

    put_env(:camera_relay_session_manager_open_result, fn id, profile, opts ->
      if id == failing, do: {:error, {:agent_offline, "agent-invented"}}, else: opens.(id, profile, opts)
    end)

    view = open_dashboard(%{"page_size" => 2})
    grid = grid(view)
    grid |> element("button", "Next") |> render_click()
    render_async(grid)
    show(grid, [3, 4])
    assert live_tiles(grid) == [camera_id(4)]
    assert_received {:opened, _id}

    put_env(:camera_relay_session_manager_open_result, opens)
    view |> element("button", "Refresh") |> render_click()

    assert_receive {:opened, ^failing}
    render_async(grid)
    assert tiles(grid) == Enum.map(3..4, &camera_id/1)
    assert live_tiles(grid) == Enum.map(3..4, &camera_id/1)
    refute_received {:opened, _id}
  end

  test "the refresh interval of a dashboard leaves its playing cameras alone" do
    install(cameras(2))
    view = open_dashboard(%{"page_size" => 2})
    grid = grid(view)
    show(grid, [1, 2])
    live = live_tiles(grid)
    assert length(live) == 2
    assert_received {:opened, _id}
    assert_received {:opened, _id}

    render_hook(view, "dashboard_tab_visibility", %{"visible" => true})
    for id <- ["wall", "events"], do: send(view.pid, {PanelRefresh, {:due, id}})

    assert render_async(view) =~ "Door opened"
    assert_received {:reloaded, "events"}
    refute_received {:reloaded, "wall"}
    assert Enum.map(live_children(view), & &1.pid) == [grid.pid]
    assert live_tiles(grid) == live
    refute_received {:opened, _id}
  end

  test "the name and the picture open the camera's live recordings page, or its own page without recordings" do
    install(cameras(1))
    id = camera_id(1)
    grid = open_wall(%{"page_size" => 1})
    assert links(grid) == List.duplicate("/cameras/#{id}/recordings?mode=live", 2)

    Cache.put(@user_id, %AuthorizationContext{permissions: MapSet.new(["devices.cameras.view"])})
    send(grid.pid, :recheck_camera_access)
    assert links(grid) == List.duplicate("/cameras/#{id}", 2)
  end

  test "a camera the viewer may no longer see leaves the page at the access check" do
    install(cameras(2))
    grid = open_wall(%{"page_size" => 2})
    assert length(tiles(grid)) == 2

    Cache.put(@user_id, %AuthorizationContext{permissions: MapSet.new()})
    send(grid.pid, :recheck_camera_access)
    assert tiles(grid) == []
  end

  test "a dashboard hands the grid its query with the variables filled in, and does not run it" do
    install(cameras(2))
    panel = %{id: "wall", visual_type: :camera_grid, srql_query: ~s|in:cameras vendor:"$vendor"|}

    assert {:ok, %{query: ~s|in:cameras vendor:"Vendor A"|}} =
             RuntimeData.panel_result(nil, panel, %{"vendor" => "Vendor A"}, [])

    refute_received {:srql, _query, _opts}
  end

  defp open_wall(config), do: config |> open_dashboard() |> grid()

  defp open_dashboard(config) do
    scope = %Scope{user: %{id: @user_id, email: "wall@example.test", role: :viewer}, permissions: @permissions}
    {:ok, view, _html} = live_isolated(build_conn(), Dashboard, session: %{"scope" => scope, "config" => config, "test" => self()})
    view
  end

  defp grid(view) do
    render(view)
    [grid] = live_children(view)
    render_async(grid)
    grid
  end

  # What the CameraGridViewport hook reports.
  defp show(grid, numbers) do
    grid
    |> element("[phx-hook=CameraGridViewport]")
    |> render_hook("visible_cameras", %{ids: Enum.map(numbers, &camera_id/1)})

    render_async(grid)
  end

  # Fires the grid's page timer now.
  defp page_due(grid) do
    timer = :sys.get_state(grid.pid).socket.assigns.page_timer
    send(grid.pid, {:camera_grid_page_due, timer})
    render_async(grid)
  end

  defp tiles(grid), do: grid |> document() |> LazyHTML.query("[data-camera-id]") |> LazyHTML.attribute("data-camera-id")

  defp radar_tiles(grid),
    do: Enum.filter(tiles(grid), &has_element?(grid, "[data-camera-id='#{&1}'] [data-role='camera-radar-badge']"))

  defp live_tiles(grid) do
    grid
    |> document()
    |> LazyHTML.query("figure[data-relay-session]")
    |> LazyHTML.attribute("data-relay-session")
    |> Enum.map(&String.trim_leading(&1, "session-"))
  end

  defp links(grid), do: grid |> document() |> LazyHTML.query("article a") |> LazyHTML.attribute("href")
  defp document(grid), do: grid |> render() |> LazyHTML.from_fragment()

  defp put_env(key, value) do
    previous = Application.fetch_env(:serviceradar_web_ng, key)
    if value, do: Application.put_env(:serviceradar_web_ng, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:serviceradar_web_ng, key, previous)
        :error -> Application.delete_env(:serviceradar_web_ng, key)
      end
    end)
  end
end
