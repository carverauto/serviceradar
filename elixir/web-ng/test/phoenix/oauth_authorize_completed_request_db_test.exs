defmodule ServiceRadarWebNGWeb.OAuthAuthorizeCompletedRequestDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.McpOAuthCode
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  @redirect "http://127.0.0.1:43721/callback"

  setup do
    RateLimiter.clear(:oauth_authorize, "127.0.0.1")
    RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous)
      RateLimiter.clear(:oauth_authorize, "127.0.0.1")
      RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    end)

    user = admin_user_fixture()
    {:ok, _grant, _url} = Server.complete_authorization(user, request(elem(pkce(), 0)), %{auth_method: :password})

    %{user: user}
  end

  test "a new request with a remembered grant goes straight back to the client", %{user: user} do
    {challenge, _verifier} = pkce()

    conn = authorize(user, challenge)

    assert String.starts_with?(redirected_to(conn), @redirect <> "?")
    assert codes_for(user, challenge) == 1
  end

  test "the same request again after its code was exchanged waits on the consent page", %{user: user} do
    {challenge, verifier} = pkce()
    url = redirected_to(authorize(user, challenge))
    assert exchange(code(url), verifier)

    conn = authorize(user, challenge)

    assert redirected_to(conn) == "/oauth/consent"
    assert codes_for(user, challenge) == 1
  end

  defp authorize(user, challenge) do
    build_conn()
    |> Map.put(:remote_ip, {127, 0, 0, 1})
    |> log_in_user(user)
    |> get(
      "/oauth/authorize",
      Map.merge(request(challenge), %{"response_type" => "code", "code_challenge_method" => "S256"})
    )
  end

  defp exchange(code, verifier) do
    params = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => @redirect,
      "client_id" => "serviceradar-mcp",
      "code_verifier" => verifier
    }

    build_conn() |> Map.put(:remote_ip, {127, 0, 0, 1}) |> post("/oauth/token", params) |> json_response(200)
  end

  defp request(challenge) do
    %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => @redirect,
      "code_challenge" => challenge,
      "scope" => "mcp read",
      "state" => "state-1"
    }
  end

  defp pkce do
    verifier = OAuth.random_token()
    {Pkce.challenge_s256(verifier), verifier}
  end

  defp code(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("code")

  defp codes_for(user, challenge) do
    McpOAuthCode
    |> Ash.read!(actor: system_actor())
    |> Enum.count(&(&1.user_id == user.id and &1.code_challenge == challenge))
  end
end
