defmodule ServiceRadar.Camera.ArchiveStorageReport do
  @moduledoc """
  What the recording archive uses and costs: bytes stored and free, bytes added
  and removed per day, the size it is heading for, and an estimated monthly bill.

  Figures cover what ServiceRadar stored in the active destination's storage
  (its bucket, and for control-plane destinations, every bucket under the same
  `provisioning_ref`).
  The estimate is storage only, at the price the operator entered: request,
  download and minimum-duration charges differ per provider.
  """

  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadar.Camera.ArchiveRates
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingUsage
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

  @oldest_sql """
  WITH same_storage AS (#{RecordingUsage.same_storage_sql()})
  SELECT min(oldest.timeline_start_us)
  FROM same_storage
  CROSS JOIN LATERAL (
    SELECT c.timeline_start_us
    FROM platform.camera_recording_catalog AS c
    WHERE c.archive_binding_id = same_storage.id
      AND c.archive_state = 'verified'
      AND c.local_state <> 'quarantined'
    ORDER BY c.timeline_start_us
    LIMIT 1
  ) AS oldest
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
         {:ok, history} <-
           history(
             settings.active_archive_binding_id,
             DateTime.to_date(now),
             usage.stored_bytes
           ),
         {:ok, oldest} <- oldest_recorded_at(settings.active_archive_binding_id) do
      budget = ArchiveCapacity.budget(settings, entitlement) || %{}

      {:ok,
       %{
         configured?: is_binary(settings.active_archive_binding_id),
         hosted?: entitlement.hosted?,
         stored_bytes: usage.stored_bytes,
         pinned_bytes: usage.pinned_bytes,
         queued_bytes: usage.queued_bytes,
         oldest_recorded_at: oldest,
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

  `:estimate_incomplete?` is true when a camera's rate is not known yet. The
  expected size leaves that camera out, and is `nil` when no other camera uploads.
  """
  @spec project(map()) :: map()
  def project(%{object_retention_enforced?: enforced?} = figures) do
    rates = if figures.hosted? and is_nil(figures.limit_bytes), do: [], else: figures.rates
    incomplete? = Enum.any?(rates, &(&1.basis == :unknown))

    {endless, expiring} =
      rates
      |> Enum.filter(&(&1.rate_bytes_per_day > 0))
      |> Enum.split_with(&(not enforced? or &1.retention_days == :unlimited))

    kept_bytes =
      if enforced?,
        do: figures.pinned_bytes + unlimited_bytes(figures.streams),
        else: figures.stored_bytes

    expected =
      if not incomplete? or endless != [] or expiring != [],
        do: expected_bytes(endless, expiring, kept_bytes, figures.limit_bytes)

    growth = endless |> Enum.map(& &1.rate_bytes_per_day) |> Enum.sum()
    price = figures.price_per_gib_month

    figures
    |> Map.drop([:rates, :streams, :first_upload_on])
    |> Map.merge(%{
      free_bytes: figures.limit_bytes && max(0, figures.limit_bytes - figures.stored_bytes),
      added_per_day: average(figures, :added_bytes),
      removed_per_day: average(figures, :removed_bytes),
      expected_bytes: expected,
      estimate_incomplete?: incomplete?,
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
    do: %{
      now: monthly(price, stored),
      expected: expected && monthly(price, expected),
      growth: nil
    }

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
  Bytes uploaded to and removed from the binding's storage on each of the last
  #{@history_days} UTC days, and the first of these days that counts in averages:
  the first one with an upload, or the first of all when footage was stored before.

  `stored_bytes` is what the storage holds now.
  """
  @spec history(String.t() | nil, Date.t(), non_neg_integer()) ::
          {:ok, %{days: [day()], first_upload_on: Date.t() | nil}} | {:error, term()}
  def history(binding_id, today, stored_bytes) do
    first_day = Date.add(today, 1 - @history_days)

    with {:ok, moved} <- moved(binding_id, first_day, today) do
      by_day = Map.new(moved, &{&1.date, &1})

      days =
        for date <- Date.range(first_day, today) do
          day = Map.get(by_day, date, %{uploaded_bytes: 0, removed_bytes: 0})
          %{date: date, added_bytes: day.uploaded_bytes, removed_bytes: day.removed_bytes}
        end

      stored_before =
        stored_bytes - Enum.sum_by(days, & &1.added_bytes) + Enum.sum_by(days, & &1.removed_bytes)

      first = if stored_before > 0, do: hd(days), else: Enum.find(days, &(&1.added_bytes > 0))
      {:ok, %{days: days, first_upload_on: first[:date]}}
    end
  end

  defp moved(nil, _from, _to), do: {:ok, []}
  defp moved(binding_id, from, to), do: RecordingUsage.days(binding_id, from, to)

  defp oldest_recorded_at(nil), do: {:ok, nil}

  defp oldest_recorded_at(binding_id) do
    with {:ok, %{rows: [[start_us]]}} <- Repo.query(@oldest_sql, [binding_id]),
         do: {:ok, start_us && DateTime.from_unix!(start_us, :microsecond)}
  end
end
