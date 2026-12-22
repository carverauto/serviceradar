defmodule ServiceRadarWebNGWeb.Plugs.RejectDocsSearchTokenTest do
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
    docs_client = %OAuthClient{
      id: Ecto.UUID.generate(),
      web_property_id: nil,
      scopes: ["docs.search"],
      secret_version: 1
    }

    rum_client = %OAuthClient{
      id: Ecto.UUID.generate(),
      web_property_id: Ecto.UUID.generate(),
      scopes: ["rum.session_summary"],
      secret_version: 1
    }

    {:ok, _token, docs_claims} = Guardian.create_docs_search_token(docs_client)
    {:ok, _token, rum_claims} = Guardian.create_rum_session_summary_token(rum_client)

    # Without a jti the token is valid but needs no revocation lookup in the database.
    {:ok, docs_token} = Jwt.create_token(Guardian, Map.delete(docs_claims, "jti"))
    {:ok, rum_token} = Jwt.create_token(Guardian, Map.delete(rum_claims, "jti"))
    %{docs_token: docs_token, rum_token: rum_token}
  end

  test "rejects a docs.search token on public, callback, and session-aware API routes", %{
    docs_token: token
  } do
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
          {"GET", "/api/devices"},
          {"POST", "/api/v1/rum/session-summary"}
        ] do
      conn = request(method, path, token)

      assert conn.status == 403, "expected 403 for #{method} #{path}, got #{conn.status}"
      assert json_response(conn, 403)["error"] == "insufficient_scope"
    end
  end

  test "rejects a rum.session_summary token on /api/v1/docs/search", %{rum_token: rum_token} do
    conn = request("POST", "/api/v1/docs/search", rum_token)

    assert conn.status == 403
    assert json_response(conn, 403)["error"] == "insufficient_scope"
  end

  test "serves the public document to anonymous callers and to other bearer values" do
    for token <- [nil, "opaque-callback-token"] do
      assert json_response(request("GET", @public_document, token), 200)["openapi"] == "3.0.3"
    end
  end

  test "lets a caller holding a docs.search token reach the token endpoint", %{docs_token: token} do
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
