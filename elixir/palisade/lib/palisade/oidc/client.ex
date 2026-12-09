defmodule Palisade.OIDC.Client do
  @moduledoc """
  Stateless, config-parameterized OpenID Connect (OIDC) Relying Party client.

  Accepts an explicit `%Palisade.OIDC.Client.Config{}` rather than reading
  process-global application environment, allowing multiple independent IdP
  configurations in a single service.

  Supports:
    * Authorization URL generation with CSPRNG `state`/`nonce` and S256 PKCE
    * Authorization code exchange with narrow 2-attempt 150ms retry on stale
      `:closed` pooled connections and `:http_poster` test seam
    * Refresh token exchange
    * ID token signature and claims verification via `Palisade.JWT.Verifier`
    * Back-Channel Logout token verification (rejecting `nonce`, requiring
      `http://schemas.openid.net/event/backchannel-logout`, and requiring `sub`
      or `sid`)
    * Claim extraction via configurable claim mappings
  """

  alias Palisade.JWT.Verifier
  alias Palisade.OIDC.Discovery
  alias Palisade.OutboundFetch
  alias Palisade.OutboundURLPolicy
  alias Palisade.PKCE
  alias Palisade.Token

  require Logger

  @logout_event "http://schemas.openid.net/event/backchannel-logout"
  @token_exchange_max_attempts 2
  @token_exchange_retry_delay_ms 150
  @default_logout_max_age_seconds 600
  @default_clock_skew_seconds 60
  @default_scopes ["openid", "profile", "email"]
  @default_claim_mappings %{"email" => "email", "name" => "name", "sub" => "sub"}

  defmodule Config do
    @moduledoc """
    Configuration struct for `Palisade.OIDC.Client`.
    """

    @enforce_keys [:client_id, :redirect_uri]
    defstruct [
      :client_id,
      :client_secret,
      :redirect_uri,
      :discovery_url,
      :authorization_endpoint,
      :token_endpoint,
      :jwks_uri,
      :issuer,
      scopes: ["openid", "profile", "email"],
      pkce_mode: :auto,
      claim_mappings: %{"email" => "email", "name" => "name", "sub" => "sub"},
      allow_insecure_http_local: false
    ]

    @type t :: %__MODULE__{
            client_id: String.t(),
            client_secret: String.t() | nil,
            redirect_uri: String.t(),
            scopes: [String.t()],
            discovery_url: String.t() | nil,
            authorization_endpoint: String.t() | nil,
            token_endpoint: String.t() | nil,
            jwks_uri: String.t() | nil,
            issuer: String.t() | nil,
            pkce_mode: :auto | :required | :disabled,
            claim_mappings: map(),
            allow_insecure_http_local: boolean()
          }
  end

  @doc """
  Generates an OIDC authorization URL along with the ephemeral session state
  (`%{state, nonce, code_verifier, pkce?}`) that the caller must bind to the
  user's session for callback verification.
  """
  @spec authorize_url(Config.t(), keyword()) ::
          {:ok, String.t(),
           %{
             state: String.t(),
             nonce: String.t(),
             code_verifier: String.t() | nil,
             pkce?: boolean()
           }}
          | {:error, term()}
  def authorize_url(%Config{} = config, opts \\ []) when is_list(opts) do
    with {:ok, metadata} <- resolve_metadata_for(config, opts, :authorize),
         {:ok, authorization_endpoint} <-
           validate_endpoint(metadata["authorization_endpoint"], config, opts),
         {:ok, pkce_decision} <- pkce_decision(config, metadata) do
      state = Keyword.get_lazy(opts, :state, fn -> Token.generate(32) end)
      nonce = Keyword.get_lazy(opts, :nonce, fn -> Token.generate(32) end)
      scopes = config.scopes || @default_scopes

      base_params = %{
        "client_id" => config.client_id,
        "redirect_uri" => opts[:redirect_uri] || config.redirect_uri,
        "response_type" => "code",
        "scope" => Enum.join(scopes, " "),
        "state" => state,
        "nonce" => nonce
      }

      {params, session} = maybe_put_pkce(base_params, pkce_decision, state, nonce)
      params = merge_extra_params(params, Keyword.get(opts, :extra_params))
      url = append_query_params(authorization_endpoint, params)
      {:ok, url, session}
    end
  end

  @doc """
  Exchanges an authorization `code` at the provider's token endpoint.

  Retries at most once (150ms delay by default) when the transport error is
  `%Req.TransportError{reason: :closed}` (stale pooled keep-alive socket).
  Accepts `:http_poster` (`(url, opts) -> {:ok, resp} | {:error, reason}`) in
  `opts` for testing.
  """
  @spec exchange_code(Config.t(), String.t(), String.t() | keyword() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def exchange_code(config, code, code_verifier_or_opts \\ nil, opts \\ [])

  def exchange_code(%Config{} = config, code, inline_opts, []) when is_list(inline_opts) do
    exchange_code(config, code, Keyword.get(inline_opts, :code_verifier), inline_opts)
  end

  def exchange_code(%Config{} = config, code, code_verifier, opts)
      when is_binary(code) and code != "" and is_list(opts) do
    verifier = code_verifier || Keyword.get(opts, :code_verifier)

    with {:ok, metadata} <- resolve_metadata_for(config, opts, :token),
         {:ok, token_endpoint} <- validate_endpoint(metadata["token_endpoint"], config, opts) do
      body =
        %{
          grant_type: "authorization_code",
          code: code,
          client_id: config.client_id,
          redirect_uri: opts[:redirect_uri] || config.redirect_uri
        }
        |> maybe_put_client_secret(config.client_secret)
        |> maybe_put_code_verifier(verifier)

      exchange_tokens(token_endpoint, body, config, opts)
    end
  end

  def exchange_code(%Config{}, _code, _code_verifier, _opts), do: {:error, :invalid_code}

  @doc """
  Refreshes tokens at the provider's token endpoint using `refresh_token`.
  """
  @spec refresh_tokens(Config.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def refresh_tokens(config, refresh_token, opts \\ [])

  def refresh_tokens(%Config{} = config, refresh_token, opts)
      when is_binary(refresh_token) and refresh_token != "" and is_list(opts) do
    with {:ok, metadata} <- resolve_metadata_for(config, opts, :token),
         {:ok, token_endpoint} <- validate_endpoint(metadata["token_endpoint"], config, opts) do
      body =
        %{
          grant_type: "refresh_token",
          refresh_token: refresh_token,
          client_id: config.client_id
        }
        |> maybe_put_client_secret(config.client_secret)

      exchange_tokens(token_endpoint, body, config, opts)
    end
  end

  def refresh_tokens(%Config{}, _refresh_token, _opts), do: {:error, :invalid_refresh_token}

  @doc """
  Verifies an OIDC ID token signature, issuer, audience, time claims
  (`exp`/`nbf`/`iat`), and required `nonce`.
  """
  @spec verify_id_token(Config.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify_id_token(config, id_token, opts \\ [])

  def verify_id_token(%Config{} = config, id_token, opts)
      when is_binary(id_token) and id_token != "" and is_list(opts) do
    with {:ok, expected_nonce} <- fetch_expected_nonce(opts),
         {:ok, metadata} <- resolve_metadata_for(config, opts, :verify),
         {:ok, jwks_uri} <- validate_endpoint(metadata["jwks_uri"], config, opts) do
      jwks_source = Keyword.get(opts, :jwks, {:jwks_uri, jwks_uri})

      verifier_opts =
        opts
        |> Keyword.drop([:jwks])
        |> Keyword.put_new(:issuer, metadata["issuer"])
        |> Keyword.put_new(:audience, config.client_id)
        |> Keyword.put(:nonce, expected_nonce)
        |> Keyword.put_new(:allow_insecure_http_local, config.allow_insecure_http_local)
        |> maybe_forbid_non_id_typ()

      with {:ok, claims} <- Verifier.verify(id_token, jwks_source, verifier_opts),
           :ok <- validate_id_token_azp(claims, Keyword.get(verifier_opts, :audience)) do
        {:ok, claims}
      end
    end
  end

  def verify_id_token(%Config{}, _id_token, _opts), do: {:error, :invalid_token_format}

  @doc """
  Verifies an OIDC Back-Channel Logout token per OpenID Connect Back-Channel
  Logout 1.0:
    * Verifies signature, `iss`, and `aud` against `config`
    * Rejects tokens containing a `nonce` claim (`:nonce_present`)
    * Requires `"events"` to include
      `"http://schemas.openid.net/event/backchannel-logout"` (`:invalid_events`)
    * Requires at least one of `"sub"` or `"sid"` (`:missing_sid`)
  """
  @spec verify_logout_token(Config.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify_logout_token(config, logout_token, opts \\ [])

  def verify_logout_token(%Config{} = config, logout_token, opts)
      when is_binary(logout_token) and logout_token != "" and is_list(opts) do
    with {:ok, metadata} <- resolve_metadata_for(config, opts, :verify),
         {:ok, jwks_uri} <- validate_endpoint(metadata["jwks_uri"], config, opts),
         jwks_source = Keyword.get(opts, :jwks, {:jwks_uri, jwks_uri}),
         verifier_opts =
           opts
           |> Keyword.drop([:jwks])
           |> Keyword.put_new(:issuer, metadata["issuer"])
           |> Keyword.put_new(:audience, config.client_id)
           |> Keyword.put(:nonce, :forbid)
           |> Keyword.put_new(:require_exp, false)
           |> Keyword.put_new(:allow_insecure_http_local, config.allow_insecure_http_local),
         {:ok, claims} <- Verifier.verify(logout_token, jwks_source, verifier_opts),
         :ok <- validate_logout_claims(claims, opts) do
      {:ok, claims}
    end
  end

  def verify_logout_token(%Config{}, _logout_token, _opts), do: {:error, :invalid_logout_token}

  @doc """
  Extracts `:external_id`, `:email`, and optional `:name` from verified ID token
  claims using `mappings` (or `%Config{}` claim mappings).
  """
  @spec extract_user_info(map(), map() | Config.t()) ::
          {:ok, %{email: String.t(), name: String.t() | nil, external_id: String.t()}}
          | {:error, :missing_external_id | :missing_email}
  def extract_user_info(claims, mappings_or_config \\ @default_claim_mappings)

  def extract_user_info(claims, %Config{claim_mappings: mappings}) when is_map(claims) do
    extract_user_info(claims, mappings || @default_claim_mappings)
  end

  def extract_user_info(claims, mappings) when is_map(claims) and is_map(mappings) do
    email = get_claim(claims, mappings["email"] || "email")
    name = get_claim(claims, mappings["name"] || "name")
    external_id = get_claim(claims, mappings["sub"] || "sub")
    validate_user_info(external_id, email, name)
  end

  def extract_user_info(_claims, _mappings), do: {:error, :missing_external_id}

  defp validate_user_info(external_id, _email, _name)
       when not is_binary(external_id) or external_id == "" do
    {:error, :missing_external_id}
  end

  defp validate_user_info(external_id, email, name) do
    trimmed_id = String.trim(external_id)

    cond do
      trimmed_id == "" ->
        {:error, :missing_external_id}

      blank?(email) ->
        {:error, :missing_email}

      true ->
        {:ok,
         %{
           email: String.trim(email),
           name: normalize_optional_claim(name),
           external_id: trimmed_id
         }}
    end
  end

  @doc false
  @spec stale_connection?(term()) :: boolean()
  def stale_connection?(%Req.TransportError{reason: :closed}), do: true
  def stale_connection?(_reason), do: false

  ## Internals

  defp resolve_metadata_for(%Config{} = config, opts, purpose) do
    if Keyword.has_key?(opts, :metadata) do
      Discovery.validate_metadata(Keyword.fetch!(opts, :metadata), discovery_opts(config, opts))
    else
      resolve_purpose_metadata(config, opts, purpose)
    end
  end

  defp resolve_purpose_metadata(%Config{} = config, opts, :authorize) do
    if present_binary?(config.authorization_endpoint) and
         not present_binary?(config.discovery_url) do
      {:ok, %{"authorization_endpoint" => config.authorization_endpoint}}
    else
      resolve_from_config_or_discovery(config, opts)
    end
  end

  defp resolve_purpose_metadata(%Config{} = config, opts, :token) do
    if present_binary?(config.token_endpoint) do
      {:ok, %{"token_endpoint" => config.token_endpoint}}
    else
      resolve_from_config_or_discovery(config, opts)
    end
  end

  defp resolve_purpose_metadata(%Config{} = config, opts, :verify) do
    if present_binary?(config.issuer) and present_binary?(config.jwks_uri) do
      {:ok, %{"issuer" => config.issuer, "jwks_uri" => config.jwks_uri}}
    else
      resolve_from_config_or_discovery(config, opts)
    end
  end

  defp resolve_from_config_or_discovery(%Config{} = config, opts) do
    inline = %{
      "issuer" => config.issuer,
      "authorization_endpoint" => config.authorization_endpoint,
      "token_endpoint" => config.token_endpoint,
      "jwks_uri" => config.jwks_uri
    }

    if Enum.all?(Map.values(inline), &present_binary?/1) do
      Discovery.validate_metadata(inline, discovery_opts(config, opts))
    else
      fetch_via_discovery(config, opts)
    end
  end

  defp present_binary?(value), do: is_binary(value) and String.trim(value) != ""

  defp fetch_via_discovery(%Config{discovery_url: discovery_url} = config, opts)
       when is_binary(discovery_url) and discovery_url != "" do
    Discovery.fetch(discovery_url, discovery_opts(config, opts))
  end

  defp fetch_via_discovery(_config, _opts), do: {:error, :oidc_not_configured}

  defp discovery_opts(%Config{} = config, opts) do
    base =
      opts
      |> Keyword.take([:cache, :cache_ttl_ms, :force_refresh, :fetcher, :allowed_ports])
      |> Keyword.put_new(:allow_insecure_http_local, config.allow_insecure_http_local)

    if is_binary(config.issuer) and config.issuer != "" do
      Keyword.put_new(base, :expected_issuer, config.issuer)
    else
      base
    end
  end

  defp validate_endpoint(url, %Config{} = config, opts) when is_binary(url) do
    allow_local? = Keyword.get(opts, :allow_insecure_http_local, config.allow_insecure_http_local)

    if allow_local? and match?({:ok, _}, OutboundURLPolicy.validate_loopback_http_url(url)) do
      {:ok, url}
    else
      policy_opts = Keyword.take(opts, [:allowed_ports])

      case OutboundURLPolicy.validate_https_public_url(url, policy_opts) do
        {:ok, _uri} -> {:ok, url}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp validate_endpoint(_url, _config, _opts), do: {:error, :invalid_url}

  defp exchange_tokens(token_endpoint, body, config, opts) do
    exchange_tokens(token_endpoint, body, config, opts, 1)
  end

  defp exchange_tokens(token_endpoint, body, config, opts, attempt) do
    case token_post(token_endpoint, [form: body], config, opts) do
      {:ok, %{status: 200, body: tokens}} when is_map(tokens) ->
        {:ok, tokens}

      {:ok, %{status: status, body: response_body}} ->
        Logger.error(
          "OIDC token exchange failed: status=#{status}#{format_safe_oauth_error(response_body)}"
        )

        {:error, :token_exchange_failed}

      {:error, reason}
      when reason in [
             :disallowed_scheme,
             :disallowed_host,
             :disallowed_port,
             :invalid_url,
             :dns_resolution_failed
           ] ->
        {:error, :token_exchange_failed}

      {:error, reason} ->
        maybe_retry_exchange(token_endpoint, body, config, opts, attempt, reason)
    end
  end

  defp maybe_retry_exchange(token_endpoint, body, config, opts, attempt, reason) do
    retry_delay_ms = Keyword.get(opts, :retry_delay_ms, @token_exchange_retry_delay_ms)

    if attempt < @token_exchange_max_attempts and stale_connection?(reason) do
      Logger.warning(
        "OIDC token exchange transport error on attempt #{attempt}, retrying on a fresh connection: #{inspect(reason)}"
      )

      if retry_delay_ms > 0, do: Process.sleep(retry_delay_ms)
      exchange_tokens(token_endpoint, body, config, opts, attempt + 1)
    else
      Logger.error("OIDC token exchange error: #{inspect(reason)}")
      {:error, :token_exchange_failed}
    end
  end

  defp token_post(url, post_opts, config, opts) do
    case Keyword.get(opts, :http_poster) do
      fun when is_function(fun, 2) ->
        fun.(url, post_opts)

      _ ->
        if Keyword.get(opts, :allow_insecure_http_local, config.allow_insecure_http_local) and
             match?({:ok, _}, OutboundURLPolicy.validate_loopback_http_url(url)) do
          OutboundFetch.local_request(:post, url, post_opts)
        else
          allowed_ports = Keyword.take(opts, [:allowed_ports])
          OutboundFetch.post(url, Keyword.merge(allowed_ports, post_opts))
        end
    end
  end

  defp format_safe_oauth_error(%{"error" => error} = body) when is_binary(error) do
    code = String.slice(error, 0, 64)

    case body["error_description"] do
      desc when is_binary(desc) and desc != "" ->
        ", error=#{inspect(code)}, error_description=#{inspect(String.slice(desc, 0, 160))}"

      _ ->
        ", error=#{inspect(code)}"
    end
  end

  defp format_safe_oauth_error(_body), do: ""

  defp maybe_forbid_non_id_typ(opts) do
    if Keyword.has_key?(opts, :typ) do
      opts
    else
      Keyword.put_new(opts, :forbid_typ, ["logout+jwt", "at+jwt"])
    end
  end

  # OIDC Core 1.0 §3.1.3.7:
  # - If the ID Token contains multiple audiences, it MUST contain an `azp` claim
  #   matching the client_id.
  # - If an `azp` claim is present, it MUST equal the client_id.
  defp validate_id_token_azp(claims, expected_client_id) when is_binary(expected_client_id) do
    aud = claims["aud"]
    azp = claims["azp"]

    cond do
      is_list(aud) and length(aud) > 1 and azp != expected_client_id ->
        {:error, :invalid_azp}

      not is_nil(azp) and azp != expected_client_id ->
        {:error, :invalid_azp}

      true ->
        :ok
    end
  end

  defp validate_id_token_azp(_claims, _expected_client_id), do: :ok

  defp validate_logout_claims(claims, opts) do
    cond do
      not logout_event?(claims["events"]) ->
        {:error, :invalid_events}

      blank?(claims["sid"]) and blank?(claims["sub"]) ->
        {:error, :missing_sid}

      not is_number(claims["iat"]) ->
        {:error, :missing_iat}

      true ->
        validate_logout_freshness(claims, opts)
    end
  end

  defp validate_logout_freshness(%{"exp" => exp}, _opts) when is_number(exp), do: :ok

  defp validate_logout_freshness(%{"iat" => iat}, opts) when is_number(iat) do
    case Keyword.get(opts, :max_age_seconds, @default_logout_max_age_seconds) do
      :infinity ->
        :ok

      max_age when is_integer(max_age) and max_age >= 0 ->
        now = Keyword.get(opts, :now, System.system_time(:second))
        skew = Keyword.get(opts, :clock_skew_seconds, @default_clock_skew_seconds)

        if now - iat > max_age + skew, do: {:error, :token_expired}, else: :ok

      _invalid ->
        {:error, :token_expired}
    end
  end

  defp logout_event?(events) when is_map(events), do: is_map(Map.get(events, @logout_event))
  defp logout_event?(_events), do: false

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: true

  defp fetch_expected_nonce(opts) do
    case Keyword.get(opts, :nonce) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, :missing_nonce}
    end
  end

  defp pkce_decision(config, metadata) do
    methods = metadata["code_challenge_methods_supported"]

    case config.pkce_mode do
      :disabled ->
        {:ok, :omit}

      :required ->
        if methods_present_without_s256?(methods) do
          {:error, :pkce_s256_unsupported}
        else
          {:ok, :s256}
        end

      _auto ->
        if methods_present_without_s256?(methods) do
          Logger.warning(
            "OIDC provider does not advertise PKCE S256; omitting PKCE and not using plain"
          )

          {:ok, :omit}
        else
          {:ok, :s256}
        end
    end
  end

  defp methods_present_without_s256?(methods) when is_list(methods), do: "S256" not in methods
  defp methods_present_without_s256?(_methods), do: false

  defp maybe_put_pkce(params, :s256, state, nonce) do
    verifier = PKCE.generate_verifier()

    params =
      Map.merge(params, %{
        "code_challenge" => PKCE.challenge_s256(verifier),
        "code_challenge_method" => "S256"
      })

    {params, %{state: state, nonce: nonce, code_verifier: verifier, pkce?: true}}
  end

  defp maybe_put_pkce(params, :omit, state, nonce) do
    {params, %{state: state, nonce: nonce, code_verifier: nil, pkce?: false}}
  end

  defp merge_extra_params(params, extra) when is_map(extra) do
    extra
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.merge(params)
  end

  defp merge_extra_params(params, _extra), do: params

  defp append_query_params(endpoint, params) do
    uri = URI.parse(endpoint)
    encoded = URI.encode_query(params)

    query =
      case uri.query do
        nil -> encoded
        "" -> encoded
        existing -> existing <> "&" <> encoded
      end

    URI.to_string(%{uri | query: query})
  end

  defp maybe_put_client_secret(body, secret) when is_binary(secret) and secret != "" do
    Map.put(body, :client_secret, secret)
  end

  defp maybe_put_client_secret(body, _secret), do: body

  defp maybe_put_code_verifier(body, verifier) when is_binary(verifier) and verifier != "" do
    Map.put(body, :code_verifier, verifier)
  end

  defp maybe_put_code_verifier(body, _verifier), do: body

  defp get_claim(claims, path) when is_binary(path) do
    path
    |> String.split(".")
    |> Enum.reduce(claims, fn key, acc ->
      case acc do
        %{} -> Map.get(acc, key)
        _ -> nil
      end
    end)
  end

  defp normalize_optional_claim(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_claim(_value), do: nil
end
