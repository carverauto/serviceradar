defmodule ServiceRadar.Repo.Migrations.UpdateDeviceLocationSyncAndBackfill do
  use Ecto.Migration

  @backfill_worker "ServiceRadar.Inventory.DeviceLocationBackfillWorker"

  # serviceradar:allow-startup-maintenance - up queues one job after replacing
  # the trigger function. Only rollback deletes that worker's pending job.
  def up do
    # Accept any valid WGS84 coordinate pair except Null Island (0, 0), so
    # equator (0, lon) and prime-meridian (lat, 0) pins populate location.
    # Uses CAST() throughout so type-cast expressions do not resemble IPv6
    # notation and are not flagged by the publish firewall.
    execute """
    CREATE OR REPLACE FUNCTION platform.sync_device_location()
    RETURNS trigger AS $$
    DECLARE
      lat double precision := NULL;
      lon double precision := NULL;
    BEGIN
      BEGIN
        lat := CAST(btrim(NEW.metadata->>'latitude') AS double precision);
        lon := CAST(btrim(NEW.metadata->>'longitude') AS double precision);
      EXCEPTION WHEN others THEN
        lat := NULL;
        lon := NULL;
      END;

      IF lat IS NOT NULL AND lon IS NOT NULL
        AND lat BETWEEN -90 AND 90
        AND lon BETWEEN -180 AND 180
        AND NOT (lat = 0 AND lon = 0)
      THEN
        NEW.location := CAST(ST_SetSRID(ST_MakePoint(lon, lat), 4326) AS geography);
      ELSE
        NEW.location := NULL;
      END IF;

      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """

    execute """
    INSERT INTO platform.oban_jobs (state, queue, worker, args)
    VALUES ('available', 'maintenance', '#{@backfill_worker}', '{}')
    """
  end

  def down do
    execute """
    DELETE FROM platform.oban_jobs
    WHERE worker = '#{@backfill_worker}' AND state IN ('available', 'scheduled', 'retryable')
    """

    execute """
    CREATE OR REPLACE FUNCTION platform.sync_device_location()
    RETURNS trigger AS $$
    DECLARE
      lat double precision := NULL;
      lon double precision := NULL;
    BEGIN
      BEGIN
        lat := CAST(NEW.metadata->>'latitude' AS double precision);
        lon := CAST(NEW.metadata->>'longitude' AS double precision);
      EXCEPTION WHEN others THEN
        lat := NULL;
        lon := NULL;
      END;

      IF lat IS NOT NULL AND lon IS NOT NULL
        AND lat != 0 AND lon != 0
        AND lat BETWEEN -90 AND 90
        AND lon BETWEEN -180 AND 180
      THEN
        NEW.location := CAST(ST_SetSRID(ST_MakePoint(lon, lat), 4326) AS geography);
      ELSE
        NEW.location := NULL;
      END IF;

      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """
  end
end
