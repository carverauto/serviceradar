defmodule ServiceRadarWebNGWeb.OAuthConsentCompletedRequestDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadar.Identity.McpOAuthCode
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.McpOAuthRefreshToken
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  @redirect "http://127.0.0.1:43721/callback"

  setup do
    RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous)
      RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    end)

    %{user: admin_user_fixture()}
  end

  # The browser keeps a request after its code is exchanged. Opening the page
  # again must not approve it a second time and take the shared grant back from
  # the login that bound it since.
  test "an exchanged request shown again waits for a click and leaves the grant as it is", %{user: user} do
    {conn, pending} = signed_in_on_consent_page(user)

    {challenge, other_verifier} = pkce()
    {:ok, grant, url} = Server.complete_authorization(user, request(challenge), sso("sid-b", "synthetic-token-b"))
    assert exchange(code(url), other_verifier)

    bound = grant_binding(grant)
    tokens = refresh_tokens(grant)
    assert tokens != []
    codes = codes_for(user, pending)

    {:ok, _view, html} = live(conn, "/oauth/consent")

    assert html =~ "Approve"
    assert codes_for(user, pending) == codes
    assert grant_binding(grant) == bound
    assert refresh_tokens(grant) == tokens
    assert Enum.all?(tokens, &is_nil(&1.revoked_at))
  end

  test "approving an exchanged request by hand still returns a code", %{user: user} do
    {conn, pending} = signed_in_on_consent_page(user)
    codes = codes_for(user, pending)

    {:ok, view, _html} = live(conn, "/oauth/consent")

    assert {:error, {:redirect, %{to: url}}} = render_click(view, "approve")
    assert String.starts_with?(url, @redirect <> "?")
    assert code(url)
    assert codes_for(user, pending) == codes + 1
  end

  test "a remembered consent whose request is not exchanged still completes on mount", %{user: user} do
    {:ok, _grant, _url} = Server.complete_authorization(user, request(elem(pkce(), 0)), %{auth_method: :password})

    pending = request(elem(pkce(), 0))
    conn = browser(user, pending)

    assert {:error, {:redirect, %{to: url}}} = live(conn, "/oauth/consent")
    assert String.starts_with?(url, @redirect <> "?")
    assert codes_for(user, pending) == 1
  end

  # A first MCP sign-in has no grant to remember, so it is approved on the page.
  defp signed_in_on_consent_page(user) do
    {challenge, verifier} = pkce()
    pending = request(challenge)
    conn = browser(user, pending)

    {:ok, view, _html} = live(conn, "/oauth/consent")
    assert {:error, {:redirect, %{to: url}}} = render_click(view, "approve")
    assert exchange(code(url), verifier)

    {conn, pending}
  end

  defp browser(user, pending) do
    build_conn()
    |> log_in_user(user)
    |> Plug.Conn.put_session("mcp_oauth_request", pending)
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

  defp sso(sid, token),
    do: %{auth_method: :oidc, idp_iss: "https://idp.example.com", idp_sid: sid, idp_refresh_token: token}

  defp pkce do
    verifier = OAuth.random_token()
    {Pkce.challenge_s256(verifier), verifier}
  end

  defp code(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("code")

  defp grant_binding(grant) do
    grant.id
    |> McpOAuthGrant.get_by_id!(actor: system_actor())
    |> Map.take([:auth_method, :idp_iss, :idp_sid, :idp_refresh_token, :revoked_at])
  end

  defp refresh_tokens(grant) do
    {:ok, tokens} = McpOAuthRefreshToken.list_by_grant(grant.id, actor: system_actor())
    tokens |> Enum.map(&Map.take(&1, [:id, :revoked_at, :replaced_by_id])) |> Enum.sort_by(& &1.id)
  end

  defp codes_for(user, pending) do
    McpOAuthCode
    |> Ash.read!(actor: system_actor())
    |> Enum.count(&(&1.user_id == user.id and &1.code_challenge == pending["code_challenge"]))
  end
end
