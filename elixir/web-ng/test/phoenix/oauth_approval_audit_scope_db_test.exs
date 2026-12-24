defmodule ServiceRadarWebNGWeb.OAuthApprovalAuditScopeDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous) end)

    %{user: record_password_sign_in(admin_user_fixture())}
  end

  test "an approval records the scope the user approved, not the grant's", %{user: user} do
    {:ok, grant, _url} = Server.complete_authorization(user, request("mcp read"), %{auth_method: :password})
    {:ok, again, _url} = Server.complete_authorization(user, request("mcp"), %{auth_method: :password})

    assert again.id == grant.id
    assert again.scope == "mcp read"
    assert approved_scopes(grant) == ["mcp", "mcp read"]
  end

  defp request(scope) do
    %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => "http://127.0.0.1:43721/callback",
      "code_challenge" => Pkce.challenge_s256(OAuth.random_token()),
      "scope" => scope,
      "state" => "state-1"
    }
  end

  defp approved_scopes(grant) do
    Events.flush()

    SecurityEvent
    |> Ash.read!(actor: system_actor(), authorize?: false)
    |> Enum.filter(&(&1.kind == :mcp_oauth_authorize_approved and &1.details["grant_id"] == grant.id))
    |> Enum.map(& &1.details["scope"])
    |> Enum.sort()
  end
end
