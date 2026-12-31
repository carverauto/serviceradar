defmodule ServiceRadarWebNGWeb.Auth.PasskeysDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias Plug.CSRFProtection.InvalidCSRFTokenError
  alias ServiceRadar.Identity.CliAuthCleanupWorker
  alias ServiceRadar.Identity.Passkey
  alias ServiceRadar.Identity.PasskeyChallenge
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserAuthEvent
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.Passkeys
  alias ServiceRadarWebNG.Auth.Passkeys.Ceremonies
  alias ServiceRadarWebNG.Auth.Passkeys.Management
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Auth.PasswordReset
  alias ServiceRadarWebNGWeb.MobileOAuthHelpers, as: Mobile
  alias ServiceRadarWebNGWeb.PasskeyAuthenticator, as: Authenticator
  alias ServiceRadarWebNGWeb.StreamSignIn
  alias ServiceRadarWebNGWeb.UserAuth

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @origin "https://monitor.example.org:8443"
  @password "test_password_123!"
  @keys "/api/v1/user/passkeys"
  @policy "/api/v1/auth/passkey-policy"
  @registration @keys <> "/registration"
  @login "/auth/passkeys"

  setup do
    restore_sign_in_policy_on_exit()
    configure_passkey_origin()
    on_exit(fn -> Events.flush() end)
    admin = admin_user_fixture()
    owner = viewer_user_fixture()
    %{owner: owner, admin: admin, key: Authenticator.new()}
  end

  test "a current administrator enables the feature, a stale scope cannot manage it", ctx do
    admin = browser(ctx.admin)
    assert %{"enabled" => false} = admin |> get(@policy) |> json_response(200)
    assert ctx.owner |> browser() |> put(@policy, %{enabled: true}) |> json_response(403)
    assert build_conn() |> request(@login <> "/options") |> json_response(401)

    assert %{"enabled" => true, "origin" => @origin} = admin |> put(@policy, %{enabled: true}) |> json_response(200)
    ConfigCache.refresh()
    assert {:ok, @origin} = Passkeys.availability()
    assert admin |> delete("/api/v1/users/#{Ecto.UUID.generate()}/passkeys") |> json_response(404)

    # Never trust privileges captured by an earlier socket render.
    stale = UserAuth.scope_for_user(ctx.admin)
    _another_admin = admin_user_fixture()
    assert {:ok, _} = Ash.update(ctx.admin, %{role: :viewer}, action: :update_role, actor: system_actor())
    assert {:error, :current_authority_denied} = Management.update_policy(stale, false)
    assert {:error, :current_authority_denied} = Management.clear(stale, ctx.owner.id)
    assert admin |> delete("/api/v1/users/#{ctx.owner.id}/passkeys") |> json_response(403)
  end

  test "registration, owner summary, rename and mobile sign-in use the real verifier and preserve consent", ctx do
    enable(ctx)
    {id, handle} = register(ctx)
    owner = browser(ctx.owner)
    assert %{"passkeys" => [summary], "eligible" => true} = owner |> get(@keys) |> json_response(200)
    assert summary |> Map.keys() |> Enum.sort() == ~w(id inserted_at label last_used_at)
    assert summary["label"] == "Laptop"
    assert summary["last_used_at"] == nil

    assert %{"passkey" => %{"label" => "Office"}} =
             owner |> patch(@keys <> "/" <> id, %{label: "Office"}) |> json_response(200)

    phone = Mobile.installation()
    authorization = get(build_conn(), "/oauth/authorize", phone.params)
    assert redirected_to(authorization) == "/users/log-in"
    {started, options} = start_login(recycle(authorization))
    credential = Authenticator.assertion(ctx.key, options, handle, counter: 1)
    signed_in = finish(started, @login, credential)
    assert %{"redirect_to" => "/oauth/consent"} = json_response(signed_in, 200)
    assert get_session(signed_in, "mcp_oauth_request")["installation_id"] == phone.id
    assert get_session(signed_in, "identity_claims") == %{"service_radar_auth_method" => "passkey"}
    refute get_session(signed_in, "oauth_request_idp_refresh")

    token = get_session(signed_in, "user_token")
    assert {:ok, user, %{"service_radar_auth_method" => "passkey"}} = Guardian.verify_token(token)
    assert user.id == ctx.owner.id and user.last_auth_method == :passkey
    assert owner |> get(@keys) |> json_response(200) |> get_in(["passkeys", Access.at(0), "last_used_at"])
    assert [event] = login_events(user.id)
    assert event.auth_method == "passkey"

    # Replaying the old encrypted cookie cannot redeem a consumed challenge.
    assert started |> finish(@login, credential) |> json_response(410)
    {retry, opts} = start_login()
    repeated = Authenticator.assertion(ctx.key, opts, handle, counter: 1)
    assert retry |> finish(@login, repeated) |> json_response(401)
    assert [_] = login_events(user.id)
  end

  test "revoking one passkey phone preserves the other installation and enrolled credential", ctx do
    enable(ctx)
    {id, handle} = register(ctx)
    {phone, first} = Mobile.sign_in(ctx.owner, Mobile.installation(), %{auth_method: :passkey})
    {tablet, second} = Mobile.sign_in(ctx.owner, Mobile.installation(), %{auth_method: :passkey})
    assert phone.auth_method == :passkey
    assert first |> bootstrap() |> json_response(200)

    owner = browser(ctx.owner)
    assert %{"devices" => devices} = owner |> get("/api/v1/mobile-devices") |> json_response(200)

    assert Enum.sort(Enum.map(devices, &{&1["id"], &1["auth_method"]})) ==
             Enum.sort([{phone.id, "passkey"}, {tablet.id, "passkey"}])

    assert %{"status" => "revoked"} = owner |> delete("/api/v1/mobile-devices/#{phone.id}") |> json_response(200)
    assert first |> bootstrap() |> json_response(401)
    assert {:error, :invalid_grant} = Mobile.refresh(first.refresh_token)
    assert second |> bootstrap() |> json_response(200)
    assert {:ok, rotated} = Mobile.refresh(second.refresh_token)
    assert rotated |> bootstrap() |> json_response(200)
    assert [%{id: ^id}] = keys(ctx.owner.id)

    {started, options} = start_login()
    assert started |> finish(@login, Authenticator.assertion(ctx.key, options, handle)) |> json_response(200)
  end

  test "web sign-in keeps the original deep link and disabling the policy ends the passkey session", ctx do
    enable(ctx)
    {_id, handle} = register(ctx)
    conn = init_test_session(build_conn(), %{user_return_to: "/settings/profile"})
    {started, options} = start_login(conn)
    signed_in = finish(started, @login, Authenticator.assertion(ctx.key, options, handle))
    assert %{"redirect_to" => "/settings/profile"} = json_response(signed_in, 200)
    token = get_session(signed_in, "user_token")
    assert {:ok, _, _} = Guardian.verify_token(token)
    refute get_session(signed_in, :passkey_browser)
    refute get_session(signed_in, :user_return_to)

    assert ctx.admin |> browser() |> put(@policy, %{enabled: false}) |> json_response(200)
    put_cached_passkey_policy(true)
    claims = get_session(signed_in, "identity_claims")
    assert {:error, :local_login_denied} = Guardian.verify_token(token)
    refute UserAuth.session_permitted?(claims, ctx.owner)

    assert {:error, _} =
             build_conn()
             |> init_test_session(get_session(signed_in))
             |> assign(:current_scope, UserAuth.scope_for_user(ctx.owner))
             |> UserAuth.keepalive_session()

    stream_conn = StreamSignIn.put_session(signed_in, %{"iat" => System.system_time(:second)}, claims)
    assert StreamSignIn.check(stream_conn, ctx.owner.id).() == {:error, :ended}
  end

  test "scheduled cleanup removes an abandoned enrollment and preserves the current one", ctx do
    enable(ctx)
    start_registration(ctx.owner)
    start_registration(ctx.admin)
    expire_enrollment(ctx.owner.id)
    assert [_] = challenges(ctx.owner.id)
    assert [current] = challenges(ctx.admin.id)

    assert :ok = CliAuthCleanupWorker.perform(%Oban.Job{args: %{}})
    assert [] == challenges(ctx.owner.id)
    assert [^current] = challenges(ctx.admin.id)
  end

  test "a browser cannot enroll without its own fresh password and matching unexpired challenge", ctx do
    enable(ctx)
    owner = browser(ctx.owner)

    for password <- [nil, "wrong password"] do
      assert owner |> request(@registration <> "/options", %{password: password, label: "Device"}) |> json_response(401)
    end

    assert [] == challenges(ctx.owner.id)
    {started, options} = start_registration(ctx.owner)
    response = Authenticator.registration(ctx.key, options)
    assert owner |> request(@registration <> "/finish", %{credential: response}) |> json_response(410)
    assert [_] = challenges(ctx.owner.id)

    # Starting again supersedes the first ceremony in this browser.
    replacement = request(recycle(started), @registration <> "/options", %{label: "New", password: @password})
    assert json_response(replacement, 200)
    assert started |> finish(@registration, response) |> json_response(401)
    assert [] == challenges(ctx.owner.id)

    {started, options} = start_registration(ctx.owner)
    expire_enrollment(ctx.owner.id)
    assert started |> finish(@registration, Authenticator.registration(ctx.key, options)) |> json_response(410)
    assert [] == keys(ctx.owner.id)
  end

  test "roles never confer another user's rename or enrollment rights, admin clearing cancels pending proof", ctx do
    enable(ctx)
    {id, handle} = register(ctx)
    other = viewer_user_fixture()
    admin = browser(ctx.admin)
    {pending, options} = start_registration(ctx.owner)
    {started, login} = start_login()

    for user <- [ctx.admin, other] do
      assert user |> browser() |> get(@keys) |> json_response(200) |> Map.fetch!("passkeys") == []
      assert user |> browser() |> patch(@keys <> "/" <> id, %{label: "Other"}) |> json_response(404)
      assert user |> browser() |> delete(@keys <> "/" <> id) |> json_response(404)
      assert [] == Ash.read!(Passkey, actor: user)
    end

    [key] = keys(ctx.owner.id)
    refute Ash.can?({key, :rename, %{label: "Other"}}, other)
    refute Ash.can?({key, :clear}, other)
    assert {:error, _} = ServiceRadar.Identity.Passkeys.clear(ctx.owner.id, actor: other)
    assert [_] = keys(ctx.owner.id)
    assert [_] = challenges(ctx.owner.id)
    assert other |> browser() |> delete("/api/v1/users/#{ctx.owner.id}/passkeys") |> json_response(403)
    assert admin |> delete("/api/v1/users/#{ctx.owner.id}/passkeys") |> response(204) == ""
    assert [] == keys(ctx.owner.id)
    assert [] == challenges(ctx.owner.id)

    assert pending
           |> finish(@registration, Authenticator.registration(Authenticator.new(), options))
           |> json_response(410)

    assert started |> finish(@login, Authenticator.assertion(ctx.key, login, handle)) |> json_response(401)
  end

  test "a credential belongs to one account and a policy change stops an unfinished enrollment", ctx do
    enable(ctx)
    {id, _handle} = register(ctx)
    other = viewer_user_fixture()
    {duplicate, options} = start_registration(other)
    assert duplicate |> finish(@registration, Authenticator.registration(ctx.key, options)) |> json_response(401)
    assert [] == keys(other.id)
    assert [%{id: ^id}] = keys(ctx.owner.id)

    {pending, options} = start_registration(other)
    assert ctx.admin |> browser() |> put(@policy, %{enabled: false}) |> json_response(200)
    # Even if discovery is stale, completion reads the current deployment policy.
    put_cached_passkey_policy(true)

    assert pending
           |> finish(@registration, Authenticator.registration(Authenticator.new(), options))
           |> json_response(401)

    assert [] == keys(other.id)
    assert [] == challenges(other.id)
  end

  test "requests for disabled policy and locked accounts cannot commit sign-in", ctx do
    enable(ctx)
    {id, handle} = register(ctx)
    {started, options} = start_login()
    lock(ctx.owner)

    owner_id = ctx.owner.id
    denied = %{"error" => "passkey_denied"}
    enrollment = request(browser(ctx.owner), @registration <> "/options", %{password: @password, label: "Phone"})
    assert json_response(enrollment, 401) == denied
    assert [] == challenges(owner_id)
    assertion = finish(started, @login, Authenticator.assertion(ctx.key, options, handle))
    assert json_response(assertion, 401) == denied
    refute get_session(assertion, :user_token)
    assert [] == login_events(owner_id)
    Events.flush()

    # The target is known from the credential. Only enrollment has an authenticated actor.
    events =
      Repo.query!(
        """
        SELECT actor_id, details->>'operation' FROM platform.security_events
        WHERE kind = 'passkey' AND details->>'user_id' = $1 AND details->>'outcome' = 'account_locked'
        ORDER BY details->>'operation'
        """,
        [owner_id]
      )

    assert [[nil, "finish"], [^owner_id, "registration_options"]] = events.rows
    assert [%{last_used_at: nil}] = keys(ctx.owner.id)

    assert ctx.admin |> browser() |> put(@policy, %{enabled: false}) |> json_response(200)
    ConfigCache.refresh()
    assert build_conn() |> request(@login <> "/options") |> json_response(401)
    assert ctx.owner |> browser() |> delete(@keys <> "/" <> id) |> response(204) == ""
    assert [] == keys(ctx.owner.id)
  end

  test "login timestamps are only recorded after passkey confirmation accepts the session", ctx do
    enable(ctx)
    {_id, handle} = register(ctx)
    {started, options} = start_login()
    credential = Authenticator.assertion(ctx.key, options, handle, counter: 2)
    assert {:ok, verified} = Ceremonies.finish(get_session(started, :passkey_browser), @origin, credential)

    assert [%{sign_count: 2}] = keys(ctx.owner.id)
    reloaded = Ash.get!(User, ctx.owner.id, actor: system_actor())
    assert {reloaded.last_login_at, reloaded.last_auth_method, reloaded.authenticated_at} == {nil, nil, nil}

    lock(ctx.owner)
    assert {:error, {:account_locked, _}} = Ceremonies.confirm(verified, @origin)
    after_lock = Ash.get!(User, ctx.owner.id, actor: system_actor())
    assert {after_lock.last_login_at, after_lock.last_auth_method, after_lock.authenticated_at} == {nil, nil, nil}

    assert ctx.admin |> browser() |> put(@policy, %{enabled: false}) |> json_response(200)
    other = viewer_user_fixture()
    assert {:error, :denied} = Ceremonies.confirm(other, @origin)
    disabled = Ash.get!(User, other.id, actor: system_actor())
    assert {disabled.last_login_at, disabled.last_auth_method, disabled.authenticated_at} == {nil, nil, nil}
  end

  test "owner deletion and provider takeover both reject an outstanding assertion", ctx do
    enable(ctx)
    {id, handle} = register(ctx)
    {started, options} = start_login()
    assert ctx.owner |> browser() |> delete(@keys <> "/" <> id) |> response(204) == ""
    assert started |> finish(@login, Authenticator.assertion(ctx.key, options, handle)) |> json_response(401)

    {_id, handle} = register(ctx)
    {started, options} = start_login()

    Repo.query!("UPDATE platform.ng_users SET external_id = $1 WHERE id = $2", [
      "subject-example",
      Ecto.UUID.dump!(ctx.owner.id)
    ])

    put_break_glass(true)
    assert started |> finish(@login, Authenticator.assertion(ctx.key, options, handle)) |> json_response(401)
    assert [] == login_events(ctx.owner.id)
  end

  for method <- [:reset, :change, :replace] do
    test "#{method} removes both an enrolled credential and in-flight enrollment", ctx do
      enable(ctx)
      register(ctx)
      {started, options} = start_registration(ctx.owner)
      assert [_] = keys(ctx.owner.id)
      assert [_] = challenges(ctx.owner.id)

      assert {:ok, _} = replace_password(unquote(method), ctx.owner)
      assert [] == keys(ctx.owner.id)
      assert [] == challenges(ctx.owner.id)
      refute finish(started, @registration, Authenticator.registration(Authenticator.new(), options)).status == 201
    end
  end

  test "management requires a real browser, CSRF and the configured origin", ctx do
    enable(ctx)
    token = get_session(browser(ctx.admin), "user_token")
    bearer = put_req_header(build_conn(), "authorization", "Bearer #{token}")
    assert bearer |> get(@policy) |> json_response(403)
    assert build_conn() |> get(@keys) |> json_response(401)

    assert build_conn()
           |> put_req_header("origin", "https://other.example.org")
           |> post(@login <> "/options")
           |> json_response(401)

    for {conn, path} <- [{build_conn(), @login <> "/options"}, {browser(ctx.owner), @registration <> "/options"}] do
      assert_raise InvalidCSRFTokenError, fn ->
        conn |> put_private(:plug_skip_csrf_protection, false) |> request(path)
      end
    end
  end

  test "a rate-limited ceremony issues nothing, abandoned and unknown credentials never lock an account", ctx do
    enable(ctx)
    {started, options} = start_login()
    session = get_session(started, :passkey_browser)
    key = :sha256 |> :crypto.hash(session) |> Base.url_encode64(padding: false)
    {limit, _} = RateLimiter.resolve_bucket(:auth_passkey_session)
    for _ <- 1..limit, do: RateLimiter.record(:auth_passkey_session, key)
    assert started |> recycle() |> request(@login <> "/options") |> json_response(429)
    assert started |> finish(@login, Authenticator.assertion(ctx.key, options, "YWJj")) |> json_response(429)

    {other, options} = start_login()
    assert other |> finish(@login, Authenticator.assertion(ctx.key, options, "YWJj")) |> json_response(401)
    assert nil == ServiceRadar.Security.Lockouts.active_lockout(to_string(ctx.owner.email))
  end

  test "the address limit covers new browsers as well as a known session", ctx do
    enable(ctx)
    address = "192.0.2.55"
    {limit, _} = RateLimiter.resolve_bucket(:auth_passkey_address)
    for _ <- 1..limit, do: RateLimiter.record(:auth_passkey_address, address)
    conn = %{build_conn() | remote_ip: {192, 0, 2, 55}}
    denied = request(conn, @login <> "/options")
    assert %{"error" => "rate_limited"} = json_response(denied, 429)
    refute get_session(denied, :passkey_browser)
    assert build_conn() |> request(@login <> "/options") |> json_response(200)
  end

  test "request logs hide personal passkey labels", ctx do
    enable(ctx)
    label = "Synthetic private label"
    owner = browser(ctx.owner)

    previous = Logger.get_module_level(Phoenix.Logger)

    on_exit(fn ->
      case previous do
        [] -> Logger.delete_module_level(Phoenix.Logger)
        [{Phoenix.Logger, level}] -> Logger.put_module_level(Phoenix.Logger, level)
      end
    end)

    log =
      ExUnit.CaptureLog.capture_log([level: :debug], fn ->
        Logger.put_module_level(Phoenix.Logger, :debug)
        assert owner |> request(@registration <> "/options", %{password: @password, label: label}) |> json_response(200)
      end)

    assert log =~ "PasskeyController.registration_options"
    assert log =~ "label"
    refute log =~ label
    refute log =~ @password
  end

  test "audit records outcomes without the challenge, key id, response, password or label", ctx do
    enable(ctx)
    {started, options} = start_registration(ctx.owner)
    response = Authenticator.registration(ctx.key, options, flags: 0x41)
    assert started |> finish(@registration, response) |> json_response(401)
    Events.flush()

    events =
      SecurityEvent
      |> Ash.Query.filter(kind == :passkey and actor_id == ^ctx.owner.id)
      |> Ash.read!(actor: system_actor())

    assert Enum.any?(events, &(&1.details["outcome"] == "passkey_denied"))

    for sensitive <- [
          options["challenge"],
          response["id"],
          response["response"]["attestationObject"],
          @password,
          "Laptop"
        ] do
      refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ sensitive
    end
  end

  defp replace_password(:reset, owner) do
    {:ok, token, _} = Guardian.create_access_token(owner, token_type: "reset")
    PasswordReset.complete(token, "test_replacement_123!")
  end

  defp replace_password(:change, owner) do
    fields = %{
      current_password: @password,
      password: "test_replacement_123!",
      password_confirmation: "test_replacement_123!"
    }

    User.change_password(owner, fields, actor: system_actor())
  end

  defp replace_password(:replace, owner),
    do: User.admin_set_password(owner, %{password: "test_replacement_123!"}, actor: system_actor())

  defp bootstrap(tokens) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{tokens.access_token}")
    |> get("/api/mobile/v1/bootstrap")
  end

  defp browser(user), do: log_in_user(build_conn(), user)

  defp request(conn, path, body \\ %{}) do
    conn
    |> put_req_header("origin", @origin)
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end

  defp finish(started, prefix, response), do: request(recycle(started), prefix <> "/finish", %{credential: response})

  defp enable(ctx) do
    assert %{"enabled" => true} = ctx.admin |> browser() |> put(@policy, %{enabled: true}) |> json_response(200)
    assert {:ok, %{passkeys_enabled: true}} = ConfigCache.refresh()
  end

  defp register(ctx) do
    {started, options} = start_registration(ctx.owner)
    ended = finish(started, @registration, Authenticator.registration(ctx.key, options))
    %{"passkey" => %{"id" => id}} = json_response(ended, 201)
    {id, options["user"]["id"]}
  end

  defp start_registration(user) do
    conn = request(browser(user), @registration <> "/options", %{password: @password, label: "Laptop"})
    {conn, json_response(conn, 200)["publicKey"]}
  end

  defp start_login(conn \\ build_conn()) do
    conn = request(conn, @login <> "/options")
    {conn, json_response(conn, 200)["publicKey"]}
  end

  defp keys(user_id), do: Passkey |> Ash.Query.filter(user_id == ^user_id) |> Ash.read!(actor: system_actor())

  defp challenges(user_id),
    do: PasskeyChallenge |> Ash.Query.filter(user_id == ^user_id) |> Ash.read!(actor: system_actor())

  defp login_events(user_id) do
    UserAuthEvent
    |> Ash.Query.filter(user_id == ^user_id and event_type == "login")
    |> Ash.read!(actor: system_actor())
  end

  defp expire_enrollment(id) do
    Repo.query!("UPDATE platform.passkey_challenges SET expires_at = now() WHERE user_id = $1", [Ecto.UUID.dump!(id)])
  end

  defp lock(user) do
    AuthLockout.lock_actor!(
      %{actor_id: to_string(user.email), reason: "test", expires_at: DateTime.shift(DateTime.utc_now(), hour: 1)},
      actor: system_actor()
    )
  end
end
