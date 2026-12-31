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
  statement, which leaves the session untouched. An INSERT, UPDATE or DELETE
  always carries its limit that way, because StarRocks bounds writes by
  `insert_timeout`, which no session sets. Only SELECT, INSERT, UPDATE and DELETE
  statements, with or without a leading WITH clause, take the hint; any other
  statement runs under the session's limit. The schema migrator sets its DDL
  limit on a dedicated connection (`limit_session/3`) and closes it after
  use. Server limits round up to whole seconds and cap at 259,200 seconds,
  including when the client timeout is `:infinity`.

  The caller's `:timeout` bounds the whole time its statement holds the
  connection. A statement that reaches it is `{:error, :deadline}`; a
  connection lost before that is `{:error, :connect_failed}`. The statements
  `after_connect` sends are bounded by the pool's default timeout.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Workload

  require Logger

  @pool __MODULE__
  @query_timeout_ms 15_000
  # StarRocks accepts query_timeout values up to 259200 seconds (three days).
  @max_server_timeout_s 259_200
  # The first word of a statement, behind blanks and comments.
  @first_word ~r/\A(?:\s++|\/\*.*?\*\/|--[^\n]*+)*+([A-Za-z_]++)/s
  # Quoted text and comments are single tokens, so a keyword inside one is never
  # taken for the statement's own.
  @statement_token ~r/'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|`[^`]*`|\/\*.*?\*\/|--[^\n]*|\(|\)|[A-Za-z_][A-Za-z0-9_]*/s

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
        started = System.monotonic_time(:millisecond)

        case MyXQL.query(conn, limit_statement(sql, timeout), [],
               query_type: :text,
               timeout: timeout
             ) do
          {:ok, result} ->
            {:ok, to_postgrex(result)}

          {:error, %DBConnection.ConnectionError{reason: :queue_timeout}} ->
            {:error, :connect_failed}

          # The pool closes the connection of a statement that ran out of time, which
          # the driver reports like any other lost connection.
          {:error, %DBConnection.ConnectionError{}} ->
            if System.monotonic_time(:millisecond) - started >= timeout,
              do: {:error, :deadline},
              else: {:error, :connect_failed}

          {:error, %MyXQL.Error{} = error} ->
            # Without the statement, which the driver appends to its message: callers tell errors
            # apart by their words, and a statement can hold the same ones.
            {:error, {:starrocks_mysql, Exception.message(%{error | statement: nil})}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # The timeout becomes a `SET_VAR` hint on the outermost statement -- after a
  # leading WITH clause, the final SELECT, INSERT, UPDATE or DELETE -- which is where
  # StarRocks reads it. A read is bounded by `query_timeout`, which a pooled
  # session already holds at the default, so a read with the default timeout
  # is sent as is. An INSERT, UPDATE or DELETE is bounded by `insert_timeout`, which no
  # session sets, so a write always carries it.
  defp limit_statement(sql, timeout_ms) do
    case outer_statement(sql) do
      {_offset, "SELECT"} when timeout_ms == @query_timeout_ms ->
        sql

      {offset, keyword} ->
        seconds = server_seconds(timeout_ms)

        binary_part(sql, 0, offset) <>
          " /*+ SET_VAR(#{timeout_vars(keyword, seconds)}) */" <>
          binary_part(sql, offset, byte_size(sql) - offset)

      nil ->
        sql
    end
  end

  defp timeout_vars("SELECT", seconds), do: "query_timeout = #{seconds}"

  defp timeout_vars(_write, seconds),
    do: "insert_timeout = #{seconds}, query_timeout = #{seconds}"

  # The end of the outermost statement keyword and the keyword, or nil. Only a statement that
  # begins with WITH is read any further: an UPDATE can hold megabytes of text, which is more
  # than a pattern can match.
  defp outer_statement(sql) do
    with [_all, {start, length}] <- Regex.run(@first_word, sql, return: :index) do
      at = start + length

      case sql |> binary_part(start, length) |> String.upcase() do
        keyword when keyword in ["SELECT", "INSERT", "UPDATE", "DELETE"] -> {at, keyword}
        "WITH" -> sql |> tokens(at) |> after_with(0)
        _other -> nil
      end
    end
  end

  defp tokens(sql, from) do
    @statement_token
    |> Regex.scan(sql, return: :index, offset: from)
    |> Enum.map(fn [{start, length}] -> {start + length, binary_part(sql, start, length)} end)
    |> Enum.reject(fn {_end, token} -> comment?(token) end)
  end

  defp after_with([], _depth), do: nil
  defp after_with([{_at, "("} | rest], depth), do: after_with(rest, depth + 1)
  defp after_with([{_at, ")"} | rest], depth), do: after_with(rest, depth - 1)

  defp after_with([{at, word} | rest], 0) do
    case String.upcase(word) do
      keyword when keyword in ["SELECT", "INSERT", "UPDATE", "DELETE"] -> {at, keyword}
      _other -> after_with(rest, 0)
    end
  end

  defp after_with([_token | rest], depth), do: after_with(rest, depth)

  defp comment?("/*" <> _), do: true
  defp comment?("--" <> _), do: true
  defp comment?(_token), do: false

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
