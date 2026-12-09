defmodule Palisade.OIDC.Discovery do
  @moduledoc """
  SSRF-safe OIDC Discovery (`/.well-known/openid-configuration`) fetcher and
  metadata validator.

  Uses `Palisade.OutboundFetch` and `Palisade.OutboundURLPolicy` so private,
  loopback, link-local, and non-HTTPS discovery URLs (or discovery-returned
  endpoints) are rejected fail-closed.
  """

  alias Palisade.OutboundFetch
  alias Palisade.OutboundURLPolicy

  require Logger

  @discovery_suffix "/.well-known/openid-configuration"
  @default_cache_ttl_ms 3_600_000
  @required_fields ["issuer", "authorization_endpoint", "token_endpoint", "jwks_uri"]
  @endpoint_fields ["authorization_endpoint", "token_endpoint", "jwks_uri"]

  @doc """
  Fetches and validates OIDC discovery metadata from `discovery_url`.

  Appends `/.well-known/openid-configuration` when not already present.

  ## Options

    * `:cache` - optional ETS table name or `:ets.tid()` for TTL caching.
    * `:cache_ttl_ms` - cache TTL in milliseconds. Default `3_600_000` (1 hour).
    * `:force_refresh` - bypass cache read when `true`. Default `false`.
    * `:expected_issuer` - when set, requires `metadata["issuer"] == expected_issuer`.
    * `:allowed_ports` - forwarded to `Palisade.OutboundURLPolicy`.
    * `:fetcher` - 2-arity `(url, opts)` test seam replacing `OutboundFetch.get/2`
      after outbound URL validation has passed.
    * `:allow_insecure_http_local` - when `true`, allows `http://` loopback
      URLs (`127.0.0.1`, `localhost`, `[::1]`) for local development/testing.
      Default `false`.
  """
  @spec fetch(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def fetch(discovery_url, opts \\ [])

  def fetch(discovery_url, opts) when is_binary(discovery_url) and is_list(opts) do
    normalized_url = ensure_discovery_suffix(String.trim(discovery_url))

    with {:ok, _uri} <- validate_url(normalized_url, opts) do
      fetch_with_optional_cache(normalized_url, opts)
    end
  end

  def fetch(_discovery_url, _opts), do: {:error, :invalid_url}

  @doc """
  Validates decoded OIDC discovery metadata, requiring `issuer`,
  `authorization_endpoint`, `token_endpoint`, and `jwks_uri` and checking each
  endpoint URL against `Palisade.OutboundURLPolicy`.
  """
  @spec validate_metadata(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def validate_metadata(metadata, opts \\ [])

  def validate_metadata(metadata, opts) when is_map(metadata) and is_list(opts) do
    with :ok <- validate_required_fields(metadata),
         :ok <- validate_expected_issuer(metadata, Keyword.get(opts, :expected_issuer)),
         :ok <- validate_endpoint_urls(metadata, opts) do
      {:ok, metadata}
    end
  end

  def validate_metadata(_metadata, _opts), do: {:error, :invalid_metadata}

  @doc false
  @spec ensure_discovery_suffix(String.t()) :: String.t()
  def ensure_discovery_suffix(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, path: path} = uri
      when is_binary(scheme) and is_binary(host) and host != "" ->
        current_path = path || ""

        if String.ends_with?(current_path, @discovery_suffix) do
          url
        else
          new_path = String.trim_trailing(current_path, "/") <> @discovery_suffix
          URI.to_string(%{uri | path: new_path})
        end

      _ ->
        url
    end
  end

  defp fetch_with_optional_cache(url, opts) do
    cache = Keyword.get(opts, :cache)
    force_refresh? = Keyword.get(opts, :force_refresh, false)

    if cache != nil and not force_refresh? do
      case cache_get(cache, url) do
        {:ok, metadata} ->
          validate_metadata(metadata, opts)

        :miss ->
          fetch_uncached(url, opts, cache)
      end
    else
      fetch_uncached(url, opts, cache)
    end
  end

  defp fetch_uncached(url, opts, cache) do
    fetch_opts =
      opts
      |> Keyword.take([:allowed_ports, :resolved_address, :connect_options, :receive_timeout])

    result =
      case Keyword.get(opts, :fetcher) do
        fun when is_function(fun, 2) -> fun.(url, fetch_opts)
        _ -> do_fetch(url, fetch_opts, opts)
      end

    handle_discovery_response(result, url, opts, cache)
  end

  defp handle_discovery_response({:ok, %{status: 200, body: body}}, url, opts, cache) do
    with {:ok, metadata} <- validate_metadata(body, opts) do
      if cache != nil do
        ttl_ms = Keyword.get(opts, :cache_ttl_ms, @default_cache_ttl_ms)
        cache_put(cache, url, metadata, ttl_ms)
      end

      {:ok, metadata}
    end
  end

  defp handle_discovery_response({:ok, %{status: status}}, _url, _opts, _cache) do
    Logger.error("OIDC discovery failed: status=#{status}")
    {:error, :discovery_failed}
  end

  defp handle_discovery_response({:error, reason}, _url, _opts, _cache)
       when reason in [
              :disallowed_scheme,
              :disallowed_host,
              :disallowed_port,
              :invalid_url,
              :dns_resolution_failed
            ] do
    {:error, reason}
  end

  defp handle_discovery_response({:error, reason}, _url, _opts, _cache) do
    Logger.error("OIDC discovery error: #{inspect(reason)}")
    {:error, :discovery_failed}
  end

  defp do_fetch(url, fetch_opts, opts) do
    if Keyword.get(opts, :allow_insecure_http_local, false) and
         match?({:ok, _}, OutboundURLPolicy.validate_loopback_http_url(url)) do
      OutboundFetch.local_request(:get, url, fetch_opts)
    else
      OutboundFetch.get(url, fetch_opts)
    end
  end

  defp validate_required_fields(metadata) do
    missing =
      Enum.filter(@required_fields, fn field ->
        value = Map.get(metadata, field)
        not is_binary(value) or String.trim(value) == ""
      end)

    if missing == [] do
      :ok
    else
      {:error, {:missing_metadata_fields, missing}}
    end
  end

  defp validate_expected_issuer(_metadata, nil), do: :ok

  defp validate_expected_issuer(metadata, expected_issuer) when is_binary(expected_issuer) do
    if metadata["issuer"] == expected_issuer do
      :ok
    else
      {:error, :issuer_mismatch}
    end
  end

  defp validate_expected_issuer(_metadata, _invalid), do: {:error, :issuer_mismatch}

  defp validate_endpoint_urls(metadata, opts) do
    Enum.reduce_while(@endpoint_fields, :ok, fn field, :ok ->
      case validate_url(metadata[field], opts) do
        {:ok, _uri} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:invalid_endpoint, field, reason}}}
      end
    end)
  end

  defp validate_url(url, opts) when is_binary(url) do
    if Keyword.get(opts, :allow_insecure_http_local, false) and
         match?({:ok, _}, OutboundURLPolicy.validate_loopback_http_url(url)) do
      OutboundURLPolicy.validate_loopback_http_url(url)
    else
      policy_opts = Keyword.take(opts, [:allowed_ports])
      OutboundURLPolicy.validate_https_public_url(url, policy_opts)
    end
  end

  defp validate_url(_url, _opts), do: {:error, :invalid_url}

  defp cache_get(table, url) do
    case :ets.lookup(table, {:oidc_discovery, url}) do
      [{{:oidc_discovery, ^url}, metadata, expires_at}] ->
        if System.monotonic_time(:millisecond) < expires_at do
          {:ok, metadata}
        else
          :ets.delete(table, {:oidc_discovery, url})
          :miss
        end

      [] ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp cache_put(table, url, metadata, ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0 do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms
    :ets.insert(table, {{:oidc_discovery, url}, metadata, expires_at})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp cache_put(_table, _url, _metadata, _ttl_ms), do: :ok
end
