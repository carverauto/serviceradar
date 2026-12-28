defmodule ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Scripts do
  @moduledoc false

  alias ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Scratch

  def startup_code do
    subprocess_preamble() <>
      ~S'''
      :ok = ServiceRadar.Cluster.StartupMigrations.run!()
      ''' <>
      "timescaledb_policy_state_sql = #{inspect(Scratch.timescaledb_policy_state_sql())}\n" <>
      startup_tail()
  end

  # Everything up to and including `ServiceRadar.Repo.start_link()`. Shared by the startup path
  # above and the migrator path below so the two cannot drift in how they boot the Repo -- the
  # comments here were all earned by a specific failure and are worth having in one place.
  def subprocess_preamble do
    ~S'''
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    Logger.configure(level: :warning)

    # Load the project config the way `mix run` used to.
    #
    # `mix run` evaluated config/config.exs and config/runtime.exs before running the given
    # code; plain `elixir -e` evaluates neither. Without them ServiceRadar.Repo starts with no
    # connection settings at all -- config/runtime.exs is what turns
    # SERVICERADAR_TEST_DATABASE_URL (handed to this process in subprocess_env/2) into the
    # Repo's url/ssl/pool options. The Repo then retries a connection it can never make and
    # the parent blocks in System.cmd until ExUnit's timeout kills the whole test, with no
    # error to show for it.
    #
    # Loaded persistently for the same reason //build:elixir_test_config_loader.exs does:
    # Application.load/1 on an app configured earlier resets its env from its .app file.
    for file <- ["config/config.exs", "config/runtime.exs"], File.exists?(file) do
      file
      |> Config.Reader.read!(env: :test, target: :host)
      |> Application.put_all_env(persistent: true)
    end

    Application.put_env(:serviceradar_core, :run_startup_migrations, true)
    Application.put_env(:serviceradar_core, :repo_enabled, true)

    # config/test.exs gives the Repo an SQL Sandbox pool. That is right for ordinary tests and
    # wrong for this production-startup subprocess: a long migration holds the sandbox-owned
    # connection until its 120-second ownership timeout kills the child midway through the
    # baseline. The subprocess owns a unique scratch database, so use the normal pool exactly
    # as the standalone migration lifecycle target does.
    repo_opts =
      :serviceradar_core
      |> Application.get_env(ServiceRadar.Repo, [])
      |> Keyword.drop([:pool, :ownership_timeout, :pool_size])
      |> Keyword.put(:timeout, :infinity)
      |> Keyword.put(:pool_size, 2)

    # Test-only hook so one test can boot the Repo the way web-ng configures it
    # (`migration_source: "ash_schema_migrations"`). Unset everywhere else, where this
    # changes nothing.
    repo_opts =
      case System.get_env("SERVICERADAR_TEST_MIGRATION_SOURCE") do
        nil -> repo_opts
        "" -> repo_opts
        source -> Keyword.put(repo_opts, :migration_source, source)
      end

    Application.put_env(:serviceradar_core, ServiceRadar.Repo, repo_opts)
    {:ok, _pid} = ServiceRadar.Repo.start_link()
    '''
  end

  # The migrator path: what `mix serviceradar.db.migrate` and
  # //elixir/serviceradar_core:migrate_db do. Reports how many migrations `Ecto.Migrator`
  # ACTUALLY applied, which is the number that distinguishes a baselined bootstrap from a full
  # replay -- both end with every version recorded, so counting recorded versions cannot tell
  # them apart.
  def migrator_code(ledger_table \\ "platform.schema_migrations") do
    subprocess_preamble() <>
      ~S'''
      migrations_path = Application.app_dir(:serviceradar_core, "priv/repo/migrations")

      :empty = ServiceRadar.Repo.SchemaBootstrap.classify(ServiceRadar.Repo)
      :ok = ServiceRadar.Repo.SchemaBootstrap.apply_baseline!(ServiceRadar.Repo, migrations_path)

      applied = Ecto.Migrator.run(ServiceRadar.Repo, :up, all: true)

      ''' <>
      """
      %{rows: [[recorded_count]]} =
        ServiceRadar.Repo.query!("SELECT count(*) FROM #{ledger_table}")
      """ <>
      ~S'''
      %{rows: [[baseline_count]]} =
        ServiceRadar.Repo.query!("SELECT count(*) FROM platform.serviceradar_schema_baselines")

      IO.puts("BOOTSTRAP_RESULT:" <> Jason.encode!(%{
        applied_count: length(applied),
        recorded_count: recorded_count,
        baseline_count: baseline_count
      }))
      '''
  end

  defp startup_tail do
    ~S'''
    %{rows: [[migration_count]]} =
      ServiceRadar.Repo.query!("SELECT count(*) FROM platform.schema_migrations")

    %{rows: [[baseline_count]]} =
      ServiceRadar.Repo.query!("SELECT count(*) FROM platform.serviceradar_schema_baselines")

    %{rows: [[platform_object_count]]} =
      ServiceRadar.Repo.query!("""
      SELECT count(*)
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'platform'
      AND c.relkind IN ('r', 'p', 'S', 'v', 'm', 'f')
      """)

    %{rows: [[logs_hypertable_present]]} =
      ServiceRadar.Repo.query!("""
      SELECT EXISTS (
        SELECT 1
        FROM timescaledb_information.hypertables
        WHERE hypertable_schema = 'platform'
          AND hypertable_name = 'logs'
      )
      """)

    %{rows: [[logs_severity_rollup_present]]} =
      ServiceRadar.Repo.query!("""
      SELECT EXISTS (
        SELECT 1
        FROM timescaledb_information.continuous_aggregates
        WHERE view_schema = 'platform'
          AND view_name = 'logs_severity_stats_5m'
      )
      """)

    %{rows: [[logs_severity_rollup_columns]]} =
      ServiceRadar.Repo.query!("""
      SELECT array_agg(column_name::text ORDER BY ordinal_position)
      FROM information_schema.columns
      WHERE table_schema = 'platform'
        AND table_name = 'logs_severity_stats_5m'
      """)

    %{rows: auth_rows} =
      ServiceRadar.Repo.query!("""
      SELECT mode, is_enabled, allow_password_fallback, sso_auto_provision
      FROM platform.auth_settings
      ORDER BY inserted_at
      """)

    auth_settings =
      case auth_rows do
        [[mode, is_enabled, allow_password_fallback, sso_auto_provision]] ->
          %{
            count: 1,
            mode: mode,
            is_enabled: is_enabled,
            allow_password_fallback: allow_password_fallback,
            sso_auto_provision: sso_auto_provision
          }

        rows ->
          %{count: length(rows)}
        end

    %{rows: [[timescaledb_policy_state]]} =
      ServiceRadar.Repo.query!(timescaledb_policy_state_sql)

    seed_rows =
      Map.new(
        ~w(availability_settings fleet_dictionary_epochs interface_classification_rules
           plugin_repositories snmp_profiles),
        fn table ->
          %{rows: [[count]]} = ServiceRadar.Repo.query!("SELECT count(*) FROM platform.#{table}")
          {table, count}
        end
      )

    IO.puts("BOOTSTRAP_RESULT:" <> Jason.encode!(%{
      missing_relations: ServiceRadar.TestSupport.BaselineRepairProbe.missing(),
      migration_count: migration_count,
      baseline_count: baseline_count,
      platform_object_count: platform_object_count,
      logs_hypertable_present: logs_hypertable_present,
      logs_severity_rollup_present: logs_severity_rollup_present,
      logs_severity_rollup_columns: logs_severity_rollup_columns,
      auth_settings: auth_settings,
      seed_rows: seed_rows,
      timescaledb_policy_state: timescaledb_policy_state
    }))
    '''
  end
end
