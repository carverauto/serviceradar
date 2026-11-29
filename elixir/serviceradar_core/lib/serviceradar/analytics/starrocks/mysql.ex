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
  keeps running on the compute nodes until the server's limit, so every
  session is opened with the server limit equal to the default client timeout
  (`prepare_session/3`). A caller that passes a different `:timeout` gets the
  same server limit for its statement: the session is set to it for that one
  statement and set back afterwards, on the same pooled connection.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Workload

  require Logger

  @pool __MODULE__
  @query_timeout_ms 15_000
  # StarRocks accepts query_timeout values up to 259200 seconds (three days).
  @max_server_timeout_s 259_200
  # Bound for each `SET query_timeout` around a statement with its own timeout.
  @session_statement_timeout_ms 5_000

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
        case submit(conn, sql, timeout) do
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
  defp submit(conn, sql, @query_timeout_ms), do: text_query(conn, sql, @query_timeout_ms)

  # Any other timeout is applied to the session for this statement only. The
  # three statements share one checkout, so no other caller's statement runs
  # under the overridden limit. The connection the migrator opens without
  # `after_connect` takes this path for every statement it sends.
  defp submit(conn, sql, timeout) do
    DBConnection.run(
      conn,
      fn session ->
        with {:ok, _set} <- set_server_timeout(session, timeout) do
          result = text_query(session, sql, timeout)
          # A reset that fails leaves this session with the longer limit until
          # it reconnects; it never shortens a later caller's statement.
          _reset = set_server_timeout(session, @query_timeout_ms)
          result
        end
      end,
      timeout: checkout_timeout(timeout)
    )
  rescue
    error in DBConnection.ConnectionError -> {:error, error}
  end

  defp set_server_timeout(conn, timeout_ms),
    do: text_query(conn, server_timeout_sql(timeout_ms), @session_statement_timeout_ms)

  defp checkout_timeout(:infinity), do: :infinity
  defp checkout_timeout(timeout), do: timeout + 2 * @session_statement_timeout_ms

  defp text_query(conn, sql, timeout),
    do: MyXQL.query(conn, sql, [], query_type: :text, timeout: timeout)

  @doc """
  The statement that holds a session's server-side `query_timeout` to the
  client timeout `timeout_ms`, rounded up to whole seconds and capped at the
  StarRocks maximum.
  """
  @spec server_timeout_sql(timeout()) :: String.t()
  def server_timeout_sql(timeout_ms), do: "SET query_timeout = #{server_seconds(timeout_ms)}"

  defp server_seconds(:infinity), do: @max_server_timeout_s

  defp server_seconds(timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0,
    do: min(div(timeout_ms + 999, 1_000), @max_server_timeout_s)

  @doc """
  The pool's `after_connect`: holds the session's server-side `query_timeout`
  to the default client timeout, then pins it to `group`
  (`Workload.pin_session/3`). Neither step fails the connection; a session
  whose limit could not be set keeps the server default and is logged.
  """
  @spec prepare_session(term(), String.t(), (term(), String.t() ->
                                               {:ok, term()} | {:error, term()})) ::
          :ok
  def prepare_session(conn, group, query \\ &text_query(&1, &2, @session_statement_timeout_ms)) do
    case query.(conn, server_timeout_sql(@query_timeout_ms)) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        Logger.warning("StarRocks session query_timeout could not be set",
          reason: inspect(reason, limit: 10, printable_limit: 500)
        )
    end

    Workload.pin_session(conn, group, query)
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
