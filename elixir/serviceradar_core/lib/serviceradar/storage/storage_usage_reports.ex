defmodule ServiceRadar.Storage.StorageUsageReports do
  @moduledoc """
  Closed-UTC-day storage usage report persistence, idempotent replay, explicit
  revision recomputation, opaque policy rate/projection formatting, and current-day
  Prometheus gauge calculation (`F.6`, `design.md` `F5`, `spec.md:742-759`).
  """

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.RecordingAccessAudit
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingUsage
  alias ServiceRadar.Camera.RetentionCalculator
  alias ServiceRadar.Policies.Checks.ActorHasPermission
  alias ServiceRadar.Storage.StorageEntitlements
  alias ServiceRadar.Storage.StorageUsageDailyReport

  require Ash.Query

  @max_days_per_page 31
  @system_actor SystemActor.system(:storage_usage_reports)

  @doc """
  Computes an opaque 64-character lowercase SHA-256 reference for a policy ID,
  guaranteeing camera names and raw source identifiers never appear in control-plane
  usage reports (`design.md:2610-2612`).
  """
  @spec opaque_policy_ref(map() | String.t()) :: String.t()
  def opaque_policy_ref(policy) when is_map(policy) do
    id = Map.get(policy, :id) || Map.get(policy, "id") || "default"
    opaque_policy_ref(to_string(id))
  end

  def opaque_policy_ref(policy_id) when is_binary(policy_id) do
    :sha256
    |> :crypto.hash("nvr-policy-ref-v1:" <> policy_id)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Queries bounded (`<= 31` days) closed UTC day reports (`GET /v1/storage/usage?from=`).

  Any previously computed closed day is returned verbatim from
  `platform.storage_usage_daily_reports` with its persisted `report_revision` and
  figures (`spec.md:756-759`). Missing closed days are computed once and persisted
  at `report_revision = 1`.
  """
  @spec query_closed_days(map() | keyword(), keyword()) :: {:ok, map()} | {:error, atom()}
  def query_closed_days(params, opts \\ [])
      when (is_map(params) or is_list(params)) and is_list(opts) do
    map_params = if is_list(params), do: Map.new(params), else: params
    now = Keyword.get(opts, :now, DateTime.utc_now())
    today = DateTime.to_date(now)

    with :ok <- authorize_usage_reader(opts),
         {:ok, from_date, closed_dates, next_from} <-
           resolve_closed_date_window(map_params, today),
         {:ok, day_entries} <- resolve_or_persist_days(closed_dates, now, opts) do
      to_str =
        case List.last(closed_dates) do
          %Date{} = last -> Date.to_iso8601(last)
          nil -> nil
        end

      {:ok,
       %{
         "schema_version" => 1,
         "from" => Date.to_iso8601(from_date),
         "to" => to_str,
         "next_from" => next_from && Date.to_iso8601(next_from),
         "days" => day_entries
       }}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, :storage_usage_unavailable}
  end

  @doc """
  Explicitly recomputes a closed UTC day (`usage_date < Date.utc_today(now)`) and
  atomically increments `report_revision` (`design.md:2613-2614`, `spec.md:744`).
  """
  @spec recompute_closed_day(Date.t() | String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def recompute_closed_day(date_or_iso, opts \\ []) when is_list(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    today = DateTime.to_date(now)

    with :ok <- authorize_system_submitter(opts),
         {:ok, date} <- cast_closed_date(date_or_iso, today),
         {:ok, snapshot} <- load_usage_inputs(opts),
         {:ok, payload} <- compute_day_payload(date, snapshot, opts),
         {:ok, persisted} <- persist_recomputed_day(date, payload, now, opts) do
      {:ok, format_day_row(persisted)}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, :storage_usage_unavailable}
  end

  @doc """
  Computes current-day object storage gauges (`used_bytes`, `hard_limit_bytes`,
  `cutoff_days`, `held_bytes`) for web-ng Prometheus `/metrics` (`design.md:2616-2617`).
  """
  @spec current_gauges(keyword()) ::
          {:ok,
           %{
             used_bytes: non_neg_integer(),
             hard_limit_bytes: non_neg_integer(),
             cutoff_days: float(),
             raw_cutoff_days: float() | :infinity,
             held_bytes: non_neg_integer()
           }}
          | {:error, term()}
  def current_gauges(opts \\ []) when is_list(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    summary_opts = Keyword.merge([actor: @system_actor, now: now], opts)

    with {:ok, summary_opts} <- put_archive_usage(summary_opts, now),
         {:ok, summary} <- RetentionCalculator.usage_summary(summary_opts) do
      obj = summary.object_projection
      used_bytes = max(0, summary.archive.archive_used_bytes || 0)
      held_bytes = max(0, summary.holds.held_archive_bytes || 0)
      hard_limit_bytes = max(0, obj.hard_limit_bytes || 0)
      raw_cutoff = obj.capacity_days
      finite_cutoff = numeric_cutoff_for_gauge(raw_cutoff, obj.policies)

      {:ok,
       %{
         used_bytes: used_bytes,
         hard_limit_bytes: hard_limit_bytes,
         cutoff_days: finite_cutoff,
         raw_cutoff_days: raw_cutoff,
         held_bytes: held_bytes
       }}
    end
  end

  # The gauges are about the archive, so what is on the recorders is not read.
  defp put_archive_usage(opts, now) do
    if opts[:loaders] do
      {:ok, opts}
    else
      with {:ok, rows} <- RecordingUsage.archive(nil, now),
           do: {:ok, Keyword.put(opts, :usage, RecordingUsage.new(archive: rows))}
    end
  end

  defp numeric_cutoff_for_gauge(cutoff, _policies) when is_number(cutoff) and cutoff >= 0,
    do: cutoff * 1.0

  defp numeric_cutoff_for_gauge(_infinity, policies) when is_list(policies) do
    finite =
      policies
      |> Enum.map(&Map.get(&1, :effective_days))
      |> Enum.filter(&is_number/1)

    if finite == [], do: 0.0, else: Enum.max(finite) * 1.0
  end

  defp numeric_cutoff_for_gauge(_, _), do: 0.0

  ## Date range parsing & bounds

  defp resolve_closed_date_window(params, today) do
    raw_from = Map.get(params, "from") || Map.get(params, :from)
    raw_to = Map.get(params, "to") || Map.get(params, :to)
    last_closed = Date.add(today, -1)

    with {:ok, from_date} <- parse_date(raw_from),
         :ok <- ensure_from_not_future(from_date, today) do
      if is_nil(raw_to) or raw_to == "" do
        build_implicit_to_window(from_date, today, last_closed)
      else
        build_explicit_to_window(from_date, raw_to, today, last_closed)
      end
    end
  end

  defp ensure_from_not_future(from_date, today) do
    if Date.after?(from_date, today) do
      {:error, :invalid_usage_date_range}
    else
      :ok
    end
  end

  defp build_implicit_to_window(from_date, today, last_closed) do
    if Date.compare(from_date, today) == :eq do
      {:ok, from_date, [], nil}
    else
      page_limit_end = Date.add(from_date, @max_days_per_page - 1)

      effective_end =
        if Date.before?(page_limit_end, last_closed),
          do: page_limit_end,
          else: last_closed

      dates = Enum.to_list(Date.range(from_date, effective_end))

      next_from =
        if Date.before?(effective_end, last_closed),
          do: Date.add(effective_end, 1)

      {:ok, from_date, dates, next_from}
    end
  end

  defp build_explicit_to_window(from_date, raw_to, today, last_closed) do
    with {:ok, to_date} <- parse_date(raw_to),
         true <- Date.compare(to_date, from_date) != :lt,
         true <- Date.before?(to_date, today),
         true <- Date.diff(to_date, from_date) + 1 <= @max_days_per_page do
      dates = Enum.to_list(Date.range(from_date, to_date))

      next_from =
        if Date.before?(to_date, last_closed),
          do: Date.add(to_date, 1)

      {:ok, from_date, dates, next_from}
    else
      _ -> {:error, :invalid_usage_date_range}
    end
  end

  defp cast_closed_date(%Date{} = date, today) do
    if Date.before?(date, today), do: {:ok, date}, else: {:error, :invalid_usage_date_range}
  end

  defp cast_closed_date(iso, today) when is_binary(iso) do
    with {:ok, date} <- parse_date(iso) do
      cast_closed_date(date, today)
    end
  end

  defp cast_closed_date(_, _), do: {:error, :invalid_usage_date_range}

  defp parse_date(%Date{} = d), do: {:ok, d}

  defp parse_date(raw) when is_binary(raw) and byte_size(raw) == 10 do
    case Date.from_iso8601(raw) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, :invalid_usage_date_range}
    end
  end

  defp parse_date(_), do: {:error, :invalid_usage_date_range}

  ## Persistence & Replay

  defp resolve_or_persist_days([], _now, _opts), do: {:ok, []}

  defp resolve_or_persist_days(closed_dates, now, opts) do
    loaders = Keyword.get(opts, :loaders, %{})
    first_date = hd(closed_dates)
    last_date = List.last(closed_dates)

    with {:ok, existing_rows} <- load_existing_reports(first_date, last_date, loaders) do
      by_date = Map.new(existing_rows, &{&1.usage_date, &1})
      missing = Enum.reject(closed_dates, &Map.has_key?(by_date, &1))

      if missing == [] do
        {:ok, Enum.map(closed_dates, &format_day_row(Map.fetch!(by_date, &1)))}
      else
        compute_and_fill_missing_days(closed_dates, by_date, missing, now, opts)
      end
    end
  end

  defp compute_and_fill_missing_days(closed_dates, by_date, missing, now, opts) do
    with {:ok, snapshot} <- load_usage_inputs(opts),
         {:ok, filled} <- fill_days(missing, by_date, snapshot, now, opts) do
      {:ok, Enum.map(closed_dates, &format_day_row(Map.fetch!(filled, &1)))}
    end
  end

  defp fill_days(missing, by_date, snapshot, now, opts) do
    Enum.reduce_while(missing, {:ok, by_date}, fn date, {:ok, filled} ->
      with {:ok, payload} <- compute_day_payload(date, snapshot, opts),
           {:ok, row} <- persist_initial_day(date, payload, now, opts) do
        {:cont, {:ok, Map.put(filled, date, row)}}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp load_existing_reports(from_date, to_date, loaders) do
    case Map.get(loaders, :reports_loader) do
      loader when is_function(loader, 2) ->
        loader.(from_date, to_date)

      loader when is_function(loader, 0) ->
        loader.()

      _ when map_size(loaders) > 0 ->
        {:ok, []}

      _ ->
        StorageUsageDailyReport.list_in_range(from_date, to_date, actor: @system_actor)
    end
  end

  defp persist_initial_day(date, payload, now, opts) do
    loaders = Keyword.get(opts, :loaders, %{})

    case Map.get(loaders, :report_persister) do
      persister when is_function(persister, 3) ->
        persister.(date, payload, now)

      _ when map_size(loaders) > 0 ->
        {:ok,
         %{
           usage_date: date,
           report_revision: 1,
           payload: payload,
           computed_at: now
         }}

      _ ->
        with {:ok, _} <-
               StorageUsageDailyReport
               |> Ash.Changeset.for_create(
                 :record_initial,
                 %{usage_date: date, payload: payload, computed_at: now},
                 actor: @system_actor
               )
               |> Ash.create(actor: @system_actor) do
          StorageUsageDailyReport.get_by_date(date, actor: @system_actor)
        end
    end
  end

  defp persist_recomputed_day(date, payload, now, opts) do
    loaders = Keyword.get(opts, :loaders, %{})

    if map_size(loaders) > 0 do
      rev = Keyword.get(opts, :previous_revision, 1) + 1
      {:ok, %{usage_date: date, report_revision: rev, payload: payload, computed_at: now}}
    else
      case StorageUsageDailyReport.get_by_date(date, actor: @system_actor) do
        {:ok, nil} ->
          persist_initial_day(date, payload, now, opts)

        {:ok, %StorageUsageDailyReport{} = existing} ->
          existing
          |> Ash.Changeset.for_update(
            :revise_report,
            %{payload: payload, computed_at: now},
            actor: @system_actor
          )
          |> Ash.update(actor: @system_actor)

        other ->
          other
      end
    end
  end

  defp format_day_row(row) do
    %{
      "date" => Date.to_iso8601(row.usage_date),
      "report_revision" => row.report_revision,
      "computed_at" => DateTime.to_iso8601(row.computed_at),
      "consumers" => row.payload
    }
  end

  ## Closed-Day Calculation (`recordings`)

  defp compute_day_payload(date, snapshot, opts) do
    day_end = DateTime.new!(Date.add(date, 1), ~T[00:00:00.000000], "Etc/UTC")

    entitlement =
      opts
      |> Keyword.put(:now, day_end)
      |> Keyword.put(:loaders, Keyword.get(opts, :loaders, %{}))
      |> StorageEntitlements.effective_state()

    settings = RecordingArchiveSettings.apply_entitlement_bounds(snapshot.settings, entitlement)

    with {:ok, figures} <- load_day(date, day_end, settings.active_archive_binding_id, opts) do
      day_metrics = day_metrics(figures)

      {rates_json, projection_json} =
        compute_day_rates_and_projection(
          snapshot.policies,
          figures.archive,
          settings,
          entitlement,
          day_metrics,
          day_end
        )

      {:ok,
       %{
         "recordings" => %{
           "retained_bytes_end" => day_metrics.retained_bytes_end,
           "retained_bytes_max" => day_metrics.retained_bytes_max,
           "added_bytes" => day_metrics.added_bytes,
           "deleted_bytes" => day_metrics.deleted_bytes,
           "held_bytes" => day_metrics.held_bytes,
           "non_reapable_bytes" => day_metrics.non_reapable_bytes,
           "object_count" => day_metrics.object_count,
           "requests" => day_metrics.requests,
           "archive_read_bytes" => day_metrics.archive_read_bytes,
           "rates" => rates_json,
           "projection" => projection_json
         }
       }}
    end
  end

  # Copies still waiting to be uploaded count as retained and cannot be deleted.
  defp day_metrics(%{archive: rows, moved: moved, reads: reads}) do
    total = fn key -> Enum.sum_by(rows, &Map.fetch!(&1, key)) end
    stored = total.(:stored_bytes)
    queued = total.(:queued_bytes)
    stored_at_start = stored - moved.uploaded_bytes + moved.removed_bytes
    {gets, heads, read_bytes} = count_reads(reads)

    %{
      retained_bytes_end: stored + queued,
      retained_bytes_max: max(stored + queued, stored_at_start + moved.uploaded_bytes),
      added_bytes: moved.uploaded_bytes,
      deleted_bytes: %{
        "object_retention" =>
          moved.removed_bytes - moved.removed_for_space_bytes - moved.removed_by_operator_bytes,
        "object_capacity" => moved.removed_for_space_bytes,
        "operator" => moved.removed_by_operator_bytes
      },
      held_bytes: total.(:held_bytes),
      non_reapable_bytes: total.(:pinned_bytes) + queued,
      object_count: total.(:stored_objects),
      requests: %{
        "put" => moved.uploaded_objects,
        "get" => gets,
        "head" => moved.uploaded_objects + moved.removed_objects + heads,
        "delete" => moved.removed_objects
      },
      archive_read_bytes: read_bytes
    }
  end

  defp count_reads(audits) do
    Enum.reduce(audits, {0, 0, 0}, fn audit, {gets, heads, read_bytes} ->
      details = field(audit, :details) || %{}
      segs = max(1, int_val(field(audit, :segment_count) || details["segment_count"] || 1))
      bytes = max(0, int_val(details["archive_read_bytes"] || details["bytes_read"] || 0))
      {gets + segs, heads + 1, read_bytes + bytes}
    end)
  end

  defp compute_day_rates_and_projection(
         policies,
         archive_rows,
         settings,
         entitlement,
         day_metrics,
         day_end
       ) do
    archiving_policies =
      if settings.archive_enabled do
        Enum.filter(policies, fn p ->
          field(p, :mode) in [:continuous, "continuous"] and
            field(p, :storage) in [:local_and_archive, "local_and_archive"]
        end)
      else
        []
      end

    by_stream = RecordingUsage.by_stream(archive_rows)

    specs =
      Enum.map(archiving_policies, fn pol ->
        ref = opaque_policy_ref(pol)
        est = CameraRecordingPolicies.profile_estimate(field(pol, :stream_profile) || pol)
        rate = RetentionCalculator.archive_rate(by_stream, pol, est.bitrate_bps, day_end)

        conf_days =
          CameraRecordingPolicies.resolve_policy_archive_retention(pol, settings, entitlement)

        %{
          id: ref,
          policy_ref: ref,
          rate_bytes_per_day: rate.bytes_per_day,
          basis: rate.basis,
          retention_days: conf_days
        }
      end)

    calc =
      RetentionCalculator.calculate_object_retention(specs, %{
        object_budget_mode: settings.object_budget_mode,
        object_budget_bytes: settings.object_budget_bytes,
        object_high_water_percent: settings.object_high_water_percent || 90,
        object_low_water_percent: settings.object_low_water_percent || 80,
        object_capacity_policy: settings.object_capacity_policy,
        non_reapable_bytes: day_metrics.non_reapable_bytes,
        usage_bytes: day_metrics.retained_bytes_end
      })

    rates_json =
      Enum.map(specs, fn s ->
        %{
          "policy_ref" => s.policy_ref,
          "bytes_per_day" => s.rate_bytes_per_day,
          "basis" => Atom.to_string(s.basis)
        }
      end)

    proj_policies =
      Enum.map(calc.policies, fn p ->
        %{
          "policy_ref" => p.id,
          "configured_days" => json_limit(p.configured_days),
          "effective_days" => json_limit(p.effective_days),
          "binding_bound" => Atom.to_string(p.binding_bound)
        }
      end)

    projection_json = %{
      "cutoff_days" => json_limit(calc.capacity_days),
      "cutoff_unbounded" => calc.capacity_days == :infinity,
      "policies" => proj_policies
    }

    {rates_json, projection_json}
  end

  defp json_limit(:infinity), do: nil
  defp json_limit(:unlimited), do: "unlimited"
  defp json_limit(val), do: val

  ## Data loading & predicates

  defp load_usage_inputs(opts) do
    loaders = Keyword.get(opts, :loaders, %{})

    with {:ok, settings} <- load_or_call(loaders, :settings_loader, &default_load_settings/0),
         {:ok, policies} <- load_or_call(loaders, :policies_loader, &default_load_policies/0) do
      {:ok,
       %{
         settings: settings || RecordingArchiveSettings.default_settings(),
         policies: policies
       }}
    end
  end

  defp load_or_call(loaders, key, default_fun) do
    case Map.get(loaders, key) do
      fun when is_function(fun, 0) -> fun.()
      _ when map_size(loaders) > 0 -> default_empty_for(key)
      _ -> default_fun.()
    end
  end

  defp default_empty_for(:settings_loader), do: {:ok, RecordingArchiveSettings.default_settings()}
  defp default_empty_for(_), do: {:ok, []}

  defp default_load_settings, do: RecordingArchiveSettings.get_settings(actor: @system_actor)

  defp default_load_policies do
    CameraRecordingPolicy
    |> Ash.Query.load(
      stream_profile: [:id, :camera_source_id, :profile_name, :relay_eligible, :metadata]
    )
    |> Ash.read(actor: @system_actor)
  end

  # What the archive held when the day ended, what moved during it, and who read it.
  defp load_day(date, day_end, binding_id, opts) do
    loaders = Keyword.get(opts, :loaders, %{})

    if map_size(loaders) > 0 do
      figures = Map.get(loaders, :day_loader, fn _date -> %{} end).(date)
      {:ok, Map.merge(%{archive: [], moved: RecordingUsage.empty_day(date), reads: []}, figures)}
    else
      with {:ok, archive} <- RecordingUsage.archive(binding_id, day_end, day_end),
           {:ok, moved} <- RecordingUsage.days(binding_id, date, date),
           {:ok, reads} <- archive_reads(date, day_end) do
        {:ok,
         %{
           archive: archive,
           moved: List.first(moved, RecordingUsage.empty_day(date)),
           reads: reads
         }}
      end
    end
  end

  defp archive_reads(date, day_end) do
    day_start = DateTime.new!(date, ~T[00:00:00.000000])

    RecordingAccessAudit
    |> Ash.Query.filter(
      source_mode == :archive and inserted_at >= ^day_start and inserted_at < ^day_end
    )
    |> Ash.read(actor: @system_actor)
  end

  defp authorize_usage_reader(opts) do
    actor = Keyword.get(opts, :actor)

    cond do
      match?(%{role: :system}, actor) ->
        :ok

      Enum.any?(
        ["settings.recording.view", "settings.recording.manage", "settings.recording.operate"],
        &ActorHasPermission.match?(actor, [permission: &1], %{})
      ) ->
        :ok

      true ->
        case RecordingArchiveSettings.authorize_recording_read(opts) do
          :ok -> :ok
          {:error, %Forbidden{}} -> {:error, :forbidden}
          _ -> {:error, :forbidden}
        end
    end
  end

  defp authorize_system_submitter(opts) do
    case Keyword.get(opts, :actor) do
      %{role: :system} -> :ok
      _ -> {:error, :forbidden}
    end
  end

  defp int_val(v) when is_integer(v), do: v
  defp int_val(v) when is_float(v), do: trunc(v)
  defp int_val(_), do: 0

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
