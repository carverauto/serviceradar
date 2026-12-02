defmodule Palisade.OIDC.JWKS do
  @moduledoc """
  Consumer-supervised ETS cache and SSRF-safe fetcher for OIDC JSON Web Key Sets
  (JWKS), with a 60-second unknown-`kid` refetch throttle.

  ## Starting it

  Start the table owner from your own supervision tree:

      children = [
        Palisade.OIDC.JWKS,
        MyAppWeb.Endpoint
      ]

  Or with a custom name:

      {Palisade.OIDC.JWKS, name: MyApp.JWKS}

  Calling `get_or_fetch/2` when the named owner is not running raises
  `ArgumentError` unless `server: nil` is passed for an uncached one-shot fetch.
  """

  use GenServer

  alias Palisade.OutboundFetch
  alias Palisade.OutboundURLPolicy

  require Logger

  @config_key {__MODULE__, :config}
  @default_ttl_ms 3_600_000
  @jwks_refetch_min_interval_ms 60_000
  @default_sweep_interval_ms 60_000

  @alg_kty %{
    "EdDSA" => "OKP",
    "ES256" => "EC",
    "ES384" => "EC",
    "ES512" => "EC",
    "RS256" => "RSA",
    "RS384" => "RSA",
    "RS512" => "RSA",
    "PS256" => "RSA",
    "PS384" => "RSA",
    "PS512" => "RSA"
  }

  ## Process

  @doc false
  def child_spec(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    %{id: {__MODULE__, name}, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "Starts the ETS-backed JWKS cache owner."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)

    refetch_min_interval_ms =
      Keyword.get(opts, :refetch_min_interval_ms, @jwks_refetch_min_interval_ms)

    sweep_interval_ms = Keyword.get(opts, :sweep_interval_ms, @default_sweep_interval_ms)

    for {key, val} <- [
          ttl_ms: ttl_ms,
          refetch_min_interval_ms: refetch_min_interval_ms,
          sweep_interval_ms: sweep_interval_ms
        ] do
      if not (is_integer(val) and val > 0) do
        raise ArgumentError, "invalid #{inspect(key)} for #{inspect(__MODULE__)}: #{inspect(val)}"
      end
    end

    GenServer.start_link(
      __MODULE__,
      %{
        name: name,
        ttl_ms: ttl_ms,
        refetch_min_interval_ms: refetch_min_interval_ms,
        sweep_interval_ms: sweep_interval_ms,
        fetcher: Keyword.get(opts, :fetcher)
      },
      name: name
    )
  end

  @impl GenServer
  def init(state) do
    table =
      :ets.new(state.name, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    config = %{
      ttl_ms: state.ttl_ms,
      refetch_min_interval_ms: state.refetch_min_interval_ms,
      fetcher: state.fetcher
    }

    :ets.insert(table, {@config_key, config})
    schedule_sweep(state.sweep_interval_ms)
    {:ok, Map.put(state, :table, table)}
  end

  @impl GenServer
  def handle_info(:sweep, %{table: table, sweep_interval_ms: interval} = state) do
    sweep(table)
    schedule_sweep(interval)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  ## Public API

  @doc """
  Returns cached JWKS keys for `jwks_uri`, or fetches them via
  `Palisade.OutboundFetch` if absent or expired.

  ## Options

    * `:server` - cache server/ETS table name (default `Palisade.OIDC.JWKS`), or
      `nil` to perform an uncached SSRF-checked fetch.
    * `:force_refresh` - when `true`, enforces the 60s refetch throttle per
      `jwks_uri`, busts the stale cache entry only when unthrottled, and fetches
      fresh keys. Returns `{:error, :jwks_refetch_throttled}` when throttled.
    * `:fetcher` - 2-arity `(url, opts)` test seam replacing `OutboundFetch.get/2`
      after URL policy checks.
    * `:allowed_ports` - forwarded to `Palisade.OutboundURLPolicy`.
    * `:allow_insecure_http_local` - allows `http://` loopback URLs in local
      dev/testing. Default `false`.
    * `:now_ms` - monotonic clock override (milliseconds) for deterministic tests.
  """
  @spec get_or_fetch(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def get_or_fetch(jwks_uri, opts \\ [])

  def get_or_fetch(jwks_uri, opts) when is_binary(jwks_uri) and is_list(opts) do
    with {:ok, _uri} <- validate_jwks_url(jwks_uri, opts) do
      fetch_with_server(Keyword.get(opts, :server, __MODULE__), jwks_uri, opts)
    end
  end

  def get_or_fetch(_jwks_uri, _opts), do: {:error, :invalid_url}

  defp fetch_with_server(nil, jwks_uri, opts), do: fetch_uncached(jwks_uri, opts, nil)

  defp fetch_with_server(server, jwks_uri, opts) do
    config = server_config!(server)
    now = now_ms(opts)

    if Keyword.get(opts, :force_refresh, false) do
      force_refetch(server, jwks_uri, opts, config, now)
    else
      lookup_or_fetch(server, jwks_uri, opts, config, now)
    end
  end

  @doc """
  Selects a signing JWK from `keys` matching `kid` and compatible with `alg`.

  Ignores encryption keys (`"use"` set to something other than `"sig"`) and
  rejects keys whose explicit `"alg"` mismatches `alg` or whose `"kty"` is
  incompatible with `alg`.
  """
  @spec select_jwk([map()] | map(), String.t() | nil, String.t()) ::
          {:ok, map()} | {:error, :key_not_found}
  def select_jwk(keys, kid, alg)

  def select_jwk(%{"keys" => keys}, kid, alg) when is_list(keys) do
    select_jwk(keys, kid, alg)
  end

  def select_jwk(keys, kid, alg) when is_list(keys) and is_binary(alg) do
    candidates = Enum.filter(keys, &compatible_signing_key?(&1, alg))

    selected =
      case kid do
        k when is_binary(k) and k != "" ->
          Enum.find(candidates, fn key -> key["kid"] == k end)

        _no_kid ->
          case candidates do
            [single] -> single
            _ -> nil
          end
      end

    case selected do
      %{} = key -> {:ok, key}
      nil -> {:error, :key_not_found}
    end
  end

  def select_jwk(_keys, _kid, _alg), do: {:error, :key_not_found}

  @doc """
  Clears all cached JWKS entries and refetch-throttle guards from `server`.
  """
  @spec clear(atom()) :: :ok
  def clear(server \\ __MODULE__) do
    case :ets.whereis(server) do
      :undefined ->
        :ok

      tid ->
        :ets.match_delete(tid, {{:jwks, :_}, :_, :_})
        :ets.match_delete(tid, {{:refetch_guard, :_}, :_, :_})
        :ok
    end
  end

  ## Internals

  defp lookup_or_fetch(server, jwks_uri, opts, config, now) do
    case :ets.lookup(server, {:jwks, jwks_uri}) do
      [{{:jwks, ^jwks_uri}, keys, expires_at}] when now < expires_at ->
        {:ok, keys}

      _miss_or_expired ->
        fetch_uncached(jwks_uri, opts, {server, config, now})
    end
  end

  defp force_refetch(server, jwks_uri, opts, config, now) do
    case :ets.lookup(server, {:refetch_guard, jwks_uri}) do
      [{{:refetch_guard, ^jwks_uri}, true, guard_expires_at}] when now < guard_expires_at ->
        {:error, :jwks_refetch_throttled}

      _miss_or_expired ->
        guard_interval =
          Keyword.get(opts, :refetch_min_interval_ms, config.refetch_min_interval_ms)

        :ets.insert(server, {{:refetch_guard, jwks_uri}, true, now + guard_interval})
        :ets.delete(server, {:jwks, jwks_uri})
        fetch_uncached(jwks_uri, opts, {server, config, now})
    end
  end

  defp fetch_uncached(jwks_uri, opts, cache_ctx) do
    fetch_opts =
      opts
      |> Keyword.take([:allowed_ports, :resolved_address, :connect_options, :receive_timeout])

    fetcher =
      Keyword.get(opts, :fetcher) ||
        case cache_ctx do
          {_server, %{fetcher: f}, _now} -> f
          _ -> nil
        end

    result =
      case fetcher do
        fun when is_function(fun, 2) -> fun.(jwks_uri, fetch_opts)
        _ -> do_fetch(jwks_uri, fetch_opts, opts)
      end

    handle_fetch_result(result, jwks_uri, opts, cache_ctx)
  end

  defp handle_fetch_result(
         {:ok, %{status: 200, body: %{"keys" => keys}}},
         jwks_uri,
         opts,
         cache_ctx
       )
       when is_list(keys) do
    case cache_ctx do
      {server, config, now} ->
        ttl_ms = Keyword.get(opts, :ttl_ms, config.ttl_ms)
        :ets.insert(server, {{:jwks, jwks_uri}, keys, now + ttl_ms})

      nil ->
        :ok
    end

    {:ok, keys}
  end

  defp handle_fetch_result({:ok, %{status: status}}, _jwks_uri, _opts, _cache_ctx) do
    Logger.error("JWKS fetch failed: status=#{status}")
    {:error, :jwks_fetch_failed}
  end

  defp handle_fetch_result({:error, reason}, _jwks_uri, _opts, _cache_ctx)
       when reason in [
              :disallowed_scheme,
              :disallowed_host,
              :disallowed_port,
              :invalid_url,
              :dns_resolution_failed
            ] do
    {:error, reason}
  end

  defp handle_fetch_result({:error, reason}, _jwks_uri, _opts, _cache_ctx) do
    Logger.error("JWKS fetch error: #{inspect(reason)}")
    {:error, :jwks_fetch_failed}
  end

  defp do_fetch(url, fetch_opts, opts) do
    if Keyword.get(opts, :allow_insecure_http_local, false) and loopback_http_url?(url) do
      Req.get(url, Keyword.merge([redirect: false, retry: false], fetch_opts))
    else
      OutboundFetch.get(url, fetch_opts)
    end
  end

  defp validate_jwks_url(url, opts) do
    if Keyword.get(opts, :allow_insecure_http_local, false) and loopback_http_url?(url) do
      {:ok, URI.parse(url)}
    else
      policy_opts = Keyword.take(opts, [:allowed_ports])
      OutboundURLPolicy.validate_https_public_url(url, policy_opts)
    end
  end

  defp loopback_http_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "http", host: host} when host in ["127.0.0.1", "localhost", "::1"] -> true
      _ -> false
    end
  end

  defp compatible_signing_key?(%{} = key, alg) do
    use_ok? = is_nil(key["use"]) or key["use"] == "sig"
    alg_ok? = is_nil(key["alg"]) or key["alg"] == alg
    kty_ok? = kty_matches_alg?(key["kty"], alg)
    use_ok? and alg_ok? and kty_ok?
  end

  defp compatible_signing_key?(_key, _alg), do: false

  defp kty_matches_alg?(kty, alg) do
    case Map.get(@alg_kty, alg) do
      nil -> true
      expected_kty -> kty == expected_kty
    end
  end

  defp server_config!(server) do
    case :ets.whereis(server) do
      :undefined ->
        raise ArgumentError,
              "#{inspect(__MODULE__)} table #{inspect(server)} is not running; " <>
                "add {#{inspect(__MODULE__)}, name: #{inspect(server)}} to a supervision tree"

      tid ->
        [{@config_key, config}] = :ets.lookup(tid, @config_key)
        config
    end
  end

  defp schedule_sweep(interval), do: Process.send_after(self(), :sweep, interval)

  defp sweep(table) do
    now = System.monotonic_time(:millisecond)
    :ets.select_delete(table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
  end

  defp now_ms(opts),
    do: Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
end
