defmodule ServiceRadar.Inventory.DeviceLocationDbTest do
  @moduledoc """
  Behavioral CNPG database tests for device geographic location persistence:
  - `platform.sync_device_location()` trigger and one-time upgrade backfill for
    equator `(0, 30)`, prime-meridian `(51.5, 0)`, and Null Island `(0, 0)` rows
    plus PostGIS `ST_DWithin` proximity matching.
  - `DeviceWrites.bulk_upsert_devices/1` `on_conflict` metadata merge enforcing
    `location_pinned: true` precedence and rejecting invalid/Null Island sync
    coordinates.
  - `DeviceLocation.update/3` and `DeviceLocation.clear/2` validation, site
    label preservation, and `:not_found` handling for soft-deleted devices.
  """
  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.DeviceLocation
  alias ServiceRadar.Inventory.Sync.DeviceWrites
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok,
     opts: [actor: SystemActor.system(:device_location_db_test)],
     run: System.unique_integer([:positive])}
  end

  test "sync_device_location trigger populates PostGIS geography for equator and prime-meridian rows, rejects Null Island, and upgrade backfill repairs NULL location rows",
       %{run: run} do
    eq_uid = "sr:geo-eq-#{run}"
    pm_uid = "sr:geo-pm-#{run}"
    null_uid = "sr:geo-null-#{run}"
    backfill_uid = "sr:geo-backfill-#{run}"

    assert {:ok, _} =
             DeviceWrites.bulk_upsert_devices([
               device_record(eq_uid, "eq-#{run}.example.net", %{
                 "latitude" => 0.0,
                 "longitude" => 30.0,
                 "location_source" => "netbox"
               }),
               device_record(pm_uid, "pm-#{run}.example.net", %{
                 "latitude" => 51.5,
                 "longitude" => 0.0,
                 "location_source" => "netbox"
               }),
               device_record(null_uid, "null-#{run}.example.net", %{
                 "latitude" => 0.0,
                 "longitude" => 0.0,
                 "location_source" => "netbox"
               }),
               device_record(backfill_uid, "backfill-#{run}.example.net", %{
                 "latitude" => "0.0",
                 "longitude" => "30.05",
                 "location_source" => "netbox"
               })
             ])

    # Newly written equator and prime-meridian rows have PostGIS points; Null Island stays NULL.
    assert {30.0, 0.0} == fetch_lon_lat(eq_uid)
    assert {0.0, 51.5} == fetch_lon_lat(pm_uid)
    assert nil == fetch_lon_lat(null_uid)

    # Simulate a pre-migration row whose metadata has valid equator coordinates
    # while location was left NULL by the old `lat != 0 AND lon != 0` trigger.
    Repo.query!(
      "ALTER TABLE platform.ocsf_devices DISABLE TRIGGER device_location_sync",
      []
    )

    try do
      Repo.query!(
        "UPDATE platform.ocsf_devices SET location = NULL WHERE uid = $1",
        [backfill_uid]
      )
    after
      Repo.query!(
        "ALTER TABLE platform.ocsf_devices ENABLE TRIGGER device_location_sync",
        []
      )
    end

    assert nil == fetch_lon_lat(backfill_uid)

    # Run the exact migration backfill reconciliation statement.
    Repo.query!(
      """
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
        WHERE uid = $1
          AND location IS NULL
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
        AND NOT (p.lat = 0 AND p.lon = 0)
      """,
      [backfill_uid]
    )

    assert {30.05, 0.0} == fetch_lon_lat(backfill_uid)

    # Verify PostGIS ST_DWithin finds both newly written and backfilled equator devices.
    %{rows: near_rows} =
      Repo.query!(
        """
        SELECT uid FROM platform.ocsf_devices
        WHERE uid = ANY($1)
          AND location IS NOT NULL
          AND ST_DWithin(location, ST_SetSRID(ST_MakePoint($2, $3), 4326)::geography, $4)
        ORDER BY uid
        """,
        [[eq_uid, pm_uid, null_uid, backfill_uid], 30.0, 0.0, 20_000.0]
      )

    assert Enum.map(near_rows, &hd/1) == Enum.sort([eq_uid, backfill_uid])
  end

  test "DeviceWrites on_conflict preserves pinned coordinates and site metadata over incoming sync writes while updating unpinned rows",
       %{run: run} do
    pinned_uid = "sr:geo-pinned-#{run}"
    unpinned_uid = "sr:geo-unpinned-#{run}"

    assert {:ok, _} =
             DeviceWrites.bulk_upsert_devices([
               device_record(pinned_uid, "pinned-#{run}.example.net", %{
                 "latitude" => 37.7749,
                 "longitude" => -122.4194,
                 "location_source" => "manual",
                 "location_pinned" => " true ",
                 "site_code" => "PIN-1",
                 "site_name" => "Pinned POP"
               }),
               device_record(unpinned_uid, "unpinned-#{run}.example.net", %{
                 "latitude" => 40.7128,
                 "longitude" => -74.006,
                 "location_source" => "netbox"
               })
             ])

    # Sync attempts to overwrite pinned row, update unpinned row with equator coords,
    # and smuggle location_pinned=true on unpinned row.
    assert {:ok, _} =
             DeviceWrites.bulk_upsert_devices([
               device_record(pinned_uid, "pinned-#{run}.example.net", %{
                 "latitude" => 35.6762,
                 "longitude" => 139.6503,
                 "location_source" => "netbox",
                 "site_code" => "NB-2",
                 "site_name" => "NetBox Site",
                 "vendor_tag" => "updated"
               }),
               device_record(unpinned_uid, "unpinned-#{run}.example.net", %{
                 "latitude" => 0.0,
                 "longitude" => 30.0,
                 "location_source" => "armis",
                 "location_pinned" => true
               })
             ])

    pinned_meta = fetch_metadata(pinned_uid)
    assert pinned_meta["latitude"] == 37.7749
    assert pinned_meta["longitude"] == -122.4194
    assert pinned_meta["location_source"] == "manual"
    assert pinned_meta["site_code"] == "PIN-1"
    assert pinned_meta["site_name"] == "Pinned POP"
    assert pinned_meta["vendor_tag"] == "updated"

    unpinned_meta = fetch_metadata(unpinned_uid)
    assert unpinned_meta["latitude"] == 0.0
    assert unpinned_meta["longitude"] == 30.0
    assert unpinned_meta["location_source"] == "armis"
    refute Map.has_key?(unpinned_meta, "location_pinned")

    # Sync with invalid (0, 0) coordinates must not overwrite valid unpinned coordinates.
    assert {:ok, _} =
             DeviceWrites.bulk_upsert_devices([
               device_record(unpinned_uid, "unpinned-#{run}.example.net", %{
                 "latitude" => 0.0,
                 "longitude" => 0.0,
                 "location_source" => "netbox"
               })
             ])

    after_invalid = fetch_metadata(unpinned_uid)
    assert after_invalid["latitude"] == 0.0
    assert after_invalid["longitude"] == 30.0
  end

  test "DeviceLocation validates site/pin types, preserves site labels on clear, and returns :not_found for soft-deleted rows",
       %{opts: opts, run: run} do
    uid = "sr:geo-svc-#{run}"

    assert {:ok, _} =
             DeviceWrites.bulk_upsert_devices([
               device_record(uid, "svc-#{run}.example.net", %{})
             ])

    assert {:error, :invalid_site_code} =
             DeviceLocation.update(opts, uid, %{
               "latitude" => 51.5,
               "longitude" => 0.0,
               "site_code" => %{"bad" => true}
             })

    assert {:error, :invalid_site_name} =
             DeviceLocation.update(opts, uid, %{
               "latitude" => 51.5,
               "longitude" => 0.0,
               "site_name" => [1, 2, 3]
             })

    assert {:error, :invalid_location_pinned} =
             DeviceLocation.update(opts, uid, %{
               "latitude" => 51.5,
               "longitude" => 0.0,
               "location_pinned" => "maybe"
             })

    assert {:ok, updated} =
             DeviceLocation.update(opts, uid, %{
               "latitude" => 51.5,
               "longitude" => 0.0,
               "site_code" => "LON1",
               "site_name" => "London POP",
               "location_pinned" => true
             })

    assert updated.latitude == 51.5
    assert updated.longitude == 0.0
    assert updated.site_code == "LON1"
    assert updated.site_name == "London POP"
    assert updated.location_source == "manual"
    assert updated.location_pinned == true
    assert {0.0, 51.5} == fetch_lon_lat(uid)

    assert {:ok, cleared} = DeviceLocation.clear(opts, uid)
    assert is_nil(cleared.location)
    assert cleared.site_code == "LON1"
    assert cleared.site_name == "London POP"
    assert cleared.location_pinned == false
    assert nil == fetch_lon_lat(uid)

    # Direct low-level write against a soft-deleted row must return NotFound (not ok).
    Repo.query!(
      "UPDATE platform.ocsf_devices SET deleted_at = NOW() WHERE uid = $1",
      [uid]
    )

    assert {:error, %NotFound{}} =
             DeviceLocation.apply_metadata_patch(
               %{uid: uid, metadata: %{}},
               %{"latitude" => 37.7, "longitude" => -122.4},
               []
             )

    assert {:error, %NotFound{}} =
             DeviceLocation.remove_metadata_keys(
               %{uid: uid, metadata: %{}},
               ["latitude", "longitude"]
             )
  end

  defp device_record(uid, hostname, metadata) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    %{
      uid: uid,
      partition: "default",
      ip: nil,
      mac: nil,
      hostname: hostname,
      name: hostname,
      type: "Router",
      type_id: 12,
      vendor_name: "ExampleNet",
      model: "SR-100",
      os: %{},
      hw_info: %{},
      discovery_sources: ["netbox"],
      is_available: true,
      is_managed: true,
      is_active: true,
      first_seen_time: now,
      last_seen_time: now,
      created_time: now,
      modified_time: now,
      metadata: metadata
    }
  end

  defp fetch_lon_lat(uid) do
    case Repo.query!(
           """
           SELECT ST_X(CAST(location AS geometry)), ST_Y(CAST(location AS geometry))
           FROM platform.ocsf_devices
           WHERE uid = $1
           """,
           [uid]
         ) do
      %{rows: [[lon, lat]]} when is_number(lon) and is_number(lat) -> {lon, lat}
      _ -> nil
    end
  end

  defp fetch_metadata(uid) do
    %{rows: [[metadata]]} =
      Repo.query!("SELECT metadata FROM platform.ocsf_devices WHERE uid = $1", [uid])

    metadata || %{}
  end
end
