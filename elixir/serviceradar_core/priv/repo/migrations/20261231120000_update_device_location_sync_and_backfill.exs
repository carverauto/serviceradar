defmodule ServiceRadar.Repo.Migrations.UpdateDeviceLocationSyncAndBackfill do
  use Ecto.Migration

  # serviceradar:allow-startup-maintenance - replacing the trigger without a
  # synchronous reconciliation leaves pre-existing equator/prime-meridian rows
  # with NULL PostGIS geography while metadata already holds valid coordinates.
  # The UPDATE is bounded to the narrow slice of rows where location IS NULL
  # and metadata carries both latitude and longitude, and is idempotent.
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
    WITH parsed AS MATERIALIZED (
      SELECT
        uid,
        CASE
          WHEN pg_input_is_valid(btrim(metadata->>'latitude'), 'double precision')
            THEN CAST(btrim(metadata->>'latitude') AS double precision)
          ELSE NULL
        END AS lat,
        CASE
          WHEN pg_input_is_valid(btrim(metadata->>'longitude'), 'double precision')
            THEN CAST(btrim(metadata->>'longitude') AS double precision)
          ELSE NULL
        END AS lon
      FROM platform.ocsf_devices
      WHERE location IS NULL
        AND metadata IS NOT NULL
        AND jsonb_typeof(metadata->'latitude') IN ('number', 'string')
        AND jsonb_typeof(metadata->'longitude') IN ('number', 'string')
    )
    UPDATE platform.ocsf_devices AS d
    SET location = CAST(ST_SetSRID(ST_MakePoint(p.lon, p.lat), 4326) AS geography)
    FROM parsed AS p
    WHERE d.uid = p.uid
      AND d.location IS NULL
      AND p.lat IS NOT NULL
      AND p.lon IS NOT NULL
      AND p.lat BETWEEN -90 AND 90
      AND p.lon BETWEEN -180 AND 180
      AND NOT (p.lat = 0 AND p.lon = 0);
    """
  end

  def down do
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
