defmodule ServiceRadarWebNGWeb.Auth.OIDCClient do
  @moduledoc """
  OIDC client for handling OpenID Connect authentication flows.

  Thin deployment adapter over `Palisade.OIDC.{Client, Discovery, JWKS}` and
  `Palisade.JWT.Verifier` that sources provider configuration from
  `ServiceRadarWebNGWeb.Auth.OIDCStrategy` and caches discovery metadata, JWKS,
  and unknown-`kid` refetch throttles in `ServiceRadarWebNGWeb.Auth.ConfigCache`.
  """

  @behaviour ServiceRadarWebNG.OAuth.IdPRefreshClient

  alias Palisade.JWT.Verifier
  alias Palisade.OIDC.Client, as: PalisadeOIDC
  alias Palisade.OIDC.Client.Config, as: PalisadeConfig
  alias Palisade.OIDC.Discovery
  alias Palisade.OIDC.JWKS
  alias Palisade.OutboundFetch
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Auth.OIDCStrategy

  # Allowed clock skew (seconds) when validating the time-based JWT claims
  # exp/nbf/iat. Accounts for small clock drift between the IdP and this host.
  @clock_skew_seconds 60

  # Minimum interval (milliseconds) between *forced* JWKS refetches for a given
  # jwks_uri. A burst of tokens carrying an unknown `kid` would otherwise
  # stampede the IdP; this throttle bounds forced refetches to one per window.
  @jwks_refetch_min_interval_ms 60_000

  # While the provider fails to answer, one request in this time asks it again and
  # the others fail at once. Anybody can start a login or send a logout token, so
  # each must not hold a connection to a provider that is down.
  @provider_retry_ms 5_000
  @provider_failure_ttl_ms 60_000

  @allowed_algs [
    "EdDSA",
    "ES256",
    "ES384",
    "ES512",
    "RS256",
    "RS384",
    "RS512",
    "PS256",
    "PS384",
    "PS512"
  ]

  @logout_event "http://schemas.openid.net/event/backchannel-logout"

  @endpoint_policy_errors [
    :disallowed_scheme,
    :disallowed_host,
    :disallowed_port,
    :invalid_url,
    :dns_resolution_failed,
    :invalid_metadata
  ]

  # Connection failures, which happen before anything is written.
  @unsent_transport_errors [:econnrefused, :nxdomain, :ehostunreach, :enetunreach]

  @doc """
  Generates the authorization URL for initiating OIDC login.

  Returns `{:ok, url, session}` where session includes `state`, `nonce`,
  `code_verifier`, and `pkce?` and must be stored for callback validation.
  """
  def authorize_url(opts \\ []) do
    with {:ok, config} <- get_config(),
         {:ok, metadata} <- fetch_discovery_metadata(config.discovery_url) do
      config
      |> to_palisade_config()
      |> PalisadeOIDC.authorize_url(Keyword.put(opts, :metadata, metadata))
      |> normalize_endpoint_error(:discovery_failed)
    end
  end

  @doc """
  Exchanges an authorization code for tokens.

  Returns `{:ok, tokens}` where tokens contains:
  - access_token
  - id_token
  - refresh_token (if provided)
  - expires_in
  """
  def exchange_code(code, opts \\ []) do
    with {:ok, config} <- get_config(),
         {:ok, metadata} <- fetch_discovery_metadata(config.discovery_url) do
      exchange_opts =
        opts
        |> Keyword.put(:metadata, metadata)
        |> maybe_put_http_poster()

      config
      |> to_palisade_config()
      |> PalisadeOIDC.exchange_code(code, Keyword.get(opts, :code_verifier), exchange_opts)
      |> normalize_endpoint_error(:token_exchange_failed)
    end
  end

  @doc """
  Refreshes IdP tokens using the identity provider's refresh token.

  Used to confirm the IdP session is still alive before minting a new
  MCP access token.

  Many providers accept a refresh token only once, so a failure says whether the
  token could have reached the provider. `:oidc_not_configured`,
  `:discovery_failed` and `:token_request_not_sent` mean it never left this
  host: endpoint policy, address resolution, or a connection that was refused
  before the first request was written. Any other failure may have reached it.
  """
  def refresh_tokens(refresh_token) when is_binary(refresh_token) and refresh_token != "" do
    with {:ok, config} <- get_config(),
         {:ok, metadata} <- fetch_discovery_metadata(config.discovery_url) do
      guard = make_ref()

      try do
        config
        |> to_palisade_config()
        |> PalisadeOIDC.refresh_tokens(refresh_token, metadata: metadata, http_poster: unsent_guard(guard))
        |> normalize_endpoint_error(:token_request_not_sent)
      catch
        :throw, ^guard -> {:error, :token_request_not_sent}
      after
        Process.delete(guard)
      end
    end
  end

  def refresh_tokens(_), do: {:error, :invalid_refresh_token}

  @doc """
  Verifies an OIDC back-channel logout token and returns its claims.
  """
  def verify_logout_token(logout_token) when is_binary(logout_token) and logout_token != "" do
    with {:ok, config} <- get_config(),
         {:ok, metadata} <- fetch_discovery_metadata(config.discovery_url),
         {:ok, jwks} <- fetch_jwks(metadata["jwks_uri"]),
         verifier_opts = [
           issuer: metadata["issuer"],
           audience: config.client_id,
           nonce: :forbid,
           require_exp: false,
           clock_skew_seconds: @clock_skew_seconds,
           allowed_algs: @allowed_algs
         ],
         {:ok, claims} <-
           verify_jwt_with_refetch(logout_token, jwks, metadata["jwks_uri"], verifier_opts),
         :ok <- validate_logout_claims(claims) do
      {:ok, claims}
    end
  end

  def verify_logout_token(_), do: {:error, :invalid_logout_token}

  @doc """
  Verifies an ID token and extracts claims.

  Validates:
  - Token signature (using JWKS; refetched once on `kid` miss for key rotation)
  - Issuer claim
  - Audience claim
  - Expiration (`exp`), not-before (`nbf`), and issued-at (`iat`) within a small
    clock-skew leeway. `nbf`/`iat` are only enforced when present.
  - Nonce (required)

  Returns `{:ok, claims}` on success.
  """
  def verify_id_token(id_token, opts \\ []) do
    with {:ok, expected_nonce} <- fetch_expected_nonce(opts),
         {:ok, config} <- get_config(),
         {:ok, metadata} <- fetch_discovery_metadata(config.discovery_url),
         {:ok, jwks} <- fetch_jwks(metadata["jwks_uri"]) do
      verifier_opts = [
        issuer: metadata["issuer"],
        audience: config.client_id,
        nonce: expected_nonce,
        require_exp: false,
        clock_skew_seconds: @clock_skew_seconds,
        allowed_algs: @allowed_algs
      ]

      verify_jwt_with_refetch(id_token, jwks, metadata["jwks_uri"], verifier_opts)
    end
  end

  @doc """
  Extracts user attributes from ID token claims using configured mappings.

  Returns a map with :email, :name, and :external_id keys.
  """
  def extract_user_info(claims) do
    PalisadeOIDC.extract_user_info(claims, OIDCStrategy.claim_mappings())
  end

  @doc """
  Fetches the OIDC discovery metadata from the provider.

  Results are cached by ConfigCache for performance.
  """
  def fetch_discovery_metadata(discovery_url) do
    fetch_cached("oidc_metadata:#{discovery_url}", :discovery_failed, fn -> Discovery.fetch(discovery_url) end)
  end

  @doc """
  Validates the OIDC configuration by attempting discovery.

  Returns :ok if the discovery URL is accessible and returns valid metadata.
  """
  def validate_config do
    with {:ok, config} <- get_config(),
         {:ok, metadata} <- fetch_discovery_metadata(config.discovery_url) do
      required_fields = ["authorization_endpoint", "token_endpoint", "jwks_uri", "issuer"]
      missing = Enum.filter(required_fields, &(not Map.has_key?(metadata, &1)))

      if Enum.empty?(missing) do
        :ok
      else
        {:error, {:missing_metadata_fields, missing}}
      end
    end
  end

  @doc false
  @spec stale_connection?(term()) :: boolean()
  defdelegate stale_connection?(reason), to: PalisadeOIDC

  defp get_config do
    case OIDCStrategy.get_config() do
      nil -> {:error, :oidc_not_configured}
      config -> {:ok, config}
    end
  end

  defp normalize_endpoint_error(result, failure_atom) do
    case result do
      {:error, reason} when reason in @endpoint_policy_errors ->
        {:error, failure_atom}

      {:error, {:missing_metadata_fields, _missing}} ->
        {:error, failure_atom}

      {:error, {:invalid_endpoint, _field, _reason}} ->
        {:error, failure_atom}

      other ->
        other
    end
  end

  defp to_palisade_config(config) do
    %PalisadeConfig{
      client_id: config.client_id,
      client_secret: config.client_secret,
      redirect_uri: config.redirect_uri,
      discovery_url: config.discovery_url,
      scopes: config.scopes,
      pkce_mode: Map.get(config, :pkce_mode, :auto),
      claim_mappings: OIDCStrategy.claim_mappings()
    }
  end

  # Palisade reports every failed token post alike, and retries a stale pooled
  # connection, so only a failure of the first attempt that provably happened
  # before writing the request leaves through the guard.
  defp unsent_guard(guard) do
    post = token_poster()

    fn url, opts ->
      first? = is_nil(Process.put(guard, :attempted))
      result = post.(url, opts)
      if first? and unsent?(result), do: throw(guard), else: result
    end
  end

  defp token_poster do
    case Application.get_env(:serviceradar_web_ng, :oidc_token_poster) do
      fun when is_function(fun, 2) -> fun
      _ -> &OutboundFetch.post/2
    end
  end

  defp unsent?({:error, reason}) when reason in @endpoint_policy_errors, do: true
  defp unsent?({:error, %Req.TransportError{reason: reason}}) when reason in @unsent_transport_errors, do: true
  defp unsent?(_result), do: false

  defp maybe_put_http_poster(opts) do
    case Application.get_env(:serviceradar_web_ng, :oidc_token_poster) do
      fun when is_function(fun, 2) -> Keyword.put(opts, :http_poster, fun)
      _ -> opts
    end
  end

  defp fetch_jwks(jwks_uri) do
    fetch_cached("oidc_jwks:#{jwks_uri}", :jwks_fetch_failed, fn -> JWKS.get_or_fetch(jwks_uri, server: nil) end)
  end

  defp fetch_cached(cache_key, failure, fetch) do
    failure_key = "failed:" <> cache_key

    with :miss <- ConfigCache.get_cached(cache_key),
         false <- failing?(failure_key),
         {:ok, value} <- fetch.() do
      ConfigCache.put_cached(cache_key, value, ttl: to_timeout(hour: 1))
      ConfigCache.delete_cached(failure_key)
      {:ok, value}
    else
      {:ok, cached} ->
        {:ok, cached}

      true ->
        {:error, failure}

      {:error, _reason} ->
        put_failure(failure_key)
        {:error, failure}
    end
  end

  defp failing?(failure_key) do
    now = System.monotonic_time(:millisecond)

    case ConfigCache.get_cached(failure_key) do
      {:ok, retry_at} when now < retry_at ->
        true

      {:ok, _past} ->
        # This request asks, so the next one waits its turn from now on.
        put_failure(failure_key)
        false

      :miss ->
        false
    end
  end

  defp put_failure(failure_key) do
    retry_at = System.monotonic_time(:millisecond) + @provider_retry_ms
    ConfigCache.put_cached(failure_key, retry_at, ttl: @provider_failure_ttl_ms)
  end

  defp verify_jwt_with_refetch(token, jwks, jwks_uri, verifier_opts) do
    case Verifier.verify(token, jwks, verifier_opts) do
      {:error, :key_not_found} ->
        verify_with_refetched_jwks(token, jwks_uri, verifier_opts)

      other ->
        other
    end
  end

  defp verify_with_refetched_jwks(token, jwks_uri, verifier_opts) do
    case refetch_jwks(jwks_uri) do
      {:ok, fresh_jwks} ->
        Verifier.verify(token, fresh_jwks, verifier_opts)

      {:error, _reason} ->
        {:error, :key_not_found}
    end
  end

  # Force a one-shot JWKS refetch for `jwks_uri`, busting the cached set so the
  # next read goes to the network. A short min-interval guard (cached under its
  # own key) ensures at most one forced refetch per window even under a flood of
  # tokens carrying unknown `kid`s, preventing a refetch storm against the IdP.
  defp refetch_jwks(jwks_uri) do
    guard_key = "oidc_jwks_refetch:#{jwks_uri}"

    case ConfigCache.get_cached(guard_key) do
      {:ok, _recent} ->
        {:error, :jwks_refetch_throttled}

      :miss ->
        ConfigCache.put_cached(guard_key, true, ttl: @jwks_refetch_min_interval_ms)
        ConfigCache.delete_cached("oidc_jwks:#{jwks_uri}")
        fetch_jwks(jwks_uri)
    end
  end

  defp validate_logout_claims(claims) do
    cond do
      not logout_event?(claims["events"]) ->
        {:error, :invalid_events}

      is_nil(claims["sid"]) and is_nil(claims["sub"]) ->
        {:error, :missing_sid}

      true ->
        :ok
    end
  end

  defp logout_event?(events) when is_map(events), do: Map.has_key?(events, @logout_event)
  defp logout_event?(_), do: false

  defp fetch_expected_nonce(opts) do
    case Keyword.get(opts, :nonce) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, :missing_nonce}
    end
  end
end
