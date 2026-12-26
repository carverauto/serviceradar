defmodule ServiceRadar.Repo.Migrations.CreateTelemetryWriterDbRole do
  @moduledoc """
  Creates the least-privilege CNPG database role `serviceradar_telemetry_writer`
  for `serviceradar-telemetry-writer` (add-rust-telemetry-writer task 6.9).

  The role receives `SELECT` and `INSERT` only on append-only telemetry tables
  under `platform` plus `CONNECT` and `TEMPORARY` on the current database (for
  `pg_temp` staging tables used by binary `COPY` with `ON CONFLICT DO NOTHING`).
  It is never granted access to Ash control-plane tables.

  Role DDL needs `SUPERUSER` or `CREATEROLE`, which the migration user lacks
  on a default CNPG cluster, so the role is created only where this connection
  may; elsewhere CNPG `managed.roles` owns it. Every grant is guarded on the
  role existing, so this migration never aborts the run. Rolling back revokes
  the grants and leaves the role to whoever owns it.
  """

  use Ecto.Migration

  @role "serviceradar_telemetry_writer"
  @schema "platform"
  @telemetry_tables [
    "logs",
    "ocsf_events",
    "timeseries_metrics",
    "otel_metrics",
    "otel_metric_points",
    "otel_traces",
    "rum_beacons",
    "device_availability_transitions",
    "bmp_routing_events",
    "mtr_traces",
    "mtr_hops"
  ]

  def role_name, do: @role
  def telemetry_tables, do: @telemetry_tables

  def up do
    execute("""
    DO $$
    DECLARE
      may_manage_roles boolean;
    BEGIN
      SELECT rolsuper OR rolcreaterole
      INTO may_manage_roles
      FROM pg_roles
      WHERE rolname = current_user;

      IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{@role}') THEN
        IF may_manage_roles THEN
          CREATE ROLE #{@role} NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE;
        ELSE
          RAISE NOTICE
            'Skipping % role: % lacks CREATEROLE. CNPG managed.roles creates it '
            'where the telemetry writer is deployed; re-run migrations afterwards '
            'to attach the grants.',
            '#{@role}', current_user;
        END IF;
      END IF;
    END $$;
    """)

    execute(
      if_role_exists("""
      EXECUTE format('GRANT CONNECT ON DATABASE %I TO %I', current_database(), '#{@role}');
      EXECUTE format('GRANT TEMPORARY ON DATABASE %I TO %I', current_database(), '#{@role}');
      EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', '#{@schema}', '#{@role}');
      """)
    )

    execute(if_role_exists(table_grants("GRANT SELECT, INSERT", "TO")))
  end

  def down do
    execute(if_role_exists(table_grants("REVOKE SELECT, INSERT", "FROM")))

    execute(
      if_role_exists("""
      EXECUTE format('REVOKE USAGE ON SCHEMA %I FROM %I', '#{@schema}', '#{@role}');
      EXECUTE format('REVOKE TEMPORARY ON DATABASE %I FROM %I', current_database(), '#{@role}');
      EXECUTE format('REVOKE CONNECT ON DATABASE %I FROM %I', current_database(), '#{@role}');
      """)
    )
  end

  defp table_grants(verb, preposition) do
    table_array = Enum.map_join(@telemetry_tables, ", ", fn name -> "'#{name}'" end)

    """
    DECLARE
      tbl text;
    BEGIN
      FOREACH tbl IN ARRAY ARRAY[#{table_array}]
      LOOP
        IF to_regclass(format('%I.%I', '#{@schema}', tbl)) IS NOT NULL THEN
          EXECUTE format(
            '#{verb} ON TABLE %I.%I #{preposition} %I',
            '#{@schema}', tbl, '#{@role}'
          );
        END IF;
      END LOOP;
    END;
    """
  end

  defp if_role_exists(body) do
    """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{@role}') THEN
        #{body}
      END IF;
    END $$;
    """
  end
end
