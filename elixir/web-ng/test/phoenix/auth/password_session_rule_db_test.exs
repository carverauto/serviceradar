defmodule ServiceRadarWebNGWeb.Auth.PasswordSessionRuleDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers
  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias Phoenix.LiveView
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNGWeb.StreamSignIn
  alias ServiceRadarWebNGWeb.UserAuth
  alias ServiceRadarWebNGWeb.UserSocket

  @moduletag :web_ng_shared_fixture_db

  @sso %{"service_radar_auth_method" => "oidc", "iss" => "https://idp.example.com"}

  setup do
    restore_sign_in_policy_on_exit()
    put_auth_mode(:active_sso)
    %{user: record_password_sign_in(viewer_user_fixture())}
  end

  test "a password session is refused everywhere once its account needs SSO", %{user: user} do
    session = session(user)
    assert ways_in(session, user) == [request: true, page: true, sudo: true, channel: true, bearer: true]

    put_local_login(user, false)
    assert ways_in(session, user) == [request: false, page: false, sudo: false, channel: false, bearer: false]

    # The session is not renewed either: the request has cleared it.
    refute get_session(request(session), "user_refresh_token")
  end

  test "a password session is refused once the installation requires SSO", %{user: user} do
    put_local_login(user, false)
    put_auth_mode(:password_only)
    session = session(user)
    assert Keyword.values(ways_in(session, user)) == List.duplicate(true, 5)

    # Settings that cannot be read end nothing.
    put_auth_mode({:error, :unavailable})
    assert Keyword.values(ways_in(session, user)) == List.duplicate(true, 5)

    put_auth_mode(:active_sso)
    assert Keyword.values(ways_in(session, user)) == List.duplicate(false, 5)
  end

  test "a session from single sign-on goes on", %{user: user} do
    session = session(user, @sso)
    put_local_login(user, false)

    assert Keyword.values(ways_in(session, user)) == List.duplicate(true, 5)
  end

  describe "a stream" do
    test "asks what its request was signed in with", %{user: user} do
      by_password = check(request(session(user)), user)
      by_sso = check(request(session(user, @sso)), user)
      assert {by_password.(), by_sso.()} == {:ok, :ok}

      put_local_login(user, false)
      assert {by_password.(), by_sso.()} == {{:error, :ended}, :ok}
    end

    test "asks for the token of a password", %{user: user} do
      {:ok, _token, claims} = Guardian.create_api_token(user, claims: Guardian.password_claims())
      check = build_conn() |> StreamSignIn.put_token(claims) |> check(user)
      assert check.() == :ok

      put_local_login(user, false)
      assert check.() == {:error, :ended}
    end

    test "has ended when the user's sign-ins have", %{user: user} do
      issued_at = System.system_time(:second) - 60
      check = build_conn() |> StreamSignIn.put_session(%{"iat" => issued_at}, @sso) |> check(user)
      assert check.() == :ok

      TokenRevocation.end_user_sessions(user.id, :password_changed)
      assert check.() == {:error, :ended}
    end

    test "has ended with the grant behind its token", %{user: user} do
      {grant, tokens} = sign_in(user, installation(), sso([]))
      {:ok, _user, claims} = Guardian.verify_token(tokens.access_token, token_type: "api")
      check = build_conn() |> StreamSignIn.put_token(claims) |> check(user)
      assert check.() == :ok

      McpOAuthGrant.revoke!(grant, actor: system_actor())
      assert check.() == {:error, :ended}
    end

    test "has ended when the grant came from a password its account may not use", %{user: user} do
      {_grant, tokens} = sign_in(user, installation())
      {:ok, _user, claims} = Guardian.verify_token(tokens.access_token, token_type: "api")
      check = build_conn() |> StreamSignIn.put_token(claims) |> check(user)
      assert check.() == :ok

      put_local_login(user, false)
      assert check.() == {:error, :ended}
    end

    test "goes on when nobody signed in for its request, as with an API key", %{user: user} do
      put_local_login(user, false)
      assert check(build_conn(), user).() == :ok
    end
  end

  # What a browser keeps after a sign-in, with which it comes back.
  defp session(user, identity_claims \\ %{}) do
    {:ok, conn} =
      build_conn() |> init_test_session(%{}) |> UserAuth.put_user_session(user, %{identity_claims: identity_claims})

    get_session(conn)
  end

  defp request(session) do
    build_conn() |> init_test_session(session) |> UserAuth.fetch_current_scope_for_user([])
  end

  defp check(conn, user), do: StreamSignIn.check(conn, user.id)

  defp ways_in(session, %User{id: user_id}) do
    bearer = build_conn() |> init_test_session(%{}) |> put_req_header("authorization", "Bearer #{session["user_token"]}")

    [
      request: signed_in?(request(session).assigns, user_id),
      page: mounted?(:require_authenticated, session),
      sudo: mounted?(:require_sudo_mode, session),
      channel: match?({:ok, _socket}, UserSocket.connect(%{}, %Phoenix.Socket{}, %{session: session})),
      bearer: signed_in?(UserAuth.fetch_current_scope_for_user(bearer, []).assigns, user_id)
    ]
  end

  defp mounted?(hook, session) do
    socket = %LiveView.Socket{endpoint: ServiceRadarWebNGWeb.Endpoint, assigns: %{__changed__: %{}, flash: %{}}}

    match?({:cont, _socket}, UserAuth.on_mount(hook, %{}, session, socket))
  end

  defp signed_in?(assigns, user_id), do: match?(%{current_scope: %{user: %{id: ^user_id}}}, assigns)
end
