defmodule ServiceRadar.Camera.RecordingUsage do
  @moduledoc """
  How much recorded footage there is: in each archive destination, on each
  recorder, and per camera stream.

  A deployment can hold tens of millions of recordings, so nothing here adds them
  all up. A trigger on the catalog keeps what every destination stores in
  `platform.camera_archive_totals` and what moved per hour in
  `platform.camera_archive_hours`. The rest is found through partial indexes: the
  few copies that are waiting, held, refused or quarantined, and the blocks still
  on a recorder.

  Windows start on the hour, because uploads are kept per hour.
  """

  alias ServiceRadar.Repo

  @blocked_class "blocked_by_provider"
  @hours_kept_days 40
  # A hold finds its blocks by start time. A block longer than this is found
  # through camera_recording_catalog_long_block_index, which has the same limit.
  @long_block_us 600_000_000

  @archive_figures ~w(
    stored_bytes stored_objects stored_copies pinned_bytes pinned_7d_bytes
    quarantined_bytes quarantined_copies blocked_bytes held_bytes held_copies
    queued_bytes queued_copies trailing_24h_bytes trailing_7d_bytes
  )a
  @local_figures ~w(
    present_blocks present_bytes unarchived_blocks unarchived_bytes local_only_bytes
    after_archive_blocks after_archive_bytes quarantined_blocks quarantined_bytes
    held_blocks held_bytes held_local_only_bytes held_after_archive_bytes held_missing
  )a
  @moved_figures ~w(
    uploaded_bytes uploaded_objects removed_bytes removed_objects
    removed_for_space_bytes removed_by_operator_bytes
  )a
  @recent_figures ~w(blocks_15m bytes_15m blocks_6h bytes_6h)a

  @typedoc """
  What one camera stream has in one destination. `pinned_*` is stored footage that
  cannot be overwritten: on hold, quarantined, refused by the provider, or without
  a catalog entry. `queued_*` still has to be uploaded.

  `measured_since` is when the uploads in the last 7 days began, or the start of
  those 7 days when there was footage before them.
  """
  @type archive_row :: %{
          archive_binding_id: String.t() | nil,
          camera_source_id: String.t() | nil,
          stream_profile_id: String.t() | nil,
          stored_bytes: non_neg_integer(),
          stored_objects: non_neg_integer(),
          stored_copies: non_neg_integer(),
          pinned_bytes: non_neg_integer(),
          pinned_7d_bytes: non_neg_integer(),
          quarantined_bytes: non_neg_integer(),
          quarantined_copies: non_neg_integer(),
          blocked_bytes: non_neg_integer(),
          held_bytes: non_neg_integer(),
          held_copies: non_neg_integer(),
          queued_bytes: non_neg_integer(),
          queued_copies: non_neg_integer(),
          trailing_24h_bytes: non_neg_integer(),
          trailing_7d_bytes: non_neg_integer(),
          measured_since: DateTime.t() | nil
        }

  @typedoc """
  What one recorder has on disk. `unarchived_*` still has to be uploaded,
  `local_only_*` never will be, and `after_archive_*` has lost its archive copy.
  `held_missing` counts footage on hold whose archive copy is missing.
  """
  @type local_row :: %{
          :storage_id => String.t(),
          :oldest_after_archive_at => DateTime.t() | nil,
          optional(atom()) => non_neg_integer()
        }

  @typedoc "What one camera stream recorded to one recorder in the last 15 minutes and 6 hours."
  @type recent_row :: %{
          storage_id: String.t(),
          camera_source_id: String.t() | nil,
          stream_profile_id: String.t() | nil,
          blocks_15m: non_neg_integer(),
          bytes_15m: non_neg_integer(),
          blocks_6h: non_neg_integer(),
          bytes_6h: non_neg_integer(),
          oldest_sealed_at: DateTime.t() | nil,
          newest_sealed_at: DateTime.t() | nil
        }

  @type t :: %{archive: [archive_row()], local: [local_row()], recent: [recent_row()]}

  @type day :: %{
          date: Date.t(),
          uploaded_bytes: non_neg_integer(),
          uploaded_objects: non_neg_integer(),
          removed_bytes: non_neg_integer(),
          removed_objects: non_neg_integer(),
          removed_for_space_bytes: non_neg_integer(),
          removed_by_operator_bytes: non_neg_integer()
        }

  @same_storage """
  SELECT retained.id
  FROM platform.camera_archive_bindings AS active
  JOIN platform.camera_archive_bindings AS retained
    ON (retained.endpoint = active.endpoint AND retained.bucket = active.bucket)
    OR (retained.provisioning_ref = active.provisioning_ref
      AND active.provisioning_ref NOT LIKE 'operator:%')
  WHERE active.id = $1::text::uuid
  """

  # Every destination, or the ones that share the storage of binding $1.
  @destinations """
  destinations AS (
    SELECT id FROM platform.camera_archive_bindings
    WHERE $1::text IS NULL OR id IN (#{@same_storage})
  )
  """

  # Footage on hold: now, or at $2. Blocks that were already gone when a hold was
  # placed are listed in the hold and not protected by it.
  #
  # Test for it with `id IN (SELECT id FROM held)`, which PostgreSQL hashes. It
  # expects one held block, so it would run a join as a loop over all of them.
  @held """
  holds AS (
    SELECT * FROM platform.camera_recording_holds
    WHERE CASE WHEN $2::timestamptz IS NULL THEN state = 'accepted'
               ELSE state IN ('accepted', 'released')
                 AND accepted_at < $2::timestamptz AT TIME ZONE 'UTC'
                 AND COALESCE(released_at >= $2::timestamptz AT TIME ZONE 'UTC', true)
          END
  ),
  unavailable AS (
    SELECT holds.id AS hold_id, block->>'catalog_entry_id' AS entry_id
    FROM holds CROSS JOIN LATERAL unnest(holds.unavailable_blocks) AS block
  ),
  held AS MATERIALIZED (
    SELECT DISTINCT covered.id
    FROM holds
    CROSS JOIN LATERAL (
      SELECT c.id
      FROM platform.camera_recording_catalog AS c
      WHERE c.camera_source_id = holds.camera_source_id
        AND (holds.stream_profile_id IS NULL OR c.stream_profile_id = holds.stream_profile_id)
        AND c.timeline_start_us >= holds.start_us - #{@long_block_us}
        AND c.timeline_start_us < holds.end_us
        AND c.timeline_end_us > holds.start_us
      UNION ALL
      SELECT c.id
      FROM platform.camera_recording_catalog AS c
      WHERE c.camera_source_id = holds.camera_source_id
        AND (holds.stream_profile_id IS NULL OR c.stream_profile_id = holds.stream_profile_id)
        AND c.timeline_end_us - c.timeline_start_us > #{@long_block_us}
        AND c.timeline_start_us < holds.start_us - #{@long_block_us}
        AND c.timeline_end_us > holds.start_us
    ) AS covered
    WHERE NOT EXISTS (
      SELECT 1 FROM unavailable
      WHERE unavailable.hold_id = holds.id AND unavailable.entry_id = covered.id::text
    )
  )
  """

  @kept_moves """
  moves AS (
    SELECT * FROM platform.camera_archive_hours WHERE hour >= $3::timestamptz AT TIME ZONE 'UTC'
  )
  """

  # The same figures for hours that are no longer kept. This reads every recording.
  @catalog_moves """
  moves AS (
    SELECT c.camera_source_id, c.stream_profile_id, move.*
    FROM platform.camera_recording_catalog AS c
    CROSS JOIN LATERAL platform.camera_archive_moves(c) AS move
    WHERE move.hour >= $3::timestamptz AT TIME ZONE 'UTC'
  )
  """

  # What is stored now and what moved since $3, the start of the 7 days. With $2,
  # what moved after that moment is taken back.
  @stored_sql """
  SELECT archive_binding_id::text, camera_source_id::text, stream_profile_id::text,
         sum(bytes)::bigint AS stored_bytes,
         sum(objects)::bigint AS stored_objects,
         sum(copies)::bigint AS stored_copies,
         sum(uncataloged_bytes)::bigint AS pinned_bytes,
         COALESCE(sum(uploaded_bytes) FILTER (WHERE uploaded_hour >= $4::timestamptz), 0)::bigint
           AS trailing_24h_bytes,
         sum(uploaded_bytes)::bigint AS trailing_7d_bytes,
         CASE WHEN sum(earlier_copies) > 0 THEN $3::timestamptz ELSE min(uploaded_hour) END
           AS measured_since
  FROM (
    SELECT archive_binding_id, camera_source_id, stream_profile_id,
           bytes, objects, copies,
           CASE WHEN cataloged THEN 0 ELSE bytes END AS uncataloged_bytes,
           CASE WHEN cataloged THEN copies ELSE 0 END AS earlier_copies,
           0::bigint AS uploaded_bytes,
           NULL::timestamptz AS uploaded_hour
    FROM platform.camera_archive_totals
    UNION ALL
    SELECT archive_binding_id, camera_source_id, stream_profile_id,
           CASE WHEN later THEN removed_bytes - uploaded_bytes ELSE 0 END,
           CASE WHEN later THEN removed_objects - uploaded_objects ELSE 0 END,
           CASE WHEN later THEN removed_copies - uploaded_copies ELSE 0 END,
           0,
           removed_copies - uploaded_copies,
           CASE WHEN later THEN 0 ELSE uploaded_bytes END,
           CASE WHEN uploaded_copies > 0 AND NOT later THEN hour AT TIME ZONE 'UTC' END
    FROM moves
    CROSS JOIN LATERAL (
      SELECT COALESCE(hour AT TIME ZONE 'UTC' >= $2::timestamptz, false) AS later
    ) AS at
  ) AS figures
  WHERE archive_binding_id IN (SELECT id FROM destinations)
  GROUP BY archive_binding_id, camera_source_id, stream_profile_id
  """

  @stored_bytes_sql """
  SELECT COALESCE(sum(bytes), 0)::bigint
  FROM platform.camera_archive_totals
  WHERE archive_binding_id IN (#{@same_storage})
  """

  # The copies that are not simply stored. Each is found through its own index.
  # The destinations are an array, so that PostgreSQL filters by them. With IN it
  # looked every copy up again for each destination.
  @exceptions_sql """
  WITH #{@destinations}, #{@held},
  marked AS (
    SELECT id FROM held
    UNION
    SELECT id FROM platform.camera_recording_catalog
    WHERE local_state = 'quarantined'
    UNION
    SELECT id FROM platform.camera_recording_catalog
    WHERE archive_last_error_class = '#{@blocked_class}'
    UNION
    SELECT id FROM platform.camera_recording_catalog
    WHERE archive_state IN ('pending', 'failed_retryable')
  ),
  copies AS (
    SELECT copy.archive_binding_id, c.camera_source_id, c.stream_profile_id, copy.bytes,
           copy.uploaded_at AT TIME ZONE 'UTC' >= $3::timestamptz AS recent,
           CASE WHEN $2::timestamptz IS NULL THEN copy.stored
                ELSE copy.uploaded_at AT TIME ZONE 'UTC' < $2::timestamptz
                  AND COALESCE(copy.removed_at AT TIME ZONE 'UTC' >= $2::timestamptz, true)
           END AS stored,
           c.archive_state IN ('pending', 'failed_retryable')
             AND ($2::timestamptz IS NULL
               OR c.sealed_at AT TIME ZONE 'UTC' < $2::timestamptz) AS queued,
           c.local_state = 'quarantined' AS quarantined,
           c.archive_last_error_class IS NOT DISTINCT FROM '#{@blocked_class}' AS blocked,
           (c.archive_state <> 'deleting'
             OR COALESCE(c.archive_state_at AT TIME ZONE 'UTC' >= $2::timestamptz, false))
             AND c.id IN (SELECT id FROM held) AS held
    FROM marked
    JOIN platform.camera_recording_catalog AS c ON c.id = marked.id
    CROSS JOIN LATERAL platform.camera_archive_copy(c) AS copy
    WHERE copy.archive_binding_id = ANY (ARRAY(SELECT id FROM destinations))
  ),
  pinned AS (
    SELECT *, stored AND (quarantined OR blocked OR held) AS pinned FROM copies
  )
  SELECT archive_binding_id::text, camera_source_id::text, stream_profile_id::text,
         sum(bytes) FILTER (WHERE pinned)::bigint AS pinned_bytes,
         sum(bytes) FILTER (WHERE pinned AND recent)::bigint AS pinned_7d_bytes,
         sum(bytes) FILTER (WHERE stored AND quarantined)::bigint AS quarantined_bytes,
         count(*) FILTER (WHERE stored AND quarantined) AS quarantined_copies,
         sum(bytes) FILTER (WHERE stored AND blocked AND NOT quarantined)::bigint AS blocked_bytes,
         sum(bytes) FILTER (WHERE stored AND held AND NOT quarantined)::bigint AS held_bytes,
         count(*) FILTER (WHERE stored AND held AND NOT quarantined) AS held_copies,
         sum(bytes) FILTER (WHERE queued)::bigint AS queued_bytes,
         count(*) FILTER (WHERE queued) AS queued_copies
  FROM pinned
  GROUP BY archive_binding_id, camera_source_id, stream_profile_id
  """

  @days_sql """
  SELECT hour::date AS date,
         sum(uploaded_bytes)::bigint AS uploaded_bytes,
         sum(uploaded_objects)::bigint AS uploaded_objects,
         sum(removed_bytes)::bigint AS removed_bytes,
         sum(removed_objects)::bigint AS removed_objects,
         sum(removed_for_space_bytes)::bigint AS removed_for_space_bytes,
         sum(removed_by_operator_bytes)::bigint AS removed_by_operator_bytes
  FROM moves
  WHERE archive_binding_id IN (SELECT id FROM destinations)
    AND hour < $2::timestamptz AT TIME ZONE 'UTC'
  GROUP BY hour::date
  """

  @local_sql """
  WITH #{@held}
  SELECT c.storage_id::text,
         count(*) FILTER (WHERE present) AS present_blocks,
         sum(c.media_bytes) FILTER (WHERE present)::bigint AS present_bytes,
         count(*) FILTER (WHERE present AND unarchived) AS unarchived_blocks,
         sum(c.media_bytes) FILTER (WHERE present AND unarchived)::bigint AS unarchived_bytes,
         sum(c.media_bytes) FILTER (
           WHERE present AND c.archive_state = 'not_required')::bigint AS local_only_bytes,
         count(*) FILTER (WHERE present AND c.archive_state = 'deleted') AS after_archive_blocks,
         sum(c.media_bytes) FILTER (
           WHERE present AND c.archive_state = 'deleted')::bigint AS after_archive_bytes,
         min(c.sealed_at) FILTER (
           WHERE present AND c.archive_state = 'deleted') AT TIME ZONE 'UTC'
           AS oldest_after_archive_at,
         count(*) FILTER (WHERE quarantined) AS quarantined_blocks,
         sum(c.quarantined_bytes) FILTER (WHERE quarantined)::bigint AS quarantined_bytes,
         count(*) FILTER (WHERE held_here) AS held_blocks,
         sum(c.media_bytes) FILTER (WHERE held_here)::bigint AS held_bytes,
         sum(c.media_bytes) FILTER (
           WHERE held_here AND c.archive_state = 'not_required')::bigint AS held_local_only_bytes,
         sum(c.media_bytes) FILTER (
           WHERE held_here AND c.archive_state = 'deleted')::bigint AS held_after_archive_bytes,
         count(*) FILTER (
           WHERE held AND NOT quarantined AND c.archive_state = 'missing')
           AS held_missing
  FROM platform.camera_recording_catalog AS c
  CROSS JOIN LATERAL (SELECT c.id IN (SELECT id FROM held) AS held) AS hold
  CROSS JOIN LATERAL (
    SELECT c.local_state = 'present' AS present,
           c.local_state = 'quarantined' AS quarantined,
           c.archive_state NOT IN ('not_required', 'verified', 'deleted') AS unarchived,
           c.local_state = 'present' AND c.archive_state <> 'verified' AND held AS held_here
  ) AS block
  WHERE (c.local_state = 'present'
      OR c.local_state = 'quarantined'
      OR c.archive_state = 'missing')
    AND ($1::text IS NULL OR c.storage_id = $1::text::uuid)
  GROUP BY c.storage_id
  """

  @recent_sql """
  SELECT storage_id::text, camera_source_id::text, stream_profile_id::text,
         count(*) FILTER (WHERE sealed_at >= $1::timestamptz AT TIME ZONE 'UTC') AS blocks_15m,
         sum(media_bytes) FILTER (
           WHERE sealed_at >= $1::timestamptz AT TIME ZONE 'UTC')::bigint AS bytes_15m,
         count(*) AS blocks_6h,
         sum(media_bytes)::bigint AS bytes_6h,
         min(sealed_at) AT TIME ZONE 'UTC' AS oldest_sealed_at,
         max(sealed_at) AT TIME ZONE 'UTC' AS newest_sealed_at
  FROM platform.camera_recording_catalog
  WHERE sealed_at >= $2::timestamptz AT TIME ZONE 'UTC' AND local_state <> 'quarantined'
  GROUP BY storage_id, camera_source_id, stream_profile_id
  """

  # Footage that needs attention, in counts. A quarantined block has the size that
  # was found on disk.
  @backlog_sql """
  SELECT waiting.*, missing.*, quarantined.*
  FROM (
    SELECT count(*) AS unarchived_count,
           COALESCE(sum(
             CASE WHEN quarantine_reason IS NOT NULL AND local_state IN ('quarantined', 'reclaiming')
                  THEN quarantined_bytes ELSE media_bytes END
           ), 0)::bigint AS unarchived_bytes,
           min(COALESCE(sealed_at, local_state_at)) AT TIME ZONE 'UTC' AS oldest_unarchived_at,
           count(*) FILTER (WHERE archive_state = 'awaiting_binding') AS awaiting_binding_count,
           count(*) FILTER (WHERE archive_state = 'pending') AS pending_count,
           count(*) FILTER (WHERE archive_state = 'failed_retryable') AS failed_retryable_count,
           count(*) FILTER (WHERE archive_state = 'failed_terminal') AS failed_terminal_count
    FROM platform.camera_recording_catalog
    WHERE archive_state IN ('awaiting_binding', 'pending', 'failed_retryable')
       OR archive_state = 'failed_terminal'
  ) AS waiting
  CROSS JOIN (
    SELECT count(*) AS missing_count
    FROM platform.camera_recording_catalog
    WHERE archive_state = 'missing'
  ) AS missing
  CROSS JOIN (
    SELECT count(*) AS quarantined_count,
           COALESCE(sum(quarantined_bytes) FILTER (WHERE local_state = 'quarantined'), 0)::bigint
             AS quarantined_bytes,
           count(*) FILTER (WHERE quarantine_reason = 'unattributable') AS unattributable_count
    FROM platform.camera_recording_catalog
    WHERE quarantine_reason IS NOT NULL AND local_state IN ('quarantined', 'reclaiming')
  ) AS quarantined
  """

  @archived_sql """
  SELECT COALESCE(sum(copy.bytes), 0)::bigint
  FROM platform.camera_recording_catalog AS c
  CROSS JOIN LATERAL platform.camera_archive_copy(c) AS copy
  WHERE c.archive_state = 'verified'
    AND c.archived_at >= $2::timestamptz AT TIME ZONE 'UTC'
    AND ($1::text IS NULL OR c.storage_id = $1::text::uuid)
  """

  @doc false
  @spec same_storage_sql() :: String.t()
  def same_storage_sql, do: @same_storage

  @doc "Usage of every destination and every recorder."
  @spec load(DateTime.t()) :: {:ok, t()} | {:error, term()}
  def load(%DateTime{} = now) do
    with {:ok, archive} <- archive(nil, now),
         {:ok, local} <- local(),
         {:ok, recent} <- recent(now),
         do: {:ok, new(archive: archive, local: local, recent: recent)}
  end

  @doc "Usage from partial rows. Figures that are left out are zero."
  @spec new(map() | keyword()) :: t()
  def new(rows) do
    %{
      archive: rows |> rows(:archive) |> Enum.map(&archive_row/1),
      local: rows |> rows(:local) |> Enum.map(&local_row/1),
      recent: rows |> rows(:recent) |> Enum.map(&recent_row/1)
    }
  end

  defp rows(rows, key), do: Access.get(rows, key) || []

  @doc """
  What the destinations that share the storage of `binding_id` hold, per camera
  stream, or every destination for `nil`.

  With `as_of` the figures are the ones at that moment, which starts an hour.
  """
  @spec archive(String.t() | nil, DateTime.t(), DateTime.t() | nil) ::
          {:ok, [archive_row()]} | {:error, term()}
  def archive(binding_id, %DateTime{} = now, as_of \\ nil) do
    week = now |> DateTime.shift(week: -1) |> start_of_hour()
    day = now |> DateTime.shift(day: -1) |> start_of_hour()

    with {:ok, stored} <-
           with_moves(@stored_sql, week, [binding_id, as_of, week, day]),
         {:ok, exceptions} <- query(@exceptions_sql, [binding_id, as_of, week]) do
      {:ok, sum_by(stored ++ exceptions, &Map.take(&1, [:archive_binding_id | stream_keys()]))}
    end
  end

  @doc "How many bytes the storage of `binding_id` holds now. Only reads the kept totals."
  @spec stored_bytes(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def stored_bytes(binding_id) do
    with {:ok, %{rows: [[bytes]]}} <- Repo.query(@stored_bytes_sql, [binding_id]),
         do: {:ok, bytes}
  end

  @doc "Archive rows by `{camera_source_id, stream_profile_id}`, over all their destinations."
  @spec by_stream([archive_row()]) :: %{{String.t() | nil, String.t() | nil} => archive_row()}
  def by_stream(rows) do
    rows
    |> sum_by(&Map.take(&1, stream_keys()))
    |> Map.new(&{{&1.camera_source_id, &1.stream_profile_id}, &1})
  end

  @doc """
  What was uploaded to and removed from the storage of `binding_id` on each UTC
  day from `from` up to and including `to`. Days without either are left out.
  """
  @spec days(String.t() | nil, Date.t(), Date.t()) :: {:ok, [day()]} | {:error, term()}
  def days(binding_id, %Date{} = from, %Date{} = to) do
    start = DateTime.new!(from, ~T[00:00:00.000000])

    with_moves(@days_sql, start, [
      binding_id,
      DateTime.new!(Date.add(to, 1), ~T[00:00:00.000000]),
      start
    ])
  end

  @doc "A day without uploads or removals."
  @spec empty_day(Date.t()) :: day()
  def empty_day(date), do: @moved_figures |> Map.new(&{&1, 0}) |> Map.put(:date, date)

  @doc "What is on disk per recorder, or on one recorder."
  @spec local(String.t() | nil) :: {:ok, [local_row()]} | {:error, term()}
  def local(storage_id \\ nil) do
    with {:ok, rows} <- query(@local_sql, [storage_id, nil]),
         do: {:ok, Enum.map(rows, &local_row/1)}
  end

  @doc "What each camera stream recorded in the last 15 minutes and 6 hours."
  @spec recent(DateTime.t()) :: {:ok, [recent_row()]} | {:error, term()}
  def recent(%DateTime{} = now) do
    with {:ok, rows} <-
           query(@recent_sql, [DateTime.shift(now, minute: -15), DateTime.shift(now, hour: -6)]),
         do: {:ok, Enum.map(rows, &recent_row/1)}
  end

  @typedoc "Counts of footage that is not archived, missing from the archive, or quarantined."
  @type backlog :: %{
          unarchived_count: non_neg_integer(),
          unarchived_bytes: non_neg_integer(),
          oldest_unarchived_at: DateTime.t() | nil,
          awaiting_binding_count: non_neg_integer(),
          pending_count: non_neg_integer(),
          failed_retryable_count: non_neg_integer(),
          failed_terminal_count: non_neg_integer(),
          missing_count: non_neg_integer(),
          quarantined_count: non_neg_integer(),
          quarantined_bytes: non_neg_integer(),
          unattributable_count: non_neg_integer()
        }

  @doc "How much footage is not archived, missing from the archive, or quarantined."
  @spec backlog() :: {:ok, backlog()} | {:error, term()}
  def backlog do
    with {:ok, [counts]} <- query(@backlog_sql, []), do: {:ok, counts}
  end

  @doc "Reservations that did not become a recording, per recorder and state."
  @spec unadopted_reservations() ::
          {:ok,
           [%{storage_id: String.t(), reconciliation_state: String.t(), count: pos_integer()}]}
          | {:error, term()}
  def unadopted_reservations do
    query(
      """
      SELECT storage_id::text, reconciliation_state, count(*) AS count
      FROM platform.camera_recording_blocks
      WHERE reconciliation_state <> 'adopted'
      GROUP BY storage_id, reconciliation_state
      """,
      []
    )
  end

  @doc "Bytes archived since `since` and still stored, from one recorder or from all."
  @spec archived_since(String.t() | nil, DateTime.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def archived_since(storage_id, %DateTime{} = since) do
    with {:ok, %{rows: [[bytes]]}} <- Repo.query(@archived_sql, [storage_id, since]),
         do: {:ok, bytes}
  end

  # Hours are kept for 40 days (@hours_kept_days). Only a usage report for an older
  # day that was never computed needs more, once.
  defp with_moves(sql, since, params) do
    if DateTime.diff(DateTime.utc_now(), since, :day) < @hours_kept_days do
      query("WITH #{@destinations}, #{@kept_moves} #{sql}", params)
    else
      query("WITH #{@destinations}, #{@catalog_moves} #{sql}", params,
        timeout: to_timeout(minute: 10)
      )
    end
  end

  defp query(sql, params, opts \\ []) do
    with {:ok, %{columns: columns, rows: rows}} <- Repo.query(sql, params, opts) do
      keys = Enum.map(columns, &String.to_existing_atom/1)
      {:ok, Enum.map(rows, &(keys |> Enum.zip(&1) |> Map.new()))}
    end
  end

  defp sum_by(rows, key) do
    for {key, group} <- Enum.group_by(rows, key),
        do: Enum.reduce(group, archive_row(key), &add/2)
  end

  defp add(row, sum) do
    Map.merge(sum, row, fn
      :measured_since, one, other -> earliest(one, other)
      key, one, other when key in @archive_figures -> one + (other || 0)
      _key, one, _other -> one
    end)
  end

  defp earliest(nil, other), do: other
  defp earliest(one, nil), do: one
  defp earliest(one, other), do: Enum.min([one, other], DateTime)

  defp start_of_hour(at),
    do: at |> DateTime.truncate(:second) |> Map.merge(%{minute: 0, second: 0})

  defp stream_keys, do: [:camera_source_id, :stream_profile_id]

  defp archive_row(attrs) do
    row(@archive_figures, [:archive_binding_id, :measured_since | stream_keys()], attrs)
  end

  defp local_row(attrs), do: row(@local_figures, [:storage_id, :oldest_after_archive_at], attrs)

  defp recent_row(attrs) do
    row(
      @recent_figures,
      [:storage_id, :oldest_sealed_at, :newest_sealed_at | stream_keys()],
      attrs
    )
  end

  defp row(figures, others, attrs) do
    given = attrs |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()
    figures |> Map.new(&{&1, 0}) |> Map.merge(Map.new(others, &{&1, nil})) |> Map.merge(given)
  end
end
