defmodule ServiceRadar.Inventory.DeviceLocationBackfillWorker do
  @moduledoc """
  Fills missing device points after the location trigger upgrade. Recheck both
  metadata values before writing so a concurrent clear stays cleared.
  """

  use Oban.Worker, queue: :maintenance

  alias ServiceRadar.Repo

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Repo.query!(
      """
      WITH parsed AS MATERIALIZED (
        SELECT
          uid,
          metadata->>'latitude' AS raw_lat,
          metadata->>'longitude' AS raw_lon,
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
        AND d.metadata->>'latitude' = p.raw_lat
        AND d.metadata->>'longitude' = p.raw_lon
        AND p.lat IS NOT NULL
        AND p.lon IS NOT NULL
        AND p.lat BETWEEN -90 AND 90
        AND p.lon BETWEEN -180 AND 180
        AND NOT (p.lat = 0 AND p.lon = 0);
      """,
      [],
      timeout: to_timeout(minute: 10)
    )

    :ok
  end
end
