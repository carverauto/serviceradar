defmodule ServiceRadarWebNGWeb.OAuthIdpUnansweredDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadarWebNG.OAuth.Grants
  alias ServiceRadarWebNG.OAuth.IdPSession

  @moduletag :web_ng_shared_fixture_db

  defmodule RefreshClient do
    @moduledoc false
    @behaviour ServiceRadarWebNG.OAuth.IdPRefreshClient

    # Discovery failed, so the token request was never sent.
    @impl true
    def refresh_tokens("synthetic-unsent"), do: {:error, :discovery_failed}
    # The token request was sent and its outcome is unknown.
    def refresh_tokens(_refresh_token), do: {:error, :token_exchange_failed}
  end

  setup do
    previous_checker = Application.get_env(:serviceradar_web_ng, :mcp_idp_session_checker)
    previous_client = Application.fetch_env!(:serviceradar_web_ng, :mcp_idp_refresh_client)

    on_exit(fn ->
      if previous_checker,
        do: Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, previous_checker),
        else: Application.delete_env(:serviceradar_web_ng, :mcp_idp_session_checker)

      Application.put_env(:serviceradar_web_ng, :mcp_idp_refresh_client, previous_client)
    end)

    %{user: viewer_user_fixture()}
  end

  test "a provider that could not be reached keeps the sign-in", %{user: user} do
    Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn _ -> {:error, :discovery_failed} end)

    {grant, tokens} = sign_in(user, installation(), idp_login("synthetic-unreached"))

    assert refresh(tokens.refresh_token) == {:error, :temporarily_unavailable}
    refute reload(grant).revoked_at
    assert {:ok, {:leased, _}} = Grants.lease_idp_check(grant.id)
  end

  test "a refusal by the provider still ends the sign-in", %{user: user} do
    Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn _ -> false end)

    {grant, tokens} = sign_in(user, installation(), idp_login("synthetic-refused"))

    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
    assert reload(grant).revoked_at
  end

  test "only a failure before the token request counts as unanswered" do
    Application.delete_env(:serviceradar_web_ng, :mcp_idp_session_checker)
    Application.put_env(:serviceradar_web_ng, :mcp_idp_refresh_client, RefreshClient)

    assert IdPSession.check(%McpOAuthGrant{auth_method: :oidc, idp_refresh_token: "synthetic-unsent"}) == :unanswered
    assert IdPSession.check(%McpOAuthGrant{auth_method: :oidc, idp_refresh_token: "synthetic-sent"}) == :error
  end

  defp idp_login(token),
    do: %{auth_method: :oidc, idp_iss: "https://idp.example.com", idp_sid: "sid-#{token}", idp_refresh_token: token}
end
