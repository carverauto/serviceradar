defmodule ServiceRadar.Analytics.StarRocks.MySQLTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Analytics.StarRocks.MySQL

  @moduletag :db_free

  # A Frontend connection that reports every text statement MyXQL hands it and
  # answers with an empty result. A statement on the table `closed_after_<ms>`
  # finds its connection closed after that time instead, and one on `no_such_table`
  # is refused, with the statement in the error as the driver puts it there.
  defmodule RecordingFrontend do
    @moduledoc false
    @behaviour DBConnection

    @impl true
    def connect(opts), do: {:ok, Keyword.fetch!(opts, :recorder)}

    @impl true
    def disconnect(_error, _recorder), do: :ok

    @impl true
    def checkout(recorder), do: {:ok, recorder}

    @impl true
    def ping(recorder), do: {:ok, recorder}

    @impl true
    def handle_status(_opts, recorder), do: {:idle, recorder}

    @impl true
    def handle_execute(%MyXQL.TextQuery{statement: statement} = query, _params, _opts, recorder) do
      statement = IO.iodata_to_binary(statement)
      send(recorder, {:statement, statement})

      cond do
        statement =~ "closed_after" ->
          [ms] = Regex.run(~r/closed_after_(\d+)/, statement, capture: :all_but_first)
          ms |> String.to_integer() |> Process.sleep()
          {:disconnect, DBConnection.ConnectionError.exception("closed"), recorder}

        statement =~ "no_such_table" ->
          mysql = %{code: 5502, name: nil}
          error = %MyXQL.Error{message: "Unknown table", mysql: mysql, statement: statement}
          {:error, error, recorder}

        true ->
          {:ok, query, %MyXQL.Result{columns: [], rows: [], num_rows: 0}, recorder}
      end
    end

    @impl true
    def handle_prepare(query, _opts, recorder), do: {:ok, query, recorder}

    @impl true
    def handle_close(_query, _opts, recorder), do: {:ok, nil, recorder}

    @impl true
    def handle_begin(_opts, recorder), do: unused(recorder)

    @impl true
    def handle_commit(_opts, recorder), do: unused(recorder)

    @impl true
    def handle_rollback(_opts, recorder), do: unused(recorder)

    @impl true
    def handle_declare(_query, _params, _opts, recorder), do: unused(recorder)

    @impl true
    def handle_fetch(_query, _cursor, _opts, recorder), do: unused(recorder)

    @impl true
    def handle_deallocate(_query, _cursor, _opts, recorder), do: unused(recorder)

    defp unused(recorder), do: {:disconnect, RuntimeError.exception("unused"), recorder}
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:db_connection)
    :ok
  end

  setup do
    name = :"starrocks_frontend_#{System.unique_integer([:positive])}"

    start_supervised!(%{
      id: name,
      start:
        {DBConnection, :start_link,
         [RecordingFrontend, [name: name, pool_size: 1, recorder: self()]]}
    })

    %{conn: name}
  end

  # The statement `MySQL.query/2` sends to the Frontend for `sql` under `timeout`.
  defp sent(conn, sql, timeout) do
    assert {:ok, %Postgrex.Result{}} = MySQL.query(sql, conn: conn, timeout: timeout)
    assert_received {:statement, statement}
    statement
  end

  # StarRocks reads a SET_VAR hint placed right after the outermost statement's
  # SELECT, INSERT, UPDATE or DELETE keyword; after a leading WITH clause that is the
  # final statement, not a CTE body, whose hint it ignores
  # (docs.starrocks.io, "Query hints"). query_timeout bounds a read and
  # insert_timeout an INSERT, UPDATE or DELETE ("System variables"; StmtExecutor picks
  # insert_timeout for DML), in whole seconds. A pooled session holds
  # query_timeout at 15 seconds and sets no insert_timeout.
  test "a CTE query carries the hint on its final SELECT, not inside the CTE", %{conn: conn} do
    sql =
      "WITH recent AS (SELECT id FROM flows WHERE note = 'select (') " <>
        "SELECT id FROM recent"

    assert sent(conn, sql, 120_000) ==
             "WITH recent AS (SELECT id FROM flows WHERE note = 'select (') " <>
               "SELECT /*+ SET_VAR(query_timeout = 120) */ id FROM recent"
  end

  test "a read is bounded by query_timeout, rounded up to whole seconds", %{conn: conn} do
    assert sent(conn, "\n  select 1", 30_001) ==
             "\n  select /*+ SET_VAR(query_timeout = 31) */ 1"
  end

  test "an INSERT, UPDATE or DELETE is bounded by insert_timeout as well", %{conn: conn} do
    assert sent(conn, "INSERT INTO t SELECT * FROM u", 120_000) ==
             "INSERT /*+ SET_VAR(insert_timeout = 120, query_timeout = 120) */ " <>
               "INTO t SELECT * FROM u"

    assert sent(conn, "DELETE FROM t WHERE day < '2000-01-01'", 60_000) ==
             "DELETE /*+ SET_VAR(insert_timeout = 60, query_timeout = 60) */ " <>
               "FROM t WHERE day < '2000-01-01'"

    assert sent(conn, "UPDATE t SET note = 'select' WHERE id = 1", 60_000) ==
             "UPDATE /*+ SET_VAR(insert_timeout = 60, query_timeout = 60) */ " <>
               "t SET note = 'select' WHERE id = 1"
  end

  test "a write of several megabytes carries its limit like any other", %{conn: conn} do
    set = " t SET note = '" <> String.duplicate("\\'", 4_000_000) <> "'"

    assert sent(conn, "UPDATE" <> set, 60_000) ==
             "UPDATE /*+ SET_VAR(insert_timeout = 60, query_timeout = 60) */" <> set
  end

  # Callers look for words such as "timeout" in it, which the hint and any value can hold.
  test "the message of an error does not repeat the statement", %{conn: conn} do
    assert MySQL.query("UPDATE no_such_table SET note = 'timeout'", conn: conn, timeout: 60_000) ==
             {:error, {:starrocks_mysql, "(5502) Unknown table"}}
  end

  # The session's 15-second query_timeout does not bound a write, so a write at
  # the pool's default timeout still carries its own limit.
  test "a write at the default timeout still carries its limit", %{conn: conn} do
    assert sent(conn, "INSERT INTO t VALUES (1)", 15_000) ==
             "INSERT /*+ SET_VAR(insert_timeout = 15, query_timeout = 15) */ INTO t VALUES (1)"

    assert sent(conn, "DELETE FROM t", 15_000) ==
             "DELETE /*+ SET_VAR(insert_timeout = 15, query_timeout = 15) */ FROM t"
  end

  test "an unbounded caller gets StarRocks' maximum limit", %{conn: conn} do
    assert sent(conn, "SELECT 1", :infinity) ==
             "SELECT /*+ SET_VAR(query_timeout = 259200) */ 1"
  end

  test "a read under the session's limit, or a statement that takes no hint, is sent unchanged",
       %{conn: conn} do
    assert sent(conn, "SELECT 1", 15_000) == "SELECT 1"

    assert sent(conn, "ALTER TABLE t ADD COLUMN c INT", 120_000) ==
             "ALTER TABLE t ADD COLUMN c INT"
  end

  # The pool closes the connection of a statement at its timeout, and the driver reports
  # that with the same error as a Frontend that went away.
  test "a statement that ran out of time is not reported as a lost connection", %{conn: conn} do
    assert MySQL.query("SELECT 1 FROM closed_after_60", conn: conn, timeout: 30) ==
             {:error, :deadline}
  end

  test "waiting for a free connection is a failed connection, not a slow statement" do
    name = :"starrocks_busy_frontend_#{System.unique_integer([:positive])}"
    pool = [name: name, pool_size: 1, recorder: self(), queue_target: 1, queue_interval: 1]
    start_supervised!(%{id: name, start: {DBConnection, :start_link, [RecordingFrontend, pool]}})

    test = self()

    holder =
      spawn_link(fn ->
        DBConnection.run(name, fn _conn ->
          send(test, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held
    assert MySQL.query("SELECT 1", conn: name, timeout: 1) == {:error, :connect_failed}
    send(holder, :release)
  end

  test "a connection lost before the timeout is a failed connection", %{conn: conn} do
    assert MySQL.query("SELECT 1 FROM closed_after_0", conn: conn, timeout: 15_000) ==
             {:error, :connect_failed}
  end
end
