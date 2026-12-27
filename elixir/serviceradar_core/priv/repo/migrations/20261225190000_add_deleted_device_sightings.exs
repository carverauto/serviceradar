defmodule ServiceRadar.Repo.Migrations.AddDeletedDeviceSightings do
  @moduledoc """
  Records what still finds a device that an operator deleted.

  One row per deleted device, observer kind and observer reference. A repeat updates the row.
  `address_seen_at`, `hostname_seen_at` and `mac_seen_at` hold when each reported value was
  observed, so that a report older than one of them does not replace that value.

  `device_uid` cascades, so a row never outlives its device record. The retention purge keeps
  the record of an operator-deleted device as a minimal tombstone, and
  `ServiceRadar.Inventory.DeviceCleanupWorker` leaves that device's sightings in place.

  Restoring a device deletes its sightings in a trigger, for the reason `trg_ocsf_devices_revival_audit`
  is one: a tombstone is cleared by several Ash actions, by bulk updates and by a raw upsert in
  `Inventory.Sync.DeviceWrites`, and only a trigger sees them all.

  `acknowledged` is generated: an acknowledgement stops counting when the reported hostname or
  MAC is no longer the acknowledged one.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    create table(:deleted_device_sightings, primary_key: false, prefix: @prefix) do
      add(:id, :uuid,
        null: false,
        default: fragment("uuid_generate_v7()"),
        primary_key: true
      )

      add(
        :device_uid,
        references(:ocsf_devices,
          column: :uid,
          type: :text,
          name: "deleted_device_sightings_device_uid_fkey",
          prefix: @prefix,
          on_delete: :delete_all
        ),
        null: false
      )

      add(:observer_kind, :text, null: false)
      add(:observer_ref, :text, null: false)
      add(:address, :text)
      add(:hostname, :text)
      add(:mac, :text)
      add(:address_seen_at, :utc_datetime_usec)
      add(:hostname_seen_at, :utc_datetime_usec)
      add(:mac_seen_at, :utc_datetime_usec)
      add(:first_seen_at, :utc_datetime_usec, null: false)
      add(:last_seen_at, :utc_datetime_usec, null: false)
      add(:seen_count, :bigint, null: false)
      add(:acknowledged_at, :utc_datetime_usec)
      add(:acknowledged_by, :text)
      add(:acknowledged_hostname, :text)
      add(:acknowledged_mac, :text)
    end

    execute("""
    ALTER TABLE #{@prefix}.deleted_device_sightings
    ADD COLUMN acknowledged boolean GENERATED ALWAYS AS (
      acknowledged_at IS NOT NULL
      AND acknowledged_hostname IS NOT DISTINCT FROM hostname
      AND acknowledged_mac IS NOT DISTINCT FROM mac
    ) STORED NOT NULL
    """)

    create(
      constraint(:deleted_device_sightings, :deleted_device_sightings_observer_kind_check,
        prefix: @prefix,
        check: "observer_kind IN ('sweep', 'mapper', 'sync', 'camera', 'agent')"
      )
    )

    create(
      unique_index(:deleted_device_sightings, [:device_uid, :observer_kind, :observer_ref],
        prefix: @prefix,
        name: :deleted_device_sightings_observer_uidx
      )
    )

    create(
      index(:deleted_device_sightings, ["last_seen_at DESC", "id"],
        prefix: @prefix,
        name: :deleted_device_sightings_unacknowledged_idx,
        where: "NOT acknowledged"
      )
    )

    create(
      index(:deleted_device_sightings, [:observer_kind, :observer_ref],
        prefix: @prefix,
        name: :deleted_device_sightings_observer_idx
      )
    )

    execute("""
    CREATE OR REPLACE FUNCTION #{@prefix}.trg_ocsf_devices_clear_deleted_sightings()
    RETURNS TRIGGER
    LANGUAGE plpgsql
    AS $$
    BEGIN
      DELETE FROM #{@prefix}.deleted_device_sightings WHERE device_uid = NEW.uid;
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER trg_ocsf_devices_clear_deleted_sightings
    AFTER UPDATE ON #{@prefix}.ocsf_devices
    FOR EACH ROW
    WHEN (OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL)
    EXECUTE FUNCTION #{@prefix}.trg_ocsf_devices_clear_deleted_sightings()
    """)
  end

  def down do
    execute("""
    DROP TRIGGER IF EXISTS trg_ocsf_devices_clear_deleted_sightings ON #{@prefix}.ocsf_devices
    """)

    execute("DROP FUNCTION IF EXISTS #{@prefix}.trg_ocsf_devices_clear_deleted_sightings()")

    drop(table(:deleted_device_sightings, prefix: @prefix))
  end
end
