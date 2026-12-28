defmodule ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Scratch do
  @moduledoc false

  # Admin DDL (CREATE/DROP DATABASE) runs on its own Postgrex connection, where
  # DBConnection's default :timeout is 15s. That default is sized for queries,
  # not for dropping a database on a shared fixture under eight parallel shards.
  @admin_query_timeout 120_000

  # TimescaleDB state a migration creates and a schema-only dump does not carry: compression
  # settings on hypertables and the policy jobs. Intervals are left out because
  # DataRetentionWorker reconciles them to runtime settings on any database; what must agree is
  # that each setting and job exists. Compression on continuous aggregates is also left out: the
  # worker enables it at runtime, on replayed and baselined databases alike.
  @timescaledb_policy_state_sql """
  SELECT coalesce(array_agg(entry ORDER BY entry), ARRAY[]::text[])
  FROM (
    SELECT format('compression %s segmentby=%s orderby=%s',
                  h.hypertable_name, coalesce(s.segmentby, ''), coalesce(s.orderby, '')) AS entry
    FROM timescaledb_information.hypertables h
    JOIN timescaledb_information.hypertable_compression_settings s
      ON format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass = s.hypertable
    WHERE h.hypertable_schema = 'platform' AND h.compression_enabled
    UNION ALL
    SELECT j.proc_name || ' ' || j.hypertable_name
    FROM timescaledb_information.jobs j
    WHERE j.hypertable_schema = 'platform'
      AND (j.proc_name IN ('policy_retention', 'policy_refresh_continuous_aggregate')
           OR (j.proc_name = 'policy_compression'
               AND EXISTS (SELECT 1 FROM timescaledb_information.hypertables h
                           WHERE h.hypertable_schema = j.hypertable_schema
                             AND h.hypertable_name = j.hypertable_name)))
  ) AS state
  """

  def timescaledb_policy_state_sql, do: @timescaledb_policy_state_sql

  def timescaledb_policy_state!(admin_opts, database) do
    admin_opts
    |> Keyword.put(:database, database)
    |> with_admin_connection!(fn conn ->
      %{rows: [[state]]} =
        Postgrex.query!(conn, @timescaledb_policy_state_sql, [], timeout: @admin_query_timeout)

      state
    end)
  end

  def create_database!(admin_opts, database) do
    with_admin_connection!(admin_opts, fn conn ->
      Postgrex.query!(conn, "CREATE DATABASE #{quote_ident(database)}", [],
        timeout: @admin_query_timeout
      )
    end)
  end

  # `bootstrap_app_role!/2` (`ServiceRadar.Cluster.StartupMigrations`) hands this database's
  # ownership to an ordinary, non-superuser application role before the baseline or any
  # migration runs (`ALTER DATABASE ... OWNER TO`). `age`/`postgis`/`vector` (and, in some
  # Postgres installs, `timescaledb` itself) genuinely require superuser to CREATE from
  # scratch -- confirmed by reproducing this directly: a fresh database owned by a plain
  # `CREATE ROLE ... LOGIN` role gets `permission denied to create extension "age"` (etc.) on
  # `CREATE EXTENSION`, even though `CREATE EXTENSION IF NOT EXISTS` on an ALREADY-installed
  # extension is a permission-free no-op for any role. Every other consumer of a scratch
  # database in this repo (`//rust/integration-db`'s `install_extensions`, and real deployments
  # via CNPG/Helm's extension-update job) pre-installs these as an admin/superuser before
  # anything runs as the unprivileged app role; this test's own `create_database!/2` never did,
  # so its ordinary-role baseline application could hit that same permission wall, or a
  # confusing downstream error far from the real cause once some object an extension created
  # (e.g. `_timescaledb_internal`) turns out not to be reachable by the app role that inherited
  # this database only after those objects already existed. Installing every required extension
  # here, as the same admin role `create_database!/2` already uses, and pre-creating (or
  # updating) the exact app role `ServiceRadar.Cluster.StartupMigrations.bootstrap_app_role!/2`
  # will use (`subprocess_env/4` pins it to a fixed name/password for this test) so ownership of
  # the schemas the extensions and later migrations live in is right from the start, matches
  # `//rust/integration-db`'s `install_extensions` instead of assuming a fresh database
  # inherited any of this from `template1`.
  @required_extensions ~w(pgcrypto pg_trgm citext timescaledb age postgis vector)
  @bootstrap_app_user "serviceradar_bootstrap_test"
  @bootstrap_app_password "serviceradar_bootstrap_test"

  def install_required_extensions!(admin_opts, database) do
    ensure_app_role!(admin_opts)

    opts = Keyword.put(admin_opts, :database, database)

    with_admin_connection!(opts, fn conn ->
      for schema <- ["platform", "ag_catalog"] do
        Postgrex.query!(
          conn,
          "CREATE SCHEMA IF NOT EXISTS #{schema} AUTHORIZATION #{quote_ident(@bootstrap_app_user)}",
          [],
          timeout: @admin_query_timeout
        )
      end

      Enum.each(@required_extensions, fn extension ->
        target_schema = if extension == "age", do: "ag_catalog", else: "platform"

        Postgrex.query!(
          conn,
          "CREATE EXTENSION IF NOT EXISTS #{quote_ident(extension)} WITH SCHEMA #{target_schema}",
          [],
          timeout: @admin_query_timeout
        )
      end)

      # Mirrors //rust/integration-db's install_extensions: AGE keeps its catalogue in
      # ag_catalog and the application role reaches it as a non-superuser, so these grants are
      # what make graphs usable at all.
      for statement <- [
            "GRANT USAGE ON SCHEMA ag_catalog TO #{quote_ident(@bootstrap_app_user)}",
            "GRANT ALL ON ALL TABLES IN SCHEMA ag_catalog TO #{quote_ident(@bootstrap_app_user)}",
            "GRANT ALL ON ALL SEQUENCES IN SCHEMA ag_catalog TO #{quote_ident(@bootstrap_app_user)}",
            "GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA ag_catalog TO #{quote_ident(@bootstrap_app_user)}"
          ] do
        Postgrex.query!(conn, statement, [], timeout: @admin_query_timeout)
      end
    end)
  end

  def ensure_app_role!(admin_opts) do
    with_admin_connection!(admin_opts, fn conn ->
      case Postgrex.query(
             conn,
             "SELECT 1 FROM pg_roles WHERE rolname = $1",
             [@bootstrap_app_user],
             timeout: @admin_query_timeout
           ) do
        {:ok, %{num_rows: 0}} ->
          Postgrex.query!(
            conn,
            "CREATE ROLE #{quote_ident(@bootstrap_app_user)} LOGIN PASSWORD #{quote_literal(@bootstrap_app_password)}",
            [],
            timeout: @admin_query_timeout
          )

          :ok

        {:ok, _} ->
          :ok
      end
    end)
  end

  defp quote_literal(value) do
    "'#{String.replace(value, "'", "''")}'"
  end

  def drop_database!(admin_opts, database) do
    case drop_database(admin_opts, database) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "failed to drop bootstrap scratch database #{database}: #{inspect(reason)}"
    end
  end

  defp drop_database(admin_opts, database) do
    Enum.reduce_while(1..5, {:error, :not_attempted}, fn attempt, _acc ->
      case drop_database_once(admin_opts, database) do
        :ok ->
          {:halt, :ok}

        {:error, reason} ->
          if attempt == 5 do
            {:halt, {:error, reason}}
          else
            Process.sleep(1_000 * attempt)
            {:cont, {:error, reason}}
          end
      end
    end)
  end

  defp drop_database_once(admin_opts, database) do
    with_admin_connection!(admin_opts, fn conn ->
      # Runs from on_exit. A loaded eight-shard fixture used to take the
      # whole shard down with `57014 query_canceled`.
      #
      # pg_terminate_backend/1 only REQUESTS termination. DROP DATABASE then
      # waits for remaining sessions, so a backend still dying -- or one that
      # reconnected in the gap -- blocked until the client cancelled.
      #
      # WITH (FORCE) folds terminate into the drop (PG13+; the fixture is
      # PG18). There are TWO timeouts: server statement_timeout and the
      # Postgrex/DBConnection client timeout (default 15s). The 15s client
      # cancel is what produced 57014 on ExUnit.OnExitHandler. Pass the
      # admin timeout on the connection AND each query.
      Postgrex.query!(conn, "SET statement_timeout = 0", [], timeout: @admin_query_timeout)

      Postgrex.query!(
        conn,
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = $1 AND pid <> pg_backend_pid()",
        [database],
        timeout: @admin_query_timeout
      )

      Postgrex.query!(
        conn,
        "DROP DATABASE IF EXISTS #{quote_ident(database)} WITH (FORCE)",
        [],
        timeout: @admin_query_timeout
      )

      :ok
    end)
  rescue
    e ->
      {:error, e}
  end

  defp with_admin_connection!(opts, fun) do
    {:ok, conn} =
      opts
      |> Keyword.put(:timeout, @admin_query_timeout)
      |> Keyword.put(:queue_target, @admin_query_timeout)
      |> Keyword.put(:queue_interval, @admin_query_timeout)
      |> Postgrex.start_link()

    try do
      fun.(conn)
    after
      GenServer.stop(conn, :normal, @admin_query_timeout)
    end
  end

  def with_delayed_tcp_proxy(admin_opts, delay_ms, fun) do
    upstream_host = admin_opts |> Keyword.fetch!(:hostname) |> String.to_charlist()
    upstream_port = Keyword.fetch!(admin_opts, :port)

    {:ok, listen_sock} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_ip, proxy_port}} = :inet.sockname(listen_sock)

    acceptor =
      spawn_link(fn ->
        accept_delayed_proxy_loop(listen_sock, upstream_host, upstream_port, delay_ms)
      end)

    delayed_opts =
      admin_opts
      |> Keyword.put(:hostname, "127.0.0.1")
      |> Keyword.put(:port, proxy_port)

    try do
      fun.(delayed_opts)
    after
      Process.unlink(acceptor)
      :gen_tcp.close(listen_sock)
      Process.exit(acceptor, :shutdown)
    end
  end

  defp accept_delayed_proxy_loop(listen_sock, upstream_host, upstream_port, delay_ms) do
    case :gen_tcp.accept(listen_sock) do
      {:ok, client_sock} ->
        spawn(fn ->
          relay_delayed_tcp(client_sock, upstream_host, upstream_port, delay_ms)
        end)

        accept_delayed_proxy_loop(listen_sock, upstream_host, upstream_port, delay_ms)

      {:error, :closed} ->
        :ok
    end
  end

  defp relay_delayed_tcp(client_sock, upstream_host, upstream_port, delay_ms) do
    Process.sleep(delay_ms)

    case :gen_tcp.connect(
           upstream_host,
           upstream_port,
           [:binary, packet: :raw, active: false, nodelay: true],
           @admin_query_timeout
         ) do
      {:ok, upstream_sock} ->
        upstream_to_client =
          Task.async(fn -> pump_tcp(upstream_sock, client_sock) end)

        pump_tcp(client_sock, upstream_sock)
        Task.await(upstream_to_client, @admin_query_timeout)
        :gen_tcp.close(upstream_sock)
        :gen_tcp.close(client_sock)

      {:error, _reason} ->
        :gen_tcp.close(client_sock)
    end
  end

  defp pump_tcp(from_sock, to_sock) do
    case :gen_tcp.recv(from_sock, 0) do
      {:ok, payload} ->
        case :gen_tcp.send(to_sock, payload) do
          :ok -> pump_tcp(from_sock, to_sock)
          {:error, _reason} -> :gen_tcp.shutdown(from_sock, :read_write)
        end

      {:error, _reason} ->
        :gen_tcp.shutdown(to_sock, :write)
    end
  end

  defp quote_ident(value) do
    ~s("#{String.replace(value, "\"", "\"\"")}")
  end
end
