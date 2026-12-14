defmodule ServiceRadar.Camera.ArchiveCapacity do
  @moduledoc """
  The archive's space limit: how much is used, which copies to overwrite when it
  fills, and when uploads have to wait.

  Space is the hard limit and the retention days are a goal inside it. The limit
  comes from the operator's object budget or, on a hosted install, from the
  applied storage entitlement.

  Usage counts what ServiceRadar stored in the active storage: every retained
  binding of the active `{endpoint, bucket}` plus, for control-plane
  destinations, every bucket issued under the same `provisioning_ref`
  (`ServiceRadar.Camera.ArchiveBinding.same_storage?/2`). Copies waiting to be
  uploaded are reported apart as `queued_bytes`: they are not stored yet, and
  counting them would let a backlog hold itself.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.Repo

  require Ash.Query

  @system_actor SystemActor.system(:camera_archive_capacity)
  @blocked_class "blocked_by_provider"
  @max_block_bytes 16 * 1024 * 1024

  @type budget :: %{
          limit_bytes: pos_integer(),
          high_water_bytes: non_neg_integer(),
          low_water_bytes: non_neg_integer(),
          high_water_percent: pos_integer(),
          low_water_percent: pos_integer(),
          policy: :reap_oldest | :stop_archiving,
          settings_revision: String.t()
        }

  @type camera_usage :: %{
          camera_source_id: String.t() | nil,
          stream_profile_id: String.t() | nil,
          stored_bytes: non_neg_integer(),
          pinned_bytes: non_neg_integer(),
          queued_bytes: non_neg_integer(),
          trailing_24h_bytes: non_neg_integer(),
          trailing_7d_bytes: non_neg_integer(),
          pinned_7d_bytes: non_neg_integer(),
          oldest_archived_at: DateTime.t() | nil,
          measured_since: DateTime.t() | nil
        }

  @type usage :: %{
          stored_bytes: non_neg_integer(),
          pinned_bytes: non_neg_integer(),
          queued_bytes: non_neg_integer(),
          pinned_7d_bytes: non_neg_integer(),
          cameras: [camera_usage()]
        }

  @type read_usage ::
          (String.t(), budget(), non_neg_integer() ->
             {:ok,
              %{
                :stored_bytes => non_neg_integer(),
                :pinned_bytes => non_neg_integer(),
                optional(atom()) => term()
              }}
             | {:error, term()})

  @same_bucket """
  SELECT retained.id
  FROM platform.camera_archive_bindings AS active
  JOIN platform.camera_archive_bindings AS retained
    ON (retained.endpoint = active.endpoint AND retained.bucket = active.bucket)
    OR (retained.provisioning_ref = active.provisioning_ref
      AND active.provisioning_ref NOT LIKE 'operator:%')
  WHERE active.id = $1::text::uuid
  """

  @held """
  EXISTS (
    SELECT 1
    FROM platform.camera_recording_holds AS h
    WHERE h.state = 'accepted'
      AND h.camera_source_id = c.camera_source_id
      AND (h.stream_profile_id IS NULL OR h.stream_profile_id = c.stream_profile_id)
      AND h.end_us > c.timeline_start_us
      AND h.start_us < c.timeline_end_us
  )
  """

  @receipt_bytes """
  LEFT JOIN LATERAL (
    SELECT sum((object->>'length')::bigint)::bigint AS bytes
    FROM unnest(r.objects) AS object
  ) AS receipt ON true
  """

  @catalog_receipt_bytes """
  LEFT JOIN platform.camera_nvr_archive_receipts AS r ON r.id = c.nvr_archive_receipt_id
  #{@receipt_bytes}
  """

  # Pinned copies are in the bucket and cannot be overwritten: held footage,
  # quarantined copies, and copies the provider refuses to delete. A receipt
  # without a catalog entry still occupies the bucket. Copies deleted since they
  # were archived count only in the upload rate.
  @usage_sql """
  WITH same_bucket AS (#{@same_bucket}),
  copies AS (
    SELECT c.camera_source_id,
           c.stream_profile_id,
           c.archived_at AT TIME ZONE 'UTC' AS archived_at,
           c.archive_state IN ('verified', 'deleting') AS stored,
           c.archive_state IN ('pending', 'failed_retryable') AS queued,
           (c.local_state = 'quarantined'
             OR c.archive_last_error_class IS NOT DISTINCT FROM '#{@blocked_class}'
             OR (c.archive_state = 'verified' AND #{@held})) AS pinned,
           COALESCE(
             receipt.bytes,
             CASE WHEN c.local_state = 'quarantined' THEN c.quarantined_bytes END,
             c.media_bytes,
             0
           ) AS bytes
    FROM platform.camera_recording_catalog AS c
    #{@catalog_receipt_bytes}
    WHERE (c.archive_state IN ('verified', 'deleting', 'pending', 'failed_retryable')
        OR (c.archive_state = 'deleted'
          AND c.archived_at >= $2::timestamptz AT TIME ZONE 'UTC' - interval '7 days'))
      AND CASE WHEN c.local_state = 'quarantined' THEN c.quarantine_binding_id
               ELSE c.archive_binding_id
          END IN (SELECT id FROM same_bucket)
    UNION ALL
    SELECT NULL, NULL, r.verified_at AT TIME ZONE 'UTC', true, false, true,
           COALESCE(receipt.bytes, 0)
    FROM platform.camera_nvr_archive_receipts AS r
    #{@receipt_bytes}
    WHERE r.archive_binding_id IN (SELECT id FROM same_bucket)
      AND NOT EXISTS (
        SELECT 1
        FROM platform.camera_recording_catalog AS c
        WHERE c.storage_id = r.storage_id AND c.block_key = r.block_key
      )
  )
  SELECT camera_source_id::text,
         stream_profile_id::text,
         COALESCE(sum(bytes) FILTER (WHERE stored), 0)::bigint,
         COALESCE(sum(bytes) FILTER (WHERE stored AND pinned), 0)::bigint,
         COALESCE(sum(bytes) FILTER (WHERE queued), 0)::bigint,
         COALESCE(sum(bytes) FILTER (
           WHERE NOT queued AND archived_at >= $2::timestamptz - interval '24 hours'), 0)::bigint,
         COALESCE(sum(bytes) FILTER (
           WHERE NOT queued AND archived_at >= $2::timestamptz - interval '7 days'), 0)::bigint,
         COALESCE(sum(bytes) FILTER (
           WHERE stored AND pinned
             AND archived_at >= $2::timestamptz - interval '7 days'), 0)::bigint,
         min(archived_at) FILTER (WHERE stored),
         min(archived_at) FILTER (WHERE NOT queued)
  FROM copies
  GROUP BY camera_source_id, stream_profile_id
  """

  # Oldest footage first, only as many copies as it takes to free $2 bytes.
  @overwritable_sql """
  WITH same_bucket AS (#{@same_bucket}),
  already_freeing AS (
    SELECT COALESCE(sum(COALESCE(receipt.bytes, c.media_bytes, 0)), 0) AS bytes
    FROM platform.camera_recording_catalog AS c
    #{@catalog_receipt_bytes}
    WHERE c.id::text = ANY ($3::text[])
      AND c.archive_binding_id IN (SELECT id FROM same_bucket)
  ),
  candidates AS (
    SELECT c.id,
           c.timeline_start_us,
           sum(COALESCE(receipt.bytes, c.media_bytes, 0))
             OVER (ORDER BY c.timeline_start_us, c.id)
             - COALESCE(receipt.bytes, c.media_bytes, 0) AS freed_before
    FROM platform.camera_recording_catalog AS c
    #{@catalog_receipt_bytes}
    WHERE c.archive_state = 'verified'
      AND c.local_state <> 'quarantined'
      AND c.archive_last_error_class IS DISTINCT FROM '#{@blocked_class}'
      AND c.archive_binding_id IN (SELECT id FROM same_bucket)
      AND c.id::text <> ALL ($3::text[])
      AND NOT #{@held}
  )
  SELECT id::text
  FROM candidates
  WHERE freed_before < $2::bigint - (SELECT bytes FROM already_freeing)
  ORDER BY timeline_start_us, id
  LIMIT $4
  """

  @uploads_to_active_bucket_sql """
  SELECT $2::text::uuid IN (#{@same_bucket})
  """

  @doc false
  @spec same_bucket_sql() :: String.t()
  def same_bucket_sql, do: @same_bucket

  @doc false
  @spec receipt_bytes_sql() :: String.t()
  def receipt_bytes_sql, do: @receipt_bytes

  @doc false
  @spec catalog_receipt_bytes_sql() :: String.t()
  def catalog_receipt_bytes_sql, do: @catalog_receipt_bytes

  @doc """
  The space limit that applies now, or `nil` when the archive has none.

  Without a recorded policy a full archive pauses uploads, because deleting
  footage needs an explicit choice. A hosted install has no limit of its own
  until its entitlement is applied, and a disabled one is not a limit of zero:
  uploads are held and stored footage stays.
  """
  @spec budget(map(), map() | nil) :: budget() | nil
  def budget(_settings, %{hosted?: true, applied?: applied?}) when applied? != true, do: nil

  def budget(settings, entitlement) when is_map(settings) do
    settings
    |> RecordingArchiveSettings.apply_entitlement_bounds(entitlement)
    |> build_budget(entitlement)
  end

  defp build_budget(%{object_budget_mode: :limited, object_budget_bytes: limit} = settings, ent)
       when is_integer(limit) and limit > 0 do
    high = settings.object_high_water_percent || 90
    low = settings.object_low_water_percent || 80

    %{
      limit_bytes: limit,
      high_water_bytes: div(limit * high, 100),
      low_water_bytes: div(limit * low, 100),
      high_water_percent: high,
      low_water_percent: low,
      policy: RecordingArchiveSettings.effective_object_capacity_policy(settings),
      settings_revision: settings_revision(settings, ent)
    }
  end

  defp build_budget(_settings, _entitlement), do: nil

  @doc "Whether the limit that applies now is kept by overwriting the oldest footage."
  @spec reaper_enabled?(map(), map() | nil) :: boolean()
  def reaper_enabled?(settings, entitlement),
    do: match?(%{policy: :reap_oldest}, budget(settings, entitlement))

  @doc "What the active storage holds, in total and per camera stream."
  @spec usage(String.t() | nil, DateTime.t()) :: {:ok, usage()} | {:error, term()}
  def usage(nil, %DateTime{}), do: {:ok, total([])}

  def usage(active_binding_id, %DateTime{} = now) do
    with {:ok, %{rows: rows}} <- Repo.query(@usage_sql, [active_binding_id, now]) do
      {:ok, rows |> Enum.map(&camera_usage/1) |> total()}
    end
  end

  defp camera_usage([
         camera,
         profile,
         stored,
         pinned,
         queued,
         day,
         week,
         pinned_week,
         oldest,
         measured_since
       ]) do
    %{
      camera_source_id: camera,
      stream_profile_id: profile,
      stored_bytes: stored,
      pinned_bytes: pinned,
      queued_bytes: queued,
      trailing_24h_bytes: day,
      trailing_7d_bytes: week,
      pinned_7d_bytes: pinned_week,
      oldest_archived_at: oldest,
      measured_since: measured_since
    }
  end

  defp total(cameras) do
    [:stored_bytes, :pinned_bytes, :queued_bytes, :pinned_7d_bytes]
    |> Map.new(fn key -> {key, cameras |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()} end)
    |> Map.put(:cameras, cameras)
  end

  @doc """
  The oldest copies to overwrite so that usage falls back to low water.

  Empty unless the policy is `:reap_oldest` and usage has reached high water.
  `selected` are entries this pass is already deleting; those in the same storage
  count as freed.
  """
  @spec overwritable_entries(map(), map() | nil, DateTime.t(), [map()], pos_integer()) ::
          {:ok, [RecordingCatalogEntry.t()]} | {:error, term()}
  def overwritable_entries(settings, entitlement, now, selected, limit)
      when is_list(selected) and is_integer(limit) and limit > 0 do
    binding_id = settings.active_archive_binding_id

    with %{policy: :reap_oldest} = budget when is_binary(binding_id) <-
           budget(settings, entitlement),
         {:ok, usage} <- usage(binding_id, now),
         true <- usage.stored_bytes >= budget.high_water_bytes,
         to_free = usage.stored_bytes - budget.low_water_bytes,
         ids = Enum.map(selected, & &1.id),
         {:ok, %{rows: rows}} <-
           Repo.query(@overwritable_sql, [binding_id, to_free, ids, limit]) do
      load_oldest_first(List.flatten(rows))
    else
      {:error, _reason} = error -> error
      _nothing_to_free -> {:ok, []}
    end
  end

  @doc """
  Whether an upload to `binding_id` has to wait for space.

  It waits when it would exceed the limit, or when footage that cannot be
  overwritten has reached high water. Recording continues locally. The limit
  covers the active storage (the active bucket and, for control-plane
  destinations, every bucket under the same `provisioning_ref`), so an upload
  outside it never waits.

  A hosted plan always has a limit, so a hosted install without one waits.

  `read_usage` gets the active binding's id, the budget and `next_bytes`, and
  returns what the active storage holds.
  """
  @spec upload_held?(map(), map() | nil, String.t(), non_neg_integer(), read_usage()) ::
          {:ok, boolean()} | {:error, term()}
  def upload_held?(settings, entitlement, binding_id, next_bytes, read_usage)
      when is_function(read_usage, 3) do
    active_id = settings.active_archive_binding_id

    with %{} = budget <- budget(settings, entitlement),
         {:ok, %{rows: [[true]]}} <-
           Repo.query(@uploads_to_active_bucket_sql, [active_id, binding_id]),
         {:ok, usage} <- read_usage.(active_id, budget, next_bytes) do
      {:ok, paused?(budget, usage, next_bytes)}
    else
      nil -> {:ok, match?(%{hosted?: true}, entitlement)}
      {:ok, %{rows: [[false]]}} -> {:ok, false}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The rule behind `upload_held?/5`, for a budget and usage already at hand.
  Without a block to upload it asks about a full-size one.
  """
  @spec paused?(
          %{:high_water_bytes => number(), :limit_bytes => number(), optional(atom()) => term()},
          %{:stored_bytes => number(), :pinned_bytes => number(), optional(atom()) => term()},
          non_neg_integer()
        ) :: boolean()
  def paused?(budget, usage, next_bytes \\ @max_block_bytes) do
    usage.pinned_bytes >= budget.high_water_bytes or
      usage.stored_bytes + max(next_bytes, 1) > budget.limit_bytes
  end

  defp settings_revision(_settings, %{
         hosted?: true,
         recordings: %{entitlement_revision: revision}
       }),
       do: "entitlement:#{revision}"

  defp settings_revision(%{updated_at: %DateTime{} = updated_at}, _entitlement),
    do: DateTime.to_iso8601(updated_at)

  defp settings_revision(_settings, _entitlement), do: "default"

  defp load_oldest_first([]), do: {:ok, []}

  defp load_oldest_first(ids) do
    RecordingCatalogEntry
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.sort(timeline_start_us: :asc, id: :asc)
    |> Ash.read(actor: @system_actor)
  end
end
