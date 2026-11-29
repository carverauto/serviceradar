defmodule ServiceRadar.Analytics.StarRocks.MySQL do
  @moduledoc """
  Pooled MySQL-protocol client to a StarRocks Frontend query port.

  EventWriter persistence stays on Stream Load HTTP. Authorized SRQL and
  loader reads use this pool so they do not pay JSON HTTP per query. Queries
  are submitted as text protocol statements: SRQL already emits full SQL, and
  StarRocks prepared-statement support is narrower than MySQL's.

  Each connection is pinned to the node's resource group when it opens
  (`ServiceRadar.Analytics.StarRocks.Workload`), or by `Workload.Pinner` once
  the group exists, so web-ng's interactive reads and core's background work
  are isolated from each other.

  The Frontend enforces its own `query_timeout` (seconds, 300 by default),
  independently of how long the client waits. A statement whose client gave up
  keeps running on the compute nodes until the server's limit, so every pooled
  session is opened with the server limit equal to the default client timeout
  (`prepare_session/3`). A caller that passes a different `:timeout` gets the
  same server limit for its statement through a `SET_VAR` hint on that one
  statement, which leaves the session untouched. Only SELECT, WITH and INSERT
  statements take the hint; any other statement runs under the session's
  limit. A connection that needs a different limit for statements that cannot
  carry the hint, as the schema migrator's does, sets it when it connects
  (`limit_session/3`) and is closed after use, so no pooled session ever
  carries it.

  The caller's `:timeout` bounds the whole time its statement holds the
  connection. The statements `after_connect` sends are bounded by the pool's
  default timeout.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Workload

  require Logger

  @pool __MODULE__
  @query_timeout_ms 15_000
  # StarRocks accepts query_timeout values up to 259200 seconds (three days).
  @max_server_timeout_s 259_200
  @hintable_statement ~r/^\s*(?:SELECT|INSERT|WITH)\b/i
  @hint_keyword ~r/\b(SELECT|INSERT)\b/i

  @spec child_spec(term()) :: Supervisor.child_spec() | nil
  def child_spec(_opts) do
    config = Env.config()

    if config[:enabled] do
      Supervisor.child_spec({MyXQL, connection_opts(config)}, id: @pool)
    end
  end

  @spec query(String.t(), keyword()) :: {:ok, Postgrex.Result.t()} | {:error, term()}
  def query(sql, opts \\ []) when is_binary(sql) do
    timeout = Keyword.get(opts, :timeout, @query_timeout_ms)
    conn = Keyword.get(opts, :conn, @pool)

    case Process.whereis(conn) do
      nil ->
        {:error, :starrocks_mysql_not_started}

      _pid ->
        case MyXQL.query(conn, limit_statement(sql, timeout), [],
               query_type: :text,
               timeout: timeout
             ) do
          {:ok, result} ->
            {:ok, to_postgrex(result)}

          {:error, %DBConnection.ConnectionError{}} ->
            {:error, :connect_failed}

          {:error, %MyXQL.Error{} = error} ->
            {:error, {:starrocks_mysql, Exception.message(error)}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # A pooled session already carries the default server limit (`prepare_session/3`).
  defp limit_statement(sql, @query_timeout_ms), do: sql

  defp limit_statement(sql, timeout_ms) do
    if Regex.match?(@hintable_statement, sql) do
      Regex.replace(
        @hint_keyword,
        sql,
        "\\1 /*+ SET_VAR(query_timeout = #{server_seconds(timeout_ms)}) */",
        global: false
      )
    else
      sql
    end
  end

  defp server_seconds(:infinity), do: @max_server_timeout_s

  defp server_seconds(timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0,
    do: min(div(timeout_ms + 999, 1_000), @max_server_timeout_s)

  defp text_query(conn, sql), do: MyXQL.query(conn, sql, [], query_type: :text)

  @doc """
  The pool's `after_connect`: holds the session's server-side `query_timeout`
  to the default client timeout (`limit_session/3`), then pins it to `group`
  (`Workload.pin_session/3`). Neither step fails the connection.
  """
  @spec prepare_session(term(), String.t(), (term(), String.t() ->
                                               {:ok, term()} | {:error, term()})) ::
          :ok
  def prepare_session(conn, group, query \\ &text_query/2) do
    limit_session(conn, @query_timeout_ms, query)
    Workload.pin_session(conn, group, query)
  end

  @doc """
  Holds a session's server-side `query_timeout` to the client timeout
  `timeout_ms`, rounded up to whole seconds and capped at the StarRocks
  maximum. A session whose limit could not be set keeps the server default;
  the failure is logged and never fails the connection.
  """
  @spec limit_session(term(), timeout(), (term(), String.t() ->
                                            {:ok, term()} | {:error, term()})) :: :ok
  def limit_session(conn, timeout_ms, query \\ &text_query/2) do
    case query.(conn, "SET query_timeout = #{server_seconds(timeout_ms)}") do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        Logger.warning("StarRocks session query_timeout could not be set",
          reason: inspect(reason, limit: 10, printable_limit: 500)
        )

        :ok
    end
  end

  @doc """
  Reconnects every pooled session, so each is pinned again by `after_connect`.
  `Workload.Pinner` runs it once the resource group a session could not be
  pinned to exists.
  """
  @spec repin_sessions() :: :ok
  def repin_sessions do
    if Process.whereis(@pool), do: DBConnection.disconnect_all(@pool, 0)
    :ok
  end

  @spec connection_opts(keyword()) :: keyword()
  def connection_opts(config) when is_list(config) do
    [
      name: @pool,
      hostname: Keyword.get(config, :fe_mysql_host, "127.0.0.1"),
      port: Keyword.get(config, :fe_mysql_port, 9030),
      username: Keyword.get(config, :user, "root"),
      password: Keyword.get(config, :password, ""),
      database: Keyword.get(config, :database, "serviceradar"),
      ssl: false,
      prepare: :unnamed,
      cache_size: 0,
      pool_size: Keyword.get(config, :mysql_pool_size, 8),
      timeout: @query_timeout_ms,
      connect_timeout: 3_000,
      # Every session holds the server limit to the client timeout and runs
      # in this node's resource group (Workload).
      after_connect: {__MODULE__, :prepare_session, [Workload.resource_group(Workload.current())]}
    ]
  end

  defp to_postgrex(%MyXQL.Result{} = result) do
    rows = result.rows || []

    %Postgrex.Result{
      command: :select,
      columns: Enum.map(result.columns || [], &to_string/1),
      rows: rows,
      num_rows: result.num_rows || length(rows),
      connection_id: nil
    }
  end
end
