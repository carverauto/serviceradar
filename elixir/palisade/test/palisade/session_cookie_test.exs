defmodule Palisade.SessionCookieTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias Palisade.SessionCookie

  test "cookie_options/2 forces secure defaults and works with Plug.Conn.put_resp_cookie/4" do
    opts = SessionCookie.cookie_options("__Host-app_session", max_age: 3600)

    assert opts[:http_only] == true
    assert opts[:secure] == true
    assert opts[:path] == "/"
    assert opts[:same_site] == "Lax"
    assert opts[:max_age] == 3600
    refute Keyword.has_key?(opts, :domain)

    conn =
      :get
      |> conn("https://app.example.com/")
      |> put_resp_cookie("__Host-app_session", "tok", opts)
      |> send_resp(200, "ok")

    [set_cookie] = get_resp_header(conn, "set-cookie")
    assert set_cookie =~ "__Host-app_session=tok"
    assert set_cookie =~ "path=/"
    assert set_cookie =~ "secure"
    assert set_cookie =~ "HttpOnly"
    assert set_cookie =~ "SameSite=Lax"
    refute set_cookie =~ "domain="
  end

  test "normalizes same_site variants" do
    assert SessionCookie.cookie_options("__Host-s", same_site: :strict)[:same_site] == "Strict"
    assert SessionCookie.cookie_options("__Host-s", same_site: "Strict")[:same_site] == "Strict"
    assert SessionCookie.cookie_options("__Host-s", same_site: :none)[:same_site] == "None"
    assert SessionCookie.cookie_options("__Host-s", same_site: "lax")[:same_site] == "Lax"
  end

  test "rejects __Host- prefix violations" do
    assert_raise ArgumentError, ~r/domain/, fn ->
      SessionCookie.cookie_options("__Host-app_session", domain: "example.com")
    end

    assert_raise ArgumentError, ~r/path/, fn ->
      SessionCookie.cookie_options("__Host-app_session", path: "/app")
    end

    assert_raise ArgumentError, ~r/secure/, fn ->
      SessionCookie.cookie_options("__Host-app_session", secure: false)
    end

    assert_raise ArgumentError, ~r/domain/, fn ->
      SessionCookie.validate_host_prefix!("__Host-app_session", domain: "example.com")
    end
  end

  test "rejects insecure or malformed cookie options" do
    assert_raise ArgumentError, fn ->
      SessionCookie.cookie_options("__Secure-s", secure: false)
    end

    assert_raise ArgumentError, fn ->
      SessionCookie.cookie_options("plain_session", http_only: false)
    end

    assert_raise ArgumentError, fn ->
      SessionCookie.cookie_options("plain_session", secure: false)
    end

    assert_raise ArgumentError, fn ->
      SessionCookie.cookie_options("plain_session", secure: nil)
    end

    assert_raise ArgumentError, fn ->
      SessionCookie.cookie_options("plain_session", http_only: nil)
    end

    assert_raise ArgumentError, fn ->
      SessionCookie.cookie_options("__Host-s", same_site: :bogus)
    end

    assert_raise ArgumentError, fn ->
      SessionCookie.cookie_options("__Host-s", max_age: -1)
    end

    for bad_name <- ["bad;name", "bad=name", "bad,name", "bad/name", "bad\"name", "", <<0xFF>>] do
      assert_raise ArgumentError, fn ->
        SessionCookie.cookie_options(bad_name)
      end
    end
  end
end
