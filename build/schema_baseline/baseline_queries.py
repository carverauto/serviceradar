# Copyright 2026 Carver Automation Corporation.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.


"""SQL for extracting replayable seed data, hypertables and TimescaleDB jobs."""

# Tables whose rows are not seed data. The migration ledgers and the baseline record are
# written by the bootstrap itself. Oban jobs that migrations enqueue are upgrade work over rows
# an existing database already holds; a database the baseline creates holds none.
SEED_DATA_EXCLUDED_TABLES = (
    "schema_migrations",
    "ash_schema_migrations",
    "serviceradar_schema_baselines",
    "oban_jobs",
    "oban_peers",
    "oban_producers",
)

# TimescaleDB creates these jobs itself, for every database that loads the extension.
EXTENSION_OWNED_JOBS = ("policy_telemetry", "policy_job_stat_history_retention")
REPRODUCED_JOBS = (
    "policy_refresh_continuous_aggregate",
    "policy_compression",
    "policy_retention",
)

TIMESCALEDB_SCHEMA_SQL = (
    "(SELECT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace "
    "WHERE e.extname = 'timescaledb')"
)

HYPERTABLE_SQL = f"""
SELECT format(
  'SELECT %I.create_hypertable(%L, %L, chunk_time_interval => %L::interval, migrate_data => true, if_not_exists => true);',
  {TIMESCALEDB_SCHEMA_SQL},
  h.hypertable_schema || '.' || h.hypertable_name,
  d.column_name,
  d.time_interval::text
)
FROM timescaledb_information.hypertables h
JOIN timescaledb_information.dimensions d
  ON d.hypertable_schema = h.hypertable_schema AND d.hypertable_name = h.hypertable_name
  AND d.dimension_number = 1
ORDER BY h.hypertable_name
"""

# pg_dump already emitted every cagg's outer name as a plain CREATE VIEW and its three internal
# objects (the materialization table plus the `_direct_view_NN`/`_partial_view_NN` pair) as
# plain CREATE TABLE/CREATE VIEW. Drop every such orphaned set BEFORE creating any real
# continuous aggregate: TimescaleDB names each new materialization table in creation order, which
# does not match the source database's numbering, so an orphan of a later cagg can collide with
# the name TimescaleDB picks for an earlier one.
CAGG_DROPS_SQL = """
SELECT format(
  'DROP VIEW IF EXISTS %I.%I CASCADE; DROP VIEW IF EXISTS %I.%I CASCADE; DROP VIEW IF EXISTS %I.%I CASCADE; DROP TABLE IF EXISTS %I.%I CASCADE;',
  view_schema, view_name,
  materialization_hypertable_schema, regexp_replace(materialization_hypertable_name, '_materialized_hypertable_', '_direct_view_'),
  materialization_hypertable_schema, regexp_replace(materialization_hypertable_name, '_materialized_hypertable_', '_partial_view_'),
  materialization_hypertable_schema, materialization_hypertable_name
)
FROM timescaledb_information.continuous_aggregates
ORDER BY view_name
"""

# No IF NOT EXISTS: TimescaleDB's continuous-aggregate DDL hook silently falls back to a plain,
# unregistered view when it is present. This only ever runs into a fresh, empty database.
CAGG_CREATES_SQL = r"""
WITH RECURSIVE cagg_depth AS (
  SELECT c.view_schema, c.view_name, c.hypertable_schema, c.hypertable_name,
         c.materialization_hypertable_schema, c.materialization_hypertable_name,
         c.view_definition, 0 AS depth
  FROM timescaledb_information.continuous_aggregates c
  WHERE c.hypertable_schema <> '_timescaledb_internal'
  UNION ALL
  SELECT c.view_schema, c.view_name, c.hypertable_schema, c.hypertable_name,
         c.materialization_hypertable_schema, c.materialization_hypertable_name,
         c.view_definition, cd.depth + 1
  FROM timescaledb_information.continuous_aggregates c
  JOIN cagg_depth cd
    ON c.hypertable_schema = cd.materialization_hypertable_schema
   AND c.hypertable_name = cd.materialization_hypertable_name
)
SELECT format(
  'CREATE MATERIALIZED VIEW %I.%I WITH (timescaledb.continuous) AS %s WITH NO DATA;',
  view_schema, view_name, regexp_replace(view_definition, ';\s*$', '')
)
FROM cagg_depth
ORDER BY depth, view_name
"""

CAGG_REFRESH_POLICIES_SQL = """
SELECT format(
  'SELECT add_continuous_aggregate_policy(%L, start_offset => %L::interval, end_offset => %L::interval, schedule_interval => %L::interval, if_not_exists => true);',
  c.view_schema || '.' || c.view_name,
  j.config->>'start_offset',
  j.config->>'end_offset',
  j.schedule_interval::text
)
FROM timescaledb_information.continuous_aggregates c
JOIN timescaledb_information.jobs j
  ON j.hypertable_schema = c.view_schema AND j.hypertable_name = c.view_name
WHERE j.proc_name = 'policy_refresh_continuous_aggregate'
ORDER BY c.view_name
"""

UNSUPPORTED_TIMESCALEDB_STATE_SQL = f"""
SELECT 'job ' || proc_schema || '.' || proc_name || ' on ' || coalesce(hypertable_name, '(none)')
FROM timescaledb_information.jobs
WHERE proc_name NOT IN ({", ".join(f"'{p}'" for p in EXTENSION_OWNED_JOBS + REPRODUCED_JOBS)})
UNION ALL
SELECT 'compression on continuous aggregate ' || view_name
FROM timescaledb_information.continuous_aggregates
WHERE compression_enabled
UNION ALL
SELECT 'compression option on ' || hypertable::text || ': '
       || concat_ws(', ',
            CASE WHEN index IS NOT NULL THEN 'index=' || index::text END,
            CASE WHEN compress_interval_length IS NOT NULL
                 THEN 'compress_interval_length=' || compress_interval_length END)
FROM timescaledb_information.hypertable_compression_settings
WHERE index IS NOT NULL OR compress_interval_length IS NOT NULL
UNION ALL
SELECT 'policy option on ' || coalesce(hypertable_name, '(none)') || ': ' || key
FROM timescaledb_information.jobs, jsonb_object_keys(config) AS key
WHERE (proc_name = 'policy_compression' AND key NOT IN ('hypertable_id', 'compress_after'))
   OR (proc_name = 'policy_retention' AND key NOT IN ('hypertable_id', 'drop_after'))
ORDER BY 1
"""

COMPRESSION_SETTINGS_SQL = """
SELECT format(
  'ALTER TABLE %I.%I SET (timescaledb.compress, timescaledb.compress_segmentby = %L, timescaledb.compress_orderby = %L);',
  h.hypertable_schema,
  h.hypertable_name,
  coalesce(s.segmentby, ''),
  coalesce(s.orderby, '')
)
FROM timescaledb_information.hypertable_compression_settings s
JOIN timescaledb_information.hypertables h
  ON format('%I.%I', h.hypertable_schema, h.hypertable_name)::regclass = s.hypertable
WHERE h.compression_enabled
ORDER BY h.hypertable_name
"""

POLICY_JOBS_SQL = f"""
SELECT format(
  CASE j.proc_name
    WHEN 'policy_compression' THEN
      'SELECT %I.add_compression_policy(%L, compress_after => %L::interval, schedule_interval => %L::interval, if_not_exists => true);'
    ELSE
      'SELECT %I.add_retention_policy(%L, drop_after => %L::interval, schedule_interval => %L::interval, if_not_exists => true);'
  END,
  {TIMESCALEDB_SCHEMA_SQL},
  j.hypertable_schema || '.' || j.hypertable_name,
  coalesce(j.config->>'compress_after', j.config->>'drop_after'),
  j.schedule_interval::text
)
FROM timescaledb_information.jobs j
WHERE j.proc_name IN ('policy_compression', 'policy_retention')
ORDER BY j.proc_name, j.hypertable_name
"""

# One INSERT per row, in foreign-key order. Values that belong to the moment of installation are
# not copied from the replay: columns whose default is not immutable (ids from gen_random_uuid()
# or a sequence, now() timestamps, a dictionary epoch) are left out so the default runs, and a
# timestamp a migration set to the time it ran (a watermark, `inserted_at`) is written as now().
# A timestamp counts as such when it falls after the replay began, less a day of margin.
# Generated and identity columns are left out because the database computes them. User
# triggers are disabled around each table's rows: whatever a trigger wrote during the replay is
# already captured as rows of its own table, and firing it again would write it twice.
SEED_DATA_SQL = f"""
CREATE FUNCTION pg_temp.baseline_seed_tables()
RETURNS TABLE (rel oid, schema_name name, table_name name, fk_depth integer)
LANGUAGE sql AS $fn$
  WITH RECURSIVE candidates AS (
    SELECT c.oid, n.nspname, c.relname
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'platform'
      AND c.relkind IN ('r', 'p')
      AND NOT c.relispartition
      AND c.relname NOT IN ({", ".join(f"'{t}'" for t in SEED_DATA_EXCLUDED_TABLES)})
      AND NOT EXISTS (
        SELECT 1 FROM pg_depend d
        WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e'
      )
  ),
  edges AS (
    SELECT DISTINCT con.conrelid, con.confrelid
    FROM pg_constraint con
    JOIN candidates c1 ON c1.oid = con.conrelid
    JOIN candidates c2 ON c2.oid = con.confrelid
    WHERE con.contype = 'f' AND con.conrelid <> con.confrelid
  ),
  depth AS (
    SELECT oid, 0 AS d FROM candidates
    UNION
    SELECT edges.conrelid, depth.d + 1
    FROM depth
    JOIN edges ON edges.confrelid = depth.oid
    WHERE depth.d < 32
  )
  SELECT candidates.oid, nspname, relname, max(depth.d)
  FROM candidates JOIN depth USING (oid)
  GROUP BY candidates.oid, nspname, relname
$fn$;

CREATE FUNCTION pg_temp.baseline_seed_columns(rel oid)
RETURNS text[]
LANGUAGE sql AS $fn$
  SELECT array_agg(a.attname::text ORDER BY a.attnum)
  FROM pg_attribute a
  LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
  WHERE a.attrelid = rel
    AND a.attnum > 0
    AND NOT a.attisdropped
    AND a.attgenerated = ''
    AND a.attidentity = ''
    AND NOT (
      ad.oid IS NOT NULL AND (
        ad.adbin::text LIKE '%SQLVALUEFUNCTION%'
        OR EXISTS (
          SELECT 1
          FROM regexp_matches(ad.adbin::text, ':(?:funcid|opfuncid) (\\d+)', 'g') AS m(f)
          JOIN pg_proc p ON p.oid = m.f[1]::oid
          WHERE p.provolatile <> 'i'
        )
      )
    )
$fn$;

CREATE FUNCTION pg_temp.baseline_seed_statements()
RETURNS SETOF text
LANGUAGE plpgsql AS $fn$
DECLARE
  t record;
  cols text[];
  has_rows boolean;
  qualified text;
  -- schema_migrations.inserted_at is written in UTC as each migration runs.
  replay_began timestamp := (SELECT min(inserted_at) FROM platform.schema_migrations) - interval '1 day';
BEGIN
  FOR t IN
    SELECT * FROM pg_temp.baseline_seed_tables() ORDER BY fk_depth, schema_name, table_name
  LOOP
    qualified := format('%I.%I', t.schema_name, t.table_name);
    EXECUTE format('SELECT EXISTS (SELECT 1 FROM %s)', qualified) INTO has_rows;
    CONTINUE WHEN NOT has_rows;

    cols := pg_temp.baseline_seed_columns(t.rel);
    RETURN NEXT format('ALTER TABLE %s DISABLE TRIGGER USER;', qualified);
    RETURN QUERY EXECUTE format(
      'SELECT stmt FROM (SELECT %L || concat_ws(%L, %s) || %L AS stmt FROM %s AS t) AS s ORDER BY stmt',
      format('INSERT INTO %s (%s) VALUES (', qualified,
             (SELECT string_agg(quote_ident(c), ', ') FROM unnest(cols) AS c)),
      ', ',
      (SELECT string_agg(
         CASE a.atttypid
           WHEN 'timestamp'::regtype THEN format(
             'CASE WHEN t.%I >= %L::timestamp THEN %L ELSE quote_nullable(t.%I) END',
             c, replay_began, '(now() AT TIME ZONE ''utc'')', c)
           WHEN 'timestamptz'::regtype THEN format(
             'CASE WHEN t.%I >= (%L::timestamp AT TIME ZONE ''UTC'') THEN %L ELSE quote_nullable(t.%I) END',
             c, replay_began, 'now()', c)
           ELSE format('quote_nullable(t.%I)', c)
         END, ', ' ORDER BY ord)
       FROM unnest(cols) WITH ORDINALITY AS u(c, ord)
       JOIN pg_attribute a ON a.attrelid = t.rel AND a.attname = u.c),
      ');',
      qualified
    );
    RETURN NEXT format('ALTER TABLE %s ENABLE TRIGGER USER;', qualified);
  END LOOP;
END
$fn$;

SELECT * FROM pg_temp.baseline_seed_statements();
"""

# Data outside the `platform` application tables would not be reproduced. Refuse rather than
# ship a baseline that silently drops it.
UNREPRODUCED_DATA_SQL = """
CREATE FUNCTION pg_temp.unreproduced_rows()
RETURNS SETOF text
LANGUAGE plpgsql AS $fn$
DECLARE
  t record;
  has_rows boolean;
BEGIN
  FOR t IN
    SELECT n.nspname, c.relname
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition
      AND n.nspname = 'platform_graph'
    ORDER BY 1, 2
  LOOP
    EXECUTE format('SELECT EXISTS (SELECT 1 FROM %I.%I)', t.nspname, t.relname) INTO has_rows;
    IF has_rows THEN
      RETURN NEXT format('%I.%I', t.nspname, t.relname);
    END IF;
  END LOOP;
END
$fn$;

SELECT * FROM pg_temp.unreproduced_rows();
"""
