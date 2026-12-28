defmodule ServiceRadar.TestSupport.BaselineRepairProbe do
  @moduledoc false

  alias ServiceRadar.Repo
  alias ServiceRadar.Repo.SchemaBootstrap

  # This is the affected December installation, independent of the baseline
  # shipped today. Its ledger incorrectly covered these late arrivals.
  @december_snapshot "0d5e66e9196dd16897d702f83a95a9bbc3bcbb46e984b4ffe571d1761cca9870"
  @included_through 20_261_226_200_000
  @omitted [
    20_261_225_190_000,
    20_261_226_000_000,
    20_261_226_010_000,
    20_261_226_020_000,
    20_261_226_030_000,
    20_261_226_160_000,
    20_261_226_182_000
  ]

  @relations ~w(deleted_device_sightings bgp_observation_receipts telemetry_writer_settings
                alerts_fire_key_unique_idx ansible_weekly_delegations webhook_endpoints
                webhook_group_times webhook_receipts)

  def missing do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT name
        FROM unnest($1::text[]) AS relation(name)
        WHERE to_regclass('platform.' || name) IS NULL
        ORDER BY name
        """,
        [@relations]
      )

    Enum.map(rows, &hd/1)
  end

  def upgrade! do
    path = Application.app_dir(:serviceradar_core, "priv/repo/migrations")
    :empty = SchemaBootstrap.classify(Repo)

    versions =
      path
      |> Path.join("*.exs")
      |> Path.wildcard()
      |> Enum.map(&SchemaBootstrap.migration_version_from_file/1)
      |> Enum.filter(&(&1 <= @included_through and &1 not in @omitted))
      |> Enum.sort()

    replay_versions!(path, versions)
    record_december_snapshot!()

    Repo.query!(
      """
      INSERT INTO platform.schema_migrations (version, inserted_at)
      SELECT version, now() FROM unnest($1::bigint[]) AS missing(version)
      """,
      [@omitted]
    )

    SchemaBootstrap.sync_migration_ledgers!(Repo)
    before = missing()
    applied = Ecto.Migrator.run(Repo, :up, all: true)
    SchemaBootstrap.sync_migration_ledgers!(Repo)
    repeated = Ecto.Migrator.run(Repo, :up, all: true)

    %{
      missing_before: before,
      missing_after: missing(),
      bgp_observation_receipts_retention: retention_policies("bgp_observation_receipts"),
      ledgers: ledger_versions(),
      applied: applied,
      repeated: repeated
    }
  end

  defp record_december_snapshot! do
    Repo.query!("""
    CREATE TABLE platform.serviceradar_schema_baselines (
      version integer NOT NULL PRIMARY KEY,
      included_through bigint NOT NULL,
      schema_sha256 text NOT NULL,
      applied_at timestamp(0) without time zone NOT NULL DEFAULT NOW()
    )
    """)

    Repo.query!(
      """
      INSERT INTO platform.serviceradar_schema_baselines (version, included_through, schema_sha256)
      VALUES (1, $1, $2)
      """,
      [@included_through, @december_snapshot]
    )
  end

  def apply_baseline_snapshot! do
    path = Application.app_dir(:serviceradar_core, "priv/repo/migrations")
    :empty = SchemaBootstrap.classify(Repo)
    :ok = SchemaBootstrap.apply_baseline!(Repo, path)
    SchemaBootstrap.sync_migration_ledgers!(Repo)
    parity_state()
  end

  def replay_covered_snapshot! do
    path = Application.app_dir(:serviceradar_core, "priv/repo/migrations")
    :empty = SchemaBootstrap.classify(Repo)
    versions = SchemaBootstrap.baseline_versions!(path, SchemaBootstrap.baseline_metadata!())
    replay_versions!(path, versions)
    parity_state()
  end

  defp replay_versions!(path, versions) do
    files = Path.wildcard(Path.join(path, "*.exs"))
    by_version = Enum.group_by(files, &SchemaBootstrap.migration_version_from_file/1)

    migrations =
      for version <- versions do
        [file] = Map.fetch!(by_version, version)

        [module] =
          for {mod, _} <- Code.compile_file(file),
              function_exported?(mod, :__migration__, 0),
              do: mod

        {version, module}
      end

    ^versions =
      Ecto.Migrator.run(Repo, migrations, :up,
        all: true,
        log: false,
        log_migrations_sql: false,
        log_migrator_sql: false
      )

    SchemaBootstrap.sync_migration_ledgers!(Repo)
  end

  defp parity_state do
    %{
      ledgers: ledger_versions(),
      timescaledb_catalog: timescaledb_catalog_state(),
      seed_state: persisted_seed_state()
    }
  end

  defp ledger_versions do
    Map.new(~w(schema_migrations ash_schema_migrations), fn table ->
      %{rows: rows} = Repo.query!("SELECT version FROM platform.#{table} ORDER BY version")
      {table, Enum.map(rows, &hd/1)}
    end)
  end

  defp retention_policies(table) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT config->>'drop_after'
        FROM timescaledb_information.jobs
        WHERE proc_name = 'policy_retention'
          AND hypertable_schema = 'platform'
          AND hypertable_name = $1
        ORDER BY job_id
        """,
        [table]
      )

    Enum.map(rows, &hd/1)
  end

  defp timescaledb_catalog_state do
    %{rows: [[entries]]} =
      Repo.query!("""
      SELECT coalesce(array_agg(entry ORDER BY entry), ARRAY[]::text[])
      FROM (
        SELECT format(
                 'hypertable %s column=%s interval=%s',
                 h.hypertable_name,
                 d.column_name,
                 d.time_interval::text
               ) AS entry
        FROM timescaledb_information.hypertables h
        JOIN timescaledb_information.dimensions d
          ON d.hypertable_schema = h.hypertable_schema
         AND d.hypertable_name = h.hypertable_name
         AND d.dimension_number = 1
        WHERE h.hypertable_schema = 'platform'
        UNION ALL
        SELECT format('cagg %s compression=%s', c.view_name, c.compression_enabled) AS entry
        FROM timescaledb_information.continuous_aggregates c
        WHERE c.view_schema = 'platform'
        UNION ALL
        SELECT format(
                 'compression %s segmentby=%s orderby=%s',
                 h.hypertable_name,
                 coalesce(s.segmentby, ''),
                 coalesce(s.orderby, '')
               ) AS entry
        FROM timescaledb_information.hypertables h
        JOIN timescaledb_information.hypertable_compression_settings s
          ON format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass = s.hypertable
        WHERE h.hypertable_schema = 'platform' AND h.compression_enabled
        UNION ALL
        SELECT format(
                 'job %s %s schedule=%s config=%s',
                 j.proc_name,
                 j.hypertable_name,
                 j.schedule_interval::text,
                 CASE j.proc_name
                   WHEN 'policy_compression' THEN
                     'compress_after=' || coalesce(j.config->>'compress_after', '')
                   WHEN 'policy_retention' THEN
                     'drop_after=' || coalesce(j.config->>'drop_after', '')
                   WHEN 'policy_refresh_continuous_aggregate' THEN
                     'start_offset=' || coalesce(j.config->>'start_offset', '') ||
                     ' end_offset=' || coalesce(j.config->>'end_offset', '')
                 END
               ) AS entry
        FROM timescaledb_information.jobs j
        WHERE j.hypertable_schema = 'platform'
          AND j.proc_name IN (
            'policy_compression',
            'policy_retention',
            'policy_refresh_continuous_aggregate'
          )
      ) AS state
      """)

    entries
  end

  defp persisted_seed_state do
    {:ok, rows} =
      Repo.transaction(
        fn ->
          Repo.query!(~S"""
          CREATE OR REPLACE FUNCTION pg_temp.baseline_seed_snapshot()
          RETURNS TABLE (qualified_table text, rows_json text)
          LANGUAGE plpgsql AS $fn$
          DECLARE
            t record;
            has_rows boolean;
            cols_expr text;
            row_list jsonb;
          BEGIN
            FOR t IN
              SELECT c.oid, n.nspname::text AS schema_name, c.relname::text AS table_name
              FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace
              WHERE n.nspname IN ('platform', 'platform_graph')
                AND c.relkind IN ('r', 'p')
                AND NOT c.relispartition
                AND NOT (
                  n.nspname = 'platform'
                  AND c.relname IN (
                    'schema_migrations',
                    'ash_schema_migrations',
                    'serviceradar_schema_baselines',
                    'oban_jobs',
                    'oban_peers',
                    'oban_producers'
                  )
                )
                AND NOT EXISTS (
                  SELECT 1 FROM pg_depend d
                  WHERE d.classid = 'pg_class'::regclass
                    AND d.objid = c.oid
                    AND d.deptype = 'e'
                )
              ORDER BY n.nspname, c.relname
            LOOP
              EXECUTE format('SELECT EXISTS (SELECT 1 FROM %I.%I)', t.schema_name, t.table_name)
                INTO has_rows;
              CONTINUE WHEN NOT has_rows;

              SELECT string_agg(
                format(
                  'jsonb_build_object(%L, %s)',
                  a.attname,
                  CASE
                    WHEN a.atttypid IN ('timestamp'::regtype, 'timestamptz'::regtype) THEN
                      format('CASE WHEN r.%I IS NULL THEN NULL::text ELSE ''<timestamp>'' END', a.attname)
                    ELSE
                      format('to_jsonb(r.%I)', a.attname)
                  END
                ),
                ' || ' ORDER BY a.attnum
              )
              INTO cols_expr
              FROM pg_attribute a
              LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
              WHERE a.attrelid = t.oid
                AND a.attnum > 0
                AND NOT a.attisdropped
                AND a.attgenerated = ''
                AND a.attidentity = ''
                AND NOT (
                  ad.oid IS NOT NULL AND (
                    ad.adbin::text LIKE '%SQLVALUEFUNCTION%'
                    OR EXISTS (
                      SELECT 1
                      FROM regexp_matches(ad.adbin::text, ':(?:funcid|opfuncid) (\d+)', 'g') AS m(f)
                      JOIN pg_proc p ON p.oid = m.f[1]::oid
                      WHERE p.provolatile <> 'i'
                    )
                  )
                );

              IF cols_expr IS NULL THEN
                EXECUTE format(
                  'SELECT coalesce(jsonb_agg(''{}''::jsonb), ''[]''::jsonb) FROM %I.%I',
                  t.schema_name,
                  t.table_name
                ) INTO row_list;
              ELSE
                EXECUTE format(
                  'SELECT coalesce(jsonb_agg(obj ORDER BY obj::text), ''[]''::jsonb) FROM (SELECT (%s) AS obj FROM %I.%I AS r) AS s',
                  cols_expr,
                  t.schema_name,
                  t.table_name
                ) INTO row_list;
              END IF;

              qualified_table := t.schema_name || '.' || t.table_name;
              rows_json := row_list::text;
              RETURN NEXT;
            END LOOP;
          END
          $fn$
          """)

          %{rows: snapshot_rows} =
            Repo.query!(
              "SELECT qualified_table, rows_json FROM pg_temp.baseline_seed_snapshot()",
              [],
              timeout: :infinity
            )

          snapshot_rows
        end,
        timeout: :infinity
      )

    Map.new(rows, fn [table, rows_json] -> {table, Jason.decode!(rows_json)} end)
  end
end
