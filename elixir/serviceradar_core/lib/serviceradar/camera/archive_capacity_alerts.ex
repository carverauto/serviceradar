defmodule ServiceRadar.Camera.ArchiveCapacityAlerts do
  @moduledoc """
  Warnings about archive space: footage that will not last as long as the chosen
  retention, a limit that is close, uploads that are waiting, and copies that are
  missing or cannot be deleted.

  Each check is recorded as `storage.recordings.<check>` through
  `ServiceRadar.Observability.TripwireHealth`, which stores one transition per
  change and clears the alert when the check passes again. An unhealthy check
  carries a `message` a person can act on.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RetentionCalculator
  alias ServiceRadar.Observability.TripwireHealth
  alias ServiceRadar.Repo
  alias ServiceRadar.Storage.StorageEntitlements

  require Ash.Query

  @system_actor SystemActor.system(:camera_archive_capacity)
  @prefix "storage.recordings."
  @warn_used_percent 75
  @critical_used_percent 90
  @warn_days 7
  @critical_days 2
  @max_block_bytes 16 * 1024 * 1024

  # A refused delete is retried daily and stamps the entry each time, so its age
  # comes from the first refusal on record.
  @counts_sql """
  SELECT count(*) FILTER (WHERE c.archive_state = 'missing'),
         count(*) FILTER (
           WHERE c.archive_state = 'missing' AND EXISTS (
             SELECT 1
             FROM platform.camera_recording_holds AS h
             WHERE h.state = 'accepted'
               AND h.camera_source_id = c.camera_source_id
               AND (h.stream_profile_id IS NULL OR h.stream_profile_id = c.stream_profile_id)
               AND h.end_us > c.timeline_start_us
               AND h.start_us < c.timeline_end_us
           )
         ),
         count(*) FILTER (
           WHERE c.archive_state IN ('verified', 'deleting')
             AND c.archive_last_error_class = 'blocked_by_provider'
             AND EXISTS (
               SELECT 1
               FROM platform.camera_recording_dispositions AS d
               WHERE d.catalog_entry_id = c.id
                 AND d.copy = 'archive'
                 AND d.step = 'failed'
                 AND d.error_class = 'blocked_by_provider'
                 AND d.inserted_at <= $1::timestamptz AT TIME ZONE 'UTC' - interval '24 hours'
             )
         )
  FROM platform.camera_recording_catalog AS c
  WHERE c.archive_state = 'missing' OR c.archive_last_error_class = 'blocked_by_provider'
  """

  @type check :: %{name: String.t(), healthy?: boolean(), metadata: map()}

  @doc """
  Evaluates and records every check. An install whose recording settings were
  never saved is skipped.
  """
  @spec run(keyword()) :: :ok | {:error, term()}
  def run(opts \\ []) when is_list(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    record = Keyword.get(opts, :recorder, &TripwireHealth.record/4)

    with {:ok, %{updated_at: %DateTime{}} = settings} <-
           RecordingArchiveSettings.get_settings(actor: @system_actor),
         entitlement = StorageEntitlements.effective_state(),
         {:ok, usage} <- ArchiveCapacity.usage(settings.active_archive_binding_id, now),
         {:ok, policies} <- archiving_policies(settings),
         {:ok, %{rows: [[missing, held_missing, blocked]]}} <- Repo.query(@counts_sql, [now]) do
      %{
        budget: ArchiveCapacity.budget(settings, entitlement),
        usage: usage,
        rates: policy_rates(policies, usage, settings, entitlement, now),
        overwrites?: overwrites?(settings, entitlement),
        allocation_bytes: metered_allocation(entitlement),
        missing: missing,
        held_missing: held_missing,
        delete_blocked: blocked
      }
      |> evaluate()
      |> Enum.each(&record.(@prefix <> &1.name, &1.healthy?, &1.metadata, refresh_metadata: true))
    else
      {:ok, _never_saved} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Every check for one set of figures. `rates` hold each archiving camera's
  `:rate_bytes_per_day`, `:retention_days` (a number or `:unlimited`, capped by
  the plan) and `:configured_days` (what was chosen).
  `:overwrites?` is whether a full archive frees space by itself.
  """
  @spec evaluate(map()) :: [check()]
  def evaluate(figures) when is_map(figures) do
    space_checks(figures.budget, figures) ++
      [
        overage(figures),
        count_check("archive_missing", figures.missing, :warning, fn n ->
          "#{n} archived recordings are missing from object storage or were changed there."
        end),
        count_check("held_archive_missing", figures.held_missing, :critical, fn n ->
          "#{n} recordings on hold are missing from object storage."
        end),
        count_check("archive_delete_blocked", figures.delete_blocked, :warning, fn n ->
          "The storage provider has refused to delete #{n} archived recordings for over a day. " <>
            "They keep using space."
        end)
      ]
  end

  # Without a limit there is nothing to run out of, and alerts raised under an
  # earlier limit clear.
  defp space_checks(nil, _figures) do
    for name <-
          ~w(object_capacity_binds object_days_to_capacity object_used_percent object_held_exceeds
             object_archive_paused_capacity),
        do: healthy(name)
  end

  defp space_checks(budget, %{usage: usage, rates: rates, overwrites?: overwrites?}) do
    projection =
      RetentionCalculator.calculate_object_retention(rates, %{
        object_budget_mode: :limited,
        object_budget_bytes: budget.limit_bytes,
        object_high_water_percent: budget.high_water_percent,
        object_low_water_percent: budget.low_water_percent,
        object_capacity_policy: budget.policy,
        non_reapable_bytes: usage.pinned_bytes,
        non_reapable_growth_bytes_per_day: usage.pinned_7d_bytes / 7,
        usage_bytes: usage.stored_bytes
      })

    [
      capacity_binds(chosen_days(rates, projection.policies), budget, overwrites?),
      days_to_capacity(projection.days_to_capacity, budget),
      used_percent(budget, usage, overwrites?),
      held_exceeds(budget, usage),
      archive_paused(budget, usage)
    ]
  end

  # `unlimited` means "as long as it fits", so only a chosen number of days can
  # fall short.
  defp chosen_days(rates, projected) do
    for {%{configured_days: days}, policy} <- Enum.zip(rates, projected),
        is_number(days),
        do: policy
  end

  defp capacity_binds(policies, budget, overwrites?) do
    policies
    |> Enum.filter(&(&1.binding_bound == :capacity))
    |> Enum.max_by(&(&1.configured_days - &1.effective_days), fn -> nil end)
    |> case do
      nil ->
        healthy("object_capacity_binds")

      short ->
        unhealthy(
          "object_capacity_binds",
          :warning,
          "Archived recordings are set to be kept #{days(short.configured_days)}, but the archive " <>
            "space holds #{about(short.effective_days)}. #{consequence(budget.policy, overwrites?)} " <>
            "Add space, or keep recordings for less time.",
          %{
            "configured_days" => short.configured_days,
            "effective_days" => trunc(short.effective_days),
            "limit_bytes" => budget.limit_bytes
          }
        )
    end
  end

  defp consequence(:reap_oldest, true), do: "The oldest footage is overwritten early."
  defp consequence(:stop_archiving, _), do: "Uploads pause when it is full."

  defp consequence(:reap_oldest, false) do
    "No delete credential is set, so nothing is overwritten and uploads pause when it is full."
  end

  defp days_to_capacity(days, budget) when is_number(days) and days < @warn_days do
    unhealthy(
      "object_days_to_capacity",
      if(days < @critical_days, do: :critical, else: :warning),
      "The archive runs out of space in #{about(days)}.",
      %{"days" => trunc(days), "limit_bytes" => budget.limit_bytes}
    )
  end

  defp days_to_capacity(_days, _budget), do: healthy("object_days_to_capacity")

  # Overwriting keeps usage between the water marks, so a high figure is normal
  # there. It is a warning only when nothing will free the space.
  defp used_percent(_budget, _usage, true), do: healthy("object_used_percent")

  defp used_percent(budget, usage, false) do
    percent = div(usage.stored_bytes * 100, budget.limit_bytes)

    if percent >= @warn_used_percent do
      unhealthy(
        "object_used_percent",
        if(percent >= @critical_used_percent, do: :critical, else: :warning),
        "The archive is #{percent}% full. Uploads pause when it is full.",
        %{"used_percent" => percent, "limit_bytes" => budget.limit_bytes}
      )
    else
      healthy("object_used_percent")
    end
  end

  defp held_exceeds(budget, usage) do
    if usage.pinned_bytes >= budget.high_water_bytes do
      unhealthy(
        "object_held_exceeds",
        :critical,
        "Recordings on hold or that cannot be deleted fill the archive space. " <>
          "Uploads are paused until a hold is released or space is added.",
        %{"used_percent" => div(usage.pinned_bytes * 100, budget.limit_bytes)}
      )
    else
      healthy("object_held_exceeds")
    end
  end

  defp archive_paused(budget, usage) do
    if ArchiveCapacity.paused?(budget, usage, @max_block_bytes) do
      unhealthy(
        "object_archive_paused_capacity",
        :critical,
        "The archive space is full and uploads are paused. Recordings stay on the recorder " <>
          "until space is free, and recording stops when the recorder is full too.",
        %{"limit_bytes" => budget.limit_bytes}
      )
    else
      healthy("object_archive_paused_capacity")
    end
  end

  defp overage(%{allocation_bytes: allocation, usage: %{stored_bytes: stored}})
       when is_integer(allocation) and stored > allocation do
    unhealthy(
      "object_overage_active",
      :warning,
      "The archive uses more space than the plan includes. Extra usage is billed.",
      %{"allocation_bytes" => allocation}
    )
  end

  defp overage(_figures), do: healthy("object_overage_active")

  defp count_check(name, 0, _severity, _message), do: healthy(name)

  defp count_check(name, count, severity, message),
    do: unhealthy(name, severity, message.(count), %{"count" => count})

  defp healthy(name), do: %{name: name, healthy?: true, metadata: %{}}

  defp unhealthy(name, severity, message, figures) do
    metadata =
      Map.merge(figures, %{"severity" => Atom.to_string(severity), "message" => message})

    %{name: name, healthy?: false, metadata: metadata}
  end

  defp about(days) when days < 1, do: "less than a day"
  defp about(days), do: "about #{days(trunc(days))}"

  defp days(1), do: "1 day"
  defp days(count), do: "#{count} days"

  defp archiving_policies(%{archive_enabled: true}) do
    CameraRecordingPolicy
    |> Ash.Query.filter(mode == :continuous and storage == :local_and_archive)
    |> Ash.Query.load(:stream_profile)
    |> Ash.read(actor: @system_actor)
  end

  defp archiving_policies(_settings), do: {:ok, []}

  defp policy_rates(policies, usage, settings, entitlement, now) do
    by_stream = Map.new(usage.cameras, &{{&1.camera_source_id, &1.stream_profile_id}, &1})

    Enum.map(policies, fn policy ->
      stored = Map.get(by_stream, {policy.camera_source_id, policy.stream_profile_id}, %{})

      rate =
        RetentionCalculator.rate_from_history_or_nominal(%{
          history_seconds: history_seconds(stored[:oldest_archived_at], now),
          trailing_24h_bytes: stored[:trailing_24h_bytes],
          trailing_7d_bytes: stored[:trailing_7d_bytes],
          nominal_bitrate_bps:
            CameraRecordingPolicies.profile_estimate(policy.stream_profile).bitrate_bps
        })

      retention =
        CameraRecordingPolicies.effective_policy_retention_details(policy, settings, entitlement)

      %{
        id: policy.id,
        rate_bytes_per_day: rate.bytes_per_day,
        retention_days: retention.effective_days,
        configured_days: retention.configured_days
      }
    end)
  end

  defp history_seconds(%DateTime{} = oldest, now), do: max(0, DateTime.diff(now, oldest))
  defp history_seconds(nil, _now), do: 0

  defp overwrites?(settings, entitlement) do
    is_binary(settings.retention_credential_secret_id) and
      ArchiveCapacity.reaper_enabled?(settings, entitlement)
  end

  defp metered_allocation(%{recordings: %{overage_mode: :metered, allocation_bytes: bytes}}),
    do: bytes

  defp metered_allocation(_entitlement), do: nil
end
