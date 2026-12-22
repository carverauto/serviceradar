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
    only: [assign!: 3, camera!: 1, grant!: 3, group!: 0, group!: 1, revoke!: 2, system: 0, user!: 1]

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Inventory.Device
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.CameraFleetSummary
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub
  alias ServiceRadarWebNGWeb.CameraArchiveAccess
  alias ServiceRadarWebNGWeb.DashboardLive.Data.ServiceSparklines

  @moduletag :web_ng_shared_fixture_db

  @view "devices.cameras.view"
  @recordings "devices.cameras.recordings.view"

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

    revoke!(ctx.member, grant)
    send(view.pid, {:camera_relay_state, %{relay_session_id: session.id}})
    refute has_element?(view, link)
    refute render(view) =~ ctx.granted.source.display_name
  end

  test "a tile opens the recordings workspace only for a camera whose recordings the viewer may open",
       %{conn: conn} = ctx do
    recorded = group!()
    both = camera!([ctx.gate, recorded])
    grant!(ctx.member, ctx.region, [@view])
    grant!(ctx.member, recorded, [@recordings])

    {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")
    render_async(view)

    assert has_element?(view, "#camera-multiview-tile-link-#{ctx.granted.id}[href='/cameras/#{ctx.granted.id}']")

    assert has_element?(
             view,
             "#camera-multiview-tile-link-#{both.id}[href='/cameras/#{both.id}/recordings?mode=timeline']"
           )
  end

  test "a user with no camera access is refused on /cameras", %{conn: conn} = ctx do
    {:ok, view, _html} = live(log_in_user(conn, ctx.member), ~p"/cameras")

    assert render_async(view) =~ "You are not authorized to view camera streams."
    refute_received {:open_session, _source_id, _profile_id, _opts}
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

  test "in:cameras returns, counts and pages only the caller's cameras", ctx do
    scope = Scope.for_user(ctx.member)
    assert {:error, :forbidden} = SRQL.query("in:cameras", %{scope: scope})
    assert {:error, :forbidden} = SRQL.query("in:cameras", %{})

    second = camera!([ctx.gate])
    grant = grant!(ctx.member, ctx.region, [@view])
    update_device!(ctx.granted, %{region: "invented-west", model: "INV-1", tags: %{"Gate" => "B12"}})
    update_device!(ctx.other, %{region: "invented-west", model: "INV-1", tags: %{"Gate" => "B12"}})
    granted = Enum.sort([ctx.granted.id, second.id])

    assert ids("in:cameras", scope) == granted
    assert ids("in:cameras include_retired:true sort:vendor:desc", scope) == granted
    assert [%{"total" => 2}] = rows(~s|in:cameras stats:"count() as total"|, scope)

    assert {:ok, %{"results" => [first], "pagination" => %{"next_cursor" => cursor}}} =
             SRQL.query("in:cameras", %{scope: scope, limit: 1})

    assert {:ok, %{"results" => [last]}} = SRQL.query("in:cameras", %{scope: scope, limit: 1, cursor: cursor})
    assert Enum.sort([first["id"], last["id"]]) == granted

    for filter <- ["tags.Gate:B12", "region:invented-west", "model:INV-1"] do
      assert ids("in:cameras #{filter}", scope) == [ctx.granted.id], filter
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

  defp update_device!(camera, attrs) do
    {:ok, device} = Device.get_by_uid(camera.device_uid, false, actor: system())
    device |> Ash.Changeset.for_update(:update, attrs, actor: system()) |> Ash.update!()
  end

  # Records every relay the page asks for and answers with an opening session.
  defp route_relays_to_stub do
    settings = [
      camera_relay_session_manager: CameraRelaySessionManagerStub,
      camera_relay_session_manager_test_pid: self(),
      camera_relay_session_manager_open_result: fn _source_id, _profile_id, _opts ->
        {:ok, %RelaySession{id: Ecto.UUID.generate(), status: :opening}}
      end
    ]

    for {key, value} <- settings do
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
end
