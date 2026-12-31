defmodule ServiceRadarWebNGWeb.OAuthSessionApprovalDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import ServiceRadarWebNGWeb.MobileOAuthHelpers
  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias Guardian.Token.Jwt
  alias ServiceRadar.Identity.CliAuthorizationCode
  alias ServiceRadar.Identity.DeviceAuthorization
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.Users
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNGWeb.UserAuth

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @sso %{"service_radar_auth_method" => "oidc", "iss" => "https://idp.example.com", "sid" => "sid-1"}

  setup do
    restore_sign_in_policy_on_exit()
    put_auth_mode(:active_sso)
    %{user: operator()}
  end

  test "browser consent is required on every mobile authorization for passkey and provider sessions", %{user: user} do
    configure_passkey_origin()
    put_passkey_policy(true)

    for claims <- [%{"service_radar_auth_method" => "passkey"}, @sso] do
      phone = installation()
      conn = user |> browser(claims) |> get("/oauth/authorize", phone.params)
      assert redirected_to(conn) == "/oauth/consent"

      {:ok, view, html} = live(conn, ~p"/oauth/consent")
      assert html =~ to_string(user.email)
      assert {:error, {:redirect, %{to: url}}} = render_click(view, "approve", %{})
      assert {:ok, _tokens} = Server.exchange_code(code_params(code(url), phone))

      next = installation(id: phone.id)
      repeated = user |> browser(claims) |> get("/oauth/authorize", next.params)
      assert redirected_to(repeated) == "/oauth/consent"
      {:ok, _view, html} = live(repeated, ~p"/oauth/consent")
      assert html =~ to_string(user.email)
    end
  end

  describe "an app sign-in" do
    test "is approved by a session from after the user's sign-ins were ended, not from before" do
      for claims <- [%{}, @sso] do
        # A new password ends every sign-in from before it, so each round has its own user.
        user = operator()
        before = session(user, issued_seconds_ago: 60)
        User.admin_set_password!(user, %{password: "test_password_456!"}, actor: system_actor())

        assert approve_app(user, before, claims) == {:error, :session_ended}
        assert grants(user) == []
        assert {:ok, _grant, _url} = approve_app(user, session(user, issued_seconds_ago: -1), %{})
      end
    end

    test "is decided by the account as it is now", %{user: user} do
      session = session(user)
      put_local_login(user, false)

      # `user` is what the page loaded before.
      assert user.local_login_enabled
      assert approve_app(user, session, %{}) == {:error, :local_login_denied}

      User.deactivate!(user, %{}, actor: system_actor())
      assert approve_app(user, session, @sso) == {:error, :session_ended}
      assert grants(user) == []
    end

    # The read fails inside PostgreSQL, which aborts the approval's transaction.
    # The rename is rolled back with the test's sandbox.
    test "is refused, storing nothing, when the user's ended sign-ins cannot be read", %{user: user} do
      session = session(user)
      ServiceRadar.Repo.query!("ALTER TABLE platform.token_revocations RENAME TO token_revocations_unreadable")

      capture_log(fn ->
        assert approve_app(user, session, %{}) == {:error, :revocation_unavailable}
      end)

      assert grants(user) == []
    end

    test "reports a passkey sign-in message when passkeys are disabled on a password-only installation", %{user: user} do
      configure_passkey_origin()
      put_auth_mode(:password_only)
      put_passkey_policy(true)
      user = put_local_login(user, false)
      phone = installation()

      conn = user |> browser(%{"service_radar_auth_method" => "passkey"}) |> get("/oauth/authorize", phone.params)
      {:ok, view, _html} = live(conn, ~p"/oauth/consent")

      put_passkey_policy(false)

      html = render_click(view, "approve", %{})
      assert html =~ "Passkey sign-in is no longer allowed for this account. Sign out, then sign in again."
      refute html =~ "organization&#39;s SSO"
      refute html =~ "organization's SSO"
      assert grants(user) == []
    end

    test "reports a temporary failure when password or passkey policy cannot be read", %{user: user} do
      configure_passkey_origin()
      put_auth_mode(:password_only)
      put_passkey_policy(true)
      user = put_local_login(user, false)
      phone = installation()

      pw_conn = user |> browser(%{}) |> get("/oauth/authorize", phone.params)
      {:ok, pw_view, _html} = live(pw_conn, ~p"/oauth/consent")
      put_auth_mode({:error, :unavailable})

      assert approve_app(user, session(user), %{}) == {:error, :revocation_unavailable}
      assert render_click(pw_view, "approve", %{}) =~ "Your sign-in cannot be checked right now. Try again shortly."
      assert grants(user) == []

      put_auth_mode(:password_only)

      pk_conn =
        user |> browser(%{"service_radar_auth_method" => "passkey"}) |> get("/oauth/authorize", installation().params)

      {:ok, pk_view, _html} = live(pk_conn, ~p"/oauth/consent")
      ServiceRadar.Repo.query!("ALTER TABLE platform.auth_settings RENAME TO auth_settings_unreadable")

      assert approve_app(user, session(user), %{"service_radar_auth_method" => "passkey"}) ==
               {:error, :revocation_unavailable}

      assert render_click(pk_view, "approve", %{}) =~ "Your sign-in cannot be checked right now. Try again shortly."
      assert grants(user) == []
    end
  end

  describe "a CLI session" do
    test "is approved by a password session only while its account may use a password" do
      for {path, stored} <- cli_requests() do
        user = operator()
        {:ok, view, _html} = user |> browser(%{}) |> live(path)
        # The page stays open: only the account changes.
        put_local_login(user, false)

        assert render_click(view, "approve") =~ "must sign in via your organization"
        assert stored.(user) == []
      end
    end

    test "reports passkey denial without naming SSO on a password-only installation" do
      configure_passkey_origin()
      put_auth_mode(:password_only)
      put_passkey_policy(true)

      for {path, stored} <- cli_requests() do
        user = put_local_login(operator(), false)
        {:ok, view, _html} = user |> browser(%{"service_radar_auth_method" => "passkey"}) |> live(path)
        put_passkey_policy(false)

        html = render_click(view, "approve")
        assert html =~ "Passkey sign-in is no longer allowed for this account. Sign out, then sign in again."
        refute html =~ "organization&#39;s SSO"
        refute html =~ "organization's SSO"
        assert stored.(user) == []

        put_passkey_policy(true)
      end
    end

    test "reports a temporary failure when sign-in policy cannot be read" do
      for {path, stored} <- cli_requests() do
        put_auth_mode(:password_only)
        user = put_local_login(operator(), false)
        {:ok, view, _html} = user |> browser(%{}) |> live(path)
        put_auth_mode({:error, :unavailable})

        assert render_click(view, "approve") =~ "Your sign-in cannot be checked right now. Try again shortly."
        assert stored.(user) == []
      end
    end

    test "is approved by an SSO session whether or not its account may use a password", %{user: user} do
      user = put_local_login(user, false)

      for {path, stored} <- cli_requests() do
        {:ok, view, _html} = user |> browser(@sso) |> live(path)
        render_click(view, "approve")

        assert [_approval] = stored.(user)
      end
    end

    test "is not approved on a page left open since before the user's sign-ins were ended" do
      for {path, stored} <- cli_requests() do
        # A new password ends every sign-in from before it, so each page has its own user.
        user = operator()
        {:ok, view, _html} = user |> browser(%{}, issued_seconds_ago: 60) |> live(path)
        # Moves the marker without the message that closes the page.
        User.admin_set_password!(user, %{password: "test_password_456!"}, actor: system_actor())

        assert render_click(view, "approve") =~ "Your sign-in has ended"
        assert stored.(user) == []
      end
    end
  end

  describe "an OAuth client" do
    test "is created by a password session only while its account may use a password", %{user: user} do
      {:ok, view, _html} = user |> credentials_browser(%{}) |> live("/settings/api-credentials")
      # The page stays open: only the account changes.
      put_local_login(user, false)

      for {event, params} <- new_clients() do
        assert render_submit(view, event, params) =~ "must sign in via your organization"
      end

      assert clients(user) == []
    end

    test "is created by an SSO session whether or not its account may use a password", %{user: user} do
      user = put_local_login(user, false)
      {:ok, view, _html} = user |> credentials_browser(@sso) |> live("/settings/api-credentials")

      for {event, params} <- new_clients(), do: render_submit(view, event, params)

      assert length(clients(user)) == length(new_clients())
    end

    test "is not created on a page left open since before the user's sign-ins were ended", %{user: user} do
      {:ok, view, _html} =
        user |> credentials_browser(%{}, issued_seconds_ago: 60) |> live("/settings/api-credentials")

      # Moves the marker without the message that closes the page.
      User.admin_set_password!(user, %{password: "test_password_456!"}, actor: system_actor())

      for {event, params} <- new_clients() do
        assert render_submit(view, event, params) =~ "Your sign-in has ended"
      end

      assert clients(user) == []
    end
  end

  test "a web session is not renewed after the user's sign-ins were ended", %{user: user} do
    conn = browser(user, %{}, issued_seconds_ago: 60)
    User.admin_set_password!(user, %{password: "test_password_456!"}, actor: system_actor())

    # The request was authenticated just before.
    assert {:error, conn} = conn |> assign(:current_scope, Scope.for_user(user)) |> UserAuth.keepalive_session()
    assert is_nil(get_session(conn, "user_token"))
  end

  # The lowest built-in role that may approve a CLI session.
  defp operator do
    :ok = ensure_admin_user()
    {:ok, user} = Users.update_role(user_fixture(), :operator, actor: system_actor())
    record_password_sign_in(user)
  end

  defp approve_app(user, session, claims) do
    idp = IdP.from_session(session, %Scope{user: user, identity_claims: claims})
    Server.complete_authorization(user, installation().params, idp)
  end

  defp session(user, opts \\ []), do: %{"user_token" => token(user, opts)}

  defp browser(user, claims, opts \\ []) do
    build_conn()
    |> log_in_user(user)
    |> put_session("user_token", token(user, opts))
    |> put_session("identity_claims", claims)
  end

  defp credentials_browser(user, claims, opts \\ []),
    do: user |> browser(claims, opts) |> put_session("sudo_authenticated_at", System.system_time(:second))

  defp new_clients do
    [
      {"create_client", %{"client" => %{"name" => "Example client", "scopes" => ["read"]}}},
      {"create_docs_search_client", %{"docs_search_client" => %{"name" => "Example search"}}}
    ]
  end

  defp clients(user) do
    OAuthClient
    |> Ash.Query.filter(user_id == ^user.id)
    |> Ash.read!(actor: system_actor())
  end

  # A token names whole seconds, so one from the second of the change is refused.
  defp token(user, opts) do
    issued_at = System.system_time(:second) - Keyword.get(opts, :issued_seconds_ago, 0)
    {:ok, _token, claims} = Guardian.create_access_token(user)
    {:ok, token} = Jwt.create_token(Guardian, %{claims | "iat" => issued_at})
    token
  end

  # Each CLI approval page with a new request, and what an approval stores for the user.
  defp cli_requests do
    code = user_code()

    DeviceAuthorization.create!(
      %{
        device_code_hash: OAuth.sha256_hex(code),
        user_code: code,
        client_id: "serviceradar-cli",
        scope: "dashboard.publish",
        expires_at: DateTime.shift(DateTime.utc_now(), minute: 15),
        interval_seconds: 5
      },
      actor: system_actor()
    )

    query =
      URI.encode_query(%{
        "response_type" => "code",
        "client_id" => "serviceradar-cli",
        "redirect_uri" => "http://127.0.0.1:4317/cli/auth/callback",
        "code_challenge" => Pkce.challenge_s256(OAuth.random_token()),
        "code_challenge_method" => "S256",
        "state" => "state-1",
        "scope" => "dashboard.publish"
      })

    [
      {"/cli/auth/device?user_code=#{code}", &stored(DeviceAuthorization, &1)},
      {"/api/v1/cli/auth/authorize?#{query}", &stored(CliAuthorizationCode, &1)}
    ]
  end

  defp user_code do
    letters = for _ <- 1..8, do: Enum.random(~c"BCDFGHJKLMNPQRSTVWXZ")
    letters |> Enum.chunk_every(4) |> Enum.map_join("-", &to_string/1)
  end

  defp stored(resource, user) do
    resource
    |> Ash.Query.filter(user_id == ^user.id)
    |> Ash.read!(actor: system_actor())
  end

  defp grants(user) do
    McpOAuthGrant
    |> Ash.Query.filter(user_id == ^user.id and is_nil(revoked_at))
    |> Ash.read!(actor: system_actor())
  end
end
