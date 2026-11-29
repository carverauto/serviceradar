defmodule ServiceRadar.Analytics.StarRocks.SchemaMigrator do
  @moduledoc """
  Brings the StarRocks warehouse up to the schema this release ships.

  Runs at startup whenever StarRocks is enabled, so a Helm install, a Helm
  upgrade and a Compose `up` all converge without an operator applying DDL by
  hand. Applied versions are recorded in `<database>.schema_migrations`, and a
  PostgreSQL advisory lock serialises the replicas that start together.

  A warehouse that predates the ledger is adopted rather than rejected: CREATEs
  are `IF NOT EXISTS`, the rollup rebuild drops before it creates, and an
  `ADD COLUMN` whose column is already there, a `MODIFY COLUMN` whose
  column already has the target type, or a bucket rewrite
  (`DISTRIBUTED BY ... BUCKETS n`) whose partitions all have n buckets, is
  skipped. A bucket rewrite runs optimize jobs over batches, bounded in stored
  size and rows, of
  the partitions that still have another count, oldest first, waiting out any
  optimize already on the table and then each of its own until FINISHED. A partition StarRocks will
  not rewrite is reported (an error log and a `rewrite_skipped` telemetry
  event) and left to age out, so it cannot hold back later migrations. The same property
  makes a migration that failed half way safe to run again, which is the only
  recovery a failed migration needs. A new statement kind that cannot be
  repeated needs a guard here before it ships.

  One upgrade cannot be written as a statement at all. A table created before
  daily partitioning, or without the sort key its shipped CREATE now names,
  has to be rebuilt beside itself and swapped in, which `PartitionRebuild`
  does on every run, ahead of the first pending migration that needs
  partitioned tables (0017's rollups). Migrations before that one are not held
  up by it.

  After the versioned DDL, the interactive and background resource groups are
  converged to the limits `Workload` ships, on every start. A failure there is
  logged and does not fail the migration. Pooled sessions opened before the
  groups existed are pinned by `Workload.Pinner` on every node, not here.

  Replicas waiting for the lock poll for it (`pg_try_advisory_xact_lock`)
  instead of queueing on a connection for as long as the holder works.

  The advisory lock is a PostgreSQL transaction, and a connection that drops
  releases it while this process carries on. So the lock is checked, with a
  query inside that transaction, before every statement sent to StarRocks: a
  runner that has lost the lock raises there, stops, and contends for the lock
  again like any other replica. What this does not cover is the one statement
  already in flight when the lock is lost. That one completes, and the runner
  that takes the lock next waits for its schema change to finish before it
  sends one of its own, then finds the column there and skips it.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.MySQL
  alias ServiceRadar.Analytics.StarRocks.PartitionRebuild
  alias ServiceRadar.Analytics.StarRocks.Retention
  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.Workload

  require Logger

  @conn __MODULE__.Conn
  @ledger "schema_migrations"
  # Arbitrary, but fixed: every replica must contend for the same key.
  @lock_key 7_203_950_114
  # DDL answers in seconds. The ceiling is for the one statement that does not:
  # PartitionRebuild copying a table, which StarRocks itself allows four hours
  # (insert_timeout). A client that gives up first abandons a copy still running.
  @ddl_timeout_ms 14_400_000
  @initial_delay_ms 5_000
  @max_delay_ms 60_000
  # A warehouse that ran out of memory has just had compute nodes killed, and
  # they serve every other query too. Retrying within a minute sends the next
  # large statement at nodes still restarting, so this waits much longer.
  @memory_exhausted_delay_ms 600_000
  @alter_poll_ms 1_000
  @alter_poll_attempts 600
  # A bucket rewrite runs optimize jobs over batches of partitions. A job takes
  # tens of seconds even for a small batch, so it is polled every two seconds,
  # for as long as the DDL client waits for any statement (@ddl_timeout_ms).
  @optimize_poll_ms 2_000
  # A job rewrites its partitions in parallel, on the same compute node, so its
  # memory follows the sum of what it rewrites: about 4x the stored data on a
  # measured 3.5 backend, and more for a table that compresses well, where
  # stored bytes understate the rows. Batches are therefore cut at this much
  # stored data, this many rows, or this many partitions, whichever comes
  # first; a partition over either budget, or whose size or row count StarRocks
  # has not reported, goes alone. Small tables then take one job, and a large
  # table's history one day at a time.
  #
  # The row budget is measured: on a node with about 2.5 GB free, one job over
  # a single 400k-row log partition finished in seconds, while one over four
  # partitions of 0.65M to 2.5M rows each ran out of memory on every task. A
  # job is held to the size of the one that finished.
  @rewrite_batch_bytes 134_217_728
  @rewrite_batch_rows 500_000
  @rewrite_batch_partitions 32
  @optimize_poll_attempts div(@ddl_timeout_ms, @optimize_poll_ms)
  @max_replication 3
  # A replica that finds the lock taken retries after this long, doubling up
  # to the cap. Waiting replicas then cost one short statement each per
  # interval, and one starts within the cap of the holder finishing.
  @lock_poll_initial_ms 1_000
  @lock_poll_max_ms 30_000
  # The holder's transaction spans its whole run, and DBConnection drops a
  # connection checked out for longer than this, which releases the lock. Well
  # beyond any run so far; one that outlasts it loses the lock at its next
  # check and resumes, like any runner that lost it.
  @lock_hold_ms 86_400_000

  @spec child_spec(term()) :: Supervisor.child_spec() | nil
  def child_spec(_opts) do
    if Env.config()[:enabled] do
      %{
        id: __MODULE__,
        start: {Task, :start_link, [__MODULE__, :run, [[]]]},
        restart: :temporary,
        type: :worker
      }
    end
  end

  @doc false
  @spec run(keyword()) :: :ok
  def run(opts) when is_list(opts) do
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)
    run_attempt(opts, Keyword.get(opts, :attempts, :infinity), @initial_delay_ms, sleep)
  end

  defp run_attempt(opts, attempts_left, delay, sleep) do
    case migrate(opts) do
      {:ok, []} ->
        Logger.info("StarRocks schema is current")

      {:ok, applied} ->
        Logger.info("StarRocks schema migrated: applied #{Enum.join(applied, ", ")}")

      {:error, reason} when attempts_left == :infinity or attempts_left > 1 ->
        wait = if memory_exhausted?(reason), do: @memory_exhausted_delay_ms, else: delay

        Logger.warning("StarRocks schema not migrated, retrying in #{wait}ms: #{inspect(reason)}")

        sleep.(wait)
        run_attempt(opts, remaining(attempts_left), min(delay * 2, @max_delay_ms), sleep)

      {:error, reason} ->
        Logger.error("StarRocks schema could not be migrated: #{inspect(reason)}")
    end

    :ok
  end

  defp remaining(:infinity), do: :infinity
  defp remaining(attempts), do: attempts - 1

  # StarRocks reports a node over its process memory limit as error 5609,
  # "Memory of process exceed limit". The failure arrives wherever in the
  # error term the statement that hit it was, so the whole term is searched.
  defp memory_exhausted?({:starrocks_mysql, message}) when is_binary(message),
    do: message =~ ~r/memory of process exceed limit|mem usage has exceed the limit/i

  defp memory_exhausted?(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.any?(&memory_exhausted?/1)

  defp memory_exhausted?(reason) when is_list(reason), do: Enum.any?(reason, &memory_exhausted?/1)
  defp memory_exhausted?(_reason), do: false

  @doc "The ledger table recording applied StarRocks schema versions."
  @spec ledger_table() :: String.t()
  def ledger_table, do: @ledger

  @doc """
  Applies every pending migration and returns the versions it applied.

  `:query`, `:try_lock`, `:migrations`, `:database`, `:replication_num` and
  `:create_database` are injectable so the ordering, adoption, failure and
  database-scoped fixture behaviour can be tested without a full cluster.
  `:try_lock` runs the function it is given under the migration lock and
  returns its result, or returns `:busy` without waiting when another replica
  holds the lock.
  """
  @spec migrate(keyword()) :: {:ok, [pos_integer()]} | {:error, term()}
  def migrate(opts \\ []) do
    database = Keyword.get_lazy(opts, :database, fn -> Env.config()[:database] end)

    if Schema.valid_database?(database) do
      with_query(opts, fn query ->
        state = %{
          query: query,
          database: database,
          create_database?: Keyword.get(opts, :create_database, true),
          migrations: Keyword.get_lazy(opts, :migrations, &Schema.migrations/0),
          sleep: Keyword.get(opts, :sleep, &Process.sleep/1),
          retention_days: Keyword.get_lazy(opts, :retention_days, &Retention.days_by_table/0),
          workload_groups: Keyword.get(opts, :workload_groups, &Workload.ensure/1)
        }

        with {:ok, replication_num} <- replication_num(query, opts) do
          try_lock = Keyword.get(opts, :try_lock, &try_advisory_lock/1)
          state = Map.put(state, :replication_num, replication_num)

          try do
            poll_lock(
              try_lock,
              fn still_locked ->
                state = Map.put(state, :still_locked, still_locked)

                with {:ok, _applied} = applied <- apply_pending(state) do
                  converge_workload_groups(state)
                  applied
                end
              end,
              state.sleep,
              @lock_poll_initial_ms
            )
          rescue
            # A connection that drops under an hours-long transaction raises,
            # from the transaction or from the lock check. Returned as an error
            # it is retried like any other; raised, it ends the migrator for
            # the life of the node.
            exception -> {:error, exception}
          end
        end
      end)
    else
      {:error, {:invalid_database, database}}
    end
  end

  @doc """
  The migrator's own warehouse connection, built from the pool's settings.

  The pool names the database in its connection options, so it cannot connect
  until this module has created that database; this connection names none.
  Nor is it pinned to the node's resource group: the background group's
  per-query memory cap is sized for background reads, and a bucket rewrite or
  a `PartitionRebuild` copy needs more, so DDL runs in `default_wg`.
  """
  @spec connection_opts(keyword()) :: keyword()
  def connection_opts(config) do
    config
    |> MySQL.connection_opts()
    |> Keyword.drop([:database, :after_connect])
    |> Keyword.merge(name: @conn, pool_size: 1)
  end

  defp with_query(opts, fun) do
    case Keyword.fetch(opts, :query) do
      {:ok, query} ->
        fun.(query)

      :error ->
        case MyXQL.start_link(connection_opts(Env.config())) do
          {:ok, pid} ->
            try do
              fun.(&MySQL.query(&1, conn: @conn, timeout: @ddl_timeout_ms))
            after
              GenServer.stop(pid)
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # A replica waiting for the lock polls for it rather than queueing on
  # pg_advisory_xact_lock. A queued wait sits silent on a pooled connection for
  # as long as the holder works -- hours, for a rebuild -- and an idle
  # connection through the pooler can be dropped with neither end told: the
  # waiter then blocks for good, and the lock it is eventually granted belongs
  # to a session nobody is reading. A poll holds a connection for one
  # statement, and a dead one fails that statement instead of hanging.
  defp poll_lock(try_lock, fun, sleep, delay) do
    case try_lock.(fun) do
      :busy ->
        if delay == @lock_poll_initial_ms,
          do: Logger.info("StarRocks schema migration running on another replica; waiting")

        sleep.(delay)
        poll_lock(try_lock, fun, sleep, min(delay * 2, @lock_poll_max_ms))

      result ->
        result
    end
  end

  # Runs `fun` holding the lock, or returns :busy at once if another replica
  # holds it. The lock belongs to this transaction, so a holder whose
  # connection or node dies releases it.
  defp try_advisory_lock(fun) do
    result =
      ServiceRadar.Repo.transaction(
        fn ->
          case ServiceRadar.Repo.query!("SELECT pg_try_advisory_xact_lock($1)", [@lock_key]) do
            %{rows: [[true]]} ->
              # The transaction then sits idle for as long as StarRocks works.
              # A deployment that sets idle_in_transaction_session_timeout
              # would have it killed, the lock released, and a second replica
              # start rebuilding the same tables.
              ServiceRadar.Repo.query!("SET LOCAL idle_in_transaction_session_timeout = 0")

              # Inside this transaction, so it raises once the connection
              # holding the lock is gone.
              fun.(fn ->
                ServiceRadar.Repo.query!("SELECT 1")
                :ok
              end)

            %{rows: [[false]]} ->
              ServiceRadar.Repo.rollback(:busy)
          end
        end,
        timeout: @lock_hold_ms
      )

    case result do
      {:ok, value} -> value
      {:error, :busy} -> :busy
      {:error, reason} -> {:error, reason}
    end
  end

  # Resource groups are cluster settings, not versioned schema: they converge
  # to the values Workload ships on every start, so a later release can resize
  # them. Best effort, because isolation is an optimisation -- a warehouse user
  # that may not manage resource groups must not stop the schema migrating.
  defp converge_workload_groups(state) do
    state.still_locked.()

    with {:error, reason} <- state.workload_groups.(state.query) do
      Logger.warning(
        "StarRocks resource groups not applied; interactive and background " <>
          "queries share default_wg: #{inspect(reason)}"
      )
    end
  end

  # Shared-nothing warehouses place replicas on backends, so a single-node
  # install cannot satisfy the pinned factor of 3. Shared-data warehouses have
  # compute nodes and no backends; object storage owns durability there and the
  # pinned value is accepted as is. Either way nothing can be created until one
  # node is alive, so that is also the readiness check.
  defp replication_num(query, opts) do
    case Keyword.fetch(opts, :replication_num) do
      {:ok, count} when is_integer(count) and count > 0 -> {:ok, count}
      :error -> replication_num(query)
    end
  end

  defp replication_num(query) do
    backends = alive(query, "SHOW BACKENDS")
    compute_nodes = alive(query, "SHOW COMPUTE NODES")

    cond do
      backends > 0 -> {:ok, min(backends, @max_replication)}
      compute_nodes > 0 -> {:ok, @max_replication}
      true -> {:error, :no_live_starrocks_node}
    end
  end

  defp alive(query, sql) do
    with {:ok, %{columns: columns, rows: rows}} <- query.(sql),
         index when is_integer(index) <- Enum.find_index(columns, &(&1 == "Alive")) do
      Enum.count(rows, &(&1 |> Enum.at(index) |> to_string() |> String.downcase() == "true"))
    else
      _ -> 0
    end
  end

  # Migrations that only need the tables to exist go first: they take seconds,
  # and EventWriter may already be loading the columns they add. A rollup
  # partitioned by day can only be created over partitioned tables, so from the
  # first such migration on, everything waits for PartitionRebuild -- which on
  # a warehouse that needs it can take hours, and on any other does nothing.
  defp apply_pending(state) do
    with :ok <- ensure_ledger(state),
         {:ok, applied} <- applied_versions(state) do
      {early, late} =
        state.migrations
        |> Enum.reject(&MapSet.member?(applied, &1.version))
        |> Enum.split_while(&(not Schema.needs_partitioned_tables?(&1)))

      with {:ok, first} <- apply_each(state, early),
           :ok <- PartitionRebuild.run(state),
           {:ok, rest} <- apply_each(state, late) do
        {:ok, first ++ rest}
      end
    end
  end

  defp apply_each(state, migrations) do
    migrations
    |> Enum.reduce_while({:ok, []}, fn migration, {:ok, done} ->
      case apply_migration(state, migration) do
        :ok -> {:cont, {:ok, [migration.version | done]}}
        {:error, reason} -> {:halt, {:error, {migration.version, reason}}}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, Enum.reverse(done)}
      error -> error
    end
  end

  defp ensure_ledger(%{
         query: query,
         database: database,
         replication_num: replication_num,
         create_database?: create_database?
       }) do
    ledger_sql = """
    CREATE TABLE IF NOT EXISTS #{database}.#{@ledger} (
      version INT NOT NULL,
      name VARCHAR(255) NOT NULL,
      checksum VARCHAR(64) NOT NULL,
      applied_at DATETIME NOT NULL
    )
    PRIMARY KEY (version)
    DISTRIBUTED BY HASH(version) BUCKETS 1
    PROPERTIES ("replication_num" = "#{replication_num}")
    """

    statements =
      if create_database?,
        do: ["CREATE DATABASE IF NOT EXISTS #{database}", ledger_sql],
        else: [ledger_sql]

    Enum.reduce_while(statements, :ok, fn sql, :ok ->
      case query.(sql) do
        {:ok, _result} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp applied_versions(%{query: query, database: database}) do
    case query.("SELECT version FROM #{database}.#{@ledger}") do
      {:ok, %{rows: rows}} -> {:ok, MapSet.new(rows, fn [version | _] -> version end)}
      {:error, reason} -> {:error, reason}
    end
  end

  # A code step is run as a whole and recorded only when it succeeds; it
  # resumes from the warehouse's state on the next attempt.
  defp apply_migration(state, %{run: run} = migration) when is_function(run, 1) do
    Logger.info("Applying StarRocks schema #{migration.version} (#{migration.name})")
    state.still_locked.()

    with :ok <- run.(state) do
      record(state, migration)
    end
  end

  defp apply_migration(state, migration) do
    Logger.info("Applying StarRocks schema #{migration.version} (#{migration.name})")

    result =
      Enum.reduce_while(migration.statements, :ok, fn statement, :ok ->
        statement = Schema.retarget(statement, state.database, state.replication_num)
        state.still_locked.()

        case execute(state, statement) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with :ok <- result do
      record(state, migration)
    end
  end

  defp execute(state, statement) do
    if not state.create_database? and create_database?(statement) do
      :ok
    else
      with :error <- Schema.add_column(statement),
           :error <- Schema.modify_column(statement),
           :error <- Schema.redistribute(statement),
           :error <- Schema.set_bloom_filter_columns(statement) do
        run_statement(state, statement)
      else
        {:ok, {:bloom_filter_columns, table, columns}} ->
          set_bloom_filter_columns(state, statement, table, columns)

        {:ok, {table, column}} ->
          add_column(state, statement, table, column)

        {:ok, {table, buckets, kind}} when is_integer(buckets) ->
          redistribute(state, statement, table, buckets, kind)

        {:ok, {table, column, type}} ->
          modify_column(state, statement, table, column, type)
      end
    end
  end

  defp create_database?(statement) do
    statement
    |> String.trim_leading()
    |> String.upcase()
    |> String.starts_with?("CREATE DATABASE")
  end

  # A new default bucket count is metadata and takes effect at once, but
  # StarRocks refuses it while an optimize job holds the table.
  defp redistribute(state, statement, table, _buckets, :default) do
    with :ok <- poll_alter(state, table, :previous, :optimize) do
      run_statement(state, statement)
    end
  end

  # A rewrite is StarRocks' optimize job, run over batches of the partitions
  # that still have another count, oldest first, each batch held to
  # @rewrite_batch_bytes of data and @rewrite_batch_rows rows: a whole-table
  # optimize rewrites every
  # partition at once, which a compute node with little headroom cannot absorb
  # for the largest tables. A fresh install, or a resumed run, finds nothing
  # pending for what is already rewritten.
  #
  # The rewrite only shrinks history: the DEFAULT statement before it already
  # gives every new day the new count, and an old partition ages out with
  # retention. So partitions StarRocks will not rewrite (their job CANCELLED,
  # or the ALTER refused) are reported and skipped rather than failing the
  # migration, which would otherwise be retried forever and hold back every
  # later one. A lost connection or a node out of memory still fails it, to be
  # resumed.
  defp redistribute(state, statement, table, buckets, :rewrite) do
    with :ok <- poll_alter(state, table, :previous, :column),
         :ok <- poll_alter(state, table, :previous, :optimize),
         {:ok, partitions} <- partition_buckets(state, table) do
      pending =
        for {name, count, size, rows} <- partitions, count != buckets, do: {name, size, rows}

      pending
      |> rewrite_batches()
      |> Enum.reduce_while({:ok, []}, fn batch, {:ok, skipped} ->
        case rewrite_batch(state, statement, table, batch) do
          :ok -> {:cont, {:ok, skipped}}
          {:skipped, reason} -> {:cont, {:ok, Enum.map(batch, &{&1, reason}) ++ skipped}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> report_rewrite(table, buckets, length(pending))
    end
  end

  defp rewrite_batches(pending) do
    Enum.chunk_while(
      pending,
      {[], 0, 0},
      fn {name, size, rows}, {batch, batch_bytes, batch_rows} ->
        size = if is_integer(size), do: size, else: @rewrite_batch_bytes
        rows = if is_integer(rows), do: rows, else: @rewrite_batch_rows

        if batch != [] and
             (batch_bytes + size > @rewrite_batch_bytes or
                batch_rows + rows > @rewrite_batch_rows or
                length(batch) >= @rewrite_batch_partitions) do
          {:cont, Enum.reverse(batch), {[name], size, rows}}
        else
          {:cont, {[name | batch], batch_bytes + size, batch_rows + rows}}
        end
      end,
      fn
        {[], _bytes, _rows} -> {:cont, []}
        {batch, _bytes, _rows} -> {:cont, Enum.reverse(batch), []}
      end
    )
  end

  defp rewrite_batch(state, statement, table, batch) do
    state.still_locked.()
    names = Enum.map_join(batch, ", ", &"`#{&1}`")

    sql =
      String.replace(statement, ~r/^(ALTER\s+TABLE\s+\S+)\s+/i, "\\1 PARTITIONS (#{names}) ",
        global: false
      )

    case run_statement(state, sql) do
      :ok ->
        case poll_alter(state, table, :own, :optimize) do
          :ok -> :ok
          {:error, {:alter_cancelled, _table}} -> {:skipped, :cancelled}
          {:error, reason} -> {:error, reason}
        end

      {:error, {:starrocks_mysql, message} = reason} ->
        if retryable?(reason), do: {:error, reason}, else: {:skipped, {:refused, message}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp retryable?({:starrocks_mysql, message} = reason) do
    memory_exhausted?(reason) or message =~ ~r/lost connection|server has gone away/i
  end

  defp report_rewrite({:ok, []}, _table, _buckets, _pending), do: :ok

  defp report_rewrite({:ok, skipped}, table, buckets, pending) do
    :telemetry.execute(
      [:serviceradar, :starrocks, :schema_migrator, :rewrite_skipped],
      %{partitions: length(skipped), pending: pending},
      %{table: table, buckets: buckets}
    )

    Logger.error(
      "StarRocks kept the old bucket count on #{length(skipped)} of #{pending} " <>
        "partitions of #{table}; new partitions use #{buckets} buckets and these age out " <>
        "with retention, or rewrite them with " <>
        "ALTER TABLE #{table} PARTITIONS (...) DISTRIBUTED BY ... BUCKETS #{buckets}: " <>
        inspect(Enum.reverse(skipped))
    )

    :ok
  end

  defp report_rewrite({:error, _reason} = error, _table, _buckets, _pending), do: error

  # Partitions with their bucket count, stored bytes and rows, oldest first.
  # The automatic partitioning placeholder holds no rows and is left alone.
  defp partition_buckets(state, table) do
    sql =
      "SELECT PARTITION_NAME, BUCKETS, DATA_SIZE, ROW_COUNT " <>
        "FROM information_schema.partitions_meta " <>
        "WHERE DB_NAME = '#{state.database}' AND TABLE_NAME = '#{table}' " <>
        "ORDER BY PARTITION_NAME"

    case state.query.(sql) do
      {:ok, %{rows: rows}} ->
        partitions =
          for [name, count, size, row_count | _] <- rows,
              name = to_string(name),
              not String.starts_with?(name, "$") do
            size = data_size(size)
            {name, to_integer(count), size, row_count(row_count, size)}
          end

        {:ok, partitions}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A partition that holds data but reports no rows has statistics StarRocks
  # has not refreshed yet, so its row count is unknown, not zero.
  defp row_count(rows, size) do
    case to_integer(rows) do
      0 when is_integer(size) and size > 0 -> nil
      rows -> rows
    end
  end

  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(nil), do: nil

  defp to_integer(value) do
    case Integer.parse(to_string(value)) do
      {integer, _} -> integer
      :error -> nil
    end
  end

  # StarRocks 4.x reports DATA_SIZE in bytes; 3.5 reports text such as
  # "157MB" or "156.9MB". Anything else is unknown, and an unknown size is
  # batched as a full budget.
  @size_units %{"B" => 1, "KB" => 1024, "MB" => 1024 ** 2, "GB" => 1024 ** 3, "TB" => 1024 ** 4}

  defp data_size(size) when is_integer(size), do: size

  defp data_size(size) when is_binary(size) do
    case Regex.run(~r/^\s*(\d+(?:\.\d+)?)\s*([KMGT]?B)?\s*$/i, size) do
      [_, amount, unit] ->
        round(parse_number(amount) * Map.fetch!(@size_units, String.upcase(unit)))

      [_, amount] ->
        round(parse_number(amount))

      nil ->
        nil
    end
  end

  defp data_size(_size), do: nil

  defp parse_number(text) do
    {number, ""} = Float.parse(text)
    number
  end

  defp modify_column(state, statement, table, column, type) do
    type_sql =
      "SELECT COLUMN_TYPE FROM information_schema.columns WHERE table_schema = '#{state.database}' " <>
        "AND table_name = '#{table}' AND column_name = '#{column}'"

    with :ok <- await_quiet(state, table) do
      modify_unless_typed(state, statement, table, type, state.query.(type_sql))
    end
  end

  defp modify_unless_typed(state, statement, table, type, probe) do
    case probe do
      {:ok, %{rows: [[current | _] | _]}} when is_binary(current) ->
        if String.downcase(current) == type do
          :ok
        else
          alter_and_await(state, statement, table)
        end

      {:ok, _none} ->
        alter_and_await(state, statement, table)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp alter_and_await(state, statement, table) do
    state.still_locked.()

    with :ok <- run_statement(state, statement) do
      await_alter(state, table)
    end
  end

  defp add_column(state, statement, table, column) do
    exists_sql =
      "SELECT 1 FROM information_schema.columns WHERE table_schema = '#{state.database}' " <>
        "AND table_name = '#{table}' AND column_name = '#{column}'"

    with :ok <- await_quiet(state, table) do
      case state.query.(exists_sql) do
        {:ok, %{rows: [_ | _]}} ->
          :ok

        {:ok, _none} ->
          alter_and_await(state, statement, table)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp set_bloom_filter_columns(state, statement, table, target_columns) do
    show_sql = "SHOW CREATE TABLE #{state.database}.#{table}"

    with :ok <- await_quiet(state, table) do
      case state.query.(show_sql) do
        {:ok, %{rows: [[_table, ddl | _] | _]}} when is_binary(ddl) ->
          if current_bloom_filter_columns(ddl) == target_columns do
            :ok
          else
            alter_and_await(state, statement, table)
          end

        {:ok, _none} ->
          alter_and_await(state, statement, table)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp current_bloom_filter_columns(ddl) do
    case Regex.run(~r/"bloom_filter_columns"\s*=\s*"([^"]*)"/i, ddl) do
      [_, columns] ->
        columns
        |> String.split(",")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.sort()

      nil ->
        []
    end
  end

  defp run_statement(state, statement) do
    case state.query.(statement) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A schema change is a background job, and StarRocks refuses a second ALTER on
  # a table while one is still running. Only FINISHED and CANCELLED are final.
  # A shared-data table passes through FINISHED_REWRITING first, and is still
  # mid-change there: an ALTER sent then is refused.
  defp await_alter(state, table), do: poll_alter(state, table, :own, :column)

  # Before an ALTER, waits out any column change or optimize job still running
  # on the table -- one a runner that lost the lock, or died, left behind. How
  # that one ended is not this runner's concern: a cancelled change left the
  # table as it was, and the probe that follows sees what a finished one did.
  defp await_quiet(state, table) do
    with :ok <- poll_alter(state, table, :previous, :column) do
      poll_alter(state, table, :previous, :optimize)
    end
  end

  # Column changes and optimize jobs are listed apart (SHOW ALTER TABLE COLUMN
  # and SHOW ALTER TABLE OPTIMIZE) with the same State semantics.
  defp poll_alter(state, table, whose, :column),
    do: poll_alter(state, table, whose, "COLUMN", @alter_poll_ms, @alter_poll_attempts)

  defp poll_alter(state, table, whose, :optimize),
    do: poll_alter(state, table, whose, "OPTIMIZE", @optimize_poll_ms, @optimize_poll_attempts)

  defp poll_alter(_state, table, _whose, _kind, _interval, 0),
    do: {:error, {:alter_not_finished, table}}

  defp poll_alter(state, table, whose, kind, interval, attempts_left) do
    sql =
      "SHOW ALTER TABLE #{kind} FROM #{state.database} WHERE TableName = '#{table}' " <>
        "ORDER BY CreateTime DESC LIMIT 1"

    case alter_state(state.query.(sql)) do
      {:ok, "CANCELLED"} when whose == :own ->
        {:error, {:alter_cancelled, table}}

      {:ok, final} when final in ["FINISHED", "CANCELLED", :none] ->
        :ok

      {:ok, _running} ->
        state.sleep.(interval)
        poll_alter(state, table, whose, kind, interval, attempts_left - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp alter_state({:ok, %{rows: []}}), do: {:ok, :none}

  defp alter_state({:ok, %{columns: columns, rows: [row | _]}}) do
    case Enum.find_index(columns, &(&1 == "State")) do
      nil -> {:error, :alter_state_column_missing}
      index -> {:ok, row |> Enum.at(index) |> to_string()}
    end
  end

  defp alter_state({:error, reason}), do: {:error, reason}

  defp record(%{query: query, database: database}, migration) do
    sql =
      "INSERT INTO #{database}.#{@ledger} (version, name, checksum, applied_at) VALUES " <>
        "(#{migration.version}, '#{migration.name}', '#{migration.checksum}', UTC_TIMESTAMP())"

    case query.(sql) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
