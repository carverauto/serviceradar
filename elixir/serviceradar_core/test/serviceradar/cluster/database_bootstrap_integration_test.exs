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

  alias ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Connection
  alias ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Scratch
  alias ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Scripts
  alias ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Subprocess
  alias ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Topology
  alias ServiceRadar.DB.FixtureConfig
  alias ServiceRadar.Repo.SchemaBootstrap

  @moduletag :integration
  @moduletag :requires_app
  # 180s was enough for two bootstrap runs on a quiet fixture and left
  # almost nothing for on_exit DROP. Under eight shards that leftover
  # budget was the 57014 cancel. Give cleanup a real window.
  @moduletag timeout: 300_000

  setup_all do
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    # This target is part of the guarded fixture lifecycle. Resolve its DDL connection from the
    # same typed SERVICERADAR_ENV instance as provisioning and the suite; never accept a legacy
    # ambient admin DSN that could point the scratch CREATE/DROP at another server. Keep the secret
    # in setup state rather than compiling it into the test module as an attribute.
    admin_url = FixtureConfig.admin_url!("postgres")
    Connection.assert_usable_admin_password!(admin_url)

    {subprocess_ca_file, remove_subprocess_ca_file?} = Connection.subprocess_ca_file()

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
     admin_opts: Connection.postgres_opts(admin_url),
     subprocess_ca_file: subprocess_ca_file}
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

      Scratch.create_database!(admin_opts, scratch_db)
      Scratch.install_required_extensions!(admin_opts, scratch_db)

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
             Scratch.timescaledb_policy_state!(admin_opts, Connection.lane_database!()),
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
    on_disk = on_disk_migration_versions()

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

  @tag timeout: 600_000
  test "a database credited by timestamp recovers the missing relations", %{
    admin_url: admin_url,
    scratch_db: scratch_db,
    subprocess_ca_file: subprocess_ca_file
  } do
    code =
      ~S'''
      result = ServiceRadar.TestSupport.BaselineRepairProbe.upgrade!()
      IO.puts("BOOTSTRAP_RESULT:" <> Jason.encode!(result))
      '''

    omitted = [
      20_261_225_190_000,
      20_261_226_000_000,
      20_261_226_010_000,
      20_261_226_020_000,
      20_261_226_030_000,
      20_261_226_160_000,
      20_261_226_182_000
    ]

    expected_versions = on_disk_migration_versions()
    result = run_subprocess!(admin_url, scratch_db, subprocess_ca_file, code)

    assert result["missing_before"] == ~w(alerts_fire_key_unique_idx ansible_weekly_delegations
      bgp_observation_receipts deleted_device_sightings telemetry_writer_settings
      webhook_endpoints webhook_group_times webhook_receipts)
    assert result["missing_after"] == []
    assert result["bgp_observation_receipts_retention"] == ["7 days"]
    assert result["repeated"] == []
    assert 20_261_228_134_000 in result["applied"]
    assert Enum.all?(omitted, &(&1 not in result["applied"]))
    assert Enum.all?(omitted, &(&1 in expected_versions))
    assert 20_261_228_134_000 in expected_versions

    assert result["ledgers"] == %{
             "schema_migrations" => expected_versions,
             "ash_schema_migrations" => expected_versions
           }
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

    Scratch.create_database!(admin_opts, replay_db)
    Scratch.install_required_extensions!(admin_opts, replay_db)

    on_exit(fn ->
      drop_database!(admin_opts, replay_db)
    end)

    baseline =
      run_subprocess!(
        admin_url,
        scratch_db,
        subprocess_ca_file,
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
    on_disk = on_disk_migration_versions()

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

    Scratch.with_delayed_tcp_proxy(admin_opts, 4_500, fn delayed_opts ->
      assert :ok = Scratch.ensure_app_role!(delayed_opts)
    end)

    assert System.monotonic_time(:millisecond) - started_at >= 4_500
  end

  defp on_disk_migration_versions do
    :serviceradar_core
    |> Application.app_dir("priv/repo/migrations")
    |> Path.join("*.exs")
    |> Path.wildcard()
    |> Enum.map(&SchemaBootstrap.migration_version_from_file/1)
    |> Enum.sort()
  end

  defp drop_database!(admin_opts, database) do
    case Scratch.drop_database(admin_opts, database) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "failed to drop bootstrap scratch database #{database}: #{inspect(reason)}"
    end
  end

  defp run_migrator_bootstrap!(admin_url, database, subprocess_ca_file) do
    run_subprocess!(admin_url, database, subprocess_ca_file, Scripts.migrator_code())
  end

  defp run_migrator_bootstrap_with_source!(admin_url, database, subprocess_ca_file, source) do
    run_subprocess!(
      admin_url,
      database,
      subprocess_ca_file,
      Scripts.migrator_code("platform.#{source}"),
      [{"SERVICERADAR_TEST_MIGRATION_SOURCE", source}]
    )
  end

  defp run_startup_migrations!(admin_url, database, subprocess_ca_file) do
    run_subprocess!(admin_url, database, subprocess_ca_file, Scripts.startup_code())
  end

  defp run_topology_forward_repair!(admin_url, database, subprocess_ca_file) do
    run_subprocess!(
      admin_url,
      database,
      subprocess_ca_file,
      Topology.topology_forward_repair_code()
    )
  end

  defp run_subprocess!(admin_url, database, ca_file, code, extra_env \\ []) do
    Subprocess.run_subprocess!(
      admin_url,
      database,
      ca_file,
      subprocess_preamble() <> code,
      [{"SERVICERADAR_TEST_DATABASE_POOL_SIZE", "2"} | extra_env]
    )
  end

  # Everything up to and including `ServiceRadar.Repo.start_link()`. Shared by the startup path
  # and the migrator path so the two cannot drift in how they boot the Repo -- the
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
      |> Keyword.put(:queue_target, 5_000)
      |> Keyword.put(:queue_interval, 10_000)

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
end
