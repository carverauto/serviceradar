defmodule ServiceRadarWebNGWeb.Plugs.RejectScopedClientTokenTest do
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
    rum_client = %OAuthClient{id: Ecto.UUID.generate(), web_property_id: Ecto.UUID.generate(), secret_version: 1}
    {:ok, _token, rum_claims} = Guardian.create_rum_session_summary_token(rum_client)

    docs_client = %OAuthClient{id: Ecto.UUID.generate(), scopes: [OAuthClient.docs_search_scope()], secret_version: 1}
    {:ok, _token, docs_claims} = Guardian.create_docs_search_token(docs_client)

    # Without a jti the token is valid but needs no revocation lookup in the database.
    tokens =
      for claims <- [rum_claims, docs_claims] do
        {:ok, token} = Jwt.create_token(Guardian, Map.delete(claims, "jti"))
        token
      end

    %{tokens: tokens}
  end

  test "rejects RUM and docs search tokens on public and session-aware API routes", %{tokens: tokens} do
    for token <- tokens,
        {method, path} <- [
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

  test "lets a caller holding a scoped token reach the token endpoint", %{tokens: tokens} do
    for token <- tokens do
      assert json_response(request("POST", "/oauth/token", token), 400)["error"] == "invalid_request"
    end
  end

  test "a personal client holding scopes besides docs.search gets no docs search token" do
    client = %OAuthClient{id: Ecto.UUID.generate(), scopes: ["docs.search", "read"], secret_version: 1}
    assert {:error, :invalid_resource} = Guardian.create_docs_search_token(client)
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
