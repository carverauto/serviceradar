defmodule ServiceRadarWebNG.OAuth.SessionLimitsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.McpOAuthRefreshToken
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

  test "only OIDC sessions can use a retained provider token for verification" do
    for method <- [:password, :passkey, :gateway] do
      refute SessionLimits.verifiable?(grant(auth_method: method, idp_refresh_token: "synthetic"))
    end

    assert SessionLimits.verifiable?(grant(auth_method: :oidc, idp_refresh_token: "synthetic"))
    refute SessionLimits.verifiable?(grant(auth_method: :oidc, idp_refresh_token: ""))
  end

  test "passkeys have the same idle and absolute limits as local passwords", %{mobile: mobile, mcp: mcp} do
    password = grant(auth_method: :password)
    passkey = grant(auth_method: :passkey)

    for client <- [mobile, mcp], time <- [@start, days(80), days(90)] do
      assert SessionLimits.refresh_expires_at(client, passkey, time) ==
               SessionLimits.refresh_expires_at(client, password, time)
    end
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

  test "MCP refreshes a gateway sign-in, which has the limits of a password sign-in", %{mcp: mcp} do
    limits =
      for method <- [:gateway, :password], do: SessionLimits.refresh_expires_at(mcp, grant(auth_method: method), @start)

    assert mcp.gateway_auth_method == :gateway
    assert [{:ok, _expiry} = limit, limit] = limits
  end

  describe "a limit changed after the token was issued" do
    test "shorter idle and absolute limits cut the token short", %{mobile: mobile} do
      grant = grant(auth_method: :password)
      token = token(issued: days(2), expires: days(32))

      assert SessionLimits.token_expires_at(mobile, grant, token) == days(32)
      assert SessionLimits.token_expires_at(%{mobile | idle_seconds: 86_400}, grant, token) == days(3)
      assert SessionLimits.token_expires_at(%{mobile | absolute_seconds: 4 * 86_400}, grant, token) == days(4)
    end

    test "an absolute limit shorter than the sign-in's age leaves the token expired", %{mobile: mobile} do
      token = token(issued: days(20), expires: days(50))
      mobile = %{mobile | absolute_seconds: 7 * 86_400}

      refute DateTime.after?(SessionLimits.token_expires_at(mobile, grant(auth_method: :password), token), days(20))
    end

    test "a longer limit does not extend the token", %{mobile: mobile} do
      token = token(issued: @start, expires: days(1))
      assert SessionLimits.token_expires_at(mobile, grant(auth_method: :password), token) == days(1)
    end
  end

  # No database is available here, so reading the settings would fail.
  test "MCP does not use the administrator's limits", %{mcp: mcp} do
    token = token(issued: @start, expires: days(365))

    assert SessionLimits.put_current(mcp) == {:ok, mcp}
    assert SessionLimits.token_expires_at(mcp, grant(auth_method: :password), token) == days(365)
  end

  defp token(issued: issued, expires: expires), do: %McpOAuthRefreshToken{inserted_at: issued, expires_at: expires}

  defp grant(attrs), do: struct!(McpOAuthGrant, [inserted_at: @start] ++ attrs)
  defp days(count), do: DateTime.shift(@start, day: count)
end
