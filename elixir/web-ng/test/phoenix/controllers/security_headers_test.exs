defmodule ServiceRadarWebNGWeb.SecurityHeadersTest do
  use ServiceRadarWebNGWeb.ConnCase

  @moduletag :web_ng_shared_fixture_db

  test "browser responses include hardened CSP without unsafe-inline scripts", %{conn: conn} do
    conn = get(conn, ~p"/")

    assert [csp] = get_resp_header(conn, "content-security-policy-report-only")
    assert csp =~ "script-src 'self' blob:"
    assert csp =~ "media-src blob: mediastream:;"
    refute csp =~ ~r/media-src[^;]*(https:|\*)/
    assert csp =~ "frame-ancestors 'none'"
    refute csp =~ "script-src 'self' 'unsafe-inline'"
  end

  test "browser responses enforce the framing, base and object rules in report-only mode", %{conn: conn} do
    conn = get(conn, ~p"/")

    assert %{"script-src" => _, "report-uri" => ["/api/security/csp-report"]} =
             directives(conn, "content-security-policy-report-only")

    assert directives(conn, "content-security-policy") == %{
             "frame-ancestors" => ["'self'"],
             "base-uri" => ["'self'"],
             "object-src" => ["'none'"]
           }

    assert get_resp_header(conn, "x-frame-options") == ["SAMEORIGIN"]
  end

  defp directives(conn, header) do
    assert [policy] = get_resp_header(conn, header)

    for directive <- String.split(policy, ";"), [name | sources] <- [String.split(directive)], into: %{} do
      {name, sources}
    end
  end
end
