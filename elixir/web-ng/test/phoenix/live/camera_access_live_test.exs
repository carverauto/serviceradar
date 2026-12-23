defmodule ServiceRadarWebNGWeb.CameraAccessLiveTest do
  @moduledoc """
  The web camera surfaces for a user whose only camera access is a device group
  grant. The access rule itself is covered by core's `Camera.AccessDbTest`; this
  covers that pages, counts, recordings and SRQL ask it.
  """
  # Device group writes flush the shared RBAC cache, so stay serial.
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import ServiceRadar.Test.CameraAccessFixtures,
    only: [
      assign!: 3,
      camera!: 1,
      camera!: 2,
      camera!: 3,
      grant!: 3,
      group!: 0,
      group!: 1,
      revoke!: 2,
      system: 0,
      user!: 1
    ]

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.CameraFleetSummary
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub
  alias ServiceRadarWebNGWeb.CameraArchiveAccess
  alias ServiceRadarWebNGWeb.DashboardLive.Data.ServiceSparklines

  @moduletag :web_ng_shared_fixture_db

  @view "devices.cameras.view"
  @recordings "devices.cameras.recordings.view"
  @ptz "devices.cameras.ptz.control"

  setup do
    on_exit(&RBAC.invalidate_all_caches/0)
    route_relays_to_stub()

    region = group!()
    gate = group!(region)
    member = user!(["analytics.view"])

    %{region: region, gate: gate, granted: camera!([gate]), other: camera!([]), member: member}
  end

  test "a scoped viewer opens /cameras and gets only their cameras", %{conn: conn} = ctx do
    grant = grant!(ctx.member, ctx.region, [@view])
    granted_id = ctx.granted.id

    {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")
    render_async(view)

    assert has_element?(view, "#camera-multiview-tile-link-#{granted_id}")
    refute has_element?(view, "#camera-multiview-tile-link-#{ctx.other.id}")
    assert_received {:open_session, ^granted_id, _profile_id, _opts}
    refute_received {:open_session, _source_id, _profile_id, _opts}

    assert %{total: 1, online: 1} = CameraFleetSummary.summarize(Scope.for_user(ctx.member))
    assert [_region, _gate] = ServiceSparklines.camera_group_ids(Scope.for_user(ctx.member))

    revoke!(ctx.member, grant)
    assert %{total: 0} = CameraFleetSummary.summarize(Scope.for_user(ctx.member))
    assert ServiceSparklines.camera_group_ids(Scope.for_user(ctx.member)) == []
  end

  test "a mounted /cameras tile leaves the page once its grant is revoked", %{conn: conn} = ctx do
    grant = grant!(ctx.member, ctx.region, [@view])

    session =
      RelaySession.create_session!(
        %{
          camera_source_id: ctx.granted.id,
          stream_profile_id: ctx.granted.profile.id,
          agent_id: "agent-example",
          gateway_id: "gateway-example"
        },
        actor: system()
      )

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, fn _, _, _ ->
      {:ok, session}
    end)

    {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")
    render_async(view)
    link = "#camera-multiview-tile-link-#{ctx.granted.id}"

    send(view.pid, {:camera_relay_state, %{relay_session_id: session.id}})
    assert has_element?(view, link)
    assert render(view) =~ "1 of 4 viewports are backed by active relay sessions."

    revoke!(ctx.member, grant)
    send(view.pid, {:camera_relay_state, %{relay_session_id: session.id}})
    refute has_element?(view, link)
    html = render(view)
    refute html =~ ctx.granted.source.display_name
    refute html =~ "viewports are backed by active relay sessions"
  end

  describe "the periodic access check" do
    test "takes a /cameras tile without a relay session off the page once its grant is revoked",
         %{conn: conn} = ctx do
      grant = grant!(ctx.member, ctx.region, [@view])
      put_env!(:camera_relay_session_manager_open_result, fn _, _, _ -> {:error, "camera unreachable"} end)

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")
      render_async(view)
      link = "#camera-multiview-tile-link-#{ctx.granted.id}"

      send(view.pid, :recheck_camera_access)
      assert has_element?(view, link)

      revoke!(ctx.member, grant)
      send(view.pid, :recheck_camera_access)
      refute has_element?(view, link)
      refute render(view) =~ ctx.granted.source.display_name
    end

    test "keeps a camera revoked while its relay opens off /cameras and off its own page", %{conn: conn} = ctx do
      grant = grant!(ctx.member, ctx.region, [@view])
      parent = self()

      put_env!(:camera_relay_session_manager_open_result, fn source_id, _profile_id, _opts ->
        send(parent, {:open_requested, source_id, self()})

        receive do
          {:answer, result} -> result
        end
      end)

      conn = log_in_user(conn, ctx.member)
      granted_id = ctx.granted.id
      name = ctx.granted.source.display_name

      {:ok, multiview, _html} = live(conn, ~p"/cameras")
      assert_receive {:open_requested, ^granted_id, layout_opener}, 5_000
      {:ok, detail, _html} = live(conn, ~p"/cameras/#{granted_id}")
      assert_receive {:open_requested, ^granted_id, detail_opener}, 5_000
      for view <- [multiview, detail], do: assert(render(view) =~ name)

      revoke!(ctx.member, grant)
      for view <- [multiview, detail], do: send(view.pid, :recheck_camera_access)

      for opener <- [layout_opener, detail_opener],
          do: send(opener, {:answer, {:ok, %RelaySession{id: Ecto.UUID.generate(), status: :opening}}})

      for view <- [multiview, detail], do: refute(render_async(view) =~ name)
    end

    test "keeps a spare revoked while the layout opens off /cameras", %{conn: conn} = ctx do
      kept_group = group!()
      spare_group = group!()
      kept = camera!([kept_group])
      spare = camera!([spare_group])

      grants = %{
        ctx.granted.id => grant!(ctx.member, ctx.region, [@view]),
        kept.id => grant!(ctx.member, kept_group, [@view]),
        spare.id => grant!(ctx.member, spare_group, [@view])
      }

      names = Map.new([ctx.granted, kept, spare], &{&1.id, &1.source.display_name})
      parent = self()

      put_env!(:camera_relay_session_manager_open_result, fn source_id, _profile_id, _opts ->
        send(parent, {:open_requested, source_id, self()})

        receive do
          {:answer, result} -> result
        end
      end)

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras?layout=2")
      assert_receive {:open_requested, failing_id, failing}, 5_000
      assert_receive {:open_requested, kept_id, kept_opener}, 5_000
      [spare_id] = Map.keys(grants) -- [failing_id, kept_id]

      revoke!(ctx.member, grants[spare_id])
      send(view.pid, :recheck_camera_access)
      render(view)
      send(failing, {:answer, {:error, "camera unreachable"}})
      assert_receive {:open_requested, ^spare_id, spare_opener}, 5_000

      for opener <- [spare_opener, kept_opener],
          do: send(opener, {:answer, {:ok, %RelaySession{id: Ecto.UUID.generate(), status: :opening}}})

      html = render_async(view)
      refute html =~ names[spare_id]
      assert html =~ names[kept_id]
    end

    test "empties a revoked /cameras camera's slot and keeps the other camera in its own",
         %{conn: conn} = ctx do
      kept_group = group!()
      kept = camera!([kept_group])
      revoked = grant!(ctx.member, ctx.region, [@view])
      grant!(ctx.member, kept_group, [@view])

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")
      render_async(view)
      shown = slot_camera_ids(view)
      assert shown |> Enum.reject(&is_nil/1) |> Enum.sort() == Enum.sort([ctx.granted.id, kept.id])

      revoke!(ctx.member, revoked)
      send(view.pid, :recheck_camera_access)
      assert slot_camera_ids(view) == Enum.map(shown, &if(&1 == ctx.granted.id, do: nil, else: &1))
    end

    test "keeps the /cameras tiles when the access read fails", %{conn: conn} = ctx do
      grant!(ctx.member, ctx.region, [@view])

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")
      render_async(view)
      link = "#camera-multiview-tile-link-#{ctx.granted.id}"

      Cache.put(ctx.member.id, %AuthorizationContext{device_group_ids: %{@view => ["not-a-group-id"]}})
      send(view.pid, :recheck_camera_access)
      assert has_element?(view, link)

      Cache.put(ctx.member.id, %AuthorizationContext{device_group_ids: %{@view => []}})
      send(view.pid, :recheck_camera_access)
      refute has_element?(view, link)
    end

    test "takes a dashboard summary tile and its count off once the grant is revoked, and links by grant",
         %{conn: conn} = ctx do
      recorded = group!()
      both = camera!([ctx.gate, recorded])
      grant = grant!(ctx.member, ctx.region, [@view])
      grant!(ctx.member, recorded, [@recordings])
      put_env!(:camera_relay_candidate_loader, fn _scope, _limit, _opts -> [] end)

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/dashboard")
      render_async(view)
      live_only = ~s([data-testid="camera-operations"] a[href="/cameras/#{ctx.granted.id}"])
      recordings = ~s([data-testid="camera-operations"] a[href="/cameras/#{both.id}/recordings?mode=live"])

      assert has_element?(view, live_only)
      assert has_element?(view, recordings)

      revoke!(ctx.member, grant)
      send(view.pid, :recheck_camera_access)
      refute has_element?(view, live_only)
      refute has_element?(view, recordings)

      render_async(view)
      refute has_element?(view, ~s([data-testid="camera-operations"]))
    end

    test "takes topology cluster tiles, opened and failed, off once the grant is revoked",
         %{conn: conn} = ctx do
      grant = grant!(ctx.member, ctx.region, [@view])
      failing = camera!([ctx.gate])
      failing_id = failing.id
      enable_topology!()

      put_env!(:camera_relay_session_manager_open_result, fn
        ^failing_id, _profile_id, _opts -> {:error, "camera unreachable"}
        _source_id, _profile_id, _opts -> {:ok, %RelaySession{id: Ecto.UUID.generate(), status: :opening}}
      end)

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/topology")

      render_hook(view, "god_view_open_camera_relay_cluster", %{
        "cluster_label" => "2 endpoints",
        "camera_tiles" => [
          camera_params(ctx.granted, "Invented Lobby"),
          camera_params(failing, "Invented Dock")
        ]
      })

      send(view.pid, :recheck_camera_access)
      html = render(view)
      assert html =~ "Invented Lobby"
      assert html =~ "Invented Dock"

      revoke!(ctx.member, grant)
      send(view.pid, :recheck_camera_access)
      html = render(view)
      refute html =~ "Invented Lobby"
      refute html =~ "Invented Dock"
    end

    test "takes a topology camera off once its grant is revoked, after an earlier camera's relay ended",
         %{conn: conn} = ctx do
      dock_group = group!()
      dock = camera!([dock_group])
      grant!(ctx.member, ctx.region, [@view])
      dock_grant = grant!(ctx.member, dock_group, [@view])
      enable_topology!()

      session =
        RelaySession.create_session!(
          %{
            camera_source_id: ctx.granted.id,
            stream_profile_id: ctx.granted.profile.id,
            agent_id: "agent-example",
            gateway_id: "gateway-example"
          },
          actor: system()
        )

      put_env!(:camera_relay_session_manager_open_result, fn _, _, _ -> {:ok, session} end)
      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/topology")
      render_hook(view, "god_view_open_camera_relay", camera_params(ctx.granted, "Invented Lobby"))

      RelaySession.fail_session!(session, %{failure_reason: "camera unreachable"}, actor: system())
      send(view.pid, {:refresh_camera_relay_session, session.id})

      put_env!(:camera_relay_session_manager_open_result, fn _, _, _ -> {:error, "camera unreachable"} end)
      render_hook(view, "god_view_open_camera_relay", camera_params(dock, "Invented Dock"))
      assert render(view) =~ "Invented Dock"

      revoke!(ctx.member, dock_grant)
      send(view.pid, :recheck_camera_access)
      refute render(view) =~ "Invented Dock"
    end

    test "takes a device page camera and its recordings link off as each grant is revoked", %{conn: conn} = ctx do
      viewer = user!(["devices.view"])
      view_grant = grant!(viewer, ctx.region, [@view])
      recordings_grant = grant!(viewer, ctx.gate, [@recordings])

      {:ok, view, _html} = live(log_in_user(conn, viewer), ~p"/devices/#{ctx.granted.device_uid}")
      render_async(view)
      recordings_link = "#camera-recordings-link-#{ctx.granted.id}"
      assert has_element?(view, recordings_link)

      revoke!(viewer, recordings_grant)
      send(view.pid, :recheck_camera_access)
      refute has_element?(view, recordings_link)
      assert render(view) =~ ctx.granted.source.display_name

      revoke!(viewer, view_grant)
      send(view.pid, :recheck_camera_access)
      refute render(view) =~ ctx.granted.source.display_name
    end

    test "shows the recordings page's live button only while the live grant holds", %{conn: conn} = ctx do
      grant!(ctx.member, ctx.gate, [@recordings])
      view_grant = grant!(ctx.member, ctx.region, [@view])
      path = ~p"/cameras/#{ctx.granted.id}/recordings?mode=timeline"

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), path)
      render_async(view)
      assert has_element?(view, "#camera-timeline-live-button")

      revoke!(ctx.member, view_grant)
      send(view.pid, :recheck_camera_access)
      refute has_element?(view, "#camera-timeline-live-button")

      grant!(ctx.member, ctx.region, [@view])
      send(view.pid, :recheck_camera_access)
      assert has_element?(view, "#camera-timeline-live-button")
    end

    test "disables the live page's camera controls unless the move grant holds", %{conn: conn} = ctx do
      camera = camera!([ctx.gate], %{ptz_capabilities: %{"pan_tilt" => true, "zoom" => true, "presets" => true}})
      grant!(ctx.member, ctx.region, [@view])
      grant!(ctx.member, ctx.region, [@recordings])
      pad = "[data-fullscreen-stage] [data-role=camera-ptz-pad]"

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras/#{camera.id}/recordings?mode=live")
      render_async(view)
      assert has_element?(view, pad <> "[data-disabled=true]")
      assert has_element?(view, "#camera-ptz-status", "You may not move this camera.")

      grant = grant!(ctx.member, ctx.region, [@ptz])
      send(view.pid, :recheck_camera_access)
      # No plugin found this camera, so the pad says so instead of offering a press.
      assert has_element?(view, "#camera-ptz-status", "is not running on its agent.")

      revoke!(ctx.member, grant)
      send(view.pid, :recheck_camera_access)
      assert has_element?(view, "#camera-ptz-status", "You may not move this camera.")
    end

    test "reloads dashboard counts when a grant for a camera off the panel is revoked", %{conn: conn} = ctx do
      hidden_group = group!()
      for _ <- 1..3, do: camera!([ctx.gate])
      camera!([hidden_group], %{display_name: "zz-hidden-camera"})
      grant!(ctx.member, ctx.region, [@view])
      hidden_grant = grant!(ctx.member, hidden_group, [@view])
      put_env!(:camera_relay_candidate_loader, fn _scope, _limit, _opts -> [] end)

      {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/dashboard")
      assert total_cameras(render_async(view)) == "5"
      refute render(view) =~ "zz-hidden-camera"

      revoke!(ctx.member, hidden_grant)
      send(view.pid, :recheck_camera_access)
      assert total_cameras(render_async(view)) == "4"
    end
  end

  test "a tile opens the recordings workspace only for a camera whose recordings the viewer may open",
       %{conn: conn} = ctx do
    recorded = group!()
    both = camera!([ctx.gate, recorded])
    grant!(ctx.member, ctx.region, [@view])
    recordings_grant = grant!(ctx.member, recorded, [@recordings])

    {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")
    render_async(view)
    # Wait again because layout candidates can start :camera_recording_access during the first wait.
    render_async(view)

    # The name and the picture of a tile open the same live page.
    for link <- ["tile-link", "view-link"] do
      assert has_element?(view, "#camera-multiview-#{link}-#{ctx.granted.id}[href='/cameras/#{ctx.granted.id}']")

      assert has_element?(
               view,
               "#camera-multiview-#{link}-#{both.id}[href='/cameras/#{both.id}/recordings?mode=live']"
             )
    end

    revoke!(ctx.member, recordings_grant)
    send(view.pid, :recheck_camera_access)
    assert has_element?(view, "#camera-multiview-tile-link-#{both.id}[href='/cameras/#{both.id}']")
  end

  test "a user with no camera access is refused on /cameras", %{conn: conn} = ctx do
    {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")

    assert render_async(view) =~ "You are not authorized to view camera streams."
    refute_received {:open_session, _source_id, _profile_id, _opts}

    send(view.pid, :recheck_camera_access)
    assert render(view) =~ "You are not authorized to view camera streams."
  end

  test "a camera outside the grant looks exactly like one that does not exist", %{conn: conn} = ctx do
    grant!(ctx.member, ctx.gate, [@view, @recordings])
    scope = Scope.for_user(ctx.member)

    granted_id = ctx.granted.id
    assert {:ok, _scope, %{id: ^granted_id}} = CameraArchiveAccess.source(scope, granted_id)

    outside = CameraArchiveAccess.source(scope, ctx.other.id)
    assert outside == {:error, :recording_block_not_found}
    assert outside == CameraArchiveAccess.source(scope, Ecto.UUID.generate())

    conn = log_in_user(conn, ctx.member)

    pages =
      for id <- [ctx.other.id, Ecto.UUID.generate()] do
        {:ok, view, _html} = live(conn, ~p"/cameras/#{id}")
        view |> render_async() |> String.replace(id, "CAMERA")
      end

    for page <- pages, do: refute(page =~ ctx.other.source.display_name)
    refute_received {:open_session, _source_id, _profile_id, _opts}
  end

  test "recordings close when the camera's device leaves the group", ctx do
    grant!(ctx.member, ctx.gate, [@recordings])
    scope = Scope.for_user(ctx.member)
    assert {:ok, _scope, _source} = CameraArchiveAccess.source(scope, ctx.granted.id)

    assign!(ctx.granted.device_uid, [], [ctx.gate])
    assert {:error, :recording_block_not_found} = CameraArchiveAccess.source(scope, ctx.granted.id)
  end

  test "a removed camera offers Restore only to a deleter with live access to it", %{conn: conn} = ctx do
    deleter = user!(["devices.delete"])
    grant!(deleter, ctx.region, [@recordings])
    restore = "#removed_cameras-#{ctx.granted.id}-restore"

    retire = %{reason: "operator_removed", changed_by: "test-invented", at: DateTime.utc_now()}
    ctx.granted.source |> Ash.Changeset.for_update(:retire, retire, actor: system()) |> Ash.update!()

    {:ok, view, _html} = live(log_in_user(conn, deleter), ~p"/cameras/removed")
    assert has_element?(view, "#removed_cameras-#{ctx.granted.id}")
    refute has_element?(view, restore)

    grant!(deleter, ctx.gate, [@view])
    {:ok, view, _html} = live(log_in_user(build_conn(), deleter), ~p"/cameras/removed")
    assert has_element?(view, restore)
  end

  test "in:cameras returns, counts and pages only the caller's cameras", ctx do
    scope = Scope.for_user(ctx.member)
    assert {:error, :forbidden} = SRQL.query("in:cameras", %{scope: scope})
    assert {:error, :forbidden} = SRQL.query("in:cameras", %{})

    device = %{region: "invented-west", model: "INV-1", tags: %{"Gate" => "B12"}}
    second = camera!([ctx.gate], %{}, device)
    camera!([], %{}, device)
    grant = grant!(ctx.member, ctx.region, [@view])
    granted = Enum.sort([ctx.granted.id, second.id])

    assert ids("in:cameras", scope) == granted
    assert ids("in:cameras include_retired:true sort:vendor:desc", scope) == granted
    assert [%{"total" => 2}] = rows(~s|in:cameras stats:"count() as total"|, scope)

    assert {:ok, %{"results" => [first], "pagination" => %{"next_cursor" => cursor}}} =
             SRQL.query("in:cameras", %{scope: scope, limit: 1})

    assert {:ok, %{"results" => [last]}} = SRQL.query("in:cameras", %{scope: scope, limit: 1, cursor: cursor})
    assert Enum.sort([first["id"], last["id"]]) == granted

    for filter <- ["tags.Gate:B12", "region:invented-west", "model:INV-1"] do
      assert ids("in:cameras #{filter}", scope) == [second.id], filter
    end

    assert ids("in:cameras group:#{ctx.region.name}", scope) == granted
    assert ids("in:cameras !group:#{ctx.gate.id}", scope) == []

    revoke!(ctx.member, grant)
    assert {:error, :forbidden} = SRQL.query("in:cameras", %{scope: scope})
  end

  test "in:cameras group: finds a camera through any membership, for a fleet-wide viewer", ctx do
    second_group = group!()
    assign!(ctx.granted.device_uid, [second_group], [])
    scope = Scope.for_user(user!([@view]))

    for group <- [ctx.region, ctx.gate, second_group] do
      assert ids("in:cameras group:#{group.name}", scope) == [ctx.granted.id]
    end

    assert ids("in:cameras device_uid:(#{ctx.granted.device_uid},#{ctx.other.device_uid})", scope) ==
             Enum.sort([ctx.granted.id, ctx.other.id])
  end

  defp rows(query, scope) do
    assert {:ok, %{"results" => rows}} = SRQL.query(query, %{scope: scope})
    rows
  end

  defp ids(query, scope), do: query |> rows(scope) |> Enum.map(& &1["id"]) |> Enum.sort()

  defp total_cameras(html) do
    [_, total] = Regex.run(~r/Total Cameras\s*<\/span>\s*<strong>([^<]*)<\/strong>/s, html)
    total
  end

  defp enable_topology! do
    put_env!(:god_view_enabled, true)
    put_env!(:camera_relay_poll_interval_ms, 600_000)
    previous_gate = System.get_env("SERVICERADAR_MIGRATIONS_GATE")
    System.put_env("SERVICERADAR_MIGRATIONS_GATE", "false")

    on_exit(fn ->
      if previous_gate,
        do: System.put_env("SERVICERADAR_MIGRATIONS_GATE", previous_gate),
        else: System.delete_env("SERVICERADAR_MIGRATIONS_GATE")
    end)
  end

  defp slot_camera_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-testid='camera-multiview'] > article")
    |> Enum.map(fn slot ->
      case slot |> LazyHTML.query("a[id^='camera-multiview-tile-link-']") |> LazyHTML.attribute("id") do
        ["camera-multiview-tile-link-" <> id] -> id
        [] -> nil
      end
    end)
  end

  defp camera_params(camera, label) do
    %{
      "camera_source_id" => camera.id,
      "stream_profile_id" => camera.profile.id,
      "device_uid" => camera.device_uid,
      "camera_label" => label
    }
  end

  # Records every relay the page asks for and answers with an opening session.
  defp route_relays_to_stub do
    put_env!(:camera_relay_session_manager, CameraRelaySessionManagerStub)
    put_env!(:camera_relay_session_manager_test_pid, self())

    put_env!(:camera_relay_session_manager_open_result, fn _source_id, _profile_id, _opts ->
      {:ok, %RelaySession{id: Ecto.UUID.generate(), status: :opening}}
    end)
  end

  defp put_env!(key, value) do
    previous = Application.fetch_env(:serviceradar_web_ng, key)
    Application.put_env(:serviceradar_web_ng, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:serviceradar_web_ng, key, previous)
        :error -> Application.delete_env(:serviceradar_web_ng, key)
      end
    end)
  end
end
