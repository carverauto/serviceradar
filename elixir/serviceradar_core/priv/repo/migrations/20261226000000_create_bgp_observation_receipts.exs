defmodule ServiceRadar.Repo.Migrations.CreateBgpObservationReceipts do
  @moduledoc """
  Tracks processed BGP observation idempotency keys so redelivered flow
  messages do not double-count `total_bytes`, `total_packets`, or `flow_count`
  in `platform.bgp_routing_info`.

  A receipt only has to outlive JetStream redelivery of the message it
  records, so the TimescaleDB hypertable keeps 7 days of receipts.
  """

  use Ecto.Migration

  @table "bgp_observation_receipts"
  @retention_interval "7 days"

  # serviceradar:allow-startup-maintenance - the table is created empty in
  # this migration immediately before it becomes a hypertable, so there are
  # no rows to process; registering the retention job is bounded metadata
  # setup and the policy is created with if_not_exists.

  def up do
    create_if_not_exists table(:bgp_observation_receipts, primary_key: false, prefix: "platform") do
      add :idempotency_key, :text, null: false, primary_key: true
      add :bucket_timestamp, :utc_datetime_usec, null: false, primary_key: true

      add :created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    execute("""
    DO $$
    DECLARE
      ts_schema text;
    BEGIN
      SELECT n.nspname
      INTO ts_schema
      FROM pg_extension e
      JOIN pg_namespace n ON n.oid = e.extnamespace
      WHERE e.extname = 'timescaledb';

      IF ts_schema IS NOT NULL THEN
        EXECUTE format(
          'SELECT %I.create_hypertable(%L::regclass, %L::name, chunk_time_interval => INTERVAL ''1 day'', if_not_exists => true)',
          ts_schema,
          'platform.#{@table}',
          'bucket_timestamp'
        );

        EXECUTE format(
          'SELECT %I.add_retention_policy(%L::regclass, INTERVAL ''#{@retention_interval}'', if_not_exists => true)',
          ts_schema,
          'platform.#{@table}'
        );
      ELSE
        RAISE NOTICE 'Skipping hypertable and retention for #{@table}: TimescaleDB not installed';
      END IF;
    END;
    $$;
    """)
  end

  def down do
    execute("""
    DO $$
    DECLARE
      ts_schema text;
    BEGIN
      SELECT n.nspname
      INTO ts_schema
      FROM pg_extension e
      JOIN pg_namespace n ON n.oid = e.extnamespace
      WHERE e.extname = 'timescaledb';

      IF ts_schema IS NOT NULL AND to_regclass('platform.#{@table}') IS NOT NULL THEN
        EXECUTE format(
          'SELECT %I.remove_retention_policy(%L::regclass, if_exists => true)',
          ts_schema,
          'platform.#{@table}'
        );
      END IF;
    END;
    $$;
    """)

    drop_if_exists table(:bgp_observation_receipts, prefix: "platform")
  end
end
