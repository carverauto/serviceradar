defmodule ServiceRadar.Repo.Migrations.AddAlertFireKey do
  @moduledoc """
  Adds `platform.alerts.fire_key`, the deterministic RFC 9562 UUIDv7 idempotency
  key the telemetry writer's promotion-alert state owner stamps on every alert
  it creates, with a partial unique index so a redelivered promotion can never
  create a second alert.
  """

  use Ecto.Migration

  def up do
    execute("ALTER TABLE platform.alerts ADD COLUMN IF NOT EXISTS fire_key uuid")

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS alerts_fire_key_unique_idx
      ON platform.alerts (fire_key)
      WHERE fire_key IS NOT NULL
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS platform.alerts_fire_key_unique_idx")
    execute("ALTER TABLE platform.alerts DROP COLUMN IF EXISTS fire_key")
  end
end
