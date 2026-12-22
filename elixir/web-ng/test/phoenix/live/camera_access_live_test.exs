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
    only: [assign!: 3, camera!: 1, grant!: 3, group!: 0, group!: 1, revoke!: 2, user!: 1]

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.CameraFleetSummary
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
