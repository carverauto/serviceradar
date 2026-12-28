defmodule ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest do
  @moduledoc """
  Startup migrations against a scratch database, run TWICE on purpose.

  `ServiceRadar.Cluster.StartupMigrations.run!/1` branches on `database_bootstrap_state/0`:

    * `:empty`    -> apply the schema baseline, then the migration history. First boot.
    * `:migrated` -> skip the baseline, apply only what is pending. EVERY pod restart.

  The second invocation is not a repeat, it is the only coverage of the `:migrated` branch --
  the one production actually takes on every restart. Its assertions (baseline still applied
  exactly once, migration count unchanged, platform object count unchanged) are what catch a
  regression that would re-baseline a live database. Collapsing this to a single run would
  leave only the rare first-boot path covered.

  Deliberately NOT `use ServiceRadar.DataCase`. This test drives its own scratch database
  through raw Postgrex and runs the migrations in a subprocess; the test process never
  touches `ServiceRadar.Repo`. DataCase checked out a sandbox connection and held it idle for
  the several minutes the test spends blocked in `System.cmd/3`, which exhausted the pool for
  everything else:

      ** (DBConnection.ConnectionError) connection not available and request was dropped from
         queue after 4000ms
  """
  use ExUnit.Case, async: false

  import ExUnit.Assertions

  alias ServiceRadar.DB.FixtureConfig
  alias ServiceRadar.Repo.SchemaBootstrap

  @moduletag :integration
  @moduletag :requires_app
  # 180s was enough for two bootstrap runs on a quiet fixture and left
  # almost nothing for on_exit DROP. Under eight shards that leftover
  # budget was the 57014 cancel. Give cleanup a real window.
  @moduletag timeout: 300_000

  # Admin DDL (CREATE/DROP DATABASE) runs on its own Postgrex connection, where
  # DBConnection's default :timeout is 15s. That default is sized for queries,
  # not for dropping a database on a shared fixture under eight parallel shards.
  @admin_query_timeout 120_000

  @result_prefix "BOOTSTRAP_RESULT:"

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

  setup_all do
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    # This target is part of the guarded fixture lifecycle. Resolve its DDL connection from the
    # same typed SERVICERADAR_ENV instance as provisioning and the suite; never accept a legacy
    # ambient admin DSN that could point the scratch CREATE/DROP at another server. Keep the secret
    # in setup state rather than compiling it into the test module as an attribute.
    admin_url = FixtureConfig.admin_url!("postgres")
    assert_usable_admin_password!(admin_url)

    {subprocess_ca_file, remove_subprocess_ca_file?} = subprocess_ca_file()

    if remove_subprocess_ca_file? do
      on_exit(fn ->
        case File.rm(subprocess_ca_file) do
          :ok -> :ok
          {:error, reason} -> raise "failed to remove bootstrap CA file: #{inspect(reason)}"
        end
      end)
    end

    {:ok,
     admin_url: admin_url,
     admin_opts: postgres_opts(admin_url),
     subprocess_ca_file: subprocess_ca_file}
  end

  # A missing admin password is a partially configured guarded fixture and fails while the typed
  # URL above is resolved rather than silently skipping the release qualification.
  #
  # StartupMigrations reaches PostgreSQL as an administrator through
  # `admin_connection_attempts/0`, which drops every candidate whose password is empty. Hand
  # it CNPG_ADMIN_PASSWORD="" and the superuser entry it just built is discarded, leaving only
  # the application role -- the subprocess then runs the whole bootstrap unprivileged and dies
  # deep inside ownership repair with
  #
  #   ** (Postgrex.Error) ERROR 42501 (insufficient_privilege) must be owner of schema platform
  #
  # which names neither the credentials nor this test. A trust-authenticated developer
  # fixture is the usual way to end up here; CI is unaffected because its admin DSN carries a
  # password. Any password satisfies the check -- under `trust` PostgreSQL ignores the value,
  # and it exists only to keep the credential from being discarded.
  defp assert_usable_admin_password!(url) do
    if password(URI.parse(url)) in [nil, ""] do
      flunk("""
      The admin DSN has no password, so this test cannot run the bootstrap with administrator
      privileges: StartupMigrations discards passwordless admin credentials and would fall
      back to the unprivileged application role.

      Configure database.admin_password for the selected SERVICERADAR_ENV identity. The guarded
      CI lifecycle selects the srql-fixtures `ci` instance and resolves that secret before this
      module can issue any DDL.
      """)
    end
  end

  setup %{admin_opts: admin_opts} = tags do
    if tags[:skip_scratch_db] do
      :ok
    else
      # Integration shards and retries use independent BEAM VMs against the same CNPG fixture,
      # so System.unique_integer/1 alone cannot make the database name globally unique.
      suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      # The `sr_core_test_` prefix lets a later stale sweep recover residue after infrastructure
      # failure. The current heavy action still fails unless its own on_exit DROP succeeds.
      scratch_db = "sr_core_test_bootstrap_#{suffix}"

      create_database!(admin_opts, scratch_db)
      install_required_extensions!(admin_opts, scratch_db)

      on_exit(fn ->
        drop_database!(admin_opts, scratch_db)
      end)

      {:ok, scratch_db: scratch_db}
    end
  end

  test "startup applies baseline once and reruns through migration history", %{
    admin_url: admin_url,
    admin_opts: admin_opts,
    scratch_db: scratch_db,
    subprocess_ca_file: subprocess_ca_file
  } do
    first = run_startup_migrations!(admin_url, scratch_db, subprocess_ca_file)

    assert first["missing_relations"] == []
    assert first["baseline_count"] == 1
    assert first["migration_count"] > 0
    assert first["platform_object_count"] > 0
    assert first["logs_hypertable_present"] == true
    assert first["logs_severity_rollup_present"] == true

    assert first["logs_severity_rollup_columns"] == [
             "bucket",
             "service_name",
             "total_count",
             "fatal_count",
             "error_count",
             "warning_count",
             "info_count",
             "debug_count"
           ]

    assert first["auth_settings"] == %{
             "count" => 1,
             "mode" => "password_only",
             "is_enabled" => false,
             "allow_password_fallback" => true,
             "sso_auto_provision" => false
           }

    # The rows other covered migrations seed arrive the same way auth_settings does: from the
    # baseline's seed-data section, not from a migration that never runs on this path.
    assert first["seed_rows"] == %{
             "availability_settings" => 1,
             "fleet_dictionary_epochs" => 1,
             "interface_classification_rules" => 3,
             "plugin_repositories" => 1,
             "snmp_profiles" => 1
           }

    # This lane's own database is a clone of a full migration replay of the same tree, so a
    # database built from the baseline must carry the same TimescaleDB policy state.
    assert first["timescaledb_policy_state"] ==
             timescaledb_policy_state!(admin_opts, lane_database!()),
           "a database created from the baseline differs from a migration replay in " <>
             "TimescaleDB compression or policy jobs; regenerate the baseline with " <>
             "`bazel run //build/schema_baseline:generate`"

    second = run_startup_migrations!(admin_url, scratch_db, subprocess_ca_file)

    assert second["missing_relations"] == []
    assert second["baseline_count"] == 1
    assert second["migration_count"] == first["migration_count"]
    assert second["platform_object_count"] == first["platform_object_count"]
    assert second["logs_hypertable_present"] == true
    assert second["logs_severity_rollup_present"] == true
    assert second["logs_severity_rollup_columns"] == first["logs_severity_rollup_columns"]
    assert second["auth_settings"] == first["auth_settings"]
    assert second["seed_rows"] == first["seed_rows"]
    assert second["timescaledb_policy_state"] == first["timescaledb_policy_state"]
  end

  test "the migrator path baselines instead of replaying the whole history", %{
    admin_url: admin_url,
    scratch_db: scratch_db,
    subprocess_ca_file: subprocess_ca_file
  } do
    # Regression cover for issue #4151. `mix ecto.migrate` and the fixture template target used
    # to replay every migration on an empty database, including the 318 the committed baseline
    # already contains -- which is what put `20260126120000` on the path at all.
    #
    # The decisive number is how many migrations Ecto ACTUALLY applied. Counting recorded
    # versions cannot distinguish the two paths: a baselined bootstrap and a full replay both
    # end with every version in `schema_migrations`. If the wiring is reverted, applied_count
    # becomes the full on-disk count and this fails.
    metadata = SchemaBootstrap.baseline_metadata!()
    included_through = metadata["included_through"]

    on_disk =
      :serviceradar_core
      |> Application.app_dir("priv/repo/migrations")
      |> Path.join("*.exs")
      |> Path.wildcard()
      |> Enum.map(&SchemaBootstrap.migration_version_from_file/1)

    expected_applied = length(on_disk -- metadata["migration_versions"])

    # Guard the guard: if the baseline ever covered nothing, the assertion below would pass
    # trivially against a full replay.
    assert expected_applied < length(on_disk),
           "baseline covers no migrations; this test could not detect a full replay"

    result = run_migrator_bootstrap!(admin_url, scratch_db, subprocess_ca_file)

    assert result["applied_count"] == expected_applied,
           """
           the migrator path applied #{result["applied_count"]} migrations, expected \
           #{expected_applied}.

           #{length(on_disk)} migrations exist on disk and the baseline has high-water mark \
           #{included_through}. Applying all of them means the baseline bootstrap was skipped \
           and every fresh database is back to a full replay -- see issue #4151.
           """

    assert result["baseline_count"] == 1
    assert result["recorded_count"] == length(on_disk)
  end

  test "a database credited by timestamp recovers the missing relations", %{
    admin_url: admin_url,
    scratch_db: scratch_db,
    subprocess_ca_file: subprocess_ca_file
  } do
    code =
      subprocess_preamble() <>
        ~S'''
        result = ServiceRadar.TestSupport.BaselineRepairProbe.upgrade!()
        IO.puts("BOOTSTRAP_RESULT:" <> Jason.encode!(result))
        '''

    result = run_subprocess!(admin_url, scratch_db, subprocess_ca_file, code)
    assert result["missing_after"] == []
    assert result["repeated"] == []
    assert Enum.all?(result["credited"], &(&1 not in result["applied"]))

    if 20_261_228_134_000 not in SchemaBootstrap.baseline_metadata!()["migration_versions"] do
      assert 20_261_226_182_000 in result["credited"]
      assert "webhook_endpoints" in result["missing_before"]
      assert "telemetry_writer_settings" in result["missing_before"]
      assert 20_261_228_134_000 in result["applied"]
    end
  end

  @tag timeout: 600_000
  test "baseline matches an independent replay of covered migrations in seed state and TimescaleDB catalog",
       %{
         admin_url: admin_url,
         admin_opts: admin_opts,
         scratch_db: scratch_db,
         subprocess_ca_file: subprocess_ca_file
       } do
    suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    replay_db = "sr_core_test_bootstrap_replay_#{suffix}"

    create_database!(admin_opts, replay_db)
    install_required_extensions!(admin_opts, replay_db)

    on_exit(fn ->
      drop_database!(admin_opts, replay_db)
    end)

    baseline =
      run_subprocess!(
        admin_url,
        scratch_db,
        subprocess_ca_file,
        subprocess_preamble() <>
          ~S'''
          result = ServiceRadar.TestSupport.BaselineRepairProbe.apply_baseline_snapshot!()
          IO.puts("BOOTSTRAP_RESULT:" <> Jason.encode!(result))
          '''
      )

    replay =
      run_subprocess!(
        admin_url,
        replay_db,
        subprocess_ca_file,
        subprocess_preamble() <>
          ~S'''
          result = ServiceRadar.TestSupport.BaselineRepairProbe.replay_covered_snapshot!()
          IO.puts("BOOTSTRAP_RESULT:" <> Jason.encode!(result))
          '''
      )

    assert baseline["ledgers"]["schema_migrations"] != []
    assert baseline["ledgers"] == replay["ledgers"]

    assert baseline["ledgers"]["schema_migrations"] ==
             baseline["ledgers"]["ash_schema_migrations"]

    assert baseline["timescaledb_catalog"] != []
    assert baseline["timescaledb_catalog"] == replay["timescaledb_catalog"]
    assert map_size(baseline["seed_state"]) > 0
    assert baseline["seed_state"] == replay["seed_state"]
  end

  test "the migrator path records the baseline in the repo's configured ledger", %{
    admin_url: admin_url,
    scratch_db: scratch_db,
    subprocess_ca_file: subprocess_ca_file
  } do
    # Regression cover for issue #321. `mix serviceradar.db.migrate` runs under web-ng's
    # config, where `:migration_source` is `"ash_schema_migrations"`, but the baseline used
    # to record every covered version in `platform.schema_migrations` -- a table Ecto never
    # reads there. The migrator then saw zero applied versions and replayed the whole
    # baseline, dying on duplicate-table errors.
    #
    # Like the test above, the decisive number is how many migrations Ecto ACTUALLY applied:
    # with the marks in the table it reads, only the post-baseline migrations run. Counting
    # recorded versions in the wrong table could not tell the two paths apart -- which is
    # exactly how this bug hid.
    metadata = SchemaBootstrap.baseline_metadata!()
    included_through = metadata["included_through"]

    on_disk =
      :serviceradar_core
      |> Application.app_dir("priv/repo/migrations")
      |> Path.join("*.exs")
      |> Path.wildcard()
      |> Enum.map(&SchemaBootstrap.migration_version_from_file/1)

    expected_applied = length(on_disk -- metadata["migration_versions"])

    # Guard the guard: if the baseline ever covered nothing, the assertion below would pass
    # trivially against a full replay.
    assert expected_applied < length(on_disk),
           "baseline covers no migrations; this test could not detect a full replay"

    result =
      run_migrator_bootstrap_with_source!(
        admin_url,
        scratch_db,
        subprocess_ca_file,
        "ash_schema_migrations"
      )

    assert result["applied_count"] == expected_applied,
           """
           the migrator path applied #{result["applied_count"]} migrations, expected \
           #{expected_applied}.

           #{length(on_disk)} migrations exist on disk and the baseline has high-water mark \
           #{included_through}. Applying all of them means the baseline marks landed in a \
           ledger the migrator does not read and every fresh database is back to a full \
           replay -- see issue #321.
           """

    assert result["baseline_count"] == 1
    assert result["recorded_count"] == length(on_disk)
  end

  test "the re-versioned topology world migration forward-repairs an already-applied schema", %{
    admin_url: admin_url,
    scratch_db: scratch_db,
    subprocess_ca_file: subprocess_ca_file
  } do
    result = run_topology_forward_repair!(admin_url, scratch_db, subprocess_ca_file)

    # Validate branch: the re-versioned migration accepts the four existing world tables and
    # leaves the invented seeded rows untouched.
    assert result["validate_device_count"] == 3
    assert result["validate_relation_count"] == 2
    assert result["validate_label"] == "invented-site-a-ep-01"

    # Create rollback removes only the tables this version created.
    assert result["create_tables_present"] == true
    assert result["create_rollback_tables_present"] == false
    assert result["create_rollback_keeps_prior_version"] == true
    assert result["create_rollback_forgets_world_version"] == true

    # Oldest supported shape gains the snapshot indexes, nullable role, and interface
    # columns, and the invented rows survive. Rolling that adoption back keeps them.
    assert result["repaired_device_count"] == 3
    assert result["repaired_relation_count"] == 2
    assert result["repaired_label"] == "invented-site-a-ep-01"
    assert result["repaired_positions_index"] =~ "(layout_version, device_id)"
    assert result["repaired_relations_index"] =~ "(layout_version, relation_id)"
    assert result["repaired_role_nullable"] == "YES"
    assert result["repaired_interface_columns"] == 4
    assert result["repaired_null_role"] == true
    assert result["adoption_rollback_device_count"] == 3
    assert result["adoption_rollback_relation_count"] == 2
    assert result["adoption_rollback_null_role"] == true
    assert result["adoption_rollback_positions_present"] == true

    # Missing-column branch: a present-but-incomplete schema is refused, not masked.
    assert result["missing_column_error"] =~ "missing column generation"

    # Partial branch: a three-of-four schema is refused rather than masked as corruption.
    assert result["partial_error"] =~ "partially-applied"

    # Logs-index forward repair recreates the four skipped indexes and is idempotent.
    assert result["logs_index_count_after"] == 4
    assert result["logs_index_count_after_rerun"] == 4
  end

  @tag :skip_scratch_db
  test "a connect delayed past 4 s still lets ensure_app_role! succeed", %{
    admin_opts: admin_opts
  } do
    started_at = System.monotonic_time(:millisecond)

    with_delayed_tcp_proxy(admin_opts, 4_500, fn delayed_opts ->
      assert :ok = ensure_app_role!(delayed_opts)
    end)

    assert System.monotonic_time(:millisecond) - started_at >= 4_500
  end

  defp run_migrator_bootstrap!(admin_url, database, subprocess_ca_file) do
    run_subprocess!(admin_url, database, subprocess_ca_file, migrator_code())
  end

  defp run_migrator_bootstrap_with_source!(admin_url, database, subprocess_ca_file, source) do
    run_subprocess!(
      admin_url,
      database,
      subprocess_ca_file,
      migrator_code("platform.#{source}"),
      [{"SERVICERADAR_TEST_MIGRATION_SOURCE", source}]
    )
  end

  defp run_startup_migrations!(admin_url, database, subprocess_ca_file) do
    run_subprocess!(admin_url, database, subprocess_ca_file, startup_code())
  end

  defp run_topology_forward_repair!(admin_url, database, subprocess_ca_file) do
    run_subprocess!(admin_url, database, subprocess_ca_file, topology_forward_repair_code())
  end

  defp run_subprocess!(admin_url, database, subprocess_ca_file, code, extra_env \\ []) do
    env = subprocess_env(admin_url, database, subprocess_ca_file, extra_env)

    # `elixir -e`, not `mix run -e`.
    #
    # Mix needs a project: under Bazel the test runs in a sandbox that has the compiled
    # application on its code path but no mix.exs, and `mix run` aborts with
    #
    #   ** (Mix) Cannot execute "mix run" without a Mix.Project
    #
    # before it evaluates anything. Handing the parent's own code path to a plain `elixir`
    # gives the child exactly the applications this test already has loaded, which is what
    # `mix run --no-start` was being used for in the first place, and works the same under
    # `mix test` and under Bazel.
    code_paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    elixir =
      System.find_executable("elixir") ||
        flunk("elixir executable not found on PATH; cannot run the bootstrap subprocess")

    {output, status} =
      System.cmd(elixir, code_paths ++ ["-e", code],
        env: env,
        stderr_to_stdout: true,
        cd: File.cwd!()
      )

    assert status == 0, output

    output
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      if String.starts_with?(line, @result_prefix) do
        line
        |> String.replace_prefix(@result_prefix, "")
        |> Jason.decode!()
      end
    end) || flunk("bootstrap result marker not found in output:\n#{output}")
  end

  defp startup_code do
    subprocess_preamble() <>
      ~S'''
      :ok = ServiceRadar.Cluster.StartupMigrations.run!()
      ''' <>
      "timescaledb_policy_state_sql = #{inspect(@timescaledb_policy_state_sql)}\n" <>
      startup_tail()
  end

  # Everything up to and including `ServiceRadar.Repo.start_link()`. Shared by the startup path
  # above and the migrator path below so the two cannot drift in how they boot the Repo -- the
  # comments here were all earned by a specific failure and are worth having in one place.
  defp subprocess_preamble do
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
  defp migrator_code(ledger_table \\ "platform.schema_migrations") do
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

  # Drives the three forward-repair branches the re-versioned topology world migration added
  # (`20260928060000`) plus the idempotent logs-index repair (`20260928070000`), all through
  # the real `Ecto.Migrator` against the migration files themselves. The ordinary bootstrap
  # tests only ever reach the create branch on a fresh database; this is the only coverage of
  # upgrading an install that already applied the old shared-version topology schema.
  defp topology_forward_repair_code do
    subprocess_preamble() <>
      ~S'''
      migrations_path = Application.app_dir(:serviceradar_core, "priv/repo/migrations")

      :empty = ServiceRadar.Repo.SchemaBootstrap.classify(ServiceRadar.Repo)

      # Replay the migrations themselves up to the topology world migration, without the schema
      # baseline. The repair branches need a schema from BEFORE that migration, and the committed
      # baseline may already include it (it is regenerated as migrations accumulate), so applying
      # it here would leave nothing for the create rollback below to remove. On a fresh database
      # this is the create branch; every later step drives a repair branch.
      Ecto.Migrator.run(ServiceRadar.Repo, migrations_path, :up, to: 20260928060000)

      %{rows: [[create_tables_present]]} =
        ServiceRadar.Repo.query!("""
        SELECT bool_and(to_regclass(name) IS NOT NULL)
        FROM unnest(ARRAY[
          'platform.topology_world_head',
          'platform.topology_world_layouts',
          'platform.topology_world_positions',
          'platform.topology_world_relations'
        ]::text[]) AS name
        """)

      Ecto.Migrator.run(ServiceRadar.Repo, :down, step: 1)

      %{rows: [[create_rollback_tables_present]]} =
        ServiceRadar.Repo.query!("""
        SELECT COALESCE(bool_or(to_regclass(name) IS NOT NULL), false)
        FROM unnest(ARRAY[
          'platform.topology_world_head',
          'platform.topology_world_layouts',
          'platform.topology_world_positions',
          'platform.topology_world_relations'
        ]::text[]) AS name
        """)

      %{rows: [[create_rollback_keeps_prior_version]]} =
        ServiceRadar.Repo.query!("""
        SELECT EXISTS (
          SELECT 1 FROM platform.schema_migrations WHERE version = 20260927130000
        )
        """)

      %{rows: [[create_rollback_forgets_world_version]]} =
        ServiceRadar.Repo.query!("""
        SELECT NOT EXISTS (
          SELECT 1 FROM platform.schema_migrations WHERE version = 20260928060000
        )
        """)

      Ecto.Migrator.run(ServiceRadar.Repo, :up, to: 20260928060000)

      # Seed invented world rows so the validate branch can prove it preserves data.
      ServiceRadar.Repo.query!("""
      INSERT INTO platform.topology_world_layouts
        (layout_version, source_digest, node_count, relation_count)
      VALUES
        ('00000000-0000-0000-0000-000000000001', 'invented-digest-0001', 3, 2)
      """)

      ServiceRadar.Repo.query!("""
      INSERT INTO platform.topology_world_positions
        (layout_version, device_id, label, x, y, min_zoom, parent_id,
         component_id, component_z, component_x, component_y, placement_depth)
      VALUES
        ('00000000-0000-0000-0000-000000000001', 'dev-1001', 'invented-site-a-agg-01', 100, 200, 2, NULL, 'comp-1', 3, 1, 2, 1),
        ('00000000-0000-0000-0000-000000000001', 'dev-1002', 'invented-site-a-acc-01', 101, 201, 4, 'dev-1001', 'comp-1', 3, 1, 3, 2),
        ('00000000-0000-0000-0000-000000000001', 'dev-1003', 'invented-site-a-ep-01', 102, 202, 6, 'dev-1002', 'comp-1', 3, 2, 3, 3)
      """)

      ServiceRadar.Repo.query!("""
      INSERT INTO platform.topology_world_relations
        (layout_version, relation_id, source_id, target_id, evidence_class, role)
      VALUES
        ('00000000-0000-0000-0000-000000000001', 'rel-1', 'dev-1001', 'dev-1002', 'invented-transport', 'backbone'),
        ('00000000-0000-0000-0000-000000000001', 'rel-2', 'dev-1002', 'dev-1003', 'invented-access', 'access')
      """)

      ServiceRadar.Repo.query!("""
      INSERT INTO platform.topology_world_head (id, active_layout_version, generation)
      VALUES ('global', '00000000-0000-0000-0000-000000000001', 0)
      """)

      # Validate branch: re-run the re-versioned migration over the already-applied schema.
      ServiceRadar.Repo.query!("DELETE FROM platform.schema_migrations WHERE version = 20260928060000")
      Ecto.Migrator.run(ServiceRadar.Repo, :up, to: 20260928060000)

      %{rows: [[validate_device_count]]} =
        ServiceRadar.Repo.query!("SELECT count(*) FROM platform.topology_world_positions")

      %{rows: [[validate_relation_count]]} =
        ServiceRadar.Repo.query!("SELECT count(*) FROM platform.topology_world_relations")

      %{rows: [[validate_label]]} =
        ServiceRadar.Repo.query!(
          "SELECT label FROM platform.topology_world_positions WHERE device_id = 'dev-1003'"
        )

      # Oldest supported shape: required role, no interface columns, positions active
      # index on layout_version only, and no relations active index.
      ServiceRadar.Repo.query!("""
      ALTER TABLE platform.topology_world_relations
        DROP CONSTRAINT IF EXISTS topology_world_relations_interface_indices
      """)

      ServiceRadar.Repo.query!("""
      ALTER TABLE platform.topology_world_relations
        DROP COLUMN IF EXISTS source_if_index,
        DROP COLUMN IF EXISTS source_if_name,
        DROP COLUMN IF EXISTS target_if_index,
        DROP COLUMN IF EXISTS target_if_name
      """)

      ServiceRadar.Repo.query!("""
      ALTER TABLE platform.topology_world_relations
        ALTER COLUMN role SET NOT NULL
      """)

      ServiceRadar.Repo.query!("DROP INDEX IF EXISTS platform.topology_world_relations_active_idx")
      ServiceRadar.Repo.query!("DROP INDEX IF EXISTS platform.topology_world_positions_active_idx")

      ServiceRadar.Repo.query!("""
      CREATE INDEX topology_world_positions_active_idx
        ON platform.topology_world_positions (layout_version)
        WHERE active
      """)

      ServiceRadar.Repo.query!("DELETE FROM platform.schema_migrations WHERE version = 20260928060000")
      Ecto.Migrator.run(ServiceRadar.Repo, :up, to: 20260928060000)

      %{rows: [[repaired_device_count]]} =
        ServiceRadar.Repo.query!("SELECT count(*) FROM platform.topology_world_positions")

      %{rows: [[repaired_relation_count]]} =
        ServiceRadar.Repo.query!("SELECT count(*) FROM platform.topology_world_relations")

      %{rows: [[repaired_label]]} =
        ServiceRadar.Repo.query!(
          "SELECT label FROM platform.topology_world_positions WHERE device_id = 'dev-1003'"
        )

      %{rows: [[repaired_positions_index]]} =
        ServiceRadar.Repo.query!("""
        SELECT indexdef FROM pg_indexes
        WHERE schemaname = 'platform' AND indexname = 'topology_world_positions_active_idx'
        """)

      %{rows: [[repaired_relations_index]]} =
        ServiceRadar.Repo.query!("""
        SELECT indexdef FROM pg_indexes
        WHERE schemaname = 'platform' AND indexname = 'topology_world_relations_active_idx'
        """)

      %{rows: [[repaired_role_nullable]]} =
        ServiceRadar.Repo.query!("""
        SELECT is_nullable FROM information_schema.columns
        WHERE table_schema = 'platform'
          AND table_name = 'topology_world_relations'
          AND column_name = 'role'
        """)

      %{rows: [[repaired_interface_columns]]} =
        ServiceRadar.Repo.query!("""
        SELECT count(*) FROM information_schema.columns
        WHERE table_schema = 'platform'
          AND table_name = 'topology_world_relations'
          AND column_name IN (
            'source_if_index', 'source_if_name', 'target_if_index', 'target_if_name'
          )
        """)

      ServiceRadar.Repo.query!("""
      UPDATE platform.topology_world_relations
      SET role = NULL
      WHERE relation_id = 'rel-1'
      """)

      %{rows: [[repaired_null_role]]} =
        ServiceRadar.Repo.query!("""
        SELECT role IS NULL
        FROM platform.topology_world_relations
        WHERE relation_id = 'rel-1'
        """)

      Ecto.Migrator.run(ServiceRadar.Repo, :down, step: 1)

      %{rows: [[adoption_rollback_device_count]]} =
        ServiceRadar.Repo.query!("SELECT count(*) FROM platform.topology_world_positions")

      %{rows: [[adoption_rollback_relation_count]]} =
        ServiceRadar.Repo.query!("SELECT count(*) FROM platform.topology_world_relations")

      %{rows: [[adoption_rollback_null_role]]} =
        ServiceRadar.Repo.query!("""
        SELECT role IS NULL
        FROM platform.topology_world_relations
        WHERE relation_id = 'rel-1'
        """)

      %{rows: [[adoption_rollback_positions_present]]} =
        ServiceRadar.Repo.query!(
          "SELECT to_regclass('platform.topology_world_positions') IS NOT NULL"
        )

      # Logs-index forward repair: drop the four indexes the shared ledger entry skipped,
      # then let the repair migration recreate them twice to prove idempotency.
      Enum.each(
        ~w(idx_logs_severity_lower_timestamp idx_logs_severity_number_timestamp idx_logs_source_timestamp idx_logs_source_ip_timestamp),
        fn index ->
          ServiceRadar.Repo.query!("DROP INDEX IF EXISTS platform." <> index)
        end
      )

      Ecto.Migrator.run(ServiceRadar.Repo, :up, to: 20260928070000)

      %{rows: [[logs_index_count_after]]} =
        ServiceRadar.Repo.query!("""
        SELECT count(*)
        FROM pg_indexes
        WHERE schemaname = 'platform'
          AND tablename = 'logs'
          AND indexname IN ('idx_logs_severity_lower_timestamp', 'idx_logs_severity_number_timestamp', 'idx_logs_source_timestamp', 'idx_logs_source_ip_timestamp')
        """)

      ServiceRadar.Repo.query!("DELETE FROM platform.schema_migrations WHERE version = 20260928070000")
      Ecto.Migrator.run(ServiceRadar.Repo, :up, to: 20260928070000)

      %{rows: [[logs_index_count_after_rerun]]} =
        ServiceRadar.Repo.query!("""
        SELECT count(*)
        FROM pg_indexes
        WHERE schemaname = 'platform'
          AND tablename = 'logs'
          AND indexname IN ('idx_logs_severity_lower_timestamp', 'idx_logs_severity_number_timestamp', 'idx_logs_source_timestamp', 'idx_logs_source_ip_timestamp')
        """)

      # Missing-column branch: a present table missing a required column is refused
      # rather than silently left half-validated.
      ServiceRadar.Repo.query!("ALTER TABLE platform.topology_world_head DROP COLUMN generation")
      ServiceRadar.Repo.query!("DELETE FROM platform.schema_migrations WHERE version = 20260928060000")

      missing_column_error =
        try do
          Ecto.Migrator.run(ServiceRadar.Repo, :up, to: 20260928060000)
          "NO_RAISE"
        rescue
          error in RuntimeError -> Exception.message(error)
        end

      # Partial branch: drop one of the four world tables and re-run the migration; it must
      # refuse rather than mask the corruption.
      ServiceRadar.Repo.query!("DROP TABLE platform.topology_world_head")
      ServiceRadar.Repo.query!("DELETE FROM platform.schema_migrations WHERE version = 20260928060000")

      partial_error =
        try do
          Ecto.Migrator.run(ServiceRadar.Repo, :up, to: 20260928060000)
          "NO_RAISE"
        rescue
          error in RuntimeError -> Exception.message(error)
        end

      IO.puts("BOOTSTRAP_RESULT:" <> Jason.encode!(%{
        create_tables_present: create_tables_present,
        create_rollback_tables_present: create_rollback_tables_present,
        create_rollback_keeps_prior_version: create_rollback_keeps_prior_version,
        create_rollback_forgets_world_version: create_rollback_forgets_world_version,
        validate_device_count: validate_device_count,
        validate_relation_count: validate_relation_count,
        validate_label: validate_label,
        repaired_device_count: repaired_device_count,
        repaired_relation_count: repaired_relation_count,
        repaired_label: repaired_label,
        repaired_positions_index: repaired_positions_index,
        repaired_relations_index: repaired_relations_index,
        repaired_role_nullable: repaired_role_nullable,
        repaired_interface_columns: repaired_interface_columns,
        repaired_null_role: repaired_null_role,
        adoption_rollback_device_count: adoption_rollback_device_count,
        adoption_rollback_relation_count: adoption_rollback_relation_count,
        adoption_rollback_null_role: adoption_rollback_null_role,
        adoption_rollback_positions_present: adoption_rollback_positions_present,
        logs_index_count_after: logs_index_count_after,
        logs_index_count_after_rerun: logs_index_count_after_rerun,
        missing_column_error: missing_column_error,
        partial_error: partial_error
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

  defp timescaledb_policy_state!(admin_opts, database) do
    admin_opts
    |> Keyword.put(:database, database)
    |> with_admin_connection!(fn conn ->
      %{rows: [[state]]} =
        Postgrex.query!(conn, @timescaledb_policy_state_sql, [], timeout: @admin_query_timeout)

      state
    end)
  end

  # The database this lane's tests run against: a clone of the schema generation the fixture
  # lifecycle built by replaying every migration in this tree.
  defp lane_database! do
    repo = Application.get_env(:serviceradar_core, ServiceRadar.Repo, [])

    case repo[:url] do
      url when is_binary(url) and url != "" -> database_name(URI.parse(url))
      _ -> Keyword.fetch!(repo, :database)
    end
  end

  defp subprocess_env(admin_url, database, subprocess_ca_file, extra_env \\ []) do
    uri = URI.parse(admin_url)
    # Same resolution as the parent's connection, and as ServiceRadar.Repo's. The subprocess
    # boots the real Repo, so handing it a mode the parent did not use would have it fail the
    # handshake against a fixture the parent just connected to.
    sslmode = sslmode(uri)
    tls_server_name = tls_server_name(uri)
    app_user = "serviceradar_bootstrap_test"
    app_password = "serviceradar_bootstrap_test"

    Enum.reject(
      [
        {"MIX_ENV", "test"},
        {"SERVICERADAR_TEST_DATABASE_URL", database_url(admin_url, database)},
        {"SERVICERADAR_TEST_DATABASE_POOL_SIZE", "2"},
        {"CNPG_HOST", uri.host || "localhost"},
        {"CNPG_PORT", Integer.to_string(uri.port || 5432)},
        {"CNPG_DATABASE", database},
        {"CNPG_USERNAME", username(uri)},
        {"CNPG_PASSWORD", password(uri)},
        {"CNPG_ADMIN_USERNAME", username(uri)},
        {"CNPG_ADMIN_PASSWORD", password(uri)},
        {"CNPG_APP_USER", app_user},
        {"CNPG_APP_PASSWORD", app_password},
        {"CNPG_SSL_MODE", sslmode},
        {"SERVICERADAR_TEST_DATABASE_SERVER_NAME", tls_server_name},
        {"SRQL_TEST_DATABASE_SERVER_NAME", tls_server_name},
        {"CNPG_TLS_SERVER_NAME", tls_server_name},
        # The CONTENT form, alongside the paths below. System.cmd merges `env:` with the
        # parent environment so this would be inherited anyway, but every other credential
        # here is passed explicitly and the child must not depend on implicit inheritance or
        # on a caller-owned path. Leaving the child's only CA implicit is how it can end up
        # with CNPG_SSL_MODE=verify-full and nothing to verify against.
        {"SERVICERADAR_TEST_DATABASE_CA_CERT", ca_pem()},
        {"SERVICERADAR_TEST_DATABASE_CA_CERT_FILE", subprocess_ca_file},
        {"SERVICERADAR_TEST_DATABASE_CERT", cert_file()},
        {"SERVICERADAR_TEST_DATABASE_KEY", key_file()},
        {"SRQL_TEST_DATABASE_CA_CERT", ca_pem()},
        {"SRQL_TEST_DATABASE_CA_CERT_FILE", subprocess_ca_file},
        {"SRQL_TEST_DATABASE_CERT", cert_file()},
        {"SRQL_TEST_DATABASE_KEY", key_file()},
        {"CNPG_CERT_FILE", cert_file()},
        {"CNPG_KEY_FILE", key_file()},
        {"CNPG_CA_FILE", subprocess_ca_file},
        {"PGSSLROOTCERT", subprocess_ca_file}
      ] ++ extra_env,
      fn {_key, value} -> value in [nil, ""] end
    )
  end

  # The guarded Bazel lifecycle transports the fixture CA as PEM content because paths on the
  # workflow runner are not portable action inputs. The bootstrap child is intentionally a
  # plain `elixir` process, however, and production StartupMigrations accepts its admin CA via
  # CNPG_CA_FILE. Materialize the public CA once inside this test's private process sandbox so
  # both contracts remain honest; setup_all removes the file even when the assertion fails.
  defp subprocess_ca_file do
    case ca_file() do
      path when is_binary(path) and path != "" ->
        {path, false}

      _ ->
        case ca_pem() do
          pem when is_binary(pem) and pem != "" ->
            path =
              Path.join(
                System.tmp_dir!(),
                "serviceradar-bootstrap-ca-#{System.pid()}-#{System.unique_integer([:positive, :monotonic])}.pem"
              )

            try do
              File.open!(path, [:write, :exclusive, :binary], fn file ->
                # Create an empty file first and restrict it before any certificate bytes are
                # written. If chmod or writing fails, the rescue below removes any residue.
                File.chmod!(path, 0o600)
                :ok = IO.binwrite(file, pem)
              end)
            rescue
              error ->
                _ = File.rm(path)
                reraise error, __STACKTRACE__
            end

            {path, true}

          _ ->
            {nil, false}
        end
    end
  end

  defp ca_file do
    System.get_env("SERVICERADAR_TEST_DATABASE_CA_CERT_FILE") ||
      System.get_env("SRQL_TEST_DATABASE_CA_CERT_FILE") ||
      System.get_env("CNPG_CA_FILE") ||
      System.get_env("PGSSLROOTCERT")
  end

  defp cert_file do
    System.get_env("SERVICERADAR_TEST_DATABASE_CERT") ||
      System.get_env("SRQL_TEST_DATABASE_CERT") ||
      System.get_env("CNPG_CERT_FILE") ||
      cert_dir_file("workstation.pem")
  end

  defp key_file do
    System.get_env("SERVICERADAR_TEST_DATABASE_KEY") ||
      System.get_env("SRQL_TEST_DATABASE_KEY") ||
      System.get_env("CNPG_KEY_FILE") ||
      cert_dir_file("workstation-key.pem")
  end

  defp cert_dir_file(file) do
    case System.get_env("CNPG_CERT_DIR") do
      value when value in [nil, ""] -> nil
      dir -> Path.join(dir, file)
    end
  end

  defp database_url(url, database) do
    url
    |> URI.parse()
    |> Map.put(:path, "/" <> database)
    |> URI.to_string()
  end

  defp postgres_opts(url) do
    uri = URI.parse(url)

    [
      hostname: uri.host || "localhost",
      port: uri.port || 5432,
      username: username(uri),
      password: password(uri),
      database: database_name(uri),
      ssl: ssl_opts(sslmode(uri), tls_server_name(uri))
    ]
  end

  defp tls_server_name(uri) do
    System.get_env("SERVICERADAR_TEST_DATABASE_SERVER_NAME") ||
      System.get_env("SRQL_TEST_DATABASE_SERVER_NAME") ||
      System.get_env("CNPG_TLS_SERVER_NAME") ||
      uri.host ||
      "localhost"
  end

  # Resolved exactly the way config/test.exs resolves it for ServiceRadar.Repo, which is what
  # every other database-backed test in this suite connects through.
  #
  # This used to read `query["sslmode"] || CNPG_SSL_MODE || "require"`, which differed from the
  # Repo in two ways: it ignored SERVICERADAR_TEST_DATABASE_SSLMODE and
  # SRQL_TEST_DATABASE_SSLMODE, and it defaulted to "require" where the Repo defaults to no
  # TLS at all. Against a plaintext fixture that made this one test demand TLS while every
  # other test connected happily, and the failure surfaced as
  #
  #   ** (DBConnection.ConnectionError) connection not available and request was dropped from
  #      queue after 4000ms
  #
  # which reads like pool exhaustion rather than a handshake that never completes.
  #
  # Checked-in Forgejo and BuildBuddy setup is unaffected: it normalizes both fixture DSNs and
  # CNPG_SSL_MODE to "verify-full" and supplies the certificate server name. This compatibility
  # fallback is only reached by an unnormalized local caller that sets no explicit mode.
  defp sslmode(%URI{} = uri) do
    from_url =
      uri.query
      |> Kernel.||("")
      |> URI.decode_query()
      |> Map.get("sslmode")

    mode =
      from_url ||
        System.get_env("SERVICERADAR_TEST_DATABASE_SSLMODE") ||
        System.get_env("SRQL_TEST_DATABASE_SSLMODE") ||
        System.get_env("CNPG_SSL_MODE")

    case mode do
      nil -> default_sslmode()
      value -> String.downcase(value)
    end
  end

  # Nothing named a mode. If a CA was supplied then TLS was intended, and defaulting to
  # "disable" here connects in plaintext to a fixture that refuses it:
  #
  #   FATAL 28000 no pg_hba.conf entry for host "...", user "srql_hydra", ..., no encryption
  #
  # which surfaces as `connection not available ... dropped from queue after 4000ms`, because
  # Postgrex retries the failed connect behind the scenes and the first query dies on the pool
  # queue rather than on the connect. Reproduced against a TLS-only local fixture.
  #
  # This mirrors config/test.exs, where the presence of a CA enables `:ssl` on its own. An
  # explicit sslmode still wins: the case above only reaches here when nothing set one.
  #
  # "require" rather than an inferred verifying mode also matches the Repo: with no mode named,
  # it turns TLS on without inventing a hostname contract. Canonical fixture callers explicitly
  # use verify-full and pass the service DNS name separately, including for NodePort addresses.
  defp default_sslmode do
    if present?(ca_pem()) or present?(ca_file()), do: "require", else: "disable"
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp username(%URI{userinfo: nil}), do: System.get_env("CNPG_USERNAME") || "postgres"

  defp username(%URI{userinfo: userinfo}) do
    userinfo
    |> String.split(":", parts: 2)
    |> hd()
    |> URI.decode_www_form()
  end

  defp password(%URI{userinfo: nil}), do: System.get_env("CNPG_PASSWORD") || ""

  defp password(%URI{userinfo: userinfo}) do
    case String.split(userinfo, ":", parts: 2) do
      [_user, password] -> URI.decode_www_form(password)
      [_user] -> ""
    end
  end

  defp database_name(%URI{path: nil}), do: "postgres"
  defp database_name(%URI{path: ""}), do: "postgres"
  defp database_name(%URI{path: "/" <> database}), do: database

  defp ssl_opts("disable", _host), do: false
  defp ssl_opts("allow", _host), do: false
  defp ssl_opts("prefer", _host), do: false

  defp ssl_opts(mode, host) do
    verify = if mode in ["verify-ca", "verify-full"], do: :verify_peer, else: :verify_none

    []
    |> Keyword.put(:verify, verify)
    |> put_ca()
    |> maybe_put(:certfile, cert_file())
    |> maybe_put(:keyfile, key_file())
    |> maybe_put(:server_name_indication, host && to_charlist(host))
  end

  # `:cacerts` (the decoded certificate) wins over `:cacertfile` (a path), mirroring
  # config/test.exs. Never both -- :ssl rejects the combination.
  #
  # The content form survives process and Bazel sandbox boundaries without depending on a
  # caller-owned path. //:buildbuddy_setup_fixture_env exports the fixture CA as PEM CONTENT
  # in SRQL_TEST_DATABASE_CA_CERT; the child also receives a private materialized file for
  # consumers that require a path.
  #
  # Without this, a DSN carrying sslmode=verify-full produced `verify: :verify_peer` with NO
  # certificate to verify against. The handshake then never completes, Postgrex keeps retrying
  # behind the scenes, and the first query dies on the pool queue instead:
  #
  #   ** (DBConnection.ConnectionError) connection not available and request was dropped
  #      from queue after 4000ms
  #
  # which is exactly the misleading shape the sslmode/0 comment above warns about. The note
  # there that "CI is unaffected either way" was true only of the Forgejo tier, which runs
  # scripts/ci/configure-srql-fixture.sh and does export the file paths.
  defp put_ca(opts) do
    case ca_certs() do
      [_ | _] = certs -> Keyword.put(opts, :cacerts, certs)
      _ -> maybe_put(opts, :cacertfile, ca_file())
    end
  end

  defp ca_pem do
    System.get_env("SERVICERADAR_TEST_DATABASE_CA_CERT") ||
      System.get_env("SRQL_TEST_DATABASE_CA_CERT")
  end

  defp ca_certs do
    pem = ca_pem()

    if is_binary(pem) and String.trim(pem) != "" do
      pem
      |> :public_key.pem_decode()
      |> Enum.filter(&match?({:Certificate, _der, _cipher}, &1))
      |> Enum.map(fn {:Certificate, der, _cipher} -> der end)
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, _key, ""), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp create_database!(admin_opts, database) do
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

  defp install_required_extensions!(admin_opts, database) do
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

  defp ensure_app_role!(admin_opts) do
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

  defp drop_database!(admin_opts, database) do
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

  defp with_delayed_tcp_proxy(admin_opts, delay_ms, fun) do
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
