defmodule ServiceRadar.TelemetryWriter.DbRoleGrants do
  @moduledoc false

  alias ServiceRadar.Repo

  def ensure do
    Repo.query(
      """
      DO $$
      DECLARE
        writer constant text := 'serviceradar_telemetry_writer';
        tbl text;
      BEGIN
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = writer) THEN
          RETURN;
        END IF;

        IF NOT has_database_privilege(writer, current_database(), 'CONNECT')
           OR NOT has_database_privilege(writer, current_database(), 'TEMPORARY') THEN
          EXECUTE format('GRANT CONNECT, TEMPORARY ON DATABASE %I TO %I', current_database(), writer);
        END IF;
        IF NOT has_schema_privilege(writer, 'platform', 'USAGE') THEN
          EXECUTE format('GRANT USAGE ON SCHEMA platform TO %I', writer);
        END IF;

        FOREACH tbl IN ARRAY ARRAY[
          'logs', 'ocsf_events', 'timeseries_metrics', 'otel_metrics', 'otel_metric_points',
          'otel_traces', 'rum_beacons', 'device_availability_transitions', 'bmp_routing_events',
          'mtr_traces', 'mtr_hops'
        ] LOOP
          IF to_regclass('platform.' || tbl) IS NOT NULL AND
            (NOT has_table_privilege(writer, to_regclass('platform.' || tbl), 'SELECT')
             OR NOT has_table_privilege(writer, to_regclass('platform.' || tbl), 'INSERT')) THEN
            EXECUTE format('GRANT SELECT, INSERT ON TABLE platform.%I TO %I', tbl, writer);
          END IF;
        END LOOP;
      END $$;
      """,
      []
    )
  end
end
