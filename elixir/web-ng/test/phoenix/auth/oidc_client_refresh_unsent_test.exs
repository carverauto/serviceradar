defmodule ServiceRadarWebNGWeb.Auth.OIDCClientRefreshUnsentTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadarWebNG.OAuth.IdPSession
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Auth.OIDCClient

  @moduletag :db_free

  @app :serviceradar_web_ng
  @issuer "https://idp.example.com"

  setup do
    maybe_start_config_cache()
    clear_auth_cache()

    previous =
      for key <- [:oidc_token_poster, :mcp_idp_session_checker, :mcp_idp_refresh_client],
          do: {key, Application.get_env(@app, key)}

    Application.delete_env(@app, :mcp_idp_session_checker)
    Application.put_env(@app, :mcp_idp_refresh_client, OIDCClient)
    put_oidc_provider()

    on_exit(fn ->
      clear_auth_cache()
      Enum.each(previous, fn {key, value} -> restore_env(key, value) end)
    end)

    :ok
  end

  # A refresh token that never left this host is still unspent, so the session
  # it belongs to is not in question.
  test "a failure before the first request is written is reported as unsent" do
    for failure <- [{:error, :dns_resolution_failed}, {:error, %Req.TransportError{reason: :econnrefused}}] do
      answer_posts([failure])

      assert OIDCClient.refresh_tokens("synthetic-refresh") == {:error, :token_request_not_sent}
      answer_posts([failure])
      assert IdPSession.check(grant()) == :unanswered
    end
  end

  # These may have reached the provider, which can have spent the token.
  test "a failure that may have reached the provider is not reported as unsent" do
    for failures <- [
          [{:error, %Req.TransportError{reason: :timeout}}],
          [{:ok, %{status: 400, body: %{"error" => "invalid_grant"}}}],
          [{:error, %Req.TransportError{reason: :closed}}, {:error, %Req.TransportError{reason: :econnrefused}}]
        ] do
      answer_posts(failures)

      assert OIDCClient.refresh_tokens("synthetic-refresh") == {:error, :token_exchange_failed}
      answer_posts(failures)
      assert IdPSession.check(grant()) == :error
    end
  end

  defp grant, do: %McpOAuthGrant{auth_method: :oidc, idp_refresh_token: "synthetic-refresh"}

  # Answers successive token posts in order, as the provider's network would.
  defp answer_posts(answers) do
    {:ok, queue} = Agent.start_link(fn -> answers end)

    Application.put_env(@app, :oidc_token_poster, fn _url, _opts ->
      Agent.get_and_update(queue, fn [answer | rest] -> {answer, rest} end)
    end)
  end

  defp put_oidc_provider do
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
      "authorization_endpoint" => "https://example.com/authorize",
      "token_endpoint" => "https://example.com/token",
      "jwks_uri" => "https://example.com/jwks"
    }

    ConfigCache.put_cached("oidc_metadata:#{@issuer}", metadata, ttl: to_timeout(minute: 5))
  end

  defp maybe_start_config_cache do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    if is_nil(Process.whereis(ServiceRadar.PubSub)), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    if is_nil(Process.whereis(ConfigCache)), do: start_supervised!({ConfigCache, ttl_ms: 60_000})
  end

  defp clear_auth_cache do
    if :ets.whereis(ConfigCache) != :undefined do
      :ets.delete(ConfigCache, :auth_settings)
      ConfigCache.clear_cache()
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(@app, key)
  defp restore_env(key, value), do: Application.put_env(@app, key, value)
end
