defmodule ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Scripts do
  @moduledoc false

  alias ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Scratch

  def startup_code do
    ~S'''
    :ok = ServiceRadar.Cluster.StartupMigrations.run!()
    ''' <>
      "timescaledb_policy_state_sql = #{inspect(Scratch.timescaledb_policy_state_sql())}\n" <>
      startup_tail()
  end

  # The migrator path: what `mix serviceradar.db.migrate` and
  # //elixir/serviceradar_core:migrate_db do. Reports how many migrations `Ecto.Migrator`
  # ACTUALLY applied, which is the number that distinguishes a baselined bootstrap from a full
  # replay -- both end with every version recorded, so counting recorded versions cannot tell
  # them apart.
  def migrator_code(ledger_table \\ "platform.schema_migrations") do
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
