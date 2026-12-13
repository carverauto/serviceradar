defmodule Palisade.JWT.Verifier do
  @moduledoc """
  Asymmetric JWT signature and claims verifier built on `JOSE`.

  ## Security invariants

    * Protected header `alg` is validated against `:allowed_algs` (default
      `["EdDSA", "ES256", "RS256"]`) **before** calling `JOSE.JWT.verify_strict/3`.
      `"none"` and `HS*` symmetric algorithms are rejected fail-closed by default
      (and `"none"` is always rejected).
    * Time claims (`exp`, optional `nbf`, optional `iat`) are checked with a
      configurable clock-skew leeway (default `@clock_skew_seconds = 60`).
    * `iss` and exact `aud` are enforced when configured.
    * When `jwks_source` is a JWKS URI, an unknown `kid` triggers a single
      throttled refresh via `Palisade.OIDC.JWKS` (60s minimum interval).
  """

  alias Palisade.OIDC.JWKS

  require Logger

  @default_allowed_algs ["EdDSA", "ES256", "RS256"]
  @clock_skew_seconds 60
  @default_max_token_bytes 16_384

  @type jwks_source ::
          [map()]
          | map()
          | String.t()
          | {:jwks_uri, String.t()}
          | {:jwks_uri, String.t(), keyword()}

  @doc """
  Verifies a compact JWT against `jwks_source` and validates its claims.

  ## Options

    * `:allowed_algs` - list of permitted JWS algorithms. Default
      `["EdDSA", "ES256", "RS256"]`. `"none"` is always rejected.
    * `:issuer` (or `:iss`) - expected exact `"iss"` claim.
    * `:audience` (or `:aud`) - expected `"aud"` claim (matches exact string or
      membership in a list of strings unless `allow_aud_list: false`).
    * `:allow_aud_list` - whether list `"aud"` claims are accepted. Default `true`.
    * `:nonce` - expected `"nonce"` string, or `:forbid` to reject tokens
      carrying a `"nonce"` claim (e.g., OIDC Back-Channel Logout tokens).
    * `:typ` - expected header `"typ"` string or list of allowed `"typ"` strings.
    * `:required_claims` - list of claim keys that must be present and non-nil,
      or a map of `claim_key => expected_value`.
    * `:clock_skew_seconds` - leeway for `exp`/`nbf`/`iat`. Default `60`.
    * `:require_exp` - require `"exp"` claim to be present and numeric.
      Default `true`.
    * `:now` - Unix timestamp (seconds) override for deterministic tests.
    * `:jwks_server` - `Palisade.OIDC.JWKS` server name (default `Palisade.OIDC.JWKS`,
      or `nil` for uncached fetches).
    * `:fetcher` - forwarded to `Palisade.OIDC.JWKS.get_or_fetch/2`.
    * `:allowed_ports` - forwarded to `Palisade.OIDC.JWKS.get_or_fetch/2`.
    * `:allow_insecure_http_local` - forwarded to `Palisade.OIDC.JWKS.get_or_fetch/2`.
    * `:now_ms` - forwarded to `Palisade.OIDC.JWKS.get_or_fetch/2` for throttle tests.
  """
  @spec verify(String.t(), jwks_source(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify(token, jwks_source, opts \\ [])

  def verify(token, jwks_source, opts) when is_binary(token) and is_list(opts) do
    with :ok <- validate_token_size(token, opts),
         {:ok, header, sig_b64} <- parse_header(token),
         {:ok, alg} <- validate_header_alg(header, opts),
         :ok <- require_signature_segment(sig_b64),
         :ok <- validate_header_typ(header, Keyword.get(opts, :typ)),
         :ok <- validate_forbidden_typ(header, Keyword.get(opts, :forbid_typ)),
         {:ok, claims} <- verify_signature(token, header["kid"], alg, jwks_source, opts),
         :ok <- validate_claims(claims, opts) do
      {:ok, claims}
    end
  end

  def verify(_token, _jwks_source, _opts), do: {:error, :invalid_token_format}

  defp validate_token_size(token, opts) do
    case Keyword.get(opts, :max_token_bytes, @default_max_token_bytes) do
      :infinity ->
        :ok

      limit when is_integer(limit) and limit > 0 ->
        if byte_size(token) <= limit, do: :ok, else: {:error, :token_too_large}

      _invalid ->
        {:error, :invalid_token_format}
    end
  end

  defp parse_header(token) do
    case String.split(token, ".") do
      [header_b64, payload_b64, sig_b64]
      when header_b64 != "" and payload_b64 != "" ->
        with {:ok, header_json} <- Base.url_decode64(header_b64, padding: false),
             {:ok, %{} = header} <- Jason.decode(header_json) do
          {:ok, header, sig_b64}
        else
          _ -> {:error, :invalid_token_format}
        end

      _ ->
        {:error, :invalid_token_format}
    end
  end

  defp require_signature_segment(sig_b64) when is_binary(sig_b64) and sig_b64 != "", do: :ok
  defp require_signature_segment(_sig_b64), do: {:error, :invalid_token_format}

  defp validate_header_alg(header, opts) do
    allowed_algs = Keyword.get(opts, :allowed_algs, @default_allowed_algs)
    alg = Map.get(header, "alg")

    cond do
      not is_binary(alg) or alg == "" ->
        {:error, :disallowed_algorithm}

      String.downcase(alg) == "none" ->
        {:error, :disallowed_algorithm}

      alg in allowed_algs ->
        {:ok, alg}

      true ->
        {:error, :disallowed_algorithm}
    end
  end

  defp validate_header_typ(_header, nil), do: :ok

  defp validate_header_typ(header, expected) when is_binary(expected) do
    if header["typ"] == expected, do: :ok, else: {:error, :invalid_typ}
  end

  defp validate_header_typ(header, expected) when is_list(expected) do
    if header["typ"] in expected, do: :ok, else: {:error, :invalid_typ}
  end

  defp validate_header_typ(_header, _expected), do: {:error, :invalid_typ}

  defp validate_forbidden_typ(_header, nil), do: :ok

  defp validate_forbidden_typ(header, forbidden) when is_list(forbidden) do
    if header["typ"] in forbidden, do: {:error, :invalid_typ}, else: :ok
  end

  defp validate_forbidden_typ(_header, _forbidden), do: :ok

  defp verify_signature(token, kid, alg, {:jwks_uri, jwks_uri}, opts) do
    verify_with_jwks_uri(token, kid, alg, jwks_uri, opts)
  end

  defp verify_signature(token, kid, alg, {:jwks_uri, jwks_uri, uri_opts}, opts)
       when is_list(uri_opts) do
    verify_with_jwks_uri(token, kid, alg, jwks_uri, Keyword.merge(opts, uri_opts))
  end

  defp verify_signature(token, kid, alg, jwks_uri, opts) when is_binary(jwks_uri) do
    verify_with_jwks_uri(token, kid, alg, jwks_uri, opts)
  end

  defp verify_signature(token, kid, alg, jwks, _opts) when is_list(jwks) or is_map(jwks) do
    case JWKS.select_jwk(jwks, kid, alg) do
      {:ok, jwk_map} -> verify_jwt_with_key(token, jwk_map, alg)
      {:error, :key_not_found} -> {:error, :key_not_found}
    end
  end

  defp verify_signature(_token, _kid, _alg, _invalid_source, _opts), do: {:error, :key_not_found}

  defp verify_with_jwks_uri(token, kid, alg, jwks_uri, opts) do
    jwks_opts = build_jwks_opts(opts)

    case JWKS.get_or_fetch(jwks_uri, jwks_opts) do
      {:ok, keys} ->
        case JWKS.select_jwk(keys, kid, alg) do
          {:ok, jwk_map} ->
            verify_jwt_with_key(token, jwk_map, alg)

          {:error, :key_not_found} ->
            verify_after_throttled_refresh(token, kid, alg, jwks_uri, jwks_opts)
        end

      {:error, _reason} ->
        {:error, :key_not_found}
    end
  end

  defp verify_after_throttled_refresh(token, kid, alg, jwks_uri, jwks_opts) do
    refresh_opts = Keyword.put(jwks_opts, :force_refresh, true)

    with {:ok, fresh_keys} <- JWKS.get_or_fetch(jwks_uri, refresh_opts),
         {:ok, jwk_map} <- JWKS.select_jwk(fresh_keys, kid, alg) do
      verify_jwt_with_key(token, jwk_map, alg)
    else
      _ -> {:error, :key_not_found}
    end
  end

  defp build_jwks_opts(opts) do
    base =
      opts
      |> Keyword.take([
        :fetcher,
        :allowed_ports,
        :allow_insecure_http_local,
        :now_ms,
        :ttl_ms,
        :refetch_min_interval_ms
      ])

    if Keyword.has_key?(opts, :jwks_server) do
      Keyword.put(base, :server, Keyword.get(opts, :jwks_server))
    else
      base
    end
  end

  defp verify_jwt_with_key(token, jwk_map, alg) do
    jwk = JOSE.JWK.from_map(jwk_map)

    case JOSE.JWT.verify_strict(jwk, [alg], token) do
      {true, %JOSE.JWT{fields: claims}, _jws} when is_map(claims) ->
        {:ok, claims}

      {false, _, _} ->
        Logger.warning("JWT signature verification failed")
        {:error, :invalid_signature}
    end
  rescue
    e ->
      Logger.error("JWT verification error: #{inspect(e)}")
      {:error, :verification_failed}
  end

  defp validate_claims(claims, opts) do
    now = Keyword.get(opts, :now, System.system_time(:second))

    with {:ok, skew} <-
           validate_clock_skew(Keyword.get(opts, :clock_skew_seconds, @clock_skew_seconds)),
         :ok <- validate_issuer(claims, fetch_opt_pair(opts, :issuer, :iss)),
         :ok <-
           validate_audience(
             claims,
             fetch_opt_pair(opts, :audience, :aud),
             Keyword.get(opts, :allow_aud_list, true)
           ),
         :ok <- validate_exp(claims, now, skew, Keyword.get(opts, :require_exp, true)),
         :ok <- validate_nbf(claims["nbf"], now, skew),
         :ok <- validate_iat(claims["iat"], now, skew),
         :ok <- validate_nonce(claims, Keyword.get(opts, :nonce)) do
      validate_required_claims(claims, Keyword.get(opts, :required_claims))
    end
  end

  defp fetch_opt_pair(opts, primary, alias_key) do
    cond do
      Keyword.has_key?(opts, primary) -> Keyword.fetch!(opts, primary)
      Keyword.has_key?(opts, alias_key) -> Keyword.fetch!(opts, alias_key)
      true -> nil
    end
  end

  defp validate_clock_skew(skew) when is_integer(skew) and skew >= 0, do: {:ok, skew}
  defp validate_clock_skew(_invalid), do: {:error, :invalid_clock_skew}

  defp validate_issuer(_claims, nil), do: :ok

  defp validate_issuer(claims, expected_issuer)
       when is_binary(expected_issuer) and expected_issuer != "" do
    if claims["iss"] == expected_issuer, do: :ok, else: {:error, :invalid_issuer}
  end

  defp validate_issuer(_claims, _invalid), do: {:error, :invalid_issuer}

  defp validate_audience(_claims, nil, _allow_list?), do: :ok

  defp validate_audience(claims, expected_audience, allow_list?)
       when is_binary(expected_audience) and expected_audience != "" do
    aud = claims["aud"]

    cond do
      aud == expected_audience ->
        :ok

      allow_list? and is_list(aud) and expected_audience in aud ->
        :ok

      true ->
        {:error, :invalid_audience}
    end
  end

  defp validate_audience(_claims, _invalid, _allow_list?), do: {:error, :invalid_audience}

  defp validate_exp(claims, now, skew, require_exp?) do
    case Map.fetch(claims, "exp") do
      {:ok, exp} when is_number(exp) ->
        if exp + skew < now, do: {:error, :token_expired}, else: :ok

      {:ok, _non_numeric} ->
        {:error, :token_expired}

      :error ->
        if require_exp?, do: {:error, :missing_exp}, else: :ok
    end
  end

  defp validate_nbf(nil, _now, _skew), do: :ok

  defp validate_nbf(nbf, now, skew) when is_number(nbf) do
    if now < nbf - skew, do: {:error, :token_not_yet_valid}, else: :ok
  end

  defp validate_nbf(_non_numeric, _now, _skew), do: {:error, :token_not_yet_valid}

  defp validate_iat(nil, _now, _skew), do: :ok

  defp validate_iat(iat, now, skew) when is_number(iat) do
    if iat > now + skew, do: {:error, :invalid_iat}, else: :ok
  end

  defp validate_iat(_non_numeric, _now, _skew), do: {:error, :invalid_iat}

  defp validate_nonce(_claims, nil), do: :ok

  defp validate_nonce(claims, :forbid) do
    if Map.has_key?(claims, "nonce"), do: {:error, :nonce_present}, else: :ok
  end

  defp validate_nonce(claims, expected_nonce)
       when is_binary(expected_nonce) and expected_nonce != "" do
    case claims["nonce"] do
      actual when is_binary(actual) ->
        if byte_size(actual) == byte_size(expected_nonce) and
             Plug.Crypto.secure_compare(actual, expected_nonce) do
          :ok
        else
          {:error, :invalid_nonce}
        end

      _ ->
        {:error, :invalid_nonce}
    end
  end

  defp validate_nonce(_claims, _invalid), do: {:error, :invalid_nonce}

  defp validate_required_claims(_claims, nil), do: :ok

  defp validate_required_claims(claims, required) when is_list(required) do
    Enum.reduce_while(required, :ok, fn key, :ok ->
      case Map.get(claims, key) do
        nil -> {:halt, {:error, {:missing_claim, key}}}
        value when is_binary(value) -> check_non_blank_claim(key, value)
        _value -> {:cont, :ok}
      end
    end)
  end

  defp validate_required_claims(claims, required) when is_map(required) do
    Enum.reduce_while(required, :ok, fn {key, expected}, :ok ->
      if Map.get(claims, key) == expected do
        {:cont, :ok}
      else
        {:halt, {:error, {:invalid_claim, key}}}
      end
    end)
  end

  defp validate_required_claims(_claims, _invalid), do: {:error, :invalid_required_claims}

  defp check_non_blank_claim(key, value) do
    if String.trim(value) == "" do
      {:halt, {:error, {:missing_claim, key}}}
    else
      {:cont, :ok}
    end
  end
end
