defmodule ServiceRadarWebNGWeb.Plugs.RejectRumSessionSummaryTokenTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [build_conn: 3, json_response: 2]
  import Plug.Conn

  alias Guardian.Token.Jwt
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free
  @moduletag :capture_log

  @public_document "/api/docs/v1/admin/openapi.json"

  setup_all do
    client = %OAuthClient{id: Ecto.UUID.generate(), web_property_id: Ecto.UUID.generate(), secret_version: 1}
    {:ok, _token, claims} = Guardian.create_rum_session_summary_token(client)

    # Without a jti the token is valid but needs no revocation lookup in the database.
    {:ok, token} = Jwt.create_token(Guardian, Map.delete(claims, "jti"))
    %{token: token}
  end

  test "rejects a bound token on public and session-aware API routes", %{token: token} do
    for {method, path} <- [
          {"GET", @public_document},
          {"POST", "/api/plugin-packages/unknown/blob/download"},
          {"POST", "/api/admin/edge-packages/unknown/download"},
          {"POST", "/api/v1/cli/auth/token"},
          {"POST", "/api/security/csp-report"},
          {"POST", "/api/northbound/action-callbacks/unknown"},
          {"POST", "/api/notifications/callbacks/unknown"},
          {"GET", "/api/notifications/actions/unknown"},
          {"POST", "/api/v1/automation/callback-grants/unknown/actions/remote_access.ssh_ca.bundle.read"},
          {"GET", "/api/v2/event-rules"},
          {"GET", "/api/devices"}
        ] do
      conn = request(method, path, token)

      assert conn.status == 403, "expected 403 for #{method} #{path}, got #{conn.status}"
      assert json_response(conn, 403)["error"] == "insufficient_scope"
    end
  end

  test "serves the public document to anonymous callers and to other bearer values" do
    for token <- [nil, "opaque-callback-token"] do
      assert json_response(request("GET", @public_document, token), 200)["openapi"] == "3.0.3"
    end
  end

  test "lets a caller holding a bound token reach the token endpoint", %{token: token} do
    assert json_response(request("POST", "/oauth/token", token), 400)["error"] == "invalid_request"
  end

  defp request(method, path, token) do
    conn =
      method
      |> build_conn(path, %{})
      |> Plug.Test.init_test_session(%{})

    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn

    Router.call(conn, Router.init([]))
  end
end
