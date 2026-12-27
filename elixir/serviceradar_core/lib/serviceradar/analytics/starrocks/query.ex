defmodule ServiceRadar.Analytics.StarRocks.Query do
  @moduledoc """
  MySQL-protocol client for authorized StarRocks SRQL execution.

  Compiles stay in the SRQL dialect; this module submits the produced SQL to a
  Frontend query port. Inject `:mysql` in tests. Missing FE connectivity is an
  error, never a silent PostgreSQL fallback. EventWriter persistence stays on
  Stream Load HTTP.
  """

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.CatalogAllowlist
  alias ServiceRadar.Analytics.StarRocks.MySQL

  @native_query_min_version {4, 2, 0}
  @native_query_min_version_label "4.2"
  @version_cache_key {__MODULE__, :native_query_version_ok}
  @version_cache_ttl_ms 60_000

  @spec execute(String.t(), keyword()) ::
          {:ok, Postgrex.Result.t()} | {:error, term()}
  def execute(sql, opts \\ []) when is_binary(sql) do
    if CatalogAllowlist.native_query?(sql) do
      with :ok <- CatalogAllowlist.assert_sql_executable(sql),
           :ok <- require_native_query_version(opts) do
        submit(sql, opts)
      end
    else
      submit(sql, opts)
    end
  end

  defp require_native_query_version(opts) do
    injected? = is_function(mysql_fun(opts), 1)

    if not injected? and cached_version_ok?() do
      :ok
    else
      probe_native_query_version(opts, injected?)
    end
  end

  defp cached_version_ok? do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@version_cache_key, nil) do
      expires_at when is_integer(expires_at) and expires_at > now -> true
      _ -> false
    end
  end

  defp probe_native_query_version(opts, injected?) do
    case submit("SELECT current_version()", opts) do
      {:ok, %{rows: [[version]]}} when is_binary(version) ->
        case Regex.run(~r/^(\d+)\.(\d+)\.(\d+)(?:-|$)/, version, capture: :all_but_first) do
          [major, minor, patch] ->
            parsed = List.to_tuple(Enum.map([major, minor, patch], &String.to_integer/1))

            if parsed >= @native_query_min_version do
              if not injected? do
                :persistent_term.put(
                  @version_cache_key,
                  System.monotonic_time(:millisecond) + @version_cache_ttl_ms
                )
              end

              :ok
            else
              {:error,
               {:starrocks_native_query_requires_version, @native_query_min_version_label,
                version}}
            end

          _ ->
            {:error, {:starrocks_version_unknown, version}}
        end

      {:error, _reason} = error ->
        error

      _ ->
        {:error, :starrocks_version_unknown}
    end
  end

  defp submit(sql, opts) do
    case mysql_fun(opts) do
      fun when is_function(fun, 1) -> fun.(sql)
      _ -> MySQL.query(sql, opts)
    end
  end

  defp mysql_fun(opts) do
    case Keyword.get(opts, :mysql) do
      fun when is_function(fun, 1) ->
        fun

      _ ->
        :serviceradar_core
        |> Application.get_env(StarRocks, [])
        |> Keyword.get(:mysql)
    end
  end
end
