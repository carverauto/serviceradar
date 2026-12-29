defmodule ServiceRadarWebNGWeb.DashboardLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.TestSupport.WebTestEnv, only: [put_env!: 2, put_env!: 3]

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.Source, as: CameraSource
  alias ServiceRadar.Camera.StreamProfile, as: CameraStreamProfile
  alias ServiceRadarWebNG.Dashboards.LiveFixtures, as: Fixtures
  alias ServiceRadarWebNG.Repo
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub
  alias ServiceRadarWebNGWeb.DashboardLive.Data

  @moduletag :web_ng_shared_fixture_db

  @dashboard_load_timeout 10_000

  setup :register_and_log_in_user

  test "renders the operations dashboard inside the authenticated shell", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/dashboard")

    assert html =~ "Unified Operations Dashboard"
    assert has_element?(view, "[data-testid='operations-dashboard']")
    assert has_element?(view, "a[aria-current='page'][href='/dashboard']")
    assert has_element?(view, "#ops-traffic-map[phx-hook='OperationsTrafficMap']")
    assert has_element?(view, "select[name='map_view']", "NetFlow Map")
    # Full Screen carries the panel's NetFlow window (default last_15m).
    assert has_element?(view, "a[href='/netflow-map?window=last_15m']", "Full Screen")
    assert has_element?(view, "#ops-traffic-map[data-topology-links]")
    assert has_element?(view, "a.sr-ops-topbar-icon[href='/observability/alerts'][aria-label='Alerts']")
    assert has_element?(view, "#ops-topbar")
    assert has_element?(view, "#ops-brand-logo")
    assert has_element?(view, ".sr-ops-brand-mark")
    assert has_element?(view, "#ops-profile-menu[phx-hook='DetailsState']")
    assert has_element?(view, "#ops-profile-menu-toggle[aria-label='Open profile menu']")
    assert has_element?(view, "#ops-profile-menu-toggle .pointer-events-none")
    assert has_element?(view, "#ops-profile-menu a[href='/settings/profile']", "Profile")
    refute has_element?(view, ".sr-ops-notification-dot")
  end

  test "dashboard summary cards expose drill-down links", %{conn: conn} do
    put_env!(:serviceradar_core, :alert_evaluation_mode, :active)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    assert has_element?(view, "a.sr-ops-kpi-card[href='/devices']", "Total Assets")
    assert has_element?(view, "a.sr-ops-kpi-card[href='/observability/events']", "Threat Level")

    assert has_element?(
             view,
             "a.sr-ops-kpi-card[href='/observability/netflows'][aria-label='Open NetFlow analytics']",
             "Network Health"
           )

    assert has_element?(view, "a.sr-ops-kpi-card[href='/observability/alerts']", "Active Alerts")
    assert has_element?(view, "a.sr-ops-small-stat[href^='/observability/netflows?']", "Window")
    assert has_element?(view, "a.sr-ops-small-stat[href^='/observability/netflows?']", "Conversations")
    assert has_element?(view, "a.sr-ops-metric-card[href='/diagnostics/mtr']", "Destination Latency")
    assert has_element?(view, "a.sr-ops-metric-card[href='/diagnostics/mtr']", "Destination Loss")
    assert has_element?(view, "a.sr-ops-metric-card[href='/services']", "Service Health")
    assert has_element?(view, "[data-testid='threat-intel-summary']")
    assert has_element?(view, "a[href='/settings/networks/threat-intel']", "Manage")
    assert has_element?(view, "a[data-testid='alerts-feed-empty'][href='/observability/alerts']")
  end

  test "dashboard data hydrates while camera previews are still opening", %{conn: conn} do
    test_pid = self()
    camera_source_id = Ecto.UUID.generate()
    stream_profile_id = Ecto.UUID.generate()

    alert =
      alert_fixture(%{
        title: "Dashboard hydration relay probe",
        severity: :warning,
        description: "Verifies relay control does not gate dashboard hydration"
      })

    put_env!(
      :camera_relay_candidate_loader,
      fn _scope, _limit ->
        [
          %{
            camera_source_id: camera_source_id,
            stream_profile_id: stream_profile_id,
            label: "Hydration camera",
            detail: "Primary stream",
            session: nil,
            error: nil
          }
        ]
      end
    )

    put_env!(
      :camera_relay_session_manager,
      CameraRelaySessionManagerStub
    )

    put_env!(
      :camera_relay_session_manager_open_result,
      fn ^camera_source_id, ^stream_profile_id, _opts ->
        send(test_pid, {:camera_preview_open_started, self()})

        receive do
          :finish_camera_preview ->
            {:ok, %{id: Ecto.UUID.generate(), status: :opening}}
        end
      end
    )

    {:ok, view, _html} = live(conn, ~p"/dashboard")

    assert_receive {:camera_preview_open_started, preview_task}, 10_000

    # Dashboard slices hydrate asynchronously; the feed must arrive while the
    # camera preview task is still blocked.
    assert eventually_has_element?(
             view,
             "[data-testid='alerts-feed'] a[href='/alerts/#{alert.id}']",
             5_000
           )

    send(preview_task, :finish_camera_preview)
    _html = render_async(view, 5_000)
  end

  test "dashboard KPI metadata includes drill-downs for conditionally hidden cards" do
    cards = Data.empty().kpi_cards

    assert Enum.find(cards, &(&1.title == "Camera Fleet")).href == "/cameras"
    assert Enum.find(cards, &(&1.title == "Wi-Fi Coverage")).href == "/spatial/field-surveys"
  end

  test "load_inventory counts active devices by canonical availability state, unknown included" do
    %{device_summary: baseline} = Data.load_inventory(nil)
    Fixtures.insert_availability_devices!()

    %{device_summary: summary} = Data.load_inventory(nil)

    assert summary.total == baseline.total + 3
    assert summary.available == baseline.available + 1
    assert summary.unavailable == baseline.unavailable + 1
    assert summary.unknown == baseline.unknown + 1
  end

  describe "camera pages before a relay session opens" do
    setup %{conn: conn} do
      test_pid = self()

      {:ok, source} =
        CameraSource.create_source(
          %{
            device_uid: "sr:#{Ecto.UUID.generate()}",
            vendor: "axis",
            vendor_camera_id: "opening-#{Ecto.UUID.generate()}",
            display_name: "Example opening camera",
            availability_status: "online",
            assigned_agent_id: "agent-example-1",
            assigned_gateway_id: "gateway-example-1"
          },
          actor: system_actor()
        )

      {:ok, _profile} =
        CameraStreamProfile.create_profile(
          %{camera_source_id: source.id, profile_name: "Low Stream", relay_eligible: true},
          actor: system_actor()
        )

      relay_id = Ecto.UUID.generate()

      # The open blocks until the test releases it. It gives up after a few
      # seconds so a page that opens inside mount still renders, without a
      # session.
      overrides = [
        camera_relay_session_manager: CameraRelaySessionManagerStub,
        camera_relay_session_manager_open_result: fn _camera_id, _stream_id, _opts ->
          send(test_pid, {:relay_open_started, self()})

          receive do
            :finish_relay_open ->
              {:ok, %RelaySession{id: relay_id, status: :active, media_ingest_id: "core-media-example"}}
          after
            3_000 -> {:error, "relay open was not released"}
          end
        end,
        camera_relay_poll_interval_ms: 120_000
      ]

      Enum.each(overrides, fn {key, value} -> put_env!(key, value) end)

      %{conn: log_in_user(conn, admin_user_fixture()), source: source, source_id: source.id, relay_id: relay_id}
    end

    for {page, player_prefix} <- [{:multiview, "camera-multiview-relay"}, {:detail, "camera-detail-relay"}] do
      test "#{page} renders while its relay session is still opening", ctx do
        path = if unquote(page) == :multiview, do: "/cameras", else: "/cameras/#{ctx.source_id}"
        {:ok, view, _html} = live(ctx.conn, path)

        assert_receive {:relay_open_started, open_pid}, 5_000
        assert render(view) =~ "Opening camera relay"

        send(open_pid, :finish_relay_open)
        _html = render_async(view, 5_000)
        assert has_element?(view, "##{unquote(player_prefix)}-#{ctx.relay_id}")
      end
    end

    test "detail opens the relay for a source with an agent and no stored gateway", ctx do
      {:ok, _} = CameraSource.update_source(ctx.source, %{assigned_gateway_id: nil}, actor: system_actor())
      {:ok, view, _html} = live(ctx.conn, "/cameras/#{ctx.source_id}")

      assert_receive {:relay_open_started, open_pid}, 5_000
      send(open_pid, :finish_relay_open)
      _html = render_async(view, 5_000)
      assert has_element?(view, "#camera-detail-relay-#{ctx.relay_id}")
    end

    test "detail explains that a source without an agent cannot open a relay", ctx do
      {:ok, _} = CameraSource.update_source(ctx.source, %{assigned_agent_id: nil}, actor: system_actor())
      {:ok, view, _html} = live(ctx.conn, "/cameras/#{ctx.source_id}")

      assert render_async(view, 5_000) =~ "Camera source has no assigned agent"
      refute_received {:relay_open_started, _}
    end

    test "a layout change waits for the relay open in flight and the newest layout wins", ctx do
      {:ok, view, _html} = live(ctx.conn, "/cameras")
      assert_receive {:relay_open_started, first_open}, 5_000

      view |> element("button[phx-value-count='8']") |> render_click()
      view |> element("button[phx-value-count='16']") |> render_click()
      refute_receive {:relay_open_started, _}, 300

      send(first_open, :finish_relay_open)
      assert_receive {:relay_open_started, latest_open}, 5_000
      send(latest_open, :finish_relay_open)
      _html = render_async(view, 5_000)

      assert has_element?(view, ".sr-camera-multiview-16")
      assert has_element?(view, "#camera-multiview-relay-#{ctx.relay_id}")
      refute_receive {:relay_open_started, _}, 300
    end
  end

  describe "camera preview viewer teardown" do
    setup %{conn: conn} do
      test_pid = self()
      user = admin_user_fixture()

      {:ok, source} =
        CameraSource.create_source(
          %{
            device_uid: "sr:#{Ecto.UUID.generate()}",
            vendor: "axis",
            vendor_camera_id: "preview-#{Ecto.UUID.generate()}",
            display_name: "Example preview camera",
            availability_status: "online"
          },
          actor: system_actor()
        )

      profile_id = Ecto.UUID.generate()
      session = %RelaySession{id: Ecto.UUID.generate(), status: :active, media_ingest_id: "core-media-example"}

      candidate = %{
        camera_source_id: source.id,
        stream_profile_id: profile_id,
        label: source.display_name,
        detail: "Primary stream",
        source_status: "online",
        session: nil,
        error: nil
      }

      overrides = [
        camera_relay_candidate_loader: fn _scope, _limit ->
          send(test_pid, {:preview_candidates_loaded, source.id})
          [candidate]
        end,
        camera_relay_session_manager: CameraRelaySessionManagerStub,
        camera_relay_session_manager_open_result: fn camera_id, stream_id, _opts ->
          send(test_pid, {:preview_opened, camera_id, stream_id})
          {:ok, session}
        end,
        camera_relay_poll_interval_ms: 120_000
      ]

      Enum.each(overrides, fn {key, value} -> put_env!(key, value) end)

      %{conn: log_in_user(conn, user), source_id: source.id, profile_id: profile_id, relay_id: session.id}
    end

    for {path, tiles_key, player_prefix} <- [
          {"/dashboard", :camera_preview_tiles, "dashboard-camera-relay"},
          {"/cameras", :camera_tiles, "camera-multiview-relay"}
        ] do
      test "#{path} keeps its mounted preview after viewers close WebRTC", ctx do
        %{conn: conn, relay_id: relay_id, source_id: source_id, profile_id: profile_id} = ctx
        {:ok, view, _html} = live(conn, unquote(path))
        _html = render_async(view, @dashboard_load_timeout)
        player_selector = "##{unquote(player_prefix)}-#{relay_id}"

        assert has_element?(view, player_selector)
        assert_received {:preview_candidates_loaded, ^source_id}
        assert_received {:preview_opened, ^source_id, ^profile_id}

        before_socket = :sys.get_state(view.pid).socket
        tiles = Map.fetch!(before_socket.assigns, unquote(tiles_key))
        assert MapSet.member?(before_socket.assigns.camera_relay_subscriptions, relay_id)
        monitor = Process.monitor(view.pid)

        # A second viewer can close the same shared session from another page.
        for _viewer <- 1..2 do
          viewer_id = Ecto.UUID.generate()
          :ok = RelayPubSub.viewer_join(relay_id, viewer_id, %{transport: "membrane_webrtc"})

          :ok =
            RelayPubSub.viewer_leave(relay_id, viewer_id, %{
              transport: "membrane_webrtc",
              reason: "viewer closed webrtc signaling session"
            })

          # The broadcast and this barrier originate in this process, so the
          # closure has been handled before state and rendering are asserted.
          after_socket = :sys.get_state(view.pid).socket
          assert Map.fetch!(after_socket.assigns, unquote(tiles_key)) == tiles
          assert Process.alive?(view.pid)
          assert render(view) =~ "Example preview camera"
          assert has_element?(view, player_selector)
        end

        send(view.pid, {:unexpected_relay_event, %{relay_session_id: relay_id}})
        assert render(view) =~ "Example preview camera"
        refute_received {:DOWN, ^monitor, :process, _, _}
        refute_received {:preview_candidates_loaded, _}
        refute_received {:preview_opened, _, _}
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  test "NetFlow map hourly rollup predicate includes the current aggregate bucket" do
    assert Data.netflow_map_time_predicate("bucket") == "f.bucket >= date_trunc('hour', $1::timestamptz)"
    assert Data.netflow_map_time_predicate("time") == "f.time >= $1"
  end

  test "dashboard falls back to NetFlow for unsupported map modes", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html = render_hook(view, "select_map_view", %{"map_view" => "unsupported"})

    assert html =~ "NetFlow Map"
    assert has_element?(view, "a[href='/netflow-map?window=last_15m']", "Full Screen")
  end

  test "dashboard selects the default dashboard package map view", %{conn: conn} do
    route_slug = "dashboard-default-map-#{System.unique_integer([:positive])}"
    Fixtures.default_map!(route_slug)

    {:ok, view, _html} = live(conn, ~p"/dashboard")
    html = render_async(view, @dashboard_load_timeout)

    assert html =~ "Default Map Package"
    assert has_element?(view, "option[value='dashboard:#{route_slug}'][selected]")
    assert has_element?(view, "a[href='/dashboards/#{route_slug}']", "Full Screen")
    refute has_element?(view, "#ops-traffic-map[phx-hook='OperationsTrafficMap']")
  end

  test "dashboard package topbar builder opens as dashboard catalog search", %{conn: conn} do
    route_slug = "dashboard-builder-map-#{System.unique_integer([:positive])}"
    Fixtures.default_map!(route_slug)

    {:ok, view, _html} = live(conn, ~p"/dashboards/#{route_slug}")
    expected_query = "in:dashboards dashboard_ref:#{route_slug} limit:100"

    assert has_element?(view, "#srql-query-bar input[name='q'][value='#{expected_query}']")

    html = render_click(view, "srql_builder_toggle", %{})

    assert has_element?(view, "#srql-query-bar input[name='q'][value='#{expected_query}']")
    # The builder opens on the dashboards catalog entity, fully representable.
    assert html =~ "Query Builder"
    assert html =~ ~r/<option value="dashboards" selected/
    refute html =~ "can't be fully represented"
    refute html =~ "can’t be fully represented"
  end

  test "renders virtualization efficiency panel from SRQL inventory", %{conn: conn} do
    unique = Fixtures.insert_virtualization_inventory!()

    {:ok, view, _html} = live(conn, ~p"/dashboard")
    html = render_async(view, @dashboard_load_timeout)

    assert has_element?(view, "[data-testid='virtualization-efficiency']")
    assert html =~ "Virtualization Efficiency"
    assert html =~ "Proxmox"
    assert html =~ "Running"
    assert html =~ "Pressure"
    assert html =~ "Pressure sources"
    assert html =~ "dashboard-pve-#{unique}"
    assert html =~ "local-zfs"
    assert html =~ "1 storage warnings"

    # The datastore bar is the fullest datastore, not usage across both, and it
    # names the one it describes.
    fullest = view |> element("[data-testid='virtualization-fullest-datastore']") |> render()
    assert fullest =~ "Fullest datastore: local-zfs"
    assert fullest =~ "92.0%"
    refute fullest =~ "archive-dir"

    # Summary tiles (except Pressure, which expands in-card sources) deep-link to
    # filtered device inventory queries.
    assert has_element?(view, "a[href*='/devices'][href*='type'][href*='Hypervisor']")
    assert has_element?(view, "a[href*='/devices'][href*='type'][href*='Virtual']", "Guests")
    assert has_element?(view, "a[href*='/devices'][href*='is_available']", "Running")
    assert has_element?(view, "a[href='#virtualization-pressure-details']", "Pressure")
  end

  test "renders honest empty states for feeds that are not implemented yet", %{conn: conn} do
    put_env!(:serviceradar_core, :alert_evaluation_mode, :active)
    # The shared-fixture lane can hold OCSF events committed by other tests.
    # Clear the default events window (last_24h, raw-table path) inside this
    # test's sandbox transaction; the rollback restores them afterwards.
    Repo.query!("DELETE FROM platform.ocsf_events WHERE time >= now() - interval '25 hours'", [])

    {:ok, view, _html} = live(conn, ~p"/dashboard")

    # Wait for every dashboard slice, including the events window, to finish
    # loading so the empty state is asserted on hydrated data, not the mount.
    _html = render_async(view, @dashboard_load_timeout)

    assert has_element?(view, "[data-testid='traffic-map-empty']")
    assert has_element?(view, "[data-testid='security-events-empty']", "No event trend data")
    assert has_element?(view, "[data-testid='alerts-feed-empty']", "No alerts in the last 24 hours")
    refute has_element?(view, "[data-testid='fieldsurvey-heatmap']")
    refute has_element?(view, "[data-testid='camera-operations']")
  end

  test "alerts feed keeps older retained alerts out of the default dashboard window", %{conn: conn} do
    put_env!(:serviceradar_core, :alert_evaluation_mode, :active)
    alert = Fixtures.retained_alert!()

    {:ok, view, _html} = live(conn, ~p"/dashboard")
    # The initial render also shows an empty feed. Wait for the data before checking it.
    _html = render_async(view, @dashboard_load_timeout)

    refute has_element?(view, "[data-testid='alerts-feed'] a[href='/alerts/#{alert.id}']")
    assert has_element?(view, "[data-testid='alerts-feed-empty']", "No alerts in the last 24 hours")
    assert has_element?(view, "a[data-testid='alerts-feed-empty'][href='/observability/alerts']")
  end

  defp eventually_has_element?(view, selector, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_has_element?(view, selector, deadline)
  end

  defp poll_has_element?(view, selector, deadline) do
    cond do
      has_element?(view, selector) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(50)
        poll_has_element?(view, selector, deadline)
    end
  end
end
