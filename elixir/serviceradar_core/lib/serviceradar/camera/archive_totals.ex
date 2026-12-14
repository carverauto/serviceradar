defmodule ServiceRadar.Camera.ArchiveTotals do
  @moduledoc """
  Recounts `platform.camera_archive_totals`.

  A trigger on the catalog keeps the totals, and every check trusts them. The
  recount reads the recordings of one stream at a time and corrects what it finds.

  One statement reads both sides, so it sees them at the same moment. It adds the
  difference instead of writing the count, so an upload that commits meanwhile is
  kept and no upload has to wait.

  Receipts without a catalog entry have no trigger. The recount is what maintains
  them.
  """

  alias ServiceRadar.Repo

  @timeout to_timeout(minute: 10)
  @hours_kept_days 40

  @type stream :: {camera_source_id :: String.t() | nil, stream_profile_id :: String.t() | nil}

  @typedoc "What was added to the totals of one destination. Negative when they were too high."
  @type correction :: %{
          archive_binding_id: String.t(),
          bytes: integer(),
          objects: integer(),
          copies: integer()
        }

  @streams_sql """
  SELECT camera_source_id::text, stream_profile_id::text FROM platform.camera_archive_totals
  WHERE cataloged
  UNION
  SELECT camera_source_id::text, id::text FROM platform.camera_stream_profiles
  UNION
  SELECT camera_source_id::text, stream_profile_id::text FROM platform.camera_recording_catalog
  WHERE local_state = 'quarantined'
  """

  @stream """
  (camera_source_id = $1::text::uuid OR ($1::text IS NULL AND camera_source_id IS NULL))
  AND (stream_profile_id = $2::text::uuid OR ($2::text IS NULL AND stream_profile_id IS NULL))
  """

  @correct """
  , difference AS (
    SELECT archive_binding_id,
           COALESCE(counted.bytes, 0) - COALESCE(kept.bytes, 0) AS bytes,
           COALESCE(counted.objects, 0) - COALESCE(kept.objects, 0) AS objects,
           COALESCE(counted.copies, 0) - COALESCE(kept.copies, 0) AS copies
    FROM counted FULL JOIN kept USING (archive_binding_id)
  ),
  corrected AS (
    INSERT INTO platform.camera_archive_totals AS total
      (archive_binding_id, camera_source_id, stream_profile_id, cataloged, bytes, objects, copies)
    SELECT archive_binding_id, $1::text::uuid, $2::text::uuid, $3::boolean, bytes, objects, copies
    FROM difference
    WHERE (bytes, objects, copies) <> (0, 0, 0)
    ON CONFLICT (archive_binding_id, camera_source_id, stream_profile_id, cataloged)
    DO UPDATE SET bytes = total.bytes + EXCLUDED.bytes,
                  objects = total.objects + EXCLUDED.objects,
                  copies = total.copies + EXCLUDED.copies
  )
  SELECT archive_binding_id::text, bytes::bigint, objects::bigint, copies::bigint
  FROM difference
  WHERE (bytes, objects, copies) <> (0, 0, 0)
  """

  @kept """
  kept AS (
    SELECT archive_binding_id, bytes, objects, copies
    FROM platform.camera_archive_totals
    WHERE cataloged = $3::boolean AND #{@stream}
  )
  """

  @recount_sql """
  WITH counted AS (
    SELECT copy.archive_binding_id, sum(copy.bytes) AS bytes, sum(copy.objects) AS objects,
           count(*) AS copies
    FROM platform.camera_recording_catalog AS c
    CROSS JOIN LATERAL platform.camera_archive_copy(c) AS copy
    WHERE #{@stream}
      AND copy.stored
      AND copy.archive_binding_id IS NOT NULL
    GROUP BY copy.archive_binding_id
  ),
  #{@kept}
  #{@correct}
  """

  # Compares two indexes first and opens only the receipts it finds. Opening all
  # of them takes ten times as long.
  @recount_uncataloged_sql """
  WITH uncataloged AS MATERIALIZED (
    SELECT r.storage_id, r.block_key, r.archive_binding_id
    FROM platform.camera_nvr_archive_receipts AS r
    WHERE NOT EXISTS (
      SELECT 1 FROM platform.camera_recording_catalog AS c
      WHERE c.storage_id = r.storage_id AND c.block_key = r.block_key
    )
  ),
  counted AS (
    SELECT archive_binding_id, sum(r.archive_bytes) AS bytes, sum(r.archive_objects) AS objects,
           count(*) AS copies
    FROM uncataloged
    JOIN platform.camera_nvr_archive_receipts AS r
      USING (storage_id, block_key, archive_binding_id)
    GROUP BY archive_binding_id
  ),
  #{@kept}
  #{@correct}
  """

  @doc "Every camera stream that can have archived footage."
  @spec streams() :: {:ok, [stream()]} | {:error, term()}
  def streams do
    with {:ok, %{rows: rows}} <- Repo.query(@streams_sql, [], timeout: @timeout),
         do: {:ok, Enum.map(rows, &List.to_tuple/1)}
  end

  @doc "Corrects the totals of one stream. Returns what was wrong, per destination."
  @spec recount(stream()) :: {:ok, [correction()]} | {:error, term()}
  def recount({camera_source_id, stream_profile_id}),
    do: correct(@recount_sql, [camera_source_id, stream_profile_id, true])

  @doc "Counts the receipts without a catalog entry again. Returns what changed."
  @spec recount_uncataloged() :: {:ok, [correction()]} | {:error, term()}
  def recount_uncataloged, do: correct(@recount_uncataloged_sql, [nil, nil, false])

  @doc "Deletes the hours that no figure needs any more."
  @spec prune_hours(DateTime.t()) :: :ok | {:error, term()}
  def prune_hours(%DateTime{} = now) do
    before = DateTime.shift(now, day: -@hours_kept_days)

    with {:ok, _result} <-
           Repo.query(
             "DELETE FROM platform.camera_archive_hours WHERE hour < $1::timestamptz AT TIME ZONE 'UTC'",
             [before],
             timeout: @timeout
           ),
         do: :ok
  end

  defp correct(sql, params) do
    with {:ok, %{rows: rows}} <- Repo.query(sql, params, timeout: @timeout) do
      {:ok,
       for [binding_id, bytes, objects, copies] <- rows do
         %{archive_binding_id: binding_id, bytes: bytes, objects: objects, copies: copies}
       end}
    end
  end
end
