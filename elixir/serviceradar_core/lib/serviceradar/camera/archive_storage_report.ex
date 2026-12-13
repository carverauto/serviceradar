defmodule ServiceRadar.Camera.ArchiveStorageReport do
  @moduledoc """
  What the recording archive uses and costs: bytes stored and free, bytes added
  and removed per day, the size it is heading for, and an estimated monthly bill.

  Figures cover what ServiceRadar stored in the active destination's bucket.
  The estimate is storage only, at the price the operator entered: request,
  download and minimum-duration charges differ per provider.
  """

  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadar.Camera.ArchiveRates
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Repo

  @history_days 30
  @average_days 7
  @days_per_month 30
  @bytes_per_gib 1_073_741_824

  @type day :: %{
          date: Date.t(),
          added_bytes: non_neg_integer(),
          removed_bytes: non_neg_integer()
        }

  # Receipts outlive the copies they describe, so days before a deletion keep
  # their uploads. Timestamps are stored in UTC without a zone.
  @daily_sql """
  WITH same_bucket AS (
    SELECT retained.id
    FROM platform.camera_archive_bindings AS active
    JOIN platform.camera_archive_bindings AS retained
      ON retained.endpoint = active.endpoint AND retained.bucket = active.bucket
    WHERE active.id = $1::text::uuid
  ),
  moved AS (
    SELECT r.verified_at::date AS day, receipt.bytes AS added, 0::bigint AS removed
    FROM platform.camera_nvr_archive_receipts AS r
    CROSS JOIN LATERAL (
      SELECT COALESCE(sum((object->>'length')::bigint), 0)::bigint AS bytes
      FROM unnest(r.objects) AS object
    ) AS receipt
    WHERE r.archive_binding_id IN (SELECT id FROM same_bucket)
      AND r.verified_at >= $2::date
    UNION ALL
    SELECT c.archive_state_at::date, 0::bigint, COALESCE(receipt.bytes, c.media_bytes, 0)
    FROM platform.camera_recording_catalog AS c
    LEFT JOIN platform.camera_nvr_archive_receipts AS r ON r.id = c.nvr_archive_receipt_id
    LEFT JOIN LATERAL (
      SELECT sum((object->>'length')::bigint)::bigint AS bytes
      FROM unnest(r.objects) AS object
    ) AS receipt ON true
    WHERE c.archive_state = 'deleted'
      AND c.archive_state_at >= $2::date
      AND c.archive_binding_id IN (SELECT id FROM same_bucket)
  ),
  first_upload AS (
    SELECT min(verified_at)::date AS day
    FROM platform.camera_nvr_archive_receipts
    WHERE archive_binding_id IN (SELECT id FROM same_bucket)
  )
  SELECT first_upload.day, moved.day, sum(added)::bigint, sum(removed)::bigint
  FROM first_upload
  LEFT JOIN moved ON true
  GROUP BY first_upload.day, moved.day
  """

  @doc "The report for the saved settings, for a user who may view recording settings."
  @spec load(keyword()) :: {:ok, map()} | {:error, term()}
  def load(opts) when is_list(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, overview} <- RecordingArchiveSettings.get_overview(opts),
         %{settings: settings, entitlement: entitlement} = overview,
         {:ok, usage} <- ArchiveCapacity.usage(settings.active_archive_binding_id, now),
         {:ok, rates} <- ArchiveRates.load(settings, entitlement, usage, now),
         {:ok, policies} <- CameraRecordingPolicies.list_policies(opts),
         {:ok, history} <- history(settings.active_archive_binding_id, DateTime.to_date(now)) do
      budget = ArchiveCapacity.budget(settings, entitlement) || %{}

      {:ok,
       %{
         configured?: is_binary(settings.active_archive_binding_id),
         hosted?: entitlement.hosted?,
         stored_bytes: usage.stored_bytes,
         pinned_bytes: usage.pinned_bytes,
         queued_bytes: usage.queued_bytes,
         oldest_archived_at: oldest(usage.cameras),
         limit_bytes: budget[:limit_bytes],
         policy: budget[:policy],
         object_retention_enforced?: overview.object_retention_enforced?,
         price_per_gib_month: settings.object_price_per_gib_month
       }
       |> Map.merge(history)
       |> Map.put(:rates, rates)
       |> Map.put(:streams, streams(usage.cameras, policies, settings, entitlement))
       |> project()}
    end
  end

  # Retention applies to stored footage whether or not its camera still records.
  defp streams(cameras, policies, settings, entitlement) do
    by_stream = Map.new(policies, &{{&1.camera_source_id, &1.stream_profile_id}, &1})

    for camera <- cameras do
      policy = Map.get(by_stream, {camera.camera_source_id, camera.stream_profile_id}, %{})

      retention =
        CameraRecordingPolicies.effective_policy_retention_details(policy, settings, entitlement)

      %{
        stored_bytes: camera.stored_bytes,
        pinned_bytes: camera.pinned_bytes,
        retention_days: retention.effective_days
      }
    end
  end

  @doc """
  Adds free space, daily averages, the expected size and the cost to `figures`.

  `:expected_bytes` is what the archive holds once every camera has reached its
  retention, capped by the space limit. It is `:growing` when recordings are kept
  without a time or space limit. While `:object_retention_enforced?` is false
  nothing is deleted, so no retention applies. A hosted install without a space
  limit has no applied plan for recordings, so its uploads are held.

  `:streams` holds what each camera stream has stored. Footage without a time
  limit stays in the expected size after its camera stops uploading.
  """
  @spec project(map()) :: map()
  def project(%{object_retention_enforced?: enforced?} = figures) do
    rates = if figures.hosted? and is_nil(figures.limit_bytes), do: [], else: figures.rates

    {endless, expiring} =
      rates
      |> Enum.filter(&(&1.rate_bytes_per_day > 0))
      |> Enum.split_with(&(not enforced? or &1.retention_days == :unlimited))

    kept_bytes =
      if enforced?,
        do: figures.pinned_bytes + unlimited_bytes(figures.streams),
        else: figures.stored_bytes

    expected = expected_bytes(endless, expiring, kept_bytes, figures.limit_bytes)
    growth = endless |> Enum.map(& &1.rate_bytes_per_day) |> Enum.sum()
    price = figures.price_per_gib_month

    figures
    |> Map.drop([:rates, :streams, :first_upload_on])
    |> Map.merge(%{
      free_bytes: figures.limit_bytes && max(0, figures.limit_bytes - figures.stored_bytes),
      added_per_day: average(figures, :added_bytes),
      removed_per_day: average(figures, :removed_bytes),
      expected_bytes: expected,
      cost: price && cost(price, figures.stored_bytes, expected, growth)
    })
  end

  defp unlimited_bytes(streams) do
    Enum.sum(
      for %{retention_days: :unlimited} = stream <- streams,
          do: stream.stored_bytes - stream.pinned_bytes
    )
  end

  defp expected_bytes([], expiring, kept_bytes, limit_bytes) do
    needed =
      expiring
      |> Enum.map(&(&1.rate_bytes_per_day * &1.retention_days))
      |> Enum.sum()
      |> round()
      |> Kernel.+(kept_bytes)

    min(needed, limit_bytes || needed)
  end

  defp expected_bytes(_endless, _expiring, _kept_bytes, limit_bytes), do: limit_bytes || :growing

  # What each month adds to the bill only matters while nothing caps it.
  defp cost(price, stored, :growing, rate) do
    %{
      now: monthly(price, stored),
      expected: nil,
      growth: monthly(price, round(rate * @days_per_month))
    }
  end

  defp cost(price, stored, expected, _rate),
    do: %{now: monthly(price, stored), expected: monthly(price, expected), growth: nil}

  defp monthly(price, bytes) do
    price |> Decimal.mult(bytes) |> Decimal.div(@bytes_per_gib) |> Decimal.round(2)
  end

  # Today is still filling up, so averages use complete days. Days before the
  # first upload do not count, or a new archive would look slower than it is.
  defp average(%{first_upload_on: nil}, _key), do: nil

  defp average(%{days: days, first_upload_on: first}, key) do
    complete =
      days
      |> Enum.drop(-1)
      |> Enum.take(-@average_days)
      |> Enum.reject(&Date.before?(&1.date, first))

    case complete do
      [] -> nil
      _ -> complete |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum() |> div(length(complete))
    end
  end

  @doc """
  Bytes uploaded to and removed from the binding's bucket on each of the last
  #{@history_days} UTC days, and the day of its first upload, whatever its age.
  """
  @spec history(String.t() | nil, Date.t()) ::
          {:ok, %{days: [day()], first_upload_on: Date.t() | nil}} | {:error, term()}
  def history(nil, today), do: {:ok, %{days: fill_days([], today), first_upload_on: nil}}

  def history(binding_id, today) do
    with {:ok, %{rows: [[first_upload_on | _] | _] = rows}} <-
           Repo.query(@daily_sql, [binding_id, first_day(today)]),
         do: {:ok, %{days: fill_days(rows, today), first_upload_on: first_upload_on}}
  end

  defp fill_days(rows, today) do
    by_day = Map.new(rows, fn [_first, day, added, removed] -> {day, {added, removed}} end)

    for date <- Date.range(first_day(today), today) do
      {added, removed} = Map.get(by_day, date, {0, 0})
      %{date: date, added_bytes: added, removed_bytes: removed}
    end
  end

  defp first_day(today), do: Date.add(today, 1 - @history_days)

  defp oldest(cameras) do
    cameras
    |> Enum.map(& &1.oldest_archived_at)
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end
end
