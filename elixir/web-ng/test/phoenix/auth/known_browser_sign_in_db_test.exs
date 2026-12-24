defmodule ServiceRadarWebNGWeb.Auth.KnownBrowserSignInDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Auth.Guardian

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @cookie "_serviceradar_web_ng_known_browser"
  @password "test_password_123!"
  @forms ["/auth/sign-in", "/auth/local/sign-in"]

  setup do
    user = user_fixture()
    %{user: user, email: to_string(user.email)}
  end

  test "a lockout stops every browser except one that signed in to that account", %{email: email} do
    colleague = to_string(user_fixture().email)

    for form <- @forms do
      cookie = known_browser(form, email)
      others = known_browser(form, colleague)
      lock(email)

      for form <- @forms do
        # The strangers share 5 attempts a minute, and a refused one counts.
        :ets.delete_all_objects(RateLimiter.__table__())
        assert signed_in?(sign_in(form, String.upcase(email), @password, cookie))

        for stranger <- [nil, others, "damaged"], do: assert(locked?(sign_in(form, email, @password, stranger)))
      end

      unlock(email)
    end
  end

  test "a known browser has 10 wrong passwords, and signing in does not refill them", %{email: email} do
    cookie = known_browser("/auth/sign-in", email)
    lock(email)

    for _ <- 1..9, do: assert(wrong?(sign_in("/auth/sign-in", email, "wrong", cookie)))

    cookie = known_browser("/auth/sign-in", email, cookie)
    assert wrong?(sign_in("/auth/sign-in", email, "wrong", cookie))
    assert locked?(sign_in("/auth/sign-in", email, @password, cookie))
  end

  test "a full limit of the address stops strangers, not a known browser with a place left", %{email: email} do
    cookie = known_browser("/auth/sign-in", email)
    {limit, _window} = RateLimiter.resolve_bucket(:auth_password_address)
    for _ <- 1..limit, do: RateLimiter.record(:auth_password_address, "192.0.2.10")

    for form <- @forms do
      assert signed_in?(sign_in(form, email, @password, cookie))
      for stranger <- [nil, "damaged"], do: assert(refused?(sign_in(form, email, @password, stranger)))
    end

    for _ <- 1..10, do: assert(wrong?(sign_in("/auth/sign-in", email, "wrong", cookie)))
    assert refused?(sign_in("/auth/sign-in", email, @password, cookie))
  end

  test "wrong passwords of a known browser use none of the places others share", %{email: email} do
    cookie = known_browser("/auth/sign-in", email)
    for _ <- 1..10, do: assert(wrong?(sign_in("/auth/sign-in", email, "wrong", cookie)))

    account = {"192.0.2.10", Lockouts.account_digest(email)}

    for {bucket, key} <- [auth_password_address: "192.0.2.10", auth_password_account: account] do
      {limit, _window} = RateLimiter.resolve_bucket(bucket)
      assert RateLimiter.remaining(bucket, key) == limit
    end
  end

  test "wrong passwords of a known browser are recorded but do not lock the account", %{email: email} do
    cookie = known_browser("/auth/sign-in", email)
    for _ <- 1..10, do: sign_in("/auth/sign-in", email, "wrong", cookie)
    for n <- 1..9, do: assert(:ok = Lockouts.record_failed_login(email, %{ip: "198.51.100.#{n}"}))
    Events.flush()

    # 20 failures are stored with this one, and 10 of them are the browser's own.
    assert :ok = Lockouts.record_failed_login(email, %{ip: "198.51.100.10"})
    assert known_browser_failures(email) == 10
  end

  test "setting a password, even the same one, ends the cookies from before", %{user: user, email: email} do
    before = known_browser("/auth/sign-in", email)
    User.admin_set_password!(user, %{password: @password}, actor: system_actor())
    lock(email)
    assert locked?(sign_in("/auth/sign-in", email, @password, before))

    unlock(email)
    since = known_browser("/auth/sign-in", email, before)
    lock(email)
    assert signed_in?(sign_in("/auth/sign-in", email, @password, since))
  end

  test "a known browser of a deactivated account signs nobody in" do
    # The last active administrator cannot be deactivated.
    user = viewer_user_fixture()
    email = to_string(user.email)
    cookie = known_browser("/auth/sign-in", email)
    User.deactivate!(user, %{}, actor: system_actor())

    assert wrong?(sign_in("/auth/sign-in", email, @password, cookie))
    # The browser was known, and the account's status refused it.
    assert known_browser_failures(email) == 1
  end

  test "a password that signs in on a web form or is set from a reset link gives the cookie", %{user: user, email: email} do
    refute given_cookie(sign_in("/auth/sign-in", email, "wrong"))

    grant = %{"grant_type" => "password", "username" => email, "password" => @password}
    conn = post(from_address(), "/oauth/token", grant)
    assert json_response(conn, 200)["access_token"]
    refute given_cookie(conn)

    {:ok, token, _claims} = Guardian.create_access_token(user, token_type: "reset", ttl: {1, :hour})
    password = "test_password_456!"

    conn =
      put(from_address(), "/auth/password-reset/#{token}", %{
        "user" => %{"password" => password, "password_confirmation" => password}
      })

    refute signed_in?(conn)
    cookie = given_cookie(conn)
    lock(email)
    assert signed_in?(sign_in("/auth/sign-in", email, password, cookie))
  end

  defp known_browser(form, email, cookie \\ nil) do
    conn = sign_in(form, email, @password, cookie)
    assert signed_in?(conn)
    given_cookie(conn)
  end

  defp sign_in(form, email, password, cookie \\ nil) do
    conn = put_req_header(from_address(), "accept", "text/html")
    conn = if cookie, do: put_req_cookie(conn, @cookie, cookie), else: conn
    post(conn, form, %{"user" => %{"email" => email, "password" => password}})
  end

  defp known_browser_failures(email) do
    Events.flush()
    actor_id = Lockouts.account_key(email)

    SecurityEvent
    |> Ash.Query.filter(kind == :login_failed and actor_id == ^actor_id)
    |> Ash.read!(actor: system_actor())
    |> Enum.count(&(&1.details["known_browser"] == true and &1.ip == "192.0.2.10"))
  end

  defp from_address, do: %{build_conn() | remote_ip: {192, 0, 2, 10}}

  defp given_cookie(conn), do: conn.resp_cookies[@cookie][:value]

  defp signed_in?(conn), do: is_binary(get_session(conn, "user_token"))
  defp locked?(conn), do: not signed_in?(conn) and error(conn) =~ "locked"
  defp refused?(conn), do: not signed_in?(conn) and error(conn) =~ "Too many login attempts"
  defp wrong?(conn), do: not signed_in?(conn) and error(conn) =~ "Invalid email or password."

  defp error(conn), do: Phoenix.Flash.get(conn.assigns.flash, :error)

  defp lock(account) do
    expires_at = DateTime.shift(DateTime.utc_now(), hour: 1)
    AuthLockout.lock_actor!(%{actor_id: account, reason: "test", expires_at: expires_at}, actor: system_actor())
  end

  defp unlock(account), do: {:ok, _lockout} = account |> Lockouts.active_lockout() |> Lockouts.unlock("test")
end
