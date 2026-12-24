defmodule ServiceRadarWebNGWeb.KnownBrowserTest do
  @moduledoc """
  Runs without the database. Reading the account raises here, so a request that
  raises has read it and a request that does not has not.
  """

  use ExUnit.Case, async: false

  import Plug.Conn

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNGWeb.KnownBrowser
  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.Router
  alias ServiceRadarWebNGWeb.SignInLimits

  @moduletag :db_free

  @cookie "_serviceradar_web_ng_known_browser"
  @secret String.duplicate("synthetic-secret", 5)
  @days_90 90 * 24 * 60 * 60

  setup_all do
    if is_nil(Process.whereis(RateLimiter)), do: start_supervised!(RateLimiter)
    :ok
  end

  setup do
    :ets.delete_all_objects(RateLimiter.__table__())
    :ok
  end

  describe "the cookie" do
    test "is for the sign-in forms only, for 90 days, and shows no account" do
      conn = remember(nil, "alice@example.com")
      %{value: value} = conn.resp_cookies[@cookie]
      [header] = conn |> send_resp(200, "") |> get_resp_header("set-cookie")

      for attribute <- ["path=/auth;", "max-age=#{@days_90};", "HttpOnly", "SameSite=Lax"],
          do: assert(header =~ attribute)

      secure? = Application.get_env(:serviceradar_web_ng, :session)[:secure]
      assert header =~ "; secure" == secure?

      digest = Lockouts.account_digest("alice@example.com")
      parts = String.split(value, ".")
      readable = parts ++ Enum.flat_map(parts, &(&1 |> Base.url_decode64(padding: false) |> decoded()))

      for text <- [header | readable], secret <- ["alice", digest], do: refute(String.contains?(text, secret))
    end

    test "names its account in every spelling and no other" do
      cookie = cookie("alice@example.com")

      for spelling <- ["alice@example.com", " Alice@Example.COM "], do: assert(reads_account?(cookie, spelling))
      refute reads_account?(cookie, "bob@example.com")
      refute reads_account?(nil, "alice@example.com")
    end

    test "that this server did not write, or wrote in another form, is no cookie" do
      cookie = cookie("alice@example.com")
      account = Lockouts.account_digest("alice@example.com")
      other_secret = String.duplicate("another-secret--", 5)

      for bad <- [
            "",
            "x",
            String.slice(cookie, 0..-9//1),
            encrypted([:entry, {account, "browser-1"}, {account, "browser-1", nil, System.system_time(:second)}]),
            encrypted("alice@example.com"),
            encrypted(entries(cookie), other_secret)
          ],
          do: refute(reads_account?(bad, "alice@example.com"))
    end

    test "is not looked at for a form without a password, which nobody judges" do
      cookie = cookie("alice@example.com")

      assert reads_account?(cookie, "alice@example.com", "wrong")
      refute reads_account?(cookie, "alice@example.com", nil)
    end

    test "forgets an account after 90 days, also when another account renewed it" do
      cookie = cookie("alice@example.com")
      now = System.system_time(:second)

      assert reads_account?(aged(cookie, now - @days_90 + 60), "alice@example.com")

      old = aged(cookie, now - @days_90)
      refute reads_account?(old, "alice@example.com")

      renewed = cookie("bob@example.com", old)
      assert reads_account?(renewed, "bob@example.com")
      refute reads_account?(renewed, "alice@example.com")
    end

    test "holds the five accounts signed in to last and stays small" do
      accounts = for n <- 1..6, do: "#{String.duplicate("a", 200)}#{n}@example.com"
      cookie = Enum.reduce(accounts, nil, &cookie/2)

      assert Enum.map(accounts, &reads_account?(cookie, &1)) == [false, true, true, true, true, true]
      assert byte_size(cookie) < 2_000
    end
  end

  describe "a request of a known browser" do
    test "passes the lockout and the limit that others at its address used up" do
      for _ <- 1..5,
          do: RateLimit.call(request("alice@example.com"), RateLimit.init(limits: &SignInLimits.password_form/1))

      assert pipeline(request("alice@example.com")).halted

      # Without the database nothing gets past the lockout check.
      refute pipeline(known("alice@example.com")).halted
      # Only the 5 strangers count for the address.
      assert RateLimiter.remaining(:auth_password_address, "192.0.2.10") == address_limit() - 5
    end

    test "passes a full limit of its address and is told about its own" do
      for _ <- 1..address_limit(), do: RateLimiter.record(:auth_password_address, "192.0.2.10")

      assert pipeline(request("alice@example.com")).halted

      conn = pipeline(known("alice@example.com"))
      refute conn.halted
      {limit, _window} = RateLimiter.resolve_bucket(:auth_known_browser)
      assert get_resp_header(conn, "x-ratelimit-limit") == ["#{limit}"]
      assert get_resp_header(conn, "x-ratelimit-remaining") == ["#{limit - 1}"]
    end

    test "keeps its place only for a wrong password" do
      stranger = {"192.0.2.10", Lockouts.account_digest("alice@example.com")}
      RateLimiter.record(:auth_password_account, stranger)

      for settle <- [&SignInLimits.accept_password/1, &SignInLimits.return_password/1] do
        conn = pipeline(known("alice@example.com"))
        assert RateLimiter.remaining(:auth_known_browser, "browser-1") == 9

        settle.(conn)
        assert RateLimiter.remaining(:auth_known_browser, "browser-1") == 10
      end

      # The failures of others at the address still count.
      assert RateLimiter.remaining(:auth_password_account, stranger) == 4
    end
  end

  defp reads_account?(cookie, account, password \\ "wrong") do
    conn = request(account, cookie, password)
    refute KnownBrowser.known?(KnownBrowser.call(conn, []))
    false
  rescue
    Ash.Error.Unknown -> true
  end

  # What the module makes of a cookie whose account has the same password.
  defp known(account) do
    {:ok, places} = RateLimiter.take(auth_known_browser: "browser-1")
    RateLimit.hold(request(account), places)
  end

  defp cookie(account, earlier \\ nil), do: remember(earlier, account).resp_cookies[@cookie].value

  defp remember(earlier, account),
    do: KnownBrowser.remember(request(account, earlier), %User{email: account, hashed_password: "synthetic-hash"})

  defp entries(cookie), do: fetch_cookies(request("", cookie), encrypted: [@cookie]).cookies[@cookie]

  defp aged(cookie, signed_in_at), do: cookie |> entries() |> Enum.map(&put_elem(&1, 3, signed_in_at)) |> encrypted()

  defp encrypted(term, secret \\ @secret) do
    conn = %{Plug.Test.conn(:get, "/") | secret_key_base: secret}
    put_resp_cookie(conn, @cookie, term, encrypt: true, max_age: @days_90).resp_cookies[@cookie].value
  end

  defp request(account, cookie \\ nil, password \\ "wrong") do
    conn = %{
      Plug.Test.conn(:post, "/auth/sign-in", %{"user" => %{"email" => account, "password" => password}})
      | remote_ip: {192, 0, 2, 10},
        secret_key_base: @secret
    }

    conn = put_req_header(conn, "accept", "text/html")
    conn = if cookie, do: put_req_header(conn, "cookie", "#{@cookie}=#{cookie}"), else: conn

    conn |> Plug.Test.init_test_session(%{}) |> Phoenix.Controller.fetch_flash([])
  end

  defp pipeline(conn), do: Router.rate_limit_auth_local(conn, [])

  defp address_limit, do: elem(RateLimiter.resolve_bucket(:auth_password_address), 0)

  defp decoded({:ok, text}), do: [text]
  defp decoded(:error), do: []
end
