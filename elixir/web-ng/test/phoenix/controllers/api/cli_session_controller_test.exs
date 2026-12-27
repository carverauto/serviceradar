defmodule ServiceRadarWebNGWeb.Api.CliSessionControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.CliSession
  alias ServiceRadar.Identity.DeviceAuthorization
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNG.Repo

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :api_auth, [])
    Application.put_env(:serviceradar_web_ng, :api_auth, Keyword.put(previous, :api_keys, ["static-cli-test-key"]))
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :api_auth, previous) end)
    :ok
  end

  test "static API keys and narrow-scoped tokens are rejected" do
    viewer = AccountsFixtures.user_fixture(%{role: :viewer})
    session = mint_session(viewer, "BCDF-GHJK")

    assert build_conn()
           |> put_req_header("x-api-key", "static-cli-test-key")
           |> get(~p"/api/v1/cli-sessions")
           |> json_response(401)

    {:ok, narrow_token, _} = Guardian.create_api_token(viewer, scopes: ["dashboard.publish"])

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{narrow_token}")
           |> get(~p"/api/v1/cli-sessions")
           |> json_response(403)

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{narrow_token}")
           |> delete(~p"/api/v1/cli-sessions/#{session.jti}")
           |> json_response(403)
  end

  test "viewer with read_own and revoke_own lists and revokes only own sessions" do
    viewer = AccountsFixtures.user_fixture(%{role: :viewer})
    other = AccountsFixtures.user_fixture(%{role: :viewer})

    own = mint_session(viewer, "LMNP-QRST")
    theirs = mint_session(other, "VWXZ-BCDF")

    conn = log_in_api_user(build_conn(), viewer)

    list_resp = conn |> get(~p"/api/v1/cli-sessions") |> json_response(200)
    assert list_resp["scope"] == "own"
    jtis = Enum.map(list_resp["sessions"], & &1["jti"])
    assert own.jti in jtis
    refute theirs.jti in jtis
    refute Enum.any?(list_resp["sessions"], &Map.has_key?(&1, "user_id"))

    assert conn
           |> get(~p"/api/v1/cli-sessions?user_id=#{other.id}")
           |> json_response(403)

    assert conn
           |> delete(~p"/api/v1/cli-sessions/#{theirs.jti}")
           |> json_response(403)

    revoked = conn |> delete(~p"/api/v1/cli-sessions/#{own.jti}") |> json_response(200)
    assert revoked["status"] == "revoked"
    assert {:error, :revoked} = TokenRevocation.check_revoked(own.jti)
  end

  test "admin with read_any and revoke_any lists all and revokes another user's session" do
    admin = AccountsFixtures.user_fixture(%{role: :admin})
    target = AccountsFixtures.user_fixture(%{role: :viewer})
    session = mint_session(target, "GHJK-LMNP")

    conn = log_in_api_user(build_conn(), admin)

    list_resp = conn |> get(~p"/api/v1/cli-sessions") |> json_response(200)
    assert list_resp["scope"] == "any"
    assert Enum.any?(list_resp["sessions"], &(&1["jti"] == session.jti and &1["user_id"] == target.id))

    older = mint_session(target, "MNPQ-RSTV")
    other = AccountsFixtures.user_fixture(%{role: :viewer})
    other_newest = mint_session(other, "WXZB-CDFG")
    set_issued_at!(older, -7200)
    set_issued_at!(session, -3600)
    set_issued_at!(other_newest, -60)

    limited = conn |> get(~p"/api/v1/cli-sessions?user_id=#{target.id}&limit=1") |> json_response(200)
    assert Enum.map(limited["sessions"], & &1["jti"]) == [session.jti]

    for query <- ["limit=0", "limit="] do
      assert conn |> get("/api/v1/cli-sessions?#{query}") |> json_response(400)
    end

    revoked = conn |> delete(~p"/api/v1/cli-sessions/#{session.jti}") |> json_response(200)
    assert revoked["status"] == "revoked"
    assert revoked["revoked_by"] == admin.id
    assert {:error, :revoked} = TokenRevocation.check_revoked(session.jti)

    retried =
      build_conn()
      |> log_in_api_user(target)
      |> delete(~p"/api/v1/cli-sessions/#{session.jti}")
      |> json_response(200)

    assert retried["revoked_by"] == admin.id
    assert retried["revoked_at"] == revoked["revoked_at"]
  end

  test "a session past expires_at but not yet swept is listed as expired, never active" do
    viewer = AccountsFixtures.user_fixture(%{role: :viewer})
    admin = AccountsFixtures.user_fixture(%{role: :admin})
    live = mint_session(viewer, "BCDF-LMNP")
    lapsed = mint_session(viewer, "GHJK-QRST")
    expire!(lapsed)

    own = build_conn() |> log_in_api_user(viewer) |> get(~p"/api/v1/cli-sessions") |> json_response(200)
    own_jtis = Enum.map(own["sessions"], & &1["jti"])
    assert live.jti in own_jtis
    refute lapsed.jti in own_jtis

    all =
      build_conn()
      |> log_in_api_user(admin)
      |> get(~p"/api/v1/cli-sessions?user_id=#{viewer.id}")
      |> json_response(200)

    statuses = Map.new(all["sessions"], &{&1["jti"], &1["status"]})
    assert statuses[live.jti] == "active"
    assert statuses[lapsed.jti] == "expired"
  end

  test "sessions issued before a user-wide revocation are reported revoked and leave the own list" do
    viewer = AccountsFixtures.user_fixture(%{role: :viewer})
    admin = AccountsFixtures.user_fixture(%{role: :admin})
    session = mint_session(viewer, "LMNP-VWXZ")

    :ok = TokenRevocation.revoke_all_for_user(viewer.id, reason: :password_changed)

    all =
      build_conn()
      |> log_in_api_user(admin)
      |> get(~p"/api/v1/cli-sessions?user_id=#{viewer.id}")
      |> json_response(200)

    assert Enum.find(all["sessions"], &(&1["jti"] == session.jti))["status"] == "revoked"

    Process.sleep(1_100)

    own = build_conn() |> log_in_api_user(viewer) |> get(~p"/api/v1/cli-sessions") |> json_response(200)
    refute Enum.any?(own["sessions"], &(&1["jti"] == session.jti))
  end

  test "structured and blank user_id filters are rejected instead of ignored" do
    admin = AccountsFixtures.user_fixture(%{role: :admin})

    for query <- ["user_id[]=abc", "user_id=", "user_id=%20"] do
      assert build_conn()
             |> log_in_api_user(admin)
             |> get("/api/v1/cli-sessions?#{query}")
             |> json_response(400)
             |> Access.get("error") == "invalid_user_id"
    end
  end

  test "caller missing cli.session permissions receives 403" do
    viewer = AccountsFixtures.user_fixture(%{role: :viewer})

    restricted =
      restrict_user(viewer, Enum.reject(Catalog.permissions_for_role(:viewer), &String.starts_with?(&1, "cli.session.")))

    session = mint_session(restricted, "QRST-VWXZ")

    conn = log_in_api_user(build_conn(), restricted)
    assert conn |> get(~p"/api/v1/cli-sessions") |> json_response(403)
    assert conn |> delete(~p"/api/v1/cli-sessions/#{session.jti}") |> json_response(403)
  end

  defp mint_session(user, code_prefix) do
    actor = SystemActor.system(:cli_session_controller_test)
    code = "#{code_prefix}-#{System.unique_integer([:positive])}"

    {:ok, device_row} =
      DeviceAuthorization.create(
        %{
          device_code_hash: :sha256 |> :crypto.hash(code) |> Base.encode16(case: :lower),
          user_code: String.slice(code, 0, 9),
          client_id: "serviceradar-cli",
          scope: "dashboard.publish",
          expires_at: DateTime.shift(DateTime.utc_now(), minute: 15),
          interval_seconds: 5
        },
        actor: actor
      )

    {:ok, _approved} = DeviceAuthorization.approve(device_row, user.id, actor: actor)
    {:ok, _jwt, claims} = Guardian.create_api_token(user, scopes: ["dashboard.publish"], ttl: {30, :day})

    {:ok, session} =
      CliSession.create(
        %{
          jti: claims["jti"],
          device_authorization_id: device_row.id,
          user_id: user.id,
          client_id: "serviceradar-cli",
          scope: "dashboard.publish",
          issued_at: DateTime.from_unix!(claims["iat"]),
          expires_at: DateTime.from_unix!(claims["exp"])
        },
        actor: actor
      )

    session
  end

  defp expire!(session) do
    {1, _} =
      Repo.update_all(
        from(s in "cli_sessions", prefix: "platform", where: s.jti == ^session.jti),
        set: [expires_at: DateTime.shift(DateTime.utc_now(), minute: -1)]
      )
  end

  defp set_issued_at!(session, offset_seconds) do
    {1, _} =
      Repo.update_all(
        from(s in "cli_sessions", prefix: "platform", where: s.jti == ^session.jti),
        set: [issued_at: DateTime.shift(DateTime.utc_now(), second: offset_seconds)]
      )
  end

  defp restrict_user(user, permissions) do
    actor = SystemActor.system(:cli_session_controller_test)

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "no-cli-#{System.unique_integer([:positive])}", permissions: permissions},
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: actor)
    RBAC.invalidate_user_cache(updated.id)
    RBAC.clear_process_cache()
    updated
  end
end
