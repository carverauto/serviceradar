defmodule ServiceRadarWebNGWeb.OAuthGatewaySessionLimitsDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNG.OAuth.SessionLimits
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Plugs.GatewayAuth
  alias ServiceRadarWebNGWeb.UserAuth

  @moduletag :web_ng_shared_fixture_db

  @rsa_private_key JOSE.JWK.generate_key({:rsa, 2048})
  @rsa_public_pem elem(JOSE.JWK.to_pem(JOSE.JWK.to_public(@rsa_private_key)), 1)
  @issuer "https://gateway.example.com"
  @audience "serviceradar"
  @day 24 * 60 * 60

  setup do
    if Process.whereis(ConfigCache) == nil, do: start_supervised!({ConfigCache, ttl_ms: 60_000})
    clear_auth_cache()

    expires_at = System.monotonic_time(:millisecond) + to_timeout(minute: 5)

    settings = %{
      is_enabled: true,
      mode: :passive_proxy,
      jwt_header_name: "authorization",
      jwt_public_key_pem: @rsa_public_pem,
      jwt_jwks_url: nil,
      jwt_issuer: @issuer,
      jwt_audience: @audience
    }

    :ets.insert(ConfigCache, {:auth_settings, settings, expires_at})

    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous)
      clear_auth_cache()
    end)

    :ok
  end

  test "an app sign-in from the request that carries the gateway token lasts one day" do
    conn = gateway_request()

    assert absolute_seconds(mobile_grant(conn.assigns.current_scope.user, IdP.from_conn(conn))) == @day
  end

  test "an app sign-in from a later request of the gateway session lasts one day" do
    conn = gateway_request()
    {scope, session} = later_request(conn)

    assert absolute_seconds(mobile_grant(scope.user, IdP.from_session(session, scope))) == @day
  end

  test "a gateway token cannot claim a password sign-in" do
    conn = gateway_request(%{"service_radar_auth_method" => "password"})
    {scope, session} = later_request(conn)

    assert absolute_seconds(mobile_grant(scope.user, IdP.from_conn(conn))) == @day
    assert absolute_seconds(mobile_grant(scope.user, IdP.from_session(session, scope))) == @day
  end

  test "an app sign-in from a local password session lasts 90 days" do
    user = viewer_user_fixture()
    {scope, session} = build_conn() |> log_in_user(user) |> later_request()

    assert absolute_seconds(mobile_grant(user, IdP.from_session(session, scope))) == 90 * @day
  end

  test "an MCP sign-in from a gateway session is refreshable and no password sign-in" do
    conn = gateway_request()
    {scope, session} = later_request(conn)
    {:ok, mcp} = Client.fetch("serviceradar-mcp")

    for idp <- [IdP.from_conn(conn), IdP.from_session(session, scope)] do
      {:ok, grant, _url} = Server.complete_authorization(admin_user_fixture(), mcp_request(), idp)

      assert grant.auth_method == :gateway
      assert {:ok, _expiry} = SessionLimits.refresh_expires_at(mcp, grant, DateTime.utc_now())
    end
  end

  defp gateway_request(extra_claims \\ %{}) do
    email = "proxy-#{System.unique_integer([:positive])}@example.com"
    token = signed_token(Map.merge(%{"email" => email, "sub" => "gateway|#{email}"}, extra_claims))

    conn =
      build_conn()
      |> init_test_session(%{})
      |> put_private(:phoenix_format, "html")
      |> put_req_header("authorization", "Bearer " <> token)
      |> GatewayAuth.call([])

    refute conn.halted
    conn
  end

  defp later_request(conn) do
    session = get_session(conn)

    socket = %Phoenix.LiveView.Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      assigns: %{__changed__: %{}, flash: %{}}
    }

    {:cont, socket} = UserAuth.on_mount(:require_authenticated, %{}, session, socket)
    {socket.assigns.current_scope, session}
  end

  defp mobile_grant(user, idp) do
    {:ok, grant, _url} = Server.complete_authorization(user, installation().params, idp)
    grant
  end

  defp absolute_seconds(grant) do
    {:ok, mobile} = Client.fetch(client_id())
    DateTime.diff(SessionLimits.absolute_deadline(mobile, reload(grant)), grant.inserted_at)
  end

  defp mcp_request do
    %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => "http://127.0.0.1:43721/callback",
      "code_challenge" => Pkce.challenge_s256(OAuth.random_token()),
      "scope" => "mcp read",
      "state" => "state-1"
    }
  end

  defp clear_auth_cache do
    if :ets.whereis(ConfigCache) != :undefined do
      :ets.delete(ConfigCache, :auth_settings)
      ConfigCache.clear_cache()
    end
  end

  defp signed_token(extra_claims) do
    claims =
      Map.merge(
        %{
          "iss" => @issuer,
          "aud" => @audience,
          "name" => "Proxy User",
          "iat" => System.system_time(:second),
          "exp" => System.system_time(:second) + 3600
        },
        extra_claims
      )

    {_meta, token} =
      @rsa_private_key
      |> JOSE.JWT.sign(%{"alg" => "RS256"}, claims)
      |> JOSE.JWS.compact()

    token
  end
end
