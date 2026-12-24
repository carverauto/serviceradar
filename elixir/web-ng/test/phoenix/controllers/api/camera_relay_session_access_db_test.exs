defmodule ServiceRadarWebNGWeb.Api.CameraRelaySessionAccessDBTest do
  @moduledoc """
  What a viewer who may not see a relay session gets from the session API and
  the relay websocket, reading real sessions. The unit tests of both inject
  their session lookup, so they cannot show how the real one reports a session
  the caller may not read.
  """
  # Device group writes flush the shared RBAC cache, so stay serial.
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadar.Test.CameraAccessFixtures,
    only: [camera!: 1, grant!: 3, group!: 0, revoke!: 2, system: 0, user!: 1]

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Channels.CameraRelayStreamHandler

  @moduletag :web_ng_shared_fixture_db

  @view "devices.cameras.view"

  setup do
    on_exit(&RBAC.invalidate_all_caches/0)

    gate = group!()
    member = user!([])
    grant = grant!(member, gate, [@view])

    %{member: member, grant: grant, granted: session!(camera!([gate])), other: session!(camera!([]))}
  end

  test "the session API answers an unseen camera's session like one that does not exist", %{conn: conn} = ctx do
    conn = log_in_user(conn, ctx.member)

    assert %{"data" => %{"id" => id}} = conn |> get(path(ctx.granted.id)) |> json_response(200)
    assert id == ctx.granted.id

    missing = conn |> get(path(Ecto.UUID.generate())) |> json_response(404)
    assert missing["error"] == "relay_session_not_found"
    assert conn |> get(path(ctx.other.id)) |> json_response(404) == missing
  end

  test "the relay websocket closes with a policy code once the viewer's grant is revoked", ctx do
    assert {:push, {:text, _snapshot}, state} = open_stream(ctx.granted, ctx.member)
    revoke!(ctx.member, ctx.grant)
    assert {:stop, :normal, {1008, _reason}, _state} = CameraRelayStreamHandler.handle_info(:poll, state)
  end

  defp path(id), do: ~p"/api/camera-relay-sessions/#{id}"

  defp open_stream(session, user) do
    CameraRelayStreamHandler.init(relay_session_id: session.id, scope: Scope.for_user(user), check_sign_in: fn -> :ok end)
  end

  defp session!(camera) do
    RelaySession.create_session!(
      %{
        camera_source_id: camera.id,
        stream_profile_id: camera.profile.id,
        agent_id: "agent-example",
        gateway_id: "gateway-example"
      },
      actor: system()
    )
  end
end
