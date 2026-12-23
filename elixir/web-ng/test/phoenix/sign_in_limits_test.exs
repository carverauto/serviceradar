defmodule ServiceRadarWebNGWeb.SignInLimitsTest do
  @moduledoc "Runs the router's own sign-in pipelines, without the sign-in itself."

  use ExUnit.Case, async: false

  import Plug.Conn

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNGWeb.AuthLive.LocalSignIn
  alias ServiceRadarWebNGWeb.PasswordLogin
  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.Router
  alias ServiceRadarWebNGWeb.SignInLimits

  @moduletag :db_free

  @office {192, 0, 2, 10}
  @elsewhere {198, 51, 100, 10}

  setup_all do
    if is_nil(Process.whereis(RateLimiter)), do: start_supervised!(RateLimiter)
    :ok
  end

  setup do
    :ets.delete_all_objects(RateLimiter.__table__())
    :ok
  end

  describe "password sign-in" do
    test "one account gets 5 failures a minute at one address, however it is typed" do
      for email <- [
            "alice@example.com",
            "Alice@Example.com",
            " alice@example.com ",
            "ALICE@EXAMPLE.COM",
            "alice@example.com"
          ],
          do: refute(password_form(email).halted)

      denied = denied_password_form("alice@example.com")
      assert denied.status == 303
      assert get_resp_header(denied, "location") == ["/users/log-in"]
      assert [_seconds] = get_resp_header(denied, "retry-after")
      assert Phoenix.Flash.get(denied.assigns.flash, :error) =~ "Too many login attempts. Please try again"

      refute password_form("bob@example.com").halted
      refute password_form("alice@example.com", @elsewhere).halted
    end

    test "one address gets 30 failures a minute over all accounts" do
      for n <- 1..30, do: refute(password_form("user#{n}@example.com").halted)

      assert denied_password_form("alice@example.com").status == 303
      refute password_form("alice@example.com", @elsewhere).halted
    end

    test "a success uses up nothing and clears only the account's own failures" do
      for _ <- 1..4, do: password_form("alice@example.com")
      password_form("bob@example.com")

      SignInLimits.accept_password(password_form("alice@example.com"))

      for _ <- 1..5, do: refute(password_form("alice@example.com").halted)
      assert denied_password_form("alice@example.com").status == 303
      # 4 failures before the success, 1 of a colleague, 5 after it.
      assert RateLimiter.remaining(:auth_password_address, "192.0.2.10") == address_limit() - 10
    end

    test "the OAuth password grant and the forms share one count" do
      for _ <- 1..5 do
        conn = request("/", %{}, @office)
        assert {:ok, _conn} = RateLimit.take(conn, SignInLimits.password(conn, "alice@example.com"))
      end

      assert denied_password_form("alice@example.com").status == 303
    end

    test "the limiter holds no account name and only short keys" do
      password_form("alice@example.com")
      password_form(String.duplicate("a", 100_000))

      state = inspect(:ets.tab2list(RateLimiter.__table__()), limit: :infinity, printable_limit: :infinity)
      refute state =~ "alice"
      assert byte_size(state) < 1_000
    end

    test "an attempt that nobody could judge uses up nothing" do
      conn = password_form("alice@example.com")
      assert RateLimiter.remaining(:auth_password_address, "192.0.2.10") == address_limit() - 1

      # This test runs without the database.
      assert_raise Ash.Error.Unknown, fn -> PasswordLogin.verify(conn, "alice@example.com", "right", "password") end

      assert RateLimiter.remaining(:auth_password_address, "192.0.2.10") == address_limit()
      for _ <- 1..5, do: refute(password_form("alice@example.com").halted)
    end

    test "a page of another site cannot use up the limits of its visitors" do
      params = %{"grant_type" => "password", "username" => "alice@example.com", "password" => "wrong"}

      for origin <- ["https://other.example.net", "null"] do
        conn =
          "/oauth/token"
          |> request(params, @office)
          |> put_req_header("accept", "*/*")
          |> put_req_header("origin", origin)
          |> Router.call(Router.init([]))

        assert conn.status == 400
        assert conn.resp_body =~ "invalid_request"
      end

      assert RateLimiter.remaining(:auth_password_address, "192.0.2.10") == address_limit()
    end

    test "an IPv6 network counts as one address" do
      for n <- 1..5, do: refute(password_form("alice@example.com", {0x2001, 0xDB8, 0, 1, 0, 0, 0, n}).halted)

      assert password_form("alice@example.com", {0x2001, 0xDB8, 0, 1, 9, 9, 9, 9}).halted
      refute password_form("alice@example.com", {0x2001, 0xDB8, 0, 2, 0, 0, 0, 1}).halted
    end

    test "a form without a usable account counts for the address" do
      for params <- [%{}, %{"user" => "x"}, %{"user" => %{"email" => ["x"]}}],
          do: refute(pipeline(:rate_limit_auth_local, request("/", params, @office)).halted)

      assert RateLimiter.remaining(:auth_password_address, "192.0.2.10") == address_limit() - 3
    end
  end

  describe "single sign-on callback" do
    test "one login attempt gets 5 callbacks, and a colleague's still works" do
      for _ <- 1..5, do: refute(callback("state-1", "state-1").halted)

      denied = callback("state-1", "state-1")
      assert denied.status == 303
      refute callback("state-2", "state-2").halted
    end

    test "callbacks that sign nobody in stop at 100 a minute for an address" do
      for n <- 1..50, do: refute(callback("state-#{n}", "state-#{n}").halted)
      for _ <- 1..50, do: refute(callback("forged", "state-1").halted)

      assert callback("state-51", "state-51").halted
      refute callback("state-51", "state-51", @elsewhere).halted
    end

    test "sign-ins that succeed use up nothing of the address" do
      for n <- 1..150 do
        conn = callback("state-#{n}", "state-#{n}")
        refute conn.halted
        SignInLimits.accept_oidc(conn)
      end
    end
  end

  test "/auth/local shows its waiting message only when the address is over its ceiling" do
    refute local_page().rate_limited

    for _ <- 2..address_limit(), do: RateLimiter.record(:auth_password_address, "192.0.2.10")
    refute local_page().rate_limited

    RateLimiter.record(:auth_password_address, "192.0.2.10")
    assert %{rate_limited: true, retry_after: seconds} = local_page()
    assert seconds in 1..60
    refute local_page(@elsewhere).rate_limited
  end

  test "/auth/local keeps its form for any browser with the cookie, and shows nothing about the cookie" do
    for _ <- 1..address_limit(), do: RateLimiter.record(:auth_password_address, "192.0.2.10")

    # Nobody can read this one, so the page cannot have looked inside.
    refute local_page(@office, "damaged").rate_limited
    # The cookie opens the page only. The form itself still needs a known browser.
    assert denied_password_form("alice@example.com").status == 303
  end

  test "/auth/local opens for a page that another release rendered without the address" do
    assert {:ok, _socket} = LocalSignIn.mount(%{}, %{}, %Socket{})
  end

  # Mounts the page with the session its route gives it.
  defp local_page(address \\ @office, cookie \\ nil) do
    %{phoenix_live_view: {LocalSignIn, _action, _opts, %{extra: %{session: {module, function, args}}}}} =
      Phoenix.Router.route_info(Router, "GET", "/auth/local", "host01.example.com")

    conn = request("/auth/local", %{}, address)
    conn = if cookie, do: put_req_header(conn, "cookie", "_serviceradar_web_ng_known_browser=#{cookie}"), else: conn
    session = apply(module, function, [conn | args])
    {:ok, socket} = LocalSignIn.mount(%{}, session, %Socket{})
    socket.assigns
  end

  # The route's limits alone: a request within them goes on to the lockout, which
  # needs the database.
  defp password_form(email, address \\ @office),
    do: RateLimit.call(form_request(email, address), RateLimit.init(limits: &SignInLimits.password_form/1))

  # The route's own pipeline, which refuses the request before the lockout.
  defp denied_password_form(email), do: pipeline(:rate_limit_auth_local, form_request(email, @office))

  defp form_request(email, address), do: request("/auth/sign-in", %{"user" => %{"email" => email}}, address)

  defp callback(state, expected, address \\ @office) do
    conn = request("/auth/oidc/callback", %{"code" => "code-1", "state" => state}, address)
    pipeline(:rate_limit_auth_oidc, put_session(conn, :oidc_state, expected))
  end

  defp request(path, params, address) do
    %{Plug.Test.conn(:post, path, params) | remote_ip: address}
    |> put_req_header("accept", "text/html")
    |> Plug.Test.init_test_session(%{})
    |> Phoenix.Controller.fetch_flash([])
  end

  defp address_limit, do: elem(RateLimiter.resolve_bucket(:auth_password_address), 0)

  defp pipeline(name, conn), do: apply(Router, name, [conn, []])
end
