defmodule ServiceRadarWebNG.OAuth.SessionLimitsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.SessionLimits

  @moduletag :db_free

  @start ~U[2026-01-01 00:00:00.000000Z]

  setup do
    {:ok, mobile} = Client.fetch("serviceradar-mobile")
    {:ok, mcp} = Client.fetch("serviceradar-mcp")
    %{mobile: mobile, mcp: mcp}
  end

  test "the idle limit applies until the absolute limit is nearer", %{mobile: mobile} do
    grant = grant(auth_method: :password)

    assert SessionLimits.refresh_expires_at(mobile, grant, @start) == {:ok, days(30)}
    assert SessionLimits.refresh_expires_at(mobile, grant, days(80)) == {:ok, days(90)}
    assert SessionLimits.refresh_expires_at(mobile, grant, days(90)) == :expired
  end

  test "SSO that can be re-checked gets the normal limits", %{mobile: mobile} do
    grant = grant(auth_method: :oidc, idp_refresh_token: "synthetic")
    assert SessionLimits.refresh_expires_at(mobile, grant, @start) == {:ok, days(30)}
  end

  test "SSO that cannot be re-checked ends after a day, however often it refreshes", %{mobile: mobile} do
    grant = grant(auth_method: :oidc)
    noon = DateTime.shift(@start, hour: 12)

    assert SessionLimits.refresh_expires_at(mobile, grant, noon) == {:ok, days(1)}
    assert SessionLimits.refresh_expires_at(mobile, grant, days(1)) == :expired
  end

  test "MCP allows no refresh token for SSO that cannot be re-checked", %{mcp: mcp} do
    assert SessionLimits.refresh_expires_at(mcp, grant(auth_method: :oidc), @start) == :not_refreshable
  end

  defp grant(attrs), do: struct!(McpOAuthGrant, [inserted_at: @start] ++ attrs)
  defp days(count), do: DateTime.shift(@start, day: count)
end
