defmodule ServiceRadar.Camera.ArchiveRetention do
  @moduledoc """
  Catalog side of object retention: which archive copies are due for deletion,
  and the state changes that follow a provider's answer.

  Nothing here talks to the object store. `ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJob`
  deletes the objects and reports back through `complete/3`, `refused/3`,
  `missing/4` and `failed/3`. The disposition steps and the catalog state of one
  outcome are committed in one transaction.

  A copy is due when it is `:verified`, its entry is not quarantined, no accepted
  hold covers it, and `archived_at` is older than the effective retention of its
  camera: the recording policy's override, otherwise the deployment setting,
  either one capped by an applied plan maximum. `unlimited` without a plan
  maximum is never due.
  """

  import Ash.Expr

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.Camera.RecordingDisposition
  alias ServiceRadar.Camera.RecordingHold
  alias ServiceRadar.Camera.RecordingHolds
  alias ServiceRadar.Edge.RecoveryTransaction
  alias ServiceRadar.Repo

  require Ash.Query

  @system_actor SystemActor.system(:camera_archive_retention)
  @actor_id "system:camera_archive_retention"
  @blocked_class "blocked_by_provider"
  @blocked_retry_hours 24

  # A hold that lists an entry as unavailable does not pin it, but this query
  # still skips it: the copy then expires when the hold is released.
  # begin_copy_deletion_intent/4 decides again under the row lock.
  # Each camera stream gives its own oldest copies from an index, because their
  # retention differs: one that keeps everything would otherwise be read in full.
  @due_sql """
  SELECT due.id::text, retention.days::integer
  FROM (
    SELECT DISTINCT camera_source_id, stream_profile_id
    FROM platform.camera_archive_totals
    WHERE cataloged AND copies > 0
  ) AS stream
  LEFT JOIN platform.camera_recording_policies AS p
    ON p.camera_source_id = stream.camera_source_id
   AND p.stream_profile_id = stream.stream_profile_id
  CROSS JOIN LATERAL (
    SELECT CASE p.archive_retention_override_mode
             WHEN 'unlimited' THEN $2::integer
             WHEN 'limited' THEN LEAST(p.archive_retention_days_override, $2::integer)
             ELSE $1::integer
           END AS days
  ) AS retention
  CROSS JOIN LATERAL (
    SELECT c.id, c.archived_at
    FROM platform.camera_recording_catalog AS c
    WHERE c.camera_source_id = stream.camera_source_id
      AND c.stream_profile_id = stream.stream_profile_id
      AND c.archive_state = 'verified'
      AND c.local_state <> 'quarantined'
      AND c.archived_at <= $3::timestamptz AT TIME ZONE 'UTC' - make_interval(days => retention.days::integer)
      AND (c.archive_last_error_class IS DISTINCT FROM $4
           OR c.archive_state_at <= $3::timestamptz AT TIME ZONE 'UTC' - make_interval(hours => $5))
      AND NOT EXISTS (
        SELECT 1
        FROM platform.camera_recording_holds AS h
        WHERE h.state = 'accepted'
          AND h.camera_source_id = c.camera_source_id
          AND (h.stream_profile_id IS NULL OR h.stream_profile_id = c.stream_profile_id)
          AND h.end_us > c.timeline_start_us
          AND h.start_us < c.timeline_end_us
      )
    ORDER BY c.archived_at
    LIMIT $6
  ) AS due
  ORDER BY due.archived_at, due.id
  LIMIT $6
  """

  @doc """
  Verified archive copies past their effective retention, oldest first, each with
  the number of days that applied to it.

  A copy whose delete the provider refused is offered again after a day.
  """
  @spec due_entries(map(), map() | nil, DateTime.t(), pos_integer()) ::
          {:ok, [{RecordingCatalogEntry.t(), pos_integer()}]} | {:error, term()}
  def due_entries(settings, entitlement, %DateTime{} = now, limit)
      when is_map(settings) and is_integer(limit) and limit > 0 do
    retention = RecordingArchiveSettings.effective_archive_retention(settings, entitlement)

    params = [
      if(is_integer(retention.effective_days), do: retention.effective_days),
      retention.plan_max_days,
      now,
      @blocked_class,
      @blocked_retry_hours,
      limit
    ]

    with {:ok, %{rows: rows}} <- Repo.query(@due_sql, params),
         days_by_id = Map.new(rows, fn [id, days] -> {id, days} end),
         {:ok, entries} <- load_in_order(Map.keys(days_by_id)) do
      {:ok, Enum.map(entries, &{&1, Map.fetch!(days_by_id, &1.id)})}
    end
  end

  @doc """
  Entries an earlier pass left in `:deleting`, least recently attempted first.
  """
  @spec resumable_entries(DateTime.t(), pos_integer()) ::
          {:ok, [RecordingCatalogEntry.t()]} | {:error, term()}
  def resumable_entries(%DateTime{} = now, limit) when is_integer(limit) and limit > 0 do
    blocked_cutoff = DateTime.shift(now, hour: -@blocked_retry_hours)

    RecordingCatalogEntry
    |> Ash.Query.filter(
      archive_state == :deleting and local_state != :quarantined and
        (is_nil(archive_last_error_class) or archive_last_error_class != @blocked_class or
           archive_state_at <= ^blocked_cutoff)
    )
    |> Ash.Query.sort(archive_state_at: :asc, id: :asc)
    |> Ash.Query.limit(limit)
    |> Ash.read(actor: @system_actor)
  end

  @doc """
  Commits the decision to delete one copy, after the hold check under its row
  lock. `attrs` carry the `:reason`: `:object_retention` or `:object_capacity`.
  """
  @spec begin(RecordingCatalogEntry.t(), map(), DateTime.t()) ::
          {:ok, %{entry: RecordingCatalogEntry.t(), disposition: RecordingDisposition.t()}}
          | {:error, term()}
  def begin(%RecordingCatalogEntry{} = entry, attrs, %DateTime{} = now) when is_map(attrs) do
    attrs = Map.put(attrs, :actor_id, @actor_id)

    RecordingHolds.begin_copy_deletion_intent(entry.id, :archive, attrs,
      actor: @system_actor,
      now: now
    )
  end

  @doc "The disposition that authorized the deletion of an entry already in `:deleting`."
  @spec requested_disposition(RecordingCatalogEntry.t()) ::
          {:ok, RecordingDisposition.t()} | {:error, term()}
  def requested_disposition(%RecordingCatalogEntry{id: id}) do
    RecordingDisposition
    |> Ash.Query.for_read(:for_catalog_entry, %{catalog_entry_id: id}, actor: @system_actor)
    |> Ash.Query.filter(copy == :archive and step == :requested)
    |> Ash.read(actor: @system_actor)
    |> case do
      {:ok, []} -> {:error, :deletion_not_requested}
      {:ok, rows} -> {:ok, List.last(rows)}
      {:error, _} = error -> error
    end
  end

  @doc "Every object is confirmed absent: the copy is `:deleted`, which is terminal."
  @spec complete(RecordingCatalogEntry.t(), RecordingDisposition.t(), DateTime.t()) ::
          {:ok, RecordingCatalogEntry.t()} | {:error, term()}
  def complete(entry, %RecordingDisposition{reason: reason} = disposition, now)
      when reason in [:object_retention, :object_capacity] do
    transact(fn ->
      with {:ok, _} <- step(disposition, :executed),
           {:ok, _} <- step(disposition, :verified_absent) do
        transition(entry, %{
          archive_state: :deleted,
          archive_deleted_reason: reason,
          archive_state_at: now,
          archive_last_error_class: nil
        })
      end
    end)
  end

  def complete(_entry, _disposition, _now), do: {:error, :unexpected_deletion_reason}

  @doc """
  The provider refused the delete, for example because of an object lock.

  The copy goes back to `:verified` only while it is still whole. Once an object
  is gone the entry stays in `:deleting`, because it can no longer be played.
  """
  @spec refused(RecordingCatalogEntry.t(), RecordingDisposition.t(), keyword()) ::
          {:ok, RecordingCatalogEntry.t()} | {:error, term()}
  def refused(entry, disposition, opts) do
    state = if Keyword.fetch!(opts, :intact?), do: :verified, else: :deleting

    transact(fn ->
      with {:ok, _} <- step(disposition, :failed, %{error_class: @blocked_class}) do
        transition(entry, %{
          archive_state: state,
          archive_state_at: Keyword.fetch!(opts, :now),
          archive_last_error_class: @blocked_class
        })
      end
    end)
  end

  @doc """
  The copy is not the one the receipt describes: an object differs
  (`object_changed`) or was already gone (`object_absent`). Nothing is deleted and
  the copy is `:missing`.
  """
  @spec missing(
          RecordingCatalogEntry.t(),
          RecordingDisposition.t() | nil,
          String.t(),
          DateTime.t()
        ) :: {:ok, map()} | {:error, term()}
  def missing(entry, disposition, error_class, now) when is_binary(error_class) do
    transact(fn ->
      with {:ok, _} <- failed_step(disposition, error_class) do
        RecordingHolds.mark_archive_missing_and_fallback_pin(
          entry.id,
          %{error_class: error_class},
          actor: @system_actor,
          now: now
        )
      end
    end)
  end

  @doc """
  The outcome is unknown. The entry stays in `:deleting` for a later pass, behind
  the others that are waiting.
  """
  @spec failed(RecordingCatalogEntry.t(), String.t(), DateTime.t()) ::
          {:ok, RecordingCatalogEntry.t()} | {:error, term()}
  def failed(entry, error_class, now) when is_binary(error_class) do
    transition(entry, %{
      archive_state: :deleting,
      archive_state_at: now,
      archive_last_error_class: error_class
    })
  end

  defp transact(fun),
    do: RecoveryTransaction.run([RecordingCatalogEntry, RecordingHold, RecordingDisposition], fun)

  defp failed_step(nil, _class), do: {:ok, nil}
  defp failed_step(disposition, class), do: step(disposition, :failed, %{error_class: class})

  defp step(disposition, step, extra \\ %{}) do
    RecordingHolds.record_disposition_step(disposition, step, extra, actor: @system_actor)
  end

  defp transition(entry, attrs) do
    entry
    |> Ash.Changeset.for_update(:transition_archive_state, attrs)
    |> Ash.Changeset.filter(expr(archive_state == :deleting))
    |> Ash.update(actor: @system_actor)
  end

  defp load_in_order([]), do: {:ok, []}

  defp load_in_order(ids) do
    RecordingCatalogEntry
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.sort(archived_at: :asc, id: :asc)
    |> Ash.read(actor: @system_actor)
  end
end
