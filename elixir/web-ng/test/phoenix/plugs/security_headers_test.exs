defmodule ServiceRadarWebNGWeb.Plugs.SecurityHeadersTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards.MapTileOriginCache
  alias ServiceRadarWebNGWeb.Plugs.SecurityHeaders

  @moduletag :db_free

  setup do
    previous = Application.get_env(:serviceradar_web_ng, SecurityHeaders, [])

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, SecurityHeaders, previous)
    end)

    Application.put_env(:serviceradar_web_ng, SecurityHeaders, [])
    :ok
  end

  describe "HSTS" do
    test "adds strict-transport-security on HTTPS responses" do
      conn = run_plug(https_conn(), [])
      conn = send_resp(conn, 200, "ok")

      assert [hsts] = get_resp_header(conn, "strict-transport-security")
      assert hsts =~ ~r/^max-age=\d+/
      assert hsts =~ "includeSubDomains"
      refute hsts =~ "preload"
    end

    test "skips HSTS on plain HTTP" do
      conn = run_plug(http_conn(), [])
      conn = send_resp(conn, 200, "ok")

      assert get_resp_header(conn, "strict-transport-security") == []
    end

    test "honors hsts_preload when explicitly enabled" do
      conn = run_plug(https_conn(), hsts_preload: true)
      conn = send_resp(conn, 200, "ok")

      assert [hsts] = get_resp_header(conn, "strict-transport-security")
      assert hsts =~ "preload"
    end
  end

  describe "Permissions-Policy" do
    test "denies camera, microphone, geolocation, payment, etc. and allows same-origin fullscreen by default" do
      conn = run_plug(http_conn(), [])
      conn = send_resp(conn, 200, "ok")

      assert [policy] = get_resp_header(conn, "permissions-policy")

      for feature <- ~w(camera microphone geolocation payment usb serial display-capture) do
        assert policy =~ "#{feature}=()", "expected permissions-policy to deny #{feature}"
      end

      assert policy =~ "fullscreen=(self)", "expected permissions-policy to allow same-origin fullscreen"
    end

    test "respects an explicit override" do
      conn = run_plug(http_conn(), permissions_policy: "camera=(self)")
      conn = send_resp(conn, 200, "ok")

      assert get_resp_header(conn, "permissions-policy") == ["camera=(self)"]
    end
  end

  describe "always-enforced rules" do
    @always_enforced [
      {"frame-ancestors", ["'self'"]},
      {"base-uri", ["'self'"]},
      {"object-src", ["'none'"]}
    ]

    test "in :report_only mode are enforced beside the full report-only policy" do
      conn =
        http_conn()
        |> put_resp_header("content-security-policy", "default-src 'self'; frame-ancestors 'none'")
        |> run_plug(csp_mode: :report_only, csp_report_uri: "/api/security/csp-report")
        |> send_resp(200, "ok")

      assert Enum.sort(directives(conn, "content-security-policy")) == Enum.sort(@always_enforced)

      assert directives(conn, "content-security-policy-report-only") == [
               {"default-src", ["'self'"]},
               {"frame-ancestors", ["'none'"]},
               {"report-uri", ["/api/security/csp-report"]}
             ]
    end

    test "in :enforce mode are added to a policy that does not set them" do
      conn =
        http_conn()
        |> put_resp_header("content-security-policy", "default-src 'self';")
        |> run_plug(csp_mode: :enforce)
        |> send_resp(200, "ok")

      directives = directives(conn, "content-security-policy")

      assert {"default-src", ["'self'"]} in directives

      for {name, value} <- @always_enforced do
        assert values(directives, name) == [value]
      end
    end

    test "in :enforce mode keep the value the policy already sets, without a second copy" do
      conn =
        http_conn()
        |> put_resp_header("content-security-policy", "Frame-Ancestors 'none'; default-src 'self'; base-uri 'none'")
        |> run_plug(csp_mode: :enforce)
        |> send_resp(200, "ok")

      directives = directives(conn, "content-security-policy")

      assert values(directives, "frame-ancestors") == [["'none'"]]
      assert values(directives, "base-uri") == [["'none'"]]
      assert values(directives, "object-src") == [["'none'"]]
    end

    test "the frame header is present in both modes, with or without a CSP" do
      for mode <- [:enforce, :report_only], policy <- [nil, "default-src 'self'"] do
        conn = if policy, do: put_resp_header(http_conn(), "content-security-policy", policy), else: http_conn()
        conn = conn |> run_plug(csp_mode: mode) |> send_resp(200, "ok")

        assert get_resp_header(conn, "x-frame-options") == ["SAMEORIGIN"]
      end
    end
  end

  describe "CSP mode" do
    test "in :enforce mode the existing CSP header passes through (with report-uri appended)" do
      conn =
        http_conn()
        |> put_resp_header("content-security-policy", "default-src 'self'")
        |> run_plug(csp_mode: :enforce, csp_report_uri: "/api/security/csp-report")
        |> send_resp(200, "ok")

      assert [csp] = get_resp_header(conn, "content-security-policy")
      assert csp =~ "default-src 'self'"
      assert csp =~ "report-uri /api/security/csp-report"
      assert get_resp_header(conn, "content-security-policy-report-only") == []
    end

    test "in :report_only mode the CSP is moved to the report-only header" do
      conn =
        http_conn()
        |> put_resp_header("content-security-policy", "default-src 'self'")
        |> run_plug(csp_mode: :report_only, csp_report_uri: "/api/security/csp-report")
        |> send_resp(200, "ok")

      assert values(directives(conn, "content-security-policy"), "default-src") == []
      assert [report_only] = get_resp_header(conn, "content-security-policy-report-only")
      assert report_only =~ "default-src 'self'"
      assert report_only =~ "report-uri /api/security/csp-report"
    end

    test "leaves responses without a CSP header alone" do
      conn = run_plug(http_conn(), csp_mode: :enforce)
      conn = send_resp(conn, 200, "ok")

      assert get_resp_header(conn, "content-security-policy") == []
      assert get_resp_header(conn, "content-security-policy-report-only") == []
    end

    test "runtime config overrides plug opts" do
      Application.put_env(
        :serviceradar_web_ng,
        SecurityHeaders,
        csp_mode: :report_only,
        csp_report_uri: "/runtime-uri"
      )

      conn =
        http_conn()
        |> put_resp_header("content-security-policy", "default-src 'self'")
        # Plug opt says :enforce; runtime config flips to :report_only.
        |> run_plug(csp_mode: :enforce, csp_report_uri: "/plug-opt-uri")
        |> send_resp(200, "ok")

      assert values(directives(conn, "content-security-policy"), "default-src") == []
      assert [report_only] = get_resp_header(conn, "content-security-policy-report-only")
      assert report_only =~ "report-uri /runtime-uri"
      refute report_only =~ "/plug-opt-uri"
    end

    test "appends configured map tile origins only to img-src and deduplicates" do
      csp = "default-src 'self'; img-src 'self' data: https://api.mapbox.com; script-src 'self'"

      updated =
        SecurityHeaders.append_img_src_origins(csp, [
          "https://api.mapbox.com",
          "https://tiles.example.com"
        ])

      assert updated ==
               "default-src 'self'; img-src 'self' data: https://api.mapbox.com https://tiles.example.com; script-src 'self'"

      assert SecurityHeaders.append_img_src_origins(csp, []) == csp
    end

    test "map_tile_origins option is a no-op when the cache table is not started" do
      if :ets.whereis(MapTileOriginCache) == :undefined do
        csp = "default-src 'self'; img-src 'self' data:"

        conn =
          http_conn()
          |> assign(:current_scope, %Scope{user: %{id: "user-1"}})
          |> put_resp_header("content-security-policy", csp)
          |> run_plug(map_tile_origins: true)
          |> send_resp(200, "ok")

        assert values(directives(conn, "content-security-policy"), "img-src") == [["'self'", "data:"]]
      end
    end

    test "map_tile_origins are added only for signed-in users" do
      if is_nil(Process.whereis(MapTileOriginCache)), do: start_supervised!(MapTileOriginCache)

      on_exit(fn ->
        if :ets.whereis(MapTileOriginCache) != :undefined, do: :ets.delete(MapTileOriginCache, :origins)
      end)

      MapTileOriginCache.put(%MapboxSettings{tile_url_light: "https://tiles.example.com/{z}/{x}/{y}.png"})

      csp = "default-src 'self'; img-src 'self' data:"

      send_with_scope = fn scope ->
        http_conn()
        |> assign(:current_scope, scope)
        |> put_resp_header("content-security-policy", csp)
        |> run_plug(map_tile_origins: true)
        |> send_resp(200, "ok")
        |> directives("content-security-policy")
        |> values("img-src")
      end

      assert send_with_scope.(nil) == [["'self'", "data:"]]
      assert send_with_scope.(%Scope{user: nil}) == [["'self'", "data:"]]

      assert send_with_scope.(%Scope{user: %{id: "user-1"}}) == [
               ["'self'", "data:", "https://tiles.example.com"]
             ]
    end
  end

  describe "websocket upgrades" do
    # WebSockAdapter.upgrade/4 (e.g. the camera relay browser stream) runs
    # before_send callbacks with the conn already handed to the transport
    # (state: :upgraded). put_resp_header/3 raises Plug.Conn.AlreadySentError
    # on such a conn, which 500'd every websocket upgrade behind this plug
    # and broke camera relay browser playback.
    test "before_send skips an upgraded conn instead of raising" do
      conn = run_plug(https_conn(), [])
      [callback | _] = conn.private[:before_send]

      upgraded = %{conn | state: :upgraded}

      assert %Plug.Conn{} = result = callback.(upgraded)
      assert result.resp_headers == upgraded.resp_headers
      assert get_resp_header(result, "permissions-policy") == []
      assert get_resp_header(result, "strict-transport-security") == []
    end

    test "before_send skips an already-sent conn" do
      conn = run_plug(http_conn(), [])
      [callback | _] = conn.private[:before_send]

      sent = %{conn | state: :sent}

      assert %Plug.Conn{} = result = callback.(sent)
      assert get_resp_header(result, "permissions-policy") == []
    end
  end

  ## Helpers

  # The single header's policy as `{name, sources}` in order, duplicates kept.
  defp directives(conn, header) do
    assert [policy] = get_resp_header(conn, header)

    for directive <- String.split(policy, ";"), [name | sources] <- [String.split(directive)] do
      {String.downcase(name), sources}
    end
  end

  defp values(directives, name) do
    for {^name, sources} <- directives, do: sources
  end

  defp run_plug(conn, opts) do
    SecurityHeaders.call(conn, SecurityHeaders.init(opts))
  end

  defp https_conn do
    %{Plug.Test.conn(:get, "/") | scheme: :https}
  end

  defp http_conn do
    %{Plug.Test.conn(:get, "/") | scheme: :http}
  end
end
