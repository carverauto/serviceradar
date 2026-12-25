defmodule ServiceRadar.Repo.Migrations.AddDeviceScaleIndexes do
  @moduledoc """
  Adds scale indexes on `platform.ocsf_devices` for live availability queries
  and trigram substring search across `hostname`, `ip`, and `name`.

  All indexes are built `CONCURRENTLY` to avoid blocking writes; DDL
  transactions and migration locks are disabled accordingly.

  The `gin_trgm_ops` operator class is left unqualified so PostgreSQL resolves
  it whether `pg_trgm` is installed in `platform` or `public`.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @availability_index "ocsf_devices_availability_live_idx"
  @hostname_trgm_index "ocsf_devices_hostname_trgm_idx"
  @ip_trgm_index "ocsf_devices_ip_trgm_idx"
  @name_trgm_index "ocsf_devices_name_trgm_idx"

  def up do
    execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@availability_index}
    ON platform.ocsf_devices (availability_state, availability_changed_at, last_seen_time)
    WHERE deleted_at IS NULL
      AND COALESCE(is_active, true) = true
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@hostname_trgm_index}
    ON platform.ocsf_devices USING gin (hostname gin_trgm_ops)
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@ip_trgm_index}
    ON platform.ocsf_devices USING gin (ip gin_trgm_ops)
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@name_trgm_index}
    ON platform.ocsf_devices USING gin (name gin_trgm_ops)
    """)
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@name_trgm_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@ip_trgm_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@hostname_trgm_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@availability_index}")
  end
end
