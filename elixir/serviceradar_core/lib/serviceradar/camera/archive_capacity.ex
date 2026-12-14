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
  alias ServiceRadar.Camera.RecordingUsage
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

  @type usage :: %{
          stored_bytes: non_neg_integer(),
          pinned_bytes: non_neg_integer(),
          queued_bytes: non_neg_integer(),
          pinned_7d_bytes: non_neg_integer(),
          cameras: [RecordingUsage.archive_row()]
        }

  @type read_pinned_bytes :: (String.t() -> {:ok, non_neg_integer()} | {:error, term()})

  @same_storage RecordingUsage.same_storage_sql()

  # Oldest footage first, only as many copies as it takes to free $2 bytes. Each
  # destination gives its own oldest copies from an index, so the rest of the
  # footage is not read.
  @overwritable_sql """
  WITH same_storage AS (#{@same_storage}),
  already_freeing AS (
    SELECT COALESCE(sum(copy.bytes), 0) AS bytes
    FROM platform.camera_recording_catalog AS c
    CROSS JOIN LATERAL platform.camera_archive_copy(c) AS copy
    WHERE c.id = ANY ($3::text[]::uuid[])
      AND c.archive_binding_id IN (SELECT id FROM same_storage)
  ),
  oldest AS (
    SELECT copies.*
    FROM same_storage
    CROSS JOIN LATERAL (
      SELECT c.id, c.timeline_start_us, copy.bytes
      FROM platform.camera_recording_catalog AS c
      CROSS JOIN LATERAL platform.camera_archive_copy(c) AS copy
      WHERE c.archive_binding_id = same_storage.id
        AND c.archive_state = 'verified'
        AND c.local_state <> 'quarantined'
        AND c.archive_last_error_class IS DISTINCT FROM '#{@blocked_class}'
        AND c.id <> ALL ($3::text[]::uuid[])
        AND NOT EXISTS (
          SELECT 1
          FROM platform.camera_recording_holds AS h
          WHERE h.state = 'accepted'
            AND h.camera_source_id = c.camera_source_id
            AND (h.stream_profile_id IS NULL OR h.stream_profile_id = c.stream_profile_id)
            AND h.end_us > c.timeline_start_us
            AND h.start_us < c.timeline_end_us
        )
      ORDER BY c.timeline_start_us, c.id
      LIMIT $4
    ) AS copies
    ORDER BY copies.timeline_start_us, copies.id
    LIMIT $4
  ),
  candidates AS (
    SELECT id, timeline_start_us,
           sum(bytes) OVER (ORDER BY timeline_start_us, id) - bytes AS freed_before
    FROM oldest
  )
  SELECT id::text
  FROM candidates
  WHERE freed_before < $2::bigint - (SELECT bytes FROM already_freeing)
  ORDER BY timeline_start_us, id
  """

  @uploads_to_active_storage_sql """
  SELECT $2::text::uuid IN (#{@same_storage})
  """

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
    with {:ok, rows} <- RecordingUsage.archive(active_binding_id, now),
         do: {:ok, rows |> RecordingUsage.by_stream() |> Map.values() |> total()}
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
  @spec overwritable_entries(map(), map() | nil, [map()], pos_integer()) ::
          {:ok, [RecordingCatalogEntry.t()]} | {:error, term()}
  def overwritable_entries(settings, entitlement, selected, limit)
      when is_list(selected) and is_integer(limit) and limit > 0 do
    binding_id = settings.active_archive_binding_id

    with %{policy: :reap_oldest} = budget when is_binary(binding_id) <-
           budget(settings, entitlement),
         {:ok, stored_bytes} <- RecordingUsage.stored_bytes(binding_id),
         true <- stored_bytes >= budget.high_water_bytes,
         to_free = stored_bytes - budget.low_water_bytes,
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

  Footage that cannot be overwritten is part of what is stored, so it only
  matters between high water and the limit. Only there is `read_pinned_bytes`
  called, with the active binding's id. Finding that footage can take seconds, so
  it may return a figure that is a minute old. The limit itself is always checked
  against the current total.
  """
  @spec upload_held?(map(), map() | nil, String.t(), non_neg_integer(), read_pinned_bytes()) ::
          {:ok, boolean()} | {:error, term()}
  def upload_held?(settings, entitlement, binding_id, next_bytes, read_pinned_bytes)
      when is_function(read_pinned_bytes, 1) do
    active_id = settings.active_archive_binding_id

    with %{} = budget <- budget(settings, entitlement),
         {:ok, %{rows: [[true]]}} <-
           Repo.query(@uploads_to_active_storage_sql, [active_id, binding_id]),
         {:ok, stored_bytes} <- RecordingUsage.stored_bytes(active_id) do
      cond do
        stored_bytes + max(next_bytes, 1) > budget.limit_bytes ->
          {:ok, true}

        stored_bytes < budget.high_water_bytes ->
          {:ok, false}

        true ->
          with {:ok, pinned_bytes} <- read_pinned_bytes.(active_id),
               do: {:ok, pinned_bytes >= budget.high_water_bytes}
      end
    else
      nil -> {:ok, match?(%{hosted?: true}, entitlement)}
      {:ok, %{rows: [[false]]}} -> {:ok, false}
      {:error, _reason} = error -> error
    end
  end

  @doc "How much of what the active binding's storage holds cannot be overwritten."
  @spec pinned_bytes(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def pinned_bytes(active_binding_id) do
    with {:ok, usage} <- usage(active_binding_id, DateTime.utc_now()),
         do: {:ok, usage.pinned_bytes}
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
