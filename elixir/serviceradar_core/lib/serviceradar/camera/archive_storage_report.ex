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
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Repo
  alias ServiceRadar.Storage.StorageEntitlements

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
  )
  SELECT day, sum(added)::bigint, sum(removed)::bigint
  FROM moved
  GROUP BY day
  """

  @doc "The report for the saved settings, for a user who may view recording settings."
  @spec load(keyword()) :: {:ok, map()} | {:error, term()}
  def load(opts) when is_list(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- RecordingArchiveSettings.authorize_recording_read(opts),
         {:ok, settings} <- RecordingArchiveSettings.get_settings(opts),
         entitlement = StorageEntitlements.effective_state(),
         {:ok, usage} <- ArchiveCapacity.usage(settings.active_archive_binding_id, now),
         {:ok, rates} <- ArchiveRates.load(settings, entitlement, usage, now),
         {:ok, days} <- history(settings.active_archive_binding_id, DateTime.to_date(now)) do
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
         days: days,
         price_per_gib_month: settings.object_price_per_gib_month
       }
       |> Map.put(:rates, rates)
       |> project()}
    end
  end

  @doc """
  Adds free space, daily averages, the expected size and the cost to `figures`.

  `:expected_bytes` is what the archive holds once every camera has reached its
  retention, capped by the space limit. It is `:growing` when recordings are kept
  without a time or space limit.
  """
  @spec project(map()) :: map()
  def project(%{rates: rates} = figures) do
    rate = rates |> Enum.map(& &1.rate_bytes_per_day) |> Enum.sum()
    expected = expected_bytes(rates, figures.pinned_bytes, figures.limit_bytes)
    price = figures.price_per_gib_month

    figures
    |> Map.delete(:rates)
    |> Map.merge(%{
      free_bytes: figures.limit_bytes && max(0, figures.limit_bytes - figures.stored_bytes),
      added_per_day: average(figures.days, :added_bytes),
      removed_per_day: average(figures.days, :removed_bytes),
      expected_bytes: expected,
      cost: price && cost(price, figures.stored_bytes, expected, rate)
    })
  end

  defp expected_bytes(rates, pinned_bytes, limit_bytes) do
    recording = Enum.filter(rates, &(&1.rate_bytes_per_day > 0))

    if Enum.any?(recording, &(&1.retention_days == :unlimited)) do
      limit_bytes || :growing
    else
      needed =
        recording
        |> Enum.map(&(&1.rate_bytes_per_day * &1.retention_days))
        |> Enum.sum()
        |> round()
        |> Kernel.+(pinned_bytes)

      min(needed, limit_bytes || needed)
    end
  end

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
  defp average(days, key) do
    complete =
      days
      |> Enum.drop(-1)
      |> Enum.drop_while(&(&1.added_bytes == 0 and &1.removed_bytes == 0))
      |> Enum.take(-@average_days)

    case complete do
      [] -> nil
      _ -> complete |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum() |> div(length(complete))
    end
  end

  @doc "Bytes uploaded to and removed from the binding's bucket on each of the last #{@history_days} UTC days."
  @spec history(String.t() | nil, Date.t()) :: {:ok, [day()]} | {:error, term()}
  def history(nil, today), do: {:ok, fill_days([], today)}

  def history(binding_id, today) do
    with {:ok, %{rows: rows}} <- Repo.query(@daily_sql, [binding_id, first_day(today)]),
         do: {:ok, fill_days(rows, today)}
  end

  defp fill_days(rows, today) do
    by_day = Map.new(rows, fn [day, added, removed] -> {day, {added, removed}} end)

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
