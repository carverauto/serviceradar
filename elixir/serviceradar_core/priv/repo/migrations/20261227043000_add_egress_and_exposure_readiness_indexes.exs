defmodule ServiceRadar.Repo.Migrations.AddEgressAndExposureReadinessIndexes do
  @moduledoc """
  Adds targeted partial indexes for two high-frequency production scans:

  - `platform.ocsf_devices` (`ocsf_devices_internet_egress_tag_idx`): eliminates
    full-table scans from `EgressScope.load_cnpg_candidates/0` filtering on
    `tags ->> 'internet_egress' IN ('true', '1', 'yes', 'on')`.
  - `platform.exposure_snapshot_generations` (`exposure_snapshot_generations_recovery_idx`):
    allows `ExposureReadiness` to inspect only non-complete, pending, or
    repair-bearing generations instead of scanning every historical complete row.

  All indexes are built `CONCURRENTLY` to avoid blocking writes; DDL
  transactions and migration locks are disabled accordingly.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @egress_index "ocsf_devices_internet_egress_tag_idx"
  @exposure_recovery_index "exposure_snapshot_generations_recovery_idx"

  def up do
    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@egress_index}
    ON platform.ocsf_devices (uid)
    WHERE deleted_at IS NULL
      AND (tags ->> 'internet_egress') IN ('true', '1', 'yes', 'on')
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@exposure_recovery_index}
    ON platform.exposure_snapshot_generations (id)
    WHERE status <> 'complete'
      OR (control -> 'pending') <> '{}'::jsonb
      OR jsonb_array_length(control -> 'repairs') > 0
    """)
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@exposure_recovery_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@egress_index}")
  end
end
