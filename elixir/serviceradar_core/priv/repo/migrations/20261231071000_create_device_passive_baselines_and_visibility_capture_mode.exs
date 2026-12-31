defmodule ServiceRadar.Repo.Migrations.CreateDevicePassiveBaselinesAndVisibilityCaptureMode do
  @moduledoc """
  Creates `platform.device_passive_baselines` keyed by `(partition_id, device_uid)`
  and adds optional `capture_mode` guidance on `platform.visibility_profiles`.
  """
  use Ecto.Migration

  @prefix "platform"

  def up do
    create_if_not_exists table(:device_passive_baselines, primary_key: false, prefix: @prefix) do
      add(:partition_id, :text, null: false, primary_key: true, default: "default")
      add(:device_uid, :text, null: false, primary_key: true)
      add(:observed_protocols, {:array, :text}, null: false, default: [])
      add(:last_ja4, :text)
      add(:last_hassh, :text)
      add(:last_passive_os_family, :text)
      add(:last_passive_os_name, :text)
      add(:seeded_at, :utc_datetime_usec)
      add(:warmup_until, :utc_datetime_usec)
      add(:cooldowns, :map, null: false, default: %{})
      add(:last_seen_at, :utc_datetime_usec)

      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = '#{@prefix}'
          AND table_name = 'visibility_profiles'
          AND column_name = 'capture_mode'
      ) THEN
        ALTER TABLE #{@prefix}.visibility_profiles
          ADD COLUMN capture_mode text;
      END IF;
    END $$;
    """)

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = '#{@prefix}'
          AND t.relname = 'visibility_profiles'
          AND c.conname = 'visibility_profiles_capture_mode_check'
      ) THEN
        ALTER TABLE #{@prefix}.visibility_profiles
          ADD CONSTRAINT visibility_profiles_capture_mode_check
          CHECK (capture_mode IS NULL OR capture_mode IN ('hypervisor_bridge', 'span_mirror', 'host_local'));
      END IF;
    END $$;
    """)
  end

  def down do
    execute("""
    ALTER TABLE #{@prefix}.visibility_profiles
      DROP CONSTRAINT IF EXISTS visibility_profiles_capture_mode_check
    """)

    execute("""
    ALTER TABLE #{@prefix}.visibility_profiles
      DROP COLUMN IF EXISTS capture_mode
    """)

    drop_if_exists(table(:device_passive_baselines, prefix: @prefix))
  end
end
