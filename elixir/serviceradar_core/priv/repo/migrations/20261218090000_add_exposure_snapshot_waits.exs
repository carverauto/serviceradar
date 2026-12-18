defmodule ServiceRadar.Repo.Migrations.AddExposureSnapshotWaits do
  @moduledoc false
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE platform.exposure_snapshot_waits (
      device_ord bigint PRIMARY KEY REFERENCES platform.exposure_reconciliation_checks(device_ord)
        ON DELETE CASCADE CHECK (device_ord > 0),
      comparison_started_at timestamp NOT NULL,
      version jsonb NOT NULL,
      due_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute(
      "CREATE INDEX exposure_snapshot_wait_due ON platform.exposure_snapshot_waits (due_at,device_ord)"
    )

    execute("""
    CREATE INDEX exposure_snapshot_generation_scope
    ON platform.exposure_snapshot_generations (((control->>'scope')::bigint), id)
    """)
  end

  def down do
    execute("""
    DO $$ BEGIN
      LOCK TABLE platform.exposure_snapshot_waits IN ACCESS EXCLUSIVE MODE;
      IF EXISTS (SELECT FROM platform.exposure_snapshot_waits) THEN
        RAISE EXCEPTION 'Hand off exposure snapshot waits before rollback';
      END IF;
      DROP TABLE platform.exposure_snapshot_waits;
    END $$
    """)

    execute("DROP INDEX platform.exposure_snapshot_generation_scope")
  end
end
