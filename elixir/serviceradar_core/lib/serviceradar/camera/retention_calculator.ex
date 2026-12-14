defmodule ServiceRadar.Camera.RetentionCalculator do
  @moduledoc """
  Shared pure retention & capacity calculators (`F.1`, `C1a`, `C3a`, `C5`, `F5`)
  and authorized CNPG usage aggregation for camera recording storage.

  Implements:
  - Piecewise common-cutoff solver `sum_i rate_i * min(limit_i, T) = available`
    used identically by object-tier retention (`C3a`/`F5`) and local-tier
    per-kind effective windows (`C1a`).
  - Per-policy archive byte-rate estimation (`rate_from_history_or_nominal/1`)
    with the `1.02` CMAF/descriptor overhead factor.
  - 3-branch `days_to_capacity/1` (`C3a`) and `archiving_paused?` rules (`V5`).
  - Disjoint pinned-bytes partition (`P1..P5`, `calculate_pinned_bytes/1`),
    local-tier effective window with block-cap detection, and pinned-growth
    `time_to_full_seconds` (`C1a`, `C5`).
  - Authorized usage summary (`usage_summary/1`) over `RecordingUsage` plus pure
    `project_settings/2` for LiveView what-if previews.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingHold
  alias ServiceRadar.Camera.RecordingUsage
  alias ServiceRadar.Storage.StorageEntitlements

  require Ash.Query

  @seconds_per_day 86_400
  @cmaf_overhead_factor 1.02
  @default_local_budget_bytes 1_073_741_824
  @default_avg_block_bytes 12_582_912
  @window_15m_seconds 900
  @window_6h_seconds 21_600
  @window_24h_seconds 86_400
  @system_actor SystemActor.system(:camera_retention_calculator)

  @type retention_limit :: number() | :unlimited | :infinity
  @type rate_basis :: :measured | :estimated | :unknown

  @doc """
  Solves `sum_i rate_i * min(limit_i, T) = available` piecewise for `T >= 0`.

  Entries are maps carrying `:rate` (`number() >= 0`) and `:limit`
  (`number() | :unlimited | :infinity`). Returns `0.0` when `available <= 0`,
  `:infinity` when every positive-rate entry has a finite limit and the maximum
  sum fits within `available` (or when total positive rate is `0`), and a
  non-negative `float()` otherwise.
  """
  @spec solve_cutoff([%{rate: number(), limit: retention_limit()}], number()) ::
          float() | :infinity
  def solve_cutoff(entries, available) when is_list(entries) and is_number(available) do
    if available <= 0 do
      0.0
    else
      active =
        entries
        |> Enum.map(fn entry ->
          %{
            rate: max(0.0, (fetch_val(entry, :rate) || 0) * 1.0),
            limit: normalize_limit(fetch_val(entry, :limit))
          }
        end)
        |> Enum.filter(&(&1.rate > 0.0))

      do_solve_cutoff(active, available * 1.0)
    end
  end

  defp do_solve_cutoff([], _available), do: :infinity

  defp do_solve_cutoff(active, available) do
    has_unlimited? = Enum.any?(active, &(&1.limit == :unlimited))

    max_finite_sum =
      if has_unlimited? do
        :infinity
      else
        Enum.reduce(active, 0.0, fn %{rate: r, limit: lim}, acc ->
          acc + r * max(0.0, lim * 1.0)
        end)
      end

    if max_finite_sum != :infinity and max_finite_sum <= available do
      :infinity
    else
      breakpoints =
        active
        |> Enum.flat_map(fn
          %{limit: lim} when is_number(lim) and lim > 0 -> [lim * 1.0]
          _ -> []
        end)
        |> Enum.uniq()
        |> Enum.sort()

      walk_breakpoints(breakpoints, active, available, 0.0, 0.0)
    end
  end

  defp walk_breakpoints([], active, available, prev_t, consumed) do
    unlimited_rate =
      active
      |> Enum.filter(&(&1.limit == :unlimited))
      |> Enum.reduce(0.0, &(&1.rate + &2))

    remaining = max(0.0, available - consumed)

    if unlimited_rate > 0.0 do
      prev_t + remaining / unlimited_rate
    else
      :infinity
    end
  end

  defp walk_breakpoints([bp | rest], active, available, prev_t, consumed) do
    slope =
      Enum.reduce(active, 0.0, fn
        %{rate: r, limit: :unlimited}, acc -> acc + r
        %{rate: r, limit: lim}, acc when is_number(lim) and lim > prev_t -> acc + r
        _, acc -> acc
      end)

    span = bp - prev_t
    segment_bytes = slope * span
    remaining = available - consumed

    if slope > 0.0 and segment_bytes >= remaining do
      prev_t + remaining / slope
    else
      walk_breakpoints(rest, active, available, bp, consumed + segment_bytes)
    end
  end

  @doc """
  Computes per-policy archived bytes/day (`C3a`).

  Uses `max(trailing_24h_bytes, trailing_7d_bytes / 7)` (`basis: :measured`) when
  at least 24 hours of history exist (`history_seconds >= 86_400` or
  `has_24h_history?: true`); otherwise `nominal_bitrate_bps * 86_400 / 8 * 1.02`
  (`basis: :estimated`), or `%{bytes_per_day: 0.0, basis: :unknown}` when no
  positive nominal bitrate is available.
  """
  @spec rate_from_history_or_nominal(map() | keyword()) :: %{
          bytes_per_day: float(),
          basis: rate_basis()
        }
  def rate_from_history_or_nominal(input) when is_map(input) or is_list(input) do
    opts = to_map(input)

    has_24h? =
      fetch_val(opts, :has_24h_history?) == true or
        number_or_zero(fetch_val(opts, :history_seconds)) >= @window_24h_seconds or
        number_or_zero(fetch_val(opts, :history_hours)) >= 24

    if has_24h? do
      b24 = max(0.0, number_or_zero(fetch_val(opts, :trailing_24h_bytes)) * 1.0)

      b7_mean =
        case fetch_val(opts, :trailing_7d_daily_mean_bytes) do
          mean when is_number(mean) and mean >= 0 ->
            mean * 1.0

          _ ->
            max(0.0, number_or_zero(fetch_val(opts, :trailing_7d_bytes)) / 7.0)
        end

      %{bytes_per_day: max(b24, b7_mean), basis: :measured}
    else
      bitrate = fetch_val(opts, :nominal_bitrate_bps)

      if is_number(bitrate) and bitrate > 0 do
        bytes_per_day = bitrate * @seconds_per_day / 8.0 * @cmaf_overhead_factor
        %{bytes_per_day: bytes_per_day, basis: :estimated}
      else
        %{bytes_per_day: 0.0, basis: :unknown}
      end
    end
  end

  @doc """
  Computes object-tier `days_to_capacity` (`C3a` 3-branch formula).

  Branches strictly on `object_budget_mode` and the recorded
  `object_capacity_policy` (`nil` behaves as `:stop_archiving`), never on
  current usage.
  """
  @spec days_to_capacity(map() | keyword()) :: float() | :not_filling
  def days_to_capacity(input) when is_map(input) or is_list(input) do
    opts = to_map(input)
    budget_mode = normalize_budget_mode(opts)

    if budget_mode == :unlimited do
      :not_filling
    else
      case normalize_capacity_policy(fetch_val(opts, :object_capacity_policy)) do
        :reap_oldest ->
          growth = number_or_zero(fetch_val(opts, :non_reapable_growth_bytes_per_day)) * 1.0
          high_water = number_or_zero(fetch_val(opts, :high_water_bytes)) * 1.0
          non_reapable = number_or_zero(fetch_val(opts, :non_reapable_bytes)) * 1.0

          if growth <= 0.0 do
            :not_filling
          else
            max(0.0, (high_water - non_reapable) / growth)
          end

        :stop_archiving ->
          rate = number_or_zero(fetch_val(opts, :total_rate_bytes_per_day)) * 1.0
          hard_limit = number_or_zero(fetch_val(opts, :hard_limit_bytes)) * 1.0
          usage = number_or_zero(fetch_val(opts, :usage_bytes)) * 1.0

          if rate <= 0.0 do
            :not_filling
          else
            max(0.0, (hard_limit - usage) / rate)
          end
      end
    end
  end

  @doc """
  Calculates object-tier common cutoff `T`, per-policy effective retention and
  binding bound (`:time | :capacity | :unlimited`), `days_to_capacity`, and
  `archiving_paused?` (`C3a` & `F5`).

  `policies` is a list of maps with:
  - `:id` (optional identifier, defaults to index or `"default"`)
  - `:rate_bytes_per_day` (or `:bytes_per_day` / `:rate`)
  - `:retention_days` (or `:configured_days`: positive number or `:unlimited`)

  `budget_or_opts` accepts either direct `:available_bytes` (for `F5` vectors)
  or budget settings (`:object_budget_mode`, `:object_budget_bytes` /
  `:hard_limit_bytes`, `:object_high_water_percent`, `:object_low_water_percent`,
  `:object_capacity_policy`, `:non_reapable_bytes`, `:used_bytes` /
  `:usage_bytes`, `:non_reapable_growth_bytes_per_day`).
  """
  @spec calculate_object_retention([map()], map() | keyword()) :: map()
  def calculate_object_retention(policies, budget_or_opts \\ %{})
      when is_list(policies) and (is_map(budget_or_opts) or is_list(budget_or_opts)) do
    opts = to_map(budget_or_opts)
    budget_mode = normalize_budget_mode(opts)
    normalized_policies = normalize_object_policies(policies)
    total_rate = Enum.reduce(normalized_policies, 0.0, &(&1.rate_bytes_per_day + &2))

    non_reapable = max(0, trunc_or_float(fetch_val(opts, :non_reapable_bytes) || 0))

    usage_bytes =
      max(0, trunc_or_float(fetch_val(opts, :usage_bytes) || fetch_val(opts, :used_bytes) || 0))

    recorded_policy = fetch_val(opts, :object_capacity_policy)

    if budget_mode == :unlimited do
      policy_results =
        Enum.map(normalized_policies, fn pol ->
          bound = if pol.configured_days == :unlimited, do: :unlimited, else: :time

          %{
            id: pol.id,
            rate_bytes_per_day: pol.rate_bytes_per_day,
            configured_days: pol.configured_days,
            effective_days: pol.configured_days,
            binding_bound: bound
          }
        end)

      %{
        object_budget_mode: :unlimited,
        hard_limit_bytes: nil,
        low_water_bytes: nil,
        high_water_bytes: nil,
        available_bytes: :infinity,
        non_reapable_bytes: non_reapable,
        usage_bytes: usage_bytes,
        total_rate_bytes_per_day: total_rate,
        capacity_days: :infinity,
        policies: policy_results,
        days_to_capacity: :not_filling,
        archiving_paused?: false
      }
    else
      {hard_limit, low_water, high_water, available} =
        resolve_object_watermarks(opts, non_reapable)

      cutoff_t =
        solve_cutoff(
          Enum.map(
            normalized_policies,
            &%{rate: &1.rate_bytes_per_day, limit: &1.configured_days}
          ),
          available
        )

      policy_results = Enum.map(normalized_policies, &project_object_policy(&1, cutoff_t))

      archiving_paused? =
        object_archiving_paused?(hard_limit, high_water, usage_bytes, non_reapable)

      days_to_cap =
        if is_nil(hard_limit) do
          :not_filling
        else
          days_to_capacity(%{
            object_budget_mode: :limited,
            object_capacity_policy: recorded_policy,
            hard_limit_bytes: hard_limit,
            high_water_bytes: high_water || hard_limit,
            non_reapable_bytes: non_reapable,
            non_reapable_growth_bytes_per_day:
              fetch_val(opts, :non_reapable_growth_bytes_per_day) || 0.0,
            usage_bytes: usage_bytes,
            total_rate_bytes_per_day: total_rate
          })
        end

      %{
        object_budget_mode: :limited,
        hard_limit_bytes: hard_limit,
        low_water_bytes: low_water,
        high_water_bytes: high_water,
        available_bytes: available,
        non_reapable_bytes: non_reapable,
        usage_bytes: usage_bytes,
        total_rate_bytes_per_day: total_rate,
        capacity_days: cutoff_t,
        policies: policy_results,
        days_to_capacity: days_to_cap,
        archiving_paused?: archiving_paused?
      }
    end
  end

  defp project_object_policy(pol, :infinity) do
    bound = if pol.configured_days == :unlimited, do: :unlimited, else: :time

    %{
      id: pol.id,
      rate_bytes_per_day: pol.rate_bytes_per_day,
      configured_days: pol.configured_days,
      effective_days: pol.configured_days,
      binding_bound: bound
    }
  end

  defp project_object_policy(pol, cutoff_t) when is_number(cutoff_t) do
    case pol.configured_days do
      :unlimited ->
        %{
          id: pol.id,
          rate_bytes_per_day: pol.rate_bytes_per_day,
          configured_days: :unlimited,
          effective_days: cutoff_t,
          binding_bound: :capacity
        }

      ret when is_number(ret) ->
        if ret <= cutoff_t do
          %{
            id: pol.id,
            rate_bytes_per_day: pol.rate_bytes_per_day,
            configured_days: ret,
            effective_days: ret,
            binding_bound: :time
          }
        else
          %{
            id: pol.id,
            rate_bytes_per_day: pol.rate_bytes_per_day,
            configured_days: ret,
            effective_days: cutoff_t,
            binding_bound: :capacity
          }
        end
    end
  end

  defp object_archiving_paused?(hard_limit, high_water, usage_bytes, non_reapable)
       when is_number(hard_limit) and hard_limit > 0 do
    ArchiveCapacity.paused?(
      %{limit_bytes: hard_limit, high_water_bytes: high_water},
      %{stored_bytes: usage_bytes, pinned_bytes: non_reapable}
    )
  end

  defp object_archiving_paused?(_hard_limit, _high_water, _usage_bytes, _non_reapable), do: false

  defp resolve_object_watermarks(opts, non_reapable) do
    hard_limit =
      fetch_val(opts, :hard_limit_bytes) ||
        fetch_val(opts, :object_budget_bytes)

    high_pct = fetch_val(opts, :object_high_water_percent) || 90
    low_pct = fetch_val(opts, :object_low_water_percent) || 80

    low_water =
      fetch_val(opts, :low_water_bytes) ||
        if(is_number(hard_limit), do: trunc(hard_limit * low_pct / 100))

    high_water =
      fetch_val(opts, :high_water_bytes) ||
        if(is_number(hard_limit), do: trunc(hard_limit * high_pct / 100))

    available =
      case fetch_val(opts, :available_bytes) do
        avail when is_number(avail) -> avail
        _ when is_number(low_water) -> low_water - non_reapable
        _ -> 0
      end

    {hard_limit, low_water, high_water, available}
  end

  @doc """
  Computes the disjoint `C1a` pinned-bytes partition (`P1 + P2 + P3 + P4 + P5`),
  counting each held block at most once (`design.md` `C1a` holds table).
  """
  @spec calculate_pinned_bytes(map() | keyword()) :: %{
          p1: non_neg_integer(),
          p2: non_neg_integer(),
          p3: non_neg_integer(),
          p4: non_neg_integer(),
          p5: non_neg_integer(),
          total_pinned_bytes: non_neg_integer()
        }
  def calculate_pinned_bytes(input) when is_map(input) or is_list(input) do
    opts = to_map(input)
    full_policy = normalize_full_policy(fetch_val(opts, :local_only_full_policy))

    p1 =
      max(0, trunc(number_or_zero(fetch_val(opts, :p1_unarchived_bytes) || fetch_val(opts, :p1))))

    p2 =
      max(
        0,
        trunc(number_or_zero(fetch_val(opts, :p2_unreconciled_bytes) || fetch_val(opts, :p2)))
      )

    kind_b_bytes =
      max(
        0,
        trunc(number_or_zero(fetch_val(opts, :kind_b_local_only_bytes) || fetch_val(opts, :p3)))
      )

    p3 = if full_policy == :stop_when_full, do: kind_b_bytes, else: 0

    held_kind_a_deleted_archive =
      max(0, trunc(number_or_zero(fetch_val(opts, :held_kind_a_local_only_bytes))))

    held_kind_b =
      max(0, trunc(number_or_zero(fetch_val(opts, :held_kind_b_bytes))))

    explicit_p4 =
      max(
        0,
        trunc(number_or_zero(fetch_val(opts, :p4_held_evictable_bytes) || fetch_val(opts, :p4)))
      )

    p4 =
      explicit_p4 + held_kind_a_deleted_archive +
        if(full_policy == :overwrite_oldest, do: held_kind_b, else: 0)

    p5 =
      max(
        0,
        trunc(number_or_zero(fetch_val(opts, :p5_quarantined_bytes) || fetch_val(opts, :p5)))
      )

    %{
      p1: p1,
      p2: p2,
      p3: p3,
      p4: p4,
      p5: p5,
      total_pinned_bytes: p1 + p2 + p3 + p4 + p5
    }
  end

  @doc """
  Computes the local-tier effective window per kind and overall, rate status
  (`:not_recording | :no_recent_ingest | :estimated | :measured`), block-cap
  binding bound, and `C5` pinned-growth `time_to_full_seconds`.
  """
  @spec calculate_local_window(map() | keyword()) :: map()
  def calculate_local_window(input) when is_map(input) or is_list(input) do
    opts = to_map(input)

    budget =
      max(
        0,
        trunc(
          number_or_zero(fetch_val(opts, :effective_budget_bytes) || @default_local_budget_bytes)
        )
      )

    high_pct = fetch_val(opts, :local_high_water_percent) || 90
    low_pct = fetch_val(opts, :local_low_water_percent) || 80

    low_water =
      case fetch_val(opts, :low_water_bytes) do
        val when is_number(val) -> val
        _ -> trunc(budget * low_pct / 100)
      end

    high_water =
      case fetch_val(opts, :high_water_bytes) do
        val when is_number(val) -> val
        _ -> trunc(budget * high_pct / 100)
      end

    pinned_bytes = resolve_pinned_bytes(opts)
    full_policy = normalize_full_policy(fetch_val(opts, :local_only_full_policy))

    {rate_status, archived_rate, local_only_rate} = resolve_local_rates(opts)
    total_rate = archived_rate + local_only_rate

    max_local_age =
      resolve_age_limit(opts, :max_local_age_mode, :max_local_age_seconds, :limited, 86_400)

    local_only_max_age =
      resolve_age_limit(
        opts,
        :local_only_max_age_mode,
        :local_only_max_age_seconds,
        :unlimited,
        nil
      )

    evictable_specs =
      build_evictable_specs(
        archived_rate,
        max_local_age,
        local_only_rate,
        local_only_max_age,
        full_policy
      )

    t_low = solve_cutoff(evictable_specs, low_water - pinned_bytes)
    t_high = solve_cutoff(evictable_specs, high_water - pinned_bytes)

    kinds =
      build_kind_windows(
        archived_rate,
        max_local_age,
        local_only_rate,
        local_only_max_age,
        full_policy,
        t_low,
        t_high
      )

    {block_cap_binds?, block_cap_seconds, kinds} =
      apply_block_cap(opts, kinds, total_rate)

    {primary_low, primary_high, primary_bound} =
      summarize_primary_window(
        rate_status,
        kinds,
        opts,
        block_cap_binds?,
        block_cap_seconds,
        low_water,
        high_water,
        pinned_bytes,
        total_rate
      )

    ttf =
      compute_local_time_to_full(
        opts,
        budget,
        pinned_bytes,
        archived_rate,
        local_only_rate,
        full_policy,
        local_only_max_age
      )

    alert_threshold =
      resolve_age_limit(
        opts,
        :local_window_alert_mode,
        :local_window_alert_seconds,
        :enabled,
        3_600
      )

    below_alert? =
      rate_status in [:measured, :estimated] and
        is_integer(alert_threshold) and
        is_number(primary_low) and
        primary_low < alert_threshold

    %{
      status: rate_status,
      rate_bytes_per_sec: total_rate,
      archived_rate_bytes_per_sec: archived_rate,
      local_only_rate_bytes_per_sec: local_only_rate,
      effective_budget_bytes: budget,
      low_water_bytes: low_water,
      high_water_bytes: high_water,
      pinned_bytes: pinned_bytes,
      window_low_seconds: primary_low,
      window_high_seconds: primary_high,
      binding_bound: primary_bound,
      block_cap_binds?: block_cap_binds?,
      block_cap_seconds: block_cap_seconds,
      below_window_alert?: below_alert?,
      time_to_full_seconds: ttf,
      kinds: kinds
    }
  end

  defp resolve_pinned_bytes(opts) do
    case fetch_val(opts, :pinned_bytes) do
      val when is_number(val) and val >= 0 ->
        val

      _ ->
        calculate_pinned_bytes(opts).total_pinned_bytes
    end
  end

  defp resolve_local_rates(opts) do
    enabled_policies = fetch_val(opts, :enabled_policy_count)
    recording_enabled? = fetch_val(opts, :recording_enabled?)

    if enabled_policies == 0 or recording_enabled? == false do
      {:not_recording, 0.0, 0.0}
    else
      do_resolve_active_local_rates(opts)
    end
  end

  defp do_resolve_active_local_rates(opts) do
    archived_explicit = fetch_val(opts, :archived_rate_bytes_per_sec)
    local_only_explicit = fetch_val(opts, :local_only_rate_bytes_per_sec)

    if is_number(archived_explicit) or is_number(local_only_explicit) do
      ar = max(0.0, number_or_zero(archived_explicit) * 1.0)
      lr = max(0.0, number_or_zero(local_only_explicit) * 1.0)
      status = if ar + lr > 0.0, do: :measured, else: :no_recent_ingest
      {status, ar, lr}
    else
      r15 = max(0.0, number_or_zero(fetch_val(opts, :r15m_bytes_per_sec)) * 1.0)
      r6h = max(0.0, number_or_zero(fetch_val(opts, :r6h_bytes_per_sec)) * 1.0)
      history_sec = fetch_val(opts, :history_seconds)
      est_bps = fetch_val(opts, :estimated_bitrate_bps) || fetch_val(opts, :nominal_bitrate_bps)
      est_rate = if is_number(est_bps) and est_bps > 0, do: est_bps / 8.0, else: 0.0

      {status, rate} =
        classify_single_rate(r15, r6h, history_sec, est_rate)

      storage_mode = fetch_val(opts, :storage_mode) || :local_only

      if storage_mode == :local_and_archive do
        {status, rate, 0.0}
      else
        {status, 0.0, rate}
      end
    end
  end

  defp classify_single_rate(r15, r6h, history_sec, est_rate) do
    short_history? = is_number(history_sec) and history_sec < @window_15m_seconds

    cond do
      short_history? and est_rate > 0.0 ->
        {:estimated, est_rate}

      r15 > 0.0 ->
        {:measured, max(r15, r6h)}

      r6h > 0.0 ->
        {:no_recent_ingest, r6h}

      est_rate > 0.0 ->
        {:estimated, est_rate}

      true ->
        {:no_recent_ingest, 0.0}
    end
  end

  defp build_evictable_specs(
         archived_rate,
         max_local_age,
         local_only_rate,
         local_only_max_age,
         full_policy
       ) do
    specs =
      if archived_rate > 0.0 do
        [%{kind: :archived, rate: archived_rate, limit: max_local_age}]
      else
        []
      end

    if full_policy == :overwrite_oldest and local_only_rate > 0.0 do
      specs ++ [%{kind: :local_only, rate: local_only_rate, limit: local_only_max_age}]
    else
      specs
    end
  end

  defp build_kind_windows(
         archived_rate,
         max_local_age,
         local_only_rate,
         local_only_max_age,
         full_policy,
         t_low,
         t_high
       ) do
    archived_map =
      if archived_rate > 0.0 do
        %{archived: evictable_kind_window(archived_rate, max_local_age, t_low, t_high)}
      else
        %{}
      end

    local_only_map =
      cond do
        local_only_rate <= 0.0 ->
          %{}

        full_policy == :overwrite_oldest ->
          %{local_only: evictable_kind_window(local_only_rate, local_only_max_age, t_low, t_high)}

        local_only_max_age == :unlimited ->
          %{
            local_only: %{
              rate_bytes_per_sec: local_only_rate,
              age_ceiling: :unlimited,
              window_low_seconds: :until_policy_or_age_changes,
              window_high_seconds: :until_policy_or_age_changes,
              binding_bound: :pinned
            }
          }

        true ->
          %{
            local_only: %{
              rate_bytes_per_sec: local_only_rate,
              age_ceiling: local_only_max_age,
              window_low_seconds: local_only_max_age * 1.0,
              window_high_seconds: local_only_max_age * 1.0,
              binding_bound: :max_age
            }
          }
      end

    Map.merge(archived_map, local_only_map)
  end

  defp evictable_kind_window(rate, age_ceiling, t_low, t_high) do
    low = cap_window(age_ceiling, t_low)
    high = cap_window(age_ceiling, t_high)

    bound =
      cond do
        age_ceiling != :unlimited and (t_low == :infinity or age_ceiling <= t_low) ->
          :max_age

        t_low == :infinity ->
          :unlimited_budget

        true ->
          :budget
      end

    %{
      rate_bytes_per_sec: rate,
      age_ceiling: age_ceiling,
      window_low_seconds: low,
      window_high_seconds: high,
      binding_bound: bound
    }
  end

  defp cap_window(:unlimited, :infinity), do: :infinity
  defp cap_window(:unlimited, t) when is_number(t), do: t * 1.0
  defp cap_window(age, :infinity) when is_number(age), do: age * 1.0
  defp cap_window(age, t) when is_number(age) and is_number(t), do: min(age * 1.0, t * 1.0)

  defp apply_block_cap(opts, kinds, total_rate) do
    max_blocks = fetch_val(opts, :max_blocks)

    if is_integer(max_blocks) and max_blocks > 0 and total_rate > 0.0 and map_size(kinds) > 0 do
      avg_block = fetch_val(opts, :avg_block_bytes) || @default_avg_block_bytes
      explicit_block_rates = fetch_val(opts, :kind_block_rates_per_sec) || %{}
      overall_block_rate = fetch_val(opts, :block_rate_per_sec)

      entries =
        Enum.map(kinds, fn {kind_key, info} ->
          br =
            cond do
              is_number(Map.get(explicit_block_rates, kind_key)) ->
                Map.get(explicit_block_rates, kind_key) * 1.0

              is_number(overall_block_rate) and map_size(kinds) == 1 ->
                overall_block_rate * 1.0

              is_number(avg_block) and avg_block > 0 ->
                info.rate_bytes_per_sec / avg_block

              true ->
                0.0
            end

          high_sec =
            case info.window_high_seconds do
              s when is_number(s) -> s
              _ -> :unlimited
            end

          plateau_blocks =
            case high_sec do
              s when is_number(s) -> br * s
              :unlimited -> :infinity
            end

          {kind_key, br, high_sec, plateau_blocks}
        end)

      projected_blocks =
        Enum.reduce(entries, 0.0, fn
          {_, _, _, :infinity}, _acc -> :infinity
          {_, _, _, _}, :infinity -> :infinity
          {_, _, _, pb}, acc -> acc + pb
        end)

      if projected_blocks == :infinity or projected_blocks > max_blocks do
        stop_seconds =
          solve_cutoff(
            Enum.map(entries, fn {_, br, high_sec, _} -> %{rate: br, limit: high_sec} end),
            max_blocks
          )

        updated_kinds =
          Map.new(kinds, fn {k, v} -> {k, %{v | binding_bound: :block_cap}} end)

        {true, stop_seconds, updated_kinds}
      else
        {false, nil, kinds}
      end
    else
      {false, nil, kinds}
    end
  end

  defp summarize_primary_window(
         :not_recording,
         _kinds,
         _opts,
         _cap_binds?,
         _cap_sec,
         _low_water,
         _high_water,
         _pinned,
         _total_rate
       ) do
    {0.0, 0.0, :not_recording}
  end

  defp summarize_primary_window(
         _status,
         kinds,
         opts,
         block_cap_binds?,
         block_cap_seconds,
         low_water,
         high_water,
         pinned_bytes,
         total_rate
       ) do
    storage_mode = fetch_val(opts, :storage_mode) || :local_only
    preferred_key = if storage_mode == :local_and_archive, do: :archived, else: :local_only

    primary =
      Map.get(kinds, preferred_key) ||
        Map.get(kinds, :archived) ||
        Map.get(kinds, :local_only)

    cond do
      block_cap_binds? ->
        low_s =
          if primary && is_number(primary.window_low_seconds),
            do: min(primary.window_low_seconds, block_cap_seconds),
            else: block_cap_seconds

        high_s =
          if primary && is_number(primary.window_high_seconds),
            do: min(primary.window_high_seconds, block_cap_seconds),
            else: block_cap_seconds

        {low_s, high_s, :block_cap}

      not is_nil(primary) ->
        {primary.window_low_seconds, primary.window_high_seconds, primary.binding_bound}

      total_rate > 0.0 ->
        {max(0.0, low_water - pinned_bytes) / total_rate,
         max(0.0, high_water - pinned_bytes) / total_rate, :budget}

      true ->
        {0.0, 0.0, :no_recent_ingest}
    end
  end

  defp compute_local_time_to_full(
         opts,
         budget,
         pinned_bytes,
         archived_rate,
         local_only_rate,
         full_policy,
         local_only_max_age
       ) do
    archive_goodput =
      case fetch_val(opts, :archive_goodput_bytes_per_sec) do
        gp when is_number(gp) and gp >= 0 -> gp * 1.0
        _ -> archived_rate
      end

    p1_growth = max(0.0, archived_rate - archive_goodput)
    p3_growth = if full_policy == :stop_when_full, do: local_only_rate, else: 0.0
    pinned_growth = p1_growth + p3_growth

    current_p3 =
      max(
        0.0,
        number_or_zero(
          fetch_val(opts, :current_p3_bytes) || fetch_val(opts, :kind_b_local_only_bytes) ||
            pinned_bytes
        ) * 1.0
      )

    ceiling_caps_growth? =
      p1_growth == 0.0 and p3_growth > 0.0 and is_number(local_only_max_age) and
        pinned_bytes - min(pinned_bytes * 1.0, current_p3) +
          max(current_p3, p3_growth * local_only_max_age) <= budget

    if pinned_growth <= 0.0 or ceiling_caps_growth? do
      :not_filling
    else
      max(0.0, (budget - pinned_bytes) / pinned_growth)
    end
  end

  @doc """
  Pure projection helper for LiveView `phx-change` what-if recalculations.

  Accepts any `RecordingArchiveSettings` struct or draft map plus optional
  usage/simulator inputs (`:archive_used_bytes`, `:trailing_24h_bytes`,
  `:trailing_7d_daily_mean_bytes`, `:history_seconds`, `:camera_count`,
  `:nominal_bitrate_bps`, `:local_budget_bytes`, `:pinned_bytes`,
  `:non_reapable_bytes`, `:max_blocks`, `:avg_block_bytes`). Performs zero DB I/O.
  """
  @spec project_settings(map(), map() | keyword()) :: map()
  def project_settings(settings_or_attrs, sim_or_usage \\ %{})
      when is_map(settings_or_attrs) and (is_map(sim_or_usage) or is_list(sim_or_usage)) do
    opts = to_map(sim_or_usage)
    camera_count = max(0, trunc(number_or_zero(fetch_val(opts, :camera_count) || 1)))
    per_camera_bps = number_or_zero(fetch_val(opts, :nominal_bitrate_bps))
    total_nominal_bps = if camera_count > 0, do: per_camera_bps * camera_count, else: 0

    rate_info =
      rate_from_history_or_nominal(%{
        history_seconds: fetch_val(opts, :history_seconds) || 0,
        trailing_24h_bytes: fetch_val(opts, :trailing_24h_bytes) || 0,
        trailing_7d_daily_mean_bytes: fetch_val(opts, :trailing_7d_daily_mean_bytes),
        trailing_7d_bytes: fetch_val(opts, :trailing_7d_bytes) || 0,
        nominal_bitrate_bps: total_nominal_bps
      })

    archive_mode = normalize_mode(fetch_val(settings_or_attrs, :archive_retention_mode), :limited)

    configured_days =
      if archive_mode == :unlimited do
        :unlimited
      else
        fetch_val(settings_or_attrs, :archive_retention_days) || 30
      end

    object_budget_mode =
      normalize_mode(fetch_val(settings_or_attrs, :object_budget_mode), :unlimited)

    object_projection =
      calculate_object_retention(
        [
          %{
            id: "deployment",
            rate_bytes_per_day: rate_info.bytes_per_day,
            retention_days: configured_days
          }
        ],
        %{
          object_budget_mode: object_budget_mode,
          object_budget_bytes: fetch_val(settings_or_attrs, :object_budget_bytes),
          object_high_water_percent:
            fetch_val(settings_or_attrs, :object_high_water_percent) || 90,
          object_low_water_percent: fetch_val(settings_or_attrs, :object_low_water_percent) || 80,
          object_capacity_policy: fetch_val(settings_or_attrs, :object_capacity_policy),
          non_reapable_bytes: fetch_val(opts, :non_reapable_bytes) || 0,
          usage_bytes: fetch_val(opts, :archive_used_bytes) || fetch_val(opts, :usage_bytes) || 0,
          non_reapable_growth_bytes_per_day:
            fetch_val(opts, :non_reapable_growth_bytes_per_day) || 0.0
        }
      )

    archive_enabled? = fetch_val(settings_or_attrs, :archive_enabled) in [true, "true"]
    has_binding? = not is_nil(fetch_val(settings_or_attrs, :active_archive_binding_id))

    storage_mode =
      fetch_val(opts, :storage_mode) ||
        if(archive_enabled? and has_binding?, do: :local_and_archive, else: :local_only)

    local_projection =
      calculate_local_window(%{
        storage_mode: storage_mode,
        effective_budget_bytes:
          fetch_val(opts, :local_budget_bytes) ||
            fetch_val(opts, :effective_budget_bytes) ||
            @default_local_budget_bytes,
        local_high_water_percent: fetch_val(settings_or_attrs, :local_high_water_percent) || 90,
        local_low_water_percent: fetch_val(settings_or_attrs, :local_low_water_percent) || 80,
        max_local_age_mode:
          normalize_mode(fetch_val(settings_or_attrs, :max_local_age_mode), :limited),
        max_local_age_seconds: fetch_val(settings_or_attrs, :max_local_age_seconds),
        local_window_alert_mode:
          normalize_mode(fetch_val(settings_or_attrs, :local_window_alert_mode), :enabled),
        local_window_alert_seconds: fetch_val(settings_or_attrs, :local_window_alert_seconds),
        local_only_full_policy: fetch_val(settings_or_attrs, :local_only_full_policy),
        local_only_max_age_mode:
          normalize_mode(fetch_val(settings_or_attrs, :local_only_max_age_mode), :unlimited),
        local_only_max_age_seconds: fetch_val(settings_or_attrs, :local_only_max_age_seconds),
        pinned_bytes: fetch_val(opts, :pinned_bytes) || 0,
        r15m_bytes_per_sec: fetch_val(opts, :r15m_bytes_per_sec) || 0.0,
        r6h_bytes_per_sec: fetch_val(opts, :r6h_bytes_per_sec) || 0.0,
        history_seconds: fetch_val(opts, :local_history_seconds) || 0,
        estimated_bitrate_bps: total_nominal_bps,
        enabled_policy_count: fetch_val(opts, :enabled_policy_count) || camera_count,
        max_blocks: fetch_val(opts, :max_blocks),
        avg_block_bytes: fetch_val(opts, :avg_block_bytes)
      })

    %{
      rate: rate_info,
      object_projection: object_projection,
      local_projection: local_projection,
      shorter_archive_than_local?:
        RecordingArchiveSettings.shorter_archive_than_local?(settings_or_attrs),
      effective_local_only_full_policy:
        RecordingArchiveSettings.effective_local_only_full_policy(settings_or_attrs),
      effective_object_capacity_policy:
        RecordingArchiveSettings.effective_object_capacity_policy(settings_or_attrs)
    }
  end

  @doc """
  Usage totals with the object and local retention they lead to, under
  `settings.recording.view | manage | operate` authorization.

  Totals cover every retained binding in the active storage
  (`ArchiveBinding.same_storage?/2`); other destinations are reported
  separately. The figures come from
  `RecordingUsage.load/1`, or from `:usage` or `loaders.usage_loader` in its shape.
  """
  @spec usage_summary(keyword()) :: {:ok, map()} | {:error, term()}
  def usage_summary(opts \\ []) when is_list(opts) do
    loaders = Keyword.get(opts, :loaders, %{})
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- RecordingArchiveSettings.authorize_recording_read(opts),
         {:ok, base_settings} <- load_settings_for_summary(opts, loaders),
         {:ok, bindings} <-
           load_bindings_for_summary(base_settings.active_archive_binding_id, loaders),
         {:ok, usage} <- load_usage(opts, loaders, now),
         {:ok, accepted_holds} <- load_accepted_holds(loaders),
         {:ok, policies} <- load_policies_for_summary(loaders) do
      base_entitlement = StorageEntitlements.effective_state(opts)

      settings =
        RecordingArchiveSettings.apply_entitlement_bounds(base_settings, base_entitlement)

      eff_archive_ret =
        RecordingArchiveSettings.effective_archive_retention(base_settings, base_entitlement)

      archive_stats =
        summarize_archive(usage.archive, bindings, settings.active_archive_binding_id, now)

      block_stats = summarize_local(usage.local, usage.recent, now)
      avg_block_bytes = estimate_avg_block_bytes(archive_stats, block_stats)

      policy_summary =
        summarize_policies_for_usage(
          policies,
          settings,
          base_entitlement,
          usage.archive,
          now
        )

      default_pinned =
        calculate_pinned_bytes(%{
          local_only_full_policy: settings.local_only_full_policy,
          p1_unarchived_bytes: block_stats.unarchived_local_bytes,
          kind_b_local_only_bytes: block_stats.kind_b_local_only_bytes,
          held_kind_b_bytes: block_stats.held_kind_b_bytes,
          held_kind_a_local_only_bytes: block_stats.held_kind_a_local_only_bytes,
          p5_quarantined_bytes: block_stats.quarantined_local_bytes
        }).total_pinned_bytes

      holds_summary = %{
        active_hold_count: length(accepted_holds),
        held_archive_bytes: archive_stats.held_archive_bytes,
        held_local_pinned_bytes: block_stats.held_local_pinned_bytes,
        held_archive_missing_count: block_stats.held_archive_missing_count
      }

      has_activity? =
        policy_summary.continuous_count > 0 or
          block_stats.local_present_blocks > 0 or
          block_stats.trailing_6h_blocks > 0 or
          archive_stats.archived_block_count > 0 or
          archive_stats.uploads_in_flight_count > 0

      default_cameras =
        if policy_summary.continuous_count > 0,
          do: policy_summary.continuous_count,
          else: if(has_activity?, do: 1, else: 0)

      default_per_camera_bps =
        if policy_summary.continuous_count > 0,
          do: div(policy_summary.total_nominal_bitrate_bps, policy_summary.continuous_count),
          else: 0

      non_reapable =
        Keyword.get(opts, :non_reapable_bytes, archive_stats.catalog_non_reapable_bytes)

      sim_inputs = %{
        archive_used_bytes: archive_stats.archive_used_bytes,
        trailing_24h_bytes: archive_stats.trailing_24h_bytes,
        trailing_7d_bytes: archive_stats.trailing_7d_bytes,
        trailing_7d_daily_mean_bytes: archive_stats.trailing_7d_daily_mean_bytes,
        history_seconds: archive_stats.history_seconds,
        local_history_seconds: block_stats.history_seconds,
        r15m_bytes_per_sec: block_stats.r15m_bytes_per_sec,
        r6h_bytes_per_sec: block_stats.r6h_bytes_per_sec,
        camera_count: Keyword.get(opts, :camera_count, default_cameras),
        nominal_bitrate_bps: Keyword.get(opts, :nominal_bitrate_bps, default_per_camera_bps),
        local_budget_bytes: Keyword.get(opts, :local_budget_bytes, @default_local_budget_bytes),
        pinned_bytes: Keyword.get(opts, :pinned_bytes, default_pinned),
        non_reapable_bytes: non_reapable,
        max_blocks: Keyword.get(opts, :max_blocks),
        avg_block_bytes: avg_block_bytes
      }

      projected = project_settings(settings, sim_inputs)

      {object_projection, measured_rate_bpd, rate_basis} =
        maybe_apply_policy_object_projection(
          policy_summary,
          settings,
          archive_stats,
          non_reapable,
          projected,
          opts
        )

      entitlement =
        enrich_entitlement_pending_projection(
          base_entitlement,
          policy_summary.archiving_specs,
          projected.rate.bytes_per_day,
          settings,
          archive_stats.archive_used_bytes,
          non_reapable
        )

      {:ok,
       %{
         settings: base_settings,
         effective_settings: settings,
         effective_archive_retention: eff_archive_ret,
         entitlement: entitlement,
         reaper_enabled?: ArchiveCapacity.reaper_enabled?(base_settings, entitlement),
         archive:
           Map.merge(archive_stats, %{
             measured_rate_bytes_per_day: measured_rate_bpd,
             rate_basis: rate_basis
           }),
         local_blocks: block_stats,
         holds: holds_summary,
         policies: Map.delete(policy_summary, :archiving_specs),
         object_projection: object_projection,
         local_projection: projected.local_projection,
         shorter_archive_than_local?: projected.shorter_archive_than_local?,
         object_retention_enforced?: not is_nil(settings.retention_credential_secret_id)
       }}
    end
  end

  defp enrich_entitlement_pending_projection(
         %{hosted?: true, applied?: true, recordings: rec, pending: pending} = ent,
         archiving_specs,
         fallback_rate_bpd,
         settings,
         used_bytes,
         non_reapable
       )
       when is_map(rec) and is_map(pending) do
    policies =
      if archiving_specs == [] do
        [
          %{
            id: "deployment",
            rate_bytes_per_day: fallback_rate_bpd,
            retention_days:
              if(settings.archive_retention_mode == :unlimited,
                do: :unlimited,
                else: settings.archive_retention_days || 30
              )
          }
        ]
      else
        archiving_specs
      end

    proj =
      StorageEntitlements.project_pending_impact(rec, pending, %{
        policies: policies,
        usage_bytes: used_bytes,
        non_reapable_bytes: non_reapable,
        object_high_water_percent: settings.object_high_water_percent || 90,
        object_low_water_percent: settings.object_low_water_percent || 80
      })

    %{ent | pending_projection: proj}
  end

  defp enrich_entitlement_pending_projection(ent, _, _, _, _, _), do: ent

  defp load_settings_for_summary(opts, loaders) do
    case Keyword.get(opts, :settings) do
      %RecordingArchiveSettings{} = settings ->
        {:ok, settings}

      _ ->
        case Map.get(loaders, :settings_loader) do
          loader when is_function(loader, 0) ->
            case loader.() do
              {:ok, nil} -> {:ok, RecordingArchiveSettings.default_settings()}
              {:ok, %RecordingArchiveSettings{} = s} -> {:ok, s}
              other -> other
            end

          _ ->
            RecordingArchiveSettings.get_settings(actor: @system_actor)
        end
    end
  end

  defp load_bindings_for_summary(active_binding_id, loaders) do
    case Map.get(loaders, :bindings_loader) do
      loader when is_function(loader, 0) ->
        loader.()

      _ when map_size(loaders) > 0 ->
        if is_nil(active_binding_id) do
          {:ok, []}
        else
          {:ok,
           [
             %{
               id: active_binding_id,
               endpoint: "https://objects.example.com",
               bucket: "default-bucket",
               namespace: "recordings/v1"
             }
           ]}
        end

      _ ->
        ArchiveBinding
        |> Ash.Query.for_read(:read, %{}, actor: @system_actor)
        |> Ash.Query.select([:id, :endpoint, :bucket, :namespace, :provisioning_ref, :generation])
        |> Ash.read(actor: @system_actor)
    end
  end

  defp load_usage(opts, loaders, now) do
    case {Keyword.get(opts, :usage), loaders} do
      {%{} = usage, _loaders} -> {:ok, usage}
      {nil, %{usage_loader: loader}} -> loader.()
      {nil, loaders} when map_size(loaders) > 0 -> {:ok, RecordingUsage.new(%{})}
      _ -> RecordingUsage.load(now)
    end
  end

  defp load_accepted_holds(loaders) do
    case Map.get(loaders, :holds_loader) do
      loader when is_function(loader, 0) ->
        loader.()

      _ when map_size(loaders) > 0 ->
        {:ok, []}

      _ ->
        RecordingHold
        |> Ash.Query.for_read(:read, %{}, actor: @system_actor)
        |> Ash.Query.filter(state == :accepted)
        |> Ash.Query.select([
          :id,
          :camera_source_id,
          :stream_profile_id,
          :start_us,
          :end_us,
          :kind,
          :state,
          :unavailable_blocks
        ])
        |> Ash.read(actor: @system_actor)
    end
  end

  defp load_policies_for_summary(loaders) do
    case Map.get(loaders, :policies_loader) do
      loader when is_function(loader, 0) ->
        loader.()

      _ when map_size(loaders) > 0 ->
        {:ok, []}

      _ ->
        CameraRecordingPolicy
        |> Ash.Query.for_read(:read, %{}, actor: @system_actor)
        |> Ash.Query.load(
          stream_profile: [:id, :camera_source_id, :profile_name, :relay_eligible, :metadata]
        )
        |> Ash.read(actor: @system_actor)
    end
  end

  defp summarize_policies_for_usage(policies, settings, entitlement, archive_rows, now) do
    continuous =
      Enum.filter(policies, &(fetch_val(&1, :mode) in [:continuous, "continuous"]))

    archiving =
      if settings.archive_enabled do
        Enum.filter(
          continuous,
          &(fetch_val(&1, :storage) in [:local_and_archive, "local_and_archive"])
        )
      else
        []
      end

    local_only_count = length(continuous) - length(archiving)

    total_nominal_bps =
      Enum.reduce(continuous, 0, fn pol, acc ->
        est = policy_nominal_estimate(pol)
        acc + (est.bitrate_bps || 0)
      end)

    by_member =
      continuous
      |> Enum.group_by(&(fetch_val(&1, :nvr_member) || "unassigned"))
      |> Map.new(fn {member, rows} -> {member, length(rows)} end)

    by_stream = RecordingUsage.by_stream(archive_rows)

    archiving_specs =
      Enum.map(archiving, fn pol ->
        est = policy_nominal_estimate(pol)
        rate_info = archive_rate(by_stream, pol, est.bitrate_bps, now)

        ret_details =
          CameraRecordingPolicies.effective_policy_retention_details(pol, settings, entitlement)

        %{
          id: to_string(fetch_val(pol, :id) || "policy"),
          camera_source_id: fetch_val(pol, :camera_source_id),
          stream_profile_id: fetch_val(pol, :stream_profile_id),
          nvr_member: fetch_val(pol, :nvr_member),
          archive_retention_override_mode:
            fetch_val(pol, :archive_retention_override_mode) || :inherit,
          archive_retention_days_override: fetch_val(pol, :archive_retention_days_override),
          raw_configured_days: ret_details.configured_days,
          capped_by_plan?: ret_details.capped_by_plan?,
          retention_summary_label: ret_details.summary_label,
          rate_bytes_per_day: rate_info.bytes_per_day,
          rate_basis: rate_info.basis,
          retention_days: ret_details.effective_days
        }
      end)

    %{
      total_count: length(policies),
      continuous_count: length(continuous),
      archiving_count: length(archiving),
      local_only_count: local_only_count,
      total_nominal_bitrate_bps: total_nominal_bps,
      by_member: by_member,
      archiving_specs: archiving_specs
    }
  end

  defp policy_nominal_estimate(pol) do
    case fetch_val(pol, :nominal_bitrate_bps) || fetch_val(pol, :observed_bitrate_bps) do
      bps when is_integer(bps) and bps > 0 ->
        CameraRecordingPolicies.profile_estimate(%{nominal_bitrate_bps: bps})

      _ ->
        CameraRecordingPolicies.profile_estimate(fetch_val(pol, :stream_profile))
    end
  end

  @doc """
  What the camera stream of `policy` uploads per day, from its row in `by_stream`
  (`RecordingUsage.by_stream/1`) or else from its nominal bitrate.
  """
  @spec archive_rate(map(), map(), number() | nil, DateTime.t()) :: %{
          bytes_per_day: float(),
          basis: rate_basis()
        }
  def archive_rate(by_stream, policy, nominal_bps, now) do
    stream = {fetch_val(policy, :camera_source_id), fetch_val(policy, :stream_profile_id)}
    uploaded = Map.get(by_stream, stream, %{})

    rate_from_history_or_nominal(%{
      history_seconds: seconds_since(uploaded[:measured_since], now),
      trailing_24h_bytes: uploaded[:trailing_24h_bytes],
      trailing_7d_bytes: uploaded[:trailing_7d_bytes],
      nominal_bitrate_bps: nominal_bps
    })
  end

  defp seconds_since(nil, _now), do: 0
  defp seconds_since(%DateTime{} = since, now), do: max(0, DateTime.diff(now, since))

  defp maybe_apply_policy_object_projection(
         %{archiving_specs: specs},
         settings,
         archive_stats,
         non_reapable,
         projected,
         opts
       )
       when specs != [] do
    if Keyword.has_key?(opts, :camera_count) or Keyword.has_key?(opts, :nominal_bitrate_bps) do
      {projected.object_projection, projected.rate.bytes_per_day, projected.rate.basis}
    else
      calc =
        calculate_object_retention(specs, %{
          object_budget_mode: settings.object_budget_mode,
          object_budget_bytes: settings.object_budget_bytes,
          object_high_water_percent: settings.object_high_water_percent || 90,
          object_low_water_percent: settings.object_low_water_percent || 80,
          object_capacity_policy: settings.object_capacity_policy,
          non_reapable_bytes: non_reapable,
          usage_bytes: archive_stats.archive_used_bytes,
          non_reapable_growth_bytes_per_day:
            Keyword.get(opts, :non_reapable_growth_bytes_per_day, 0.0)
        })

      specs_by_id = Map.new(specs, &{&1.id, &1})

      enriched =
        Enum.map(calc.policies, fn p ->
          meta = Map.get(specs_by_id, to_string(p.id), %{})

          Map.merge(p, %{
            camera_source_id: Map.get(meta, :camera_source_id),
            stream_profile_id: Map.get(meta, :stream_profile_id),
            nvr_member: Map.get(meta, :nvr_member),
            archive_retention_override_mode: Map.get(meta, :archive_retention_override_mode),
            archive_retention_days_override: Map.get(meta, :archive_retention_days_override),
            rate_basis: Map.get(meta, :rate_basis, :unknown)
          })
        end)

      basis =
        cond do
          Enum.any?(specs, &(&1.rate_basis == :measured)) -> :measured
          Enum.any?(specs, &(&1.rate_basis == :estimated)) -> :estimated
          true -> projected.rate.basis
        end

      total_rate =
        if calc.total_rate_bytes_per_day > 0.0,
          do: calc.total_rate_bytes_per_day,
          else: projected.rate.bytes_per_day

      {%{calc | policies: enriched}, total_rate, basis}
    end
  end

  defp maybe_apply_policy_object_projection(
         _policy_summary,
         _settings,
         _archive_stats,
         _non_reapable,
         projected,
         _opts
       ) do
    {projected.object_projection, projected.rate.bytes_per_day, projected.rate.basis}
  end

  defp summarize_archive(rows, bindings, active_binding_id, now) do
    bindings_by_id = Map.new(bindings, &{to_string(fetch_val(&1, :id)), &1})

    {active_bucket, same_bucket_ids} =
      resolve_same_bucket_bindings(bindings, bindings_by_id, active_binding_id)

    {active, others} =
      Enum.split_with(rows, &MapSet.member?(same_bucket_ids, &1.archive_binding_id))

    other_buckets = summarize_other_buckets(others, bindings_by_id)

    measured_since =
      active
      |> Enum.map(& &1.measured_since)
      |> Enum.reject(&is_nil/1)
      |> Enum.min(DateTime, fn -> nil end)

    trailing_7d = sum(active, :trailing_7d_bytes)

    active
    |> stored_totals()
    |> Map.merge(%{
      archive_used_bytes: sum(active, :stored_bytes),
      uploads_in_flight_count: sum(active, :queued_copies),
      blocked_by_provider_bytes: sum(active, :blocked_bytes),
      held_archive_bytes: sum(active, :held_bytes),
      held_archive_block_count: sum(active, :held_copies),
      catalog_non_reapable_bytes: sum(active, :pinned_bytes),
      history_seconds: seconds_since(measured_since, now),
      trailing_24h_bytes: sum(active, :trailing_24h_bytes),
      trailing_7d_bytes: trailing_7d,
      trailing_7d_daily_mean_bytes: trailing_7d / 7.0,
      active_archive_binding_id: active_binding_id,
      active_bucket: active_bucket,
      same_bucket_binding_ids: same_bucket_ids |> MapSet.to_list() |> Enum.sort(),
      same_bucket_binding_count: MapSet.size(same_bucket_ids),
      other_buckets: other_buckets,
      other_buckets_count: length(other_buckets),
      other_buckets_used_bytes: sum(other_buckets, :used_bytes)
    })
  end

  defp stored_totals(rows) do
    quarantined = sum(rows, :quarantined_bytes)

    %{
      verified_and_deleting_bytes: sum(rows, :stored_bytes) - quarantined,
      uploads_in_flight_bytes: sum(rows, :queued_bytes),
      quarantine_object_bytes: quarantined,
      archived_block_count: sum(rows, :stored_copies) - sum(rows, :quarantined_copies),
      archived_object_count: sum(rows, :stored_objects)
    }
  end

  defp summarize_other_buckets(rows, bindings_by_id) do
    by_bucket =
      Enum.group_by(rows, fn %{archive_binding_id: id} ->
        binding = Map.get(bindings_by_id, id, %{})
        {fetch_val(binding, :endpoint) || "unknown", fetch_val(binding, :bucket) || id}
      end)

    buckets =
      for {{endpoint, bucket}, rows} <- by_bucket, sum(rows, :stored_bytes) > 0 do
        ids = rows |> Enum.map(& &1.archive_binding_id) |> Enum.uniq() |> Enum.sort()

        rows
        |> stored_totals()
        |> Map.merge(%{
          endpoint: endpoint,
          bucket: bucket,
          binding_ids: ids,
          binding_count: length(ids),
          used_bytes: sum(rows, :stored_bytes)
        })
      end

    Enum.sort_by(buckets, &{&1.endpoint, &1.bucket})
  end

  defp sum(rows, key), do: Enum.sum_by(rows, &Map.fetch!(&1, key))

  defp resolve_same_bucket_bindings(_bindings, _bindings_by_id, nil) do
    {nil, MapSet.new()}
  end

  defp resolve_same_bucket_bindings(bindings, bindings_by_id, active_binding_id) do
    active_id_str = to_string(active_binding_id)

    case Map.get(bindings_by_id, active_id_str) do
      nil ->
        {nil, MapSet.new([active_id_str])}

      active_b ->
        endpoint = fetch_val(active_b, :endpoint)
        bucket = fetch_val(active_b, :bucket)

        if is_binary(endpoint) and is_binary(bucket) do
          matching_ids =
            for b <- bindings,
                ArchiveBinding.same_storage?(active_b, b),
                into: MapSet.new([active_id_str]),
                do: to_string(fetch_val(b, :id))

          {%{endpoint: endpoint, bucket: bucket}, matching_ids}
        else
          {nil, MapSet.new([active_id_str])}
        end
    end
  end

  defp summarize_local(local, recent, now) do
    recent_by_storage = Enum.group_by(recent, & &1.storage_id)
    local_by_storage = Map.new(local, &{&1.storage_id, &1})
    storage_ids = Enum.uniq(Map.keys(local_by_storage) ++ Map.keys(recent_by_storage))

    by_storage =
      Map.new(storage_ids, fn id ->
        recorded = Map.get(recent_by_storage, id, [])
        {oldest, newest} = recorded_between(recorded)
        present = List.wrap(local_by_storage[id])

        {id,
         present
         |> local_totals()
         |> Map.merge(recent_totals(recorded))
         |> Map.put(:history_seconds, if(oldest, do: seconds_since(oldest, newest), else: 0))}
      end)

    {oldest, _newest} = recorded_between(recent)

    oldest_after_archive =
      local
      |> Enum.map(& &1.oldest_after_archive_at)
      |> Enum.reject(&is_nil/1)
      |> Enum.min(DateTime, fn -> nil end)

    local
    |> local_totals()
    |> Map.merge(recent_totals(recent))
    |> Map.merge(%{
      unarchived_local_count: sum(local, :unarchived_blocks),
      kind_b_local_only_bytes: sum(local, :local_only_bytes),
      held_local_pinned_count: sum(local, :held_blocks),
      held_kind_b_bytes: sum(local, :held_local_only_bytes),
      held_kind_a_local_only_bytes: sum(local, :held_after_archive_bytes),
      held_archive_missing_count: sum(local, :held_missing),
      quarantined_local_count: sum(local, :quarantined_blocks),
      local_only_after_archive_count: sum(local, :after_archive_blocks),
      local_only_after_archive_bytes: sum(local, :after_archive_bytes),
      oldest_local_only_after_archive_at: oldest_after_archive,
      history_seconds: seconds_since(oldest, now),
      by_storage: by_storage
    })
  end

  defp local_totals(rows) do
    %{
      local_present_blocks: sum(rows, :present_blocks),
      local_present_bytes: sum(rows, :present_bytes),
      unarchived_local_bytes: sum(rows, :unarchived_bytes),
      held_local_pinned_bytes: sum(rows, :held_bytes),
      quarantined_local_bytes: sum(rows, :quarantined_bytes)
    }
  end

  defp recent_totals(rows) do
    %{
      trailing_15m_blocks: sum(rows, :blocks_15m),
      trailing_6h_blocks: sum(rows, :blocks_6h),
      r15m_bytes_per_sec: sum(rows, :bytes_15m) / @window_15m_seconds,
      r6h_bytes_per_sec: sum(rows, :bytes_6h) / @window_6h_seconds
    }
  end

  defp recorded_between([]), do: {nil, nil}

  defp recorded_between(rows) do
    {rows |> Enum.map(& &1.oldest_sealed_at) |> Enum.min(DateTime),
     rows |> Enum.map(& &1.newest_sealed_at) |> Enum.max(DateTime)}
  end

  defp estimate_avg_block_bytes(_archive_stats, %{
         local_present_blocks: p_count,
         local_present_bytes: p_bytes
       })
       when p_count > 0 and p_bytes > 0 do
    div(p_bytes, p_count)
  end

  defp estimate_avg_block_bytes(
         %{archived_block_count: count, verified_and_deleting_bytes: bytes},
         _block_stats
       )
       when count > 0 and bytes > 0 do
    div(bytes, count)
  end

  defp estimate_avg_block_bytes(_, _), do: @default_avg_block_bytes

  defp normalize_object_policies(policies) do
    policies
    |> Enum.with_index(1)
    |> Enum.map(fn {pol, idx} ->
      rate =
        fetch_val(pol, :rate_bytes_per_day) ||
          fetch_val(pol, :bytes_per_day) ||
          fetch_val(pol, :rate) || 0

      raw_ret =
        case fetch_val(pol, :retention_days) do
          nil -> fetch_val(pol, :configured_days)
          val -> val
        end

      %{
        id: fetch_val(pol, :id) || "policy-#{idx}",
        rate_bytes_per_day: max(0.0, rate * 1.0),
        configured_days: normalize_limit(raw_ret)
      }
    end)
  end

  defp resolve_age_limit(opts, mode_key, val_key, default_mode, default_val) do
    mode = normalize_mode(fetch_val(opts, mode_key), default_mode)

    if mode in [:unlimited, :disabled, :none] do
      :unlimited
    else
      case fetch_val(opts, val_key) do
        v when is_integer(v) and v > 0 -> v
        _ -> default_val || :unlimited
      end
    end
  end

  defp normalize_budget_mode(opts) do
    case fetch_val(opts, :object_budget_mode) do
      mode when mode in [:unlimited, "unlimited"] ->
        :unlimited

      mode when mode in [:limited, "limited"] ->
        :limited

      _ ->
        if is_number(fetch_val(opts, :available_bytes)) or
             is_number(fetch_val(opts, :hard_limit_bytes)) or
             is_number(fetch_val(opts, :object_budget_bytes)) do
          :limited
        else
          :unlimited
        end
    end
  end

  defp normalize_capacity_policy(val) when val in [:reap_oldest, "reap_oldest"], do: :reap_oldest
  defp normalize_capacity_policy(_), do: :stop_archiving

  defp normalize_full_policy(val) when val in [:overwrite_oldest, "overwrite_oldest"],
    do: :overwrite_oldest

  defp normalize_full_policy(_), do: :stop_when_full

  defp normalize_mode(val, _default) when val in [:limited, "limited"], do: :limited
  defp normalize_mode(val, _default) when val in [:unlimited, "unlimited"], do: :unlimited
  defp normalize_mode(val, _default) when val in [:enabled, "enabled"], do: :enabled
  defp normalize_mode(val, _default) when val in [:disabled, "disabled"], do: :disabled
  defp normalize_mode(val, _default) when val in [:target, "target"], do: :target
  defp normalize_mode(val, _default) when val in [:none, "none"], do: :none
  defp normalize_mode(_, default), do: default

  defp normalize_limit(val) when val in [:unlimited, "unlimited", :infinity, "infinity", nil],
    do: :unlimited

  defp normalize_limit(val) when is_number(val), do: val

  defp number_or_zero(val) when is_number(val), do: val
  defp number_or_zero(_), do: 0

  defp trunc_or_float(val) when is_integer(val), do: val
  defp trunc_or_float(val) when is_float(val), do: val
  defp trunc_or_float(_), do: 0

  defp to_map(val) when is_map(val), do: val
  defp to_map(val) when is_list(val), do: Map.new(val)

  defp fetch_val(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
