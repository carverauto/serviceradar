defmodule ServiceRadarWebNGWeb.OAuthTokenLimitsDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  @address "192.0.2.10"
  @iss "https://idp.example.com"

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :mcp_logout_token_verifier)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_web_ng, :mcp_logout_token_verifier, previous),
        else: Application.delete_env(:serviceradar_web_ng, :mcp_logout_token_verifier)
    end)

    %{user: admin_user_fixture()}
  end

  test "each device gets 30 refreshes a minute and can sign out after them", %{user: user} do
    {_grant, phone} = sign_in(user, installation())
    {_grant, tablet} = sign_in(user, installation())

    last =
      Enum.reduce(1..30, phone, fn _, tokens -> json_response(refresh_at_office(refresh_token(tokens)), 200) end)

    assert json_response(refresh_at_office(refresh_token(last)), 429)["error"] == "slow_down"
    assert json_response(refresh_at_office(refresh_token(tablet)), 200)["refresh_token"]
    # Known devices use up nothing of the address.
    assert RateLimiter.remaining(:oauth_bad_request, @address) == 600

    assert response(post_form("/oauth/revoke", %{"token" => refresh_token(last)}), 200) == ""
    assert {:error, :invalid_grant} = refresh(refresh_token(last))
  end

  test "an authorization code gets 10 exchanges a minute", %{user: user} do
    installation = installation()
    {:ok, _grant, url} = Server.complete_authorization(user, installation.params, %{auth_method: :password})
    wrong = %{code_params(code(url), installation) | "code_verifier" => "wrong"}

    for _ <- 1..10, do: assert(post_form("/oauth/token", wrong).status == 400)

    assert json_response(post_form("/oauth/token", wrong), 429)["error"] == "slow_down"
  end

  test "bad requests fill the address ceiling, which refuses no known device or logout", %{user: user} do
    {_grant, tokens} = sign_in(user, installation(), %{auth_method: :oidc, idp_iss: @iss, idp_sid: "sid-1"})
    {_grant, other} = sign_in(user, installation())

    refresh_at_office("unknown")
    post_form("/oauth/token", %{code_params("unknown", installation()) | "code_verifier" => "x"})
    assert response(post_form("/oauth/revoke", %{"token" => "unknown"}), 200) == ""
    assert post_form("/oauth/backchannel-logout", %{}).status == 400
    assert RateLimiter.remaining(:oauth_bad_request, @address) == 596

    for _ <- 1..596, do: RateLimiter.record(:oauth_bad_request, @address)

    assert json_response(refresh_at_office("unknown"), 429)["error"] == "slow_down"
    assert json_response(post_form("/oauth/backchannel-logout", %{}), 429)["error"] == "slow_down"
    assert json_response(refresh_at_office(refresh_token(other)), 200)["refresh_token"]

    Application.put_env(:serviceradar_web_ng, :mcp_logout_token_verifier, fn _ ->
      {:ok, %{"iss" => @iss, "sid" => "sid-1"}}
    end)

    assert response(post_form("/oauth/backchannel-logout", %{"logout_token" => "unused"}), 200) == ""
    assert {:error, :invalid_grant} = refresh(refresh_token(tokens))
  end

  defp refresh_at_office(token),
    do: post_form("/oauth/token", %{"grant_type" => "refresh_token", "refresh_token" => token})

  defp post_form(path, params),
    do: post(%{build_conn() | remote_ip: {192, 0, 2, 10}}, path, Map.put_new(params, "client_id", client_id()))

  defp refresh_token(%{refresh_token: token}), do: token
  defp refresh_token(%{"refresh_token" => token}), do: token
end
