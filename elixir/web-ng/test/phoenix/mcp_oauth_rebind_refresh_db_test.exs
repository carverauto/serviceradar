defmodule ServiceRadarWebNGWeb.McpOAuthRebindRefreshDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  @ip "127.0.0.1"
  @redirect "http://127.0.0.1:43721/callback"
  @client_id "serviceradar-mcp"

  setup do
    clear_limits()
    previous_flag = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous_flag)
      clear_limits()
    end)

    %{user: admin_user_fixture()}
  end

  # A refresh token refused because the shared grant was taken over by a login
  # it cannot refresh stays refused, whatever login comes next.
  test "a refused refresh token stays refused after a password login takes the grant back", %{user: user} do
    {challenge, verifier} = pkce()
    code = authorize!(user, challenge, %{auth_method: :password})
    first = exchange!(code, verifier)["refresh_token"]
    assert first

    authorize!(user, elem(pkce(), 0), %{auth_method: :oidc, idp_iss: "https://idp.example.com"})
    assert refresh_error(first) == "invalid_grant"

    authorize!(user, elem(pkce(), 0), %{auth_method: :password})
    assert refresh_error(first) == "invalid_grant"
  end

  defp authorize!(user, challenge, idp) do
    request = %{
      "client_id" => @client_id,
      "redirect_uri" => @redirect,
      "code_challenge" => challenge,
      "scope" => "mcp read",
      "state" => "state-1"
    }

    {:ok, _grant, url} = Server.complete_authorization(user, request, idp)
    URI.decode_query(URI.parse(url).query)["code"]
  end

  defp exchange!(code, verifier) do
    %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => @redirect,
      "client_id" => @client_id,
      "code_verifier" => verifier
    }
    |> token_conn()
    |> json_response(200)
  end

  defp refresh_error(token) do
    %{"grant_type" => "refresh_token", "refresh_token" => token}
    |> token_conn()
    |> json_response(400)
    |> Map.fetch!("error")
  end

  defp token_conn(params) do
    build_conn()
    |> Map.put(:remote_ip, {127, 0, 0, 1})
    |> post("/oauth/token", params)
  end

  defp pkce do
    verifier = OAuth.random_token()
    {Pkce.challenge_s256(verifier), verifier}
  end

  defp clear_limits do
    for bucket <- [:oauth_authorize, :oauth_authorization_code], do: RateLimiter.clear(bucket, @ip)
  end
end
