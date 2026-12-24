defmodule ServiceRadarWebNGWeb.Auth.PasswordGrantPolicyDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ExUnit.CaptureLog
  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserAuthEvent
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.PasswordLogin

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @address "192.0.2.10"
  @password "test_password_123!"

  setup do
    restore_sign_in_policy_on_exit()
    put_auth_mode(:active_sso)
    %{user: put_local_login(user_fixture(), false)}
  end

  test "an account that needs SSO gets the answer of a wrong password", %{user: user} do
    assert [refused, wrong] = for(password <- [@password, "wrong"], do: answer(grant(user, password)))

    assert refused == wrong
    assert {401, _headers, body} = refused
    assert Jason.decode!(body)["error"] == "invalid_grant"
  end

  test "a refusal reads the database as often as a wrong password", %{user: user} do
    # Both start with the settings in the cache.
    grant(user, "wrong")

    assert queries(fn -> grant(user, @password) end) == queries(fn -> grant(user, "wrong") end)
  end

  test "both web forms answer a refusal as a wrong password", %{user: user} do
    for path <- ["/auth/sign-in", "/auth/local/sign-in"] do
      refused = web_form(user, @password, path)
      wrong = web_form(user, "wrong", path)

      assert is_nil(get_session(refused, "user_token"))
      assert redirected_to(refused) == redirected_to(wrong)
      assert Phoenix.Flash.get(refused.assigns.flash, :error) == Phoenix.Flash.get(wrong.assigns.flash, :error)
    end
  end

  test "a refusal uses the limits of a wrong password", %{user: user} do
    for _ <- 1..4, do: assert(json_response(grant(user, @password), 401))
    web_form(user, @password)
    assert json_response(grant(user, @password), 429)["error"] == "slow_down"

    {limit, _window} = RateLimiter.resolve_bucket(:auth_password_address)
    assert RateLimiter.remaining(:auth_password_address, @address) == limit - 5
  end

  test "a refusal is recorded as a failed password, with its reason", %{user: user} do
    grant(user, @password)
    grant(user, "wrong")
    web_form(user, @password)

    recorded = user |> failures() |> Enum.map(&{&1.ip, &1.details["method"], &1.details["reason"]}) |> Enum.sort()

    assert recorded ==
             Enum.sort([
               {@address, "oauth_password_grant", "local_login_denied"},
               {@address, "oauth_password_grant", nil},
               {@address, "password", "local_login_denied"}
             ])
  end

  test "refusals lock the account like as many wrong passwords", %{user: user} do
    other = put_local_login(user_fixture(), false)

    for {account, password} <- [{user, @password}, {other, "wrong"}] do
      # Each from an address of its own, whose limits it does not fill.
      answers = for host <- 1..21, do: grant(from_address({198, 51, 100, host}), account, password).status

      assert answers == List.duplicate(401, 20) ++ [423]
    end
  end

  test "a refusal is logged as on the web form", %{user: user} do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    line = "Local login denied by policy (SSO-enforced) for #{user.email}"

    assert capture_log(fn -> grant(user, @password) end) =~ line
    assert capture_log(fn -> web_form(user, @password) end) =~ line
    refute capture_log(fn -> grant(user, "wrong") end) =~ line
  end

  test "settings that cannot be read permit only accounts with local sign-in", %{user: user} do
    put_auth_mode({:error, :unavailable})

    assert json_response(grant(user, @password), 401)["error"] == "invalid_grant"
    assert issued_to(grant(put_local_login(user, true), @password)) == user.id
  end

  test "whoever may use the web form gets a token", %{user: user} do
    put_break_glass(true)
    assert issued_to(grant(user, @password)) == user.id

    put_break_glass(false)
    put_auth_mode(:password_only)
    assert issued_to(grant(user, @password)) == user.id

    put_auth_mode(:active_sso)
    assert issued_to(grant(put_local_login(user, true), @password)) == user.id
  end

  test "a token is good only while its account may sign in with the password", %{user: user} do
    user = put_local_login(user, true)
    token = json_response(grant(user, @password), 200)["access_token"]
    assert {:ok, _user, _claims} = Guardian.verify_token(token, token_type: "api")

    put_local_login(user, false)
    assert Guardian.verify_token(token, token_type: "api") == {:error, :local_login_denied}

    # Nobody has decided anything while the settings cannot be read.
    put_auth_mode({:error, :unavailable})
    assert {:ok, _user, _claims} = Guardian.verify_token(token, token_type: "api")
  end

  test "a token is recorded as a sign-in, and as one under break glass", %{user: user} do
    put_break_glass(true)
    assert issued_to(grant(user, @password)) == user.id

    events = events(user)
    assert events |> Enum.map(& &1.auth_method) |> Enum.sort() == ["break_glass_local_login", "oauth_password_grant"]
    assert Enum.all?(events, &(&1.event_type == "login" and &1.ip == @address and &1.user_agent == "example-script/1.0"))
  end

  test "a refusal is recorded as no sign-in", %{user: user} do
    grant(user, @password)
    assert events(user) == []
  end

  test "a password that has been changed since it was checked is not confirmed", %{user: user} do
    {:ok, verified} = User.authenticate(user.email, @password, actor: system_actor())
    assert PasswordLogin.confirm(verified) == :ok

    # Even the same password, set again, is a new one.
    User.admin_set_password!(user, %{password: @password}, actor: system_actor())
    assert PasswordLogin.confirm(verified) == {:error, :password_changed}
  end

  test "a deactivated account gets the answer of a wrong password" do
    # The last active administrator cannot be deactivated.
    user = viewer_user_fixture()
    User.deactivate!(user, %{}, actor: system_actor())

    assert answer(grant(user, @password)) == answer(grant(user, "wrong"))
  end

  defp grant(conn \\ from_address(), user, password) do
    conn
    |> put_req_header("user-agent", "example-script/1.0")
    |> post("/oauth/token", %{
      "grant_type" => "password",
      "username" => to_string(user.email),
      "password" => password
    })
  end

  defp web_form(user, password, path \\ "/auth/sign-in") do
    from_address()
    |> put_req_header("accept", "text/html")
    |> post(path, %{"user" => %{"email" => to_string(user.email), "password" => password}})
  end

  defp from_address(address \\ {192, 0, 2, 10}), do: %{build_conn() | remote_ip: address}

  # The tables this process queries while `fun` runs. A request runs in it.
  defp queries(fun) do
    test = self()
    handler = "queries-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:service_radar, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test, do: send(test, {handler, metadata.source})
      end,
      nil
    )

    fun.()
    :telemetry.detach(handler)
    received(handler)
  end

  defp received(handler) do
    receive do
      {^handler, source} -> [source | received(handler)]
    after
      0 -> []
    end
  end

  # Everything a client can compare, without what differs between any two requests.
  defp answer(conn) do
    headers = Enum.reject(conn.resp_headers, fn {name, _value} -> name =~ ~r/request-id|ratelimit|content-security/ end)
    {conn.status, headers, conn.resp_body}
  end

  defp issued_to(conn) do
    token = json_response(conn, 200)["access_token"]
    assert {:ok, user, _claims} = Guardian.verify_token(token, token_type: "api")
    user.id
  end

  defp events(user) do
    UserAuthEvent
    |> Ash.Query.filter(user_id == ^user.id)
    |> Ash.read!(actor: system_actor())
  end

  defp failures(user) do
    Events.flush()
    account = Lockouts.account_key(to_string(user.email))

    SecurityEvent
    |> Ash.Query.filter(kind == :login_failed and actor_id == ^account)
    |> Ash.read!(actor: system_actor())
  end
end
