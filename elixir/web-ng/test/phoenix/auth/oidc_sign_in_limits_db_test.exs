defmodule ServiceRadarWebNGWeb.Auth.OIDCSignInLimitsDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNGWeb.Auth.ConfigCache

  @moduletag :web_ng_shared_fixture_db

  @address "192.0.2.10"
  @issuer "https://idp.example.com"
  @jwks_uri "https://idp.example.com/jwks"

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :oidc_token_poster)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_web_ng, :oidc_token_poster, previous),
        else: Application.delete_env(:serviceradar_web_ng, :oidc_token_poster)

      if :ets.whereis(ConfigCache) != :undefined do
        :ets.delete(ConfigCache, :auth_settings)
        ConfigCache.clear_cache()
      end
    end)

    put_provider()
    %{claims: claims()}
  end

  test "only a callback that signs somebody in uses up nothing of the address", %{claims: claims} do
    answer_with({:error, :timeout})
    refute claims |> callback() |> get_session("user_token")
    assert RateLimiter.remaining(:auth_oidc_failure, @address) == 99

    answer_with(claims)
    signed_in = callback(claims)
    assert get_session(signed_in, "user_token")
    # Only a password makes a browser known.
    refute Enum.any?(Map.keys(signed_in.resp_cookies), &(&1 =~ "known_browser"))
    assert RateLimiter.remaining(:auth_oidc_failure, @address) == 99
  end

  defp callback(claims) do
    %{build_conn() | remote_ip: {192, 0, 2, 10}}
    |> init_test_session(%{oidc_state: "state-1", oidc_nonce: claims["nonce"], oidc_pkce: false})
    |> get("/auth/oidc/callback", %{"code" => "code-1", "state" => "state-1"})
  end

  defp answer_with({:error, _reason} = error),
    do: Application.put_env(:serviceradar_web_ng, :oidc_token_poster, fn _url, _opts -> error end)

  defp answer_with(claims) do
    jwk = JOSE.JWK.generate_key({:rsa, 2048})
    {_modules, public} = JOSE.JWK.to_public_map(jwk)
    keys = [Map.merge(public, %{"kid" => "key-1", "alg" => "RS256", "use" => "sig"})]
    ConfigCache.put_cached("oidc_jwks:#{@jwks_uri}", keys, ttl: to_timeout(minute: 5))

    {_protected, token} = jwk |> JOSE.JWT.sign(%{"alg" => "RS256", "kid" => "key-1"}, claims) |> JOSE.JWS.compact()

    Application.put_env(:serviceradar_web_ng, :oidc_token_poster, fn _url, _opts ->
      {:ok, %{status: 200, body: %{"access_token" => "tok", "id_token" => token}}}
    end)
  end

  defp claims do
    unique = System.unique_integer([:positive])
    now = System.system_time(:second)

    {:ok, user} =
      User.provision_sso_user(
        %{email: "sso-#{unique}@example.com", display_name: "SSO", external_id: "sso-#{unique}", provider: :oidc},
        actor: SystemActor.system(:test)
      )

    %{
      "iss" => @issuer,
      "aud" => "client-id",
      "sub" => user.external_id,
      "email" => to_string(user.email),
      "nonce" => "nonce-1",
      "exp" => now + 300,
      "iat" => now
    }
  end

  defp put_provider do
    settings = %{
      is_enabled: true,
      mode: :active_sso,
      provider_type: :oidc,
      oidc_client_id: "client-id",
      oidc_client_secret_encrypted: "client-secret",
      oidc_discovery_url: @issuer,
      oidc_scopes: "openid email profile",
      oidc_pkce_mode: :auto
    }

    :ets.insert(ConfigCache, {:auth_settings, settings, System.monotonic_time(:millisecond) + to_timeout(minute: 5)})

    metadata = %{
      "issuer" => @issuer,
      "authorization_endpoint" => "https://idp.example.com/authorize",
      "token_endpoint" => "https://idp.example.com/token",
      "jwks_uri" => @jwks_uri
    }

    ConfigCache.put_cached("oidc_metadata:#{@issuer}", metadata, ttl: to_timeout(minute: 5))
  end
end
