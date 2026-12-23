defmodule ServiceRadarWebNGWeb.OAuthConsentDisconnectedDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadar.Identity.McpOAuthCode
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  @redirect "http://127.0.0.1:43721/callback"

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous) end)

    %{user: admin_user_fixture()}
  end

  # The disconnected render must not read grants or issue a code; the connected
  # mount completes a remembered consent.
  test "a remembered consent is completed only by the connected mount", %{user: user} do
    {:ok, _grant, _url} = Server.complete_authorization(user, request(), %{auth_method: :password})

    pending = request()
    conn = user |> log_in(pending) |> get("/oauth/consent")

    assert html_response(conn, 200) =~ "Authorize MCP access"
    assert codes_for(user, pending) == 0

    assert {:error, {:redirect, %{to: url}}} = live(conn)
    assert String.starts_with?(url, @redirect <> "?")
    assert codes_for(user, pending) == 1
  end

  defp log_in(user, pending) do
    build_conn()
    |> log_in_user(user)
    |> Plug.Conn.put_session("mcp_oauth_request", pending)
  end

  defp request do
    %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => @redirect,
      "code_challenge" => Pkce.challenge_s256(OAuth.random_token()),
      "scope" => "mcp read",
      "state" => "state-1"
    }
  end

  defp codes_for(user, pending) do
    McpOAuthCode
    |> Ash.read!(actor: system_actor())
    |> Enum.count(&(&1.user_id == user.id and &1.code_challenge == pending["code_challenge"]))
  end
end
