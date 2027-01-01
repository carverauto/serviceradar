defmodule ServiceRadar.Accounting.PowerService.Aggregation do
  @moduledoc false

  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.PowerService.Support

  @bucket_seconds PercentileCalculator.bucket_seconds()

  @doc """
  Aggregates kWh energy, peak kW demand, and phase imbalance from 5-minute
  power samples.

  Within each bucket, demand derived from cumulative energy readings is
  weighted by the seconds each interval covers. This keeps short intervals
  from skewing peak demand when polls are unevenly spaced. Direct kW polls
  use the arithmetic mean per meter. The bucket sums demand across meters
  and uses each meter's energy deltas when available, otherwise estimating
  energy from its mean demand over five minutes.
  """
  @spec compute_power_period([map()], Decimal.t() | number(), keyword()) :: map()
  def compute_power_period(samples, commitment_kw, opts \\ []) when is_list(samples) do
    kwh_rate = Support.to_decimal(Keyword.get(opts, :kwh_rate, 0))
    demand_rate = Support.to_decimal(Keyword.get(opts, :demand_kw_rate, 0))
    commit_dec = Support.to_decimal(commitment_kw)
    phase_currents = Keyword.get(opts, :phase_currents, [])

    buckets =
      samples
      |> Enum.group_by(fn s ->
        unix = Support.to_unix(Map.get(s, :timestamp))
        div(unix, @bucket_seconds) * @bucket_seconds
      end)
      |> Enum.sort_by(fn {ts, _} -> ts end)
      |> Enum.map(fn {ts, rows} -> aggregate_bucket(ts, rows) end)

    kw_values = Enum.map(buckets, & &1.kw_f)
    peak_kw = if kw_values == [], do: 0.0, else: Enum.max(kw_values)
    avg_kw = if kw_values == [], do: 0.0, else: Enum.sum(kw_values) / length(kw_values)
    total_kwh = Enum.reduce(buckets, 0.0, fn b, acc -> acc + b.kwh_f end)

    peak_dec = Decimal.from_float(Float.round(peak_kw, 3))
    avg_dec = Decimal.from_float(Float.round(avg_kw, 3))
    kwh_dec = Decimal.from_float(Float.round(total_kwh, 4))

    overage_dec =
      if Decimal.gt?(peak_dec, commit_dec),
        do: Decimal.sub(peak_dec, commit_dec),
        else: Decimal.new("0")

    imbalance = Decimal.from_float(PercentileCalculator.phase_imbalance_pct(phase_currents))

    energy_cost = Decimal.mult(kwh_dec, kwh_rate)
    demand_cost = Decimal.mult(peak_dec, demand_rate)
    estimated = Decimal.round(Decimal.add(energy_cost, demand_cost), 4)

    observed = length(buckets)
    expected = max(observed, Keyword.get(opts, :expected_bucket_count, observed))

    %{
      total_kwh: kwh_dec,
      peak_kw: peak_dec,
      avg_kw: avg_dec,
      commitment_kw: commit_dec,
      overage_kw: overage_dec,
      phase_imbalance_pct: imbalance,
      estimated_amount: estimated,
      observed_bucket_count: observed,
      expected_bucket_count: expected,
      series: Enum.map(buckets, &Map.drop(&1, [:kw_f, :kwh_f]))
    }
  end

  defp aggregate_bucket(ts, rows) do
    meter_groups =
      Enum.group_by(rows, fn r ->
        Map.get(r, :meter_key) || Map.get(r, :device_id) || "default"
      end)

    {kw_sum, total_bucket_kwh} =
      Enum.reduce(meter_groups, {0.0, 0.0}, fn {_meter, meter_rows}, {acc_kw, acc_kwh} ->
        {meter_kw, meter_kwh} = aggregate_meter_rows(meter_rows)
        {acc_kw + meter_kw, acc_kwh + meter_kwh}
      end)

    %{
      bucket_start: ts,
      timestamp: ts |> DateTime.from_unix!() |> DateTime.to_iso8601(),
      kw_f: kw_sum,
      kwh_f: total_bucket_kwh,
      kw: Float.round(kw_sum, 3)
    }
  end

  defp aggregate_meter_rows(meter_rows) do
    weighted_rows =
      Enum.filter(meter_rows, fn r ->
        is_number(Map.get(r, :kw)) and
          is_number(Map.get(r, :duration_seconds)) and
          Support.to_float(Map.get(r, :duration_seconds)) > 0.0
      end)

    kw_vals =
      meter_rows
      |> Enum.filter(&is_number(Map.get(&1, :kw)))
      |> Enum.map(&max(Support.to_float(Map.get(&1, :kw)), 0.0))

    kwh_vals =
      meter_rows
      |> Enum.filter(&is_number(Map.get(&1, :kwh_delta)))
      |> Enum.map(&max(Support.to_float(Map.get(&1, :kwh_delta)), 0.0))

    meter_kw =
      cond do
        weighted_rows != [] ->
          {weighted_sum, total_dur} =
            Enum.reduce(weighted_rows, {0.0, 0.0}, fn r, {acc_w, acc_d} ->
              dur = Support.to_float(Map.get(r, :duration_seconds))
              kw = max(Support.to_float(Map.get(r, :kw)), 0.0)
              {acc_w + kw * dur, acc_d + dur}
            end)

          if total_dur > 0.0, do: weighted_sum / total_dur, else: 0.0

        kw_vals != [] ->
          Enum.sum(kw_vals) / length(kw_vals)

        kwh_vals != [] ->
          Enum.sum(kwh_vals) * (3600.0 / @bucket_seconds)

        true ->
          0.0
      end

    meter_kwh =
      if kwh_vals == [] do
        meter_kw * (@bucket_seconds / 3600.0)
      else
        Enum.sum(kwh_vals)
      end

    {meter_kw, meter_kwh}
  end

  @spec parse_power_billing_rows(list(), DateTime.t(), DateTime.t()) ::
          {:ok, [map()], [float()]} | {:error, term()}
  def parse_power_billing_rows(rows, start_dt, end_dt) do
    start_us = DateTime.to_unix(start_dt, :microsecond)
    end_us = DateTime.to_unix(end_dt, :microsecond)

    rows
    |> Enum.reduce_while({:ok, [], [], %{}}, fn row,
                                                {:ok, power_obs, energy_rows, latest_currents} ->
      [ts, device_id, metric_name, val, unit, meta_raw, tags_raw, scale] = row

      case Support.parse_telemetry_datetime(ts) do
        {:ok, dt} ->
          dt_us = DateTime.to_unix(dt, :microsecond)
          in_window? = dt_us >= start_us and dt_us < end_us
          meta = Support.merge_meta(meta_raw, tags_raw)
          scaled_val = Support.normalize_power_value(val, scale, meta)
          norm_name = String.downcase(PercentileCalculator.normalize_metric_name(metric_name))
          norm_unit = String.downcase(to_string(Map.get(meta, "power_unit") || unit || ""))
          phase = Map.get(meta, "power_phase") || "total"
          subsystem = Map.get(meta, "power_subsystem")
          meter_scope = Support.extract_meter_scope(meta, norm_name, phase)

          latest_currents =
            if in_window? and (String.contains?(norm_name, "current") or norm_unit == "a") and
                 subsystem in ["output", "pdu_phase", nil] and phase in ["A", "B", "C"] do
              Map.put(latest_currents, {device_id, meter_scope, phase}, scaled_val)
            else
              latest_currents
            end

          cond do
            Support.energy_metric?(norm_name, norm_unit) and dt_us <= end_us ->
              kwh_val =
                if norm_unit == "wh" and not String.contains?(norm_name, "kwh"),
                  do: scaled_val / 1000.0,
                  else: scaled_val

              entry = %{
                timestamp: dt,
                device_id: device_id,
                meter_scope: meter_scope,
                metric_name: norm_name,
                subsystem: subsystem,
                phase: phase,
                meter_key: "#{device_id}:#{meter_scope}:#{norm_name}:#{phase}",
                kwh: kwh_val
              }

              {:cont, {:ok, power_obs, [entry | energy_rows], latest_currents}}

            in_window? and Support.active_power_metric?(norm_name, norm_unit) ->
              kw = Support.to_kw(scaled_val, norm_name, norm_unit)
              bucket_ts = div(DateTime.to_unix(dt, :second), @bucket_seconds) * @bucket_seconds

              obs = %{
                timestamp: dt,
                bucket_ts: bucket_ts,
                device_id: device_id,
                meter_scope: meter_scope,
                metric_name: norm_name,
                subsystem: subsystem,
                phase: phase,
                meter_key: "#{device_id}:#{meter_scope}:#{norm_name}:#{phase}",
                kw: kw
              }

              {:cont, {:ok, [obs | power_obs], energy_rows, latest_currents}}

            true ->
              {:cont, {:ok, power_obs, energy_rows, latest_currents}}
          end

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, power_obs, energy_rows, latest_currents} ->
        canonical_power = select_canonical_power_observations(power_obs)

        covered_meter_buckets =
          MapSet.new(canonical_power, fn s -> {s.device_id, s.meter_scope, s.bucket_ts} end)

        energy_fallback_samples =
          energy_rows
          |> select_canonical_energy_rows()
          |> derive_energy_delta_samples(start_dt, end_dt)
          |> Enum.reject(
            &MapSet.member?(covered_meter_buckets, {&1.device_id, &1.meter_scope, &1.bucket_ts})
          )

        phase_currents =
          latest_currents
          |> Enum.group_by(fn {{_dev, _scope, phase}, _amps} -> phase end, fn {_, amps} ->
            amps
          end)
          |> Enum.sort_by(fn {phase, _} -> phase end)
          |> Enum.map(fn {_phase, amps} -> Enum.sum(amps) end)

        {:ok, canonical_power ++ energy_fallback_samples, phase_currents}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp select_canonical_power_observations([]), do: []

  defp select_canonical_power_observations(observations) do
    observations
    |> Enum.group_by(fn o -> {o.device_id, o.meter_scope, o.bucket_ts} end)
    |> Enum.flat_map(fn {_key, group} -> select_single_representation(group) end)
  end

  defp select_canonical_energy_rows([]), do: []

  defp select_canonical_energy_rows(rows) do
    rows
    |> Enum.group_by(fn r -> {r.device_id, r.meter_scope} end)
    |> Enum.flat_map(fn {_key, group} -> select_single_representation(group) end)
  end

  defp select_single_representation(rows) do
    min_tier = rows |> Enum.map(&subsystem_tier(&1.subsystem)) |> Enum.min()
    tier_rows = Enum.filter(rows, &(subsystem_tier(&1.subsystem) == min_tier))
    min_granularity = tier_rows |> Enum.map(&phase_granularity(&1.phase)) |> Enum.min()
    gran_rows = Enum.filter(tier_rows, &(phase_granularity(&1.phase) == min_granularity))
    chosen_metric = gran_rows |> Enum.map(& &1.metric_name) |> Enum.min()
    Enum.filter(gran_rows, &(&1.metric_name == chosen_metric))
  end

  defp subsystem_tier("output"), do: 1
  defp subsystem_tier("pdu_phase"), do: 1
  defp subsystem_tier(nil), do: 1
  defp subsystem_tier("input"), do: 2
  defp subsystem_tier("bypass"), do: 3
  defp subsystem_tier(_), do: 4

  defp phase_granularity("total"), do: 1
  defp phase_granularity(nil), do: 1
  defp phase_granularity(_), do: 2

  defp derive_energy_delta_samples([], _start_dt, _end_dt), do: []

  defp derive_energy_delta_samples(rows, start_dt, end_dt) do
    start_unix = DateTime.to_unix(start_dt, :second)
    end_unix = DateTime.to_unix(end_dt, :second)
    bucket_us = @bucket_seconds * 1_000_000

    rows
    |> Enum.group_by(& &1.meter_key)
    |> Enum.flat_map(fn {_meter_key, meter_rows} ->
      meter_rows
      |> Enum.sort_by(&DateTime.to_unix(&1.timestamp, :microsecond))
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.flat_map(fn [prev, cur] ->
        prev_us = DateTime.to_unix(prev.timestamp, :microsecond)
        cur_us = DateTime.to_unix(cur.timestamp, :microsecond)
        elapsed_us = cur_us - prev_us
        delta_kwh = cur.kwh - prev.kwh

        if elapsed_us > 0 and delta_kwh >= 0.0 do
          elapsed_s = elapsed_us / 1_000_000.0
          avg_kw = delta_kwh * (3600.0 / elapsed_s)
          first_b = max(start_unix, Integer.floor_div(prev_us, bucket_us) * @bucket_seconds)

          last_b =
            min(
              end_unix - @bucket_seconds,
              Integer.floor_div(cur_us - 1, bucket_us) * @bucket_seconds
            )

          if first_b <= last_b do
            first_b
            |> Stream.iterate(&(&1 + @bucket_seconds))
            |> Enum.take_while(&(&1 <= last_b))
            |> Enum.flat_map(fn b ->
              b_start_us = b * 1_000_000
              b_end_us = (b + @bucket_seconds) * 1_000_000
              overlap_us = min(cur_us, b_end_us) - max(prev_us, b_start_us)

              if overlap_us > 0 do
                [
                  %{
                    timestamp: DateTime.from_unix!(b),
                    bucket_ts: b,
                    device_id: cur.device_id,
                    meter_scope: cur.meter_scope,
                    meter_key: cur.meter_key,
                    kw: avg_kw,
                    kwh_delta: delta_kwh * (overlap_us / elapsed_us),
                    duration_seconds: overlap_us / 1_000_000.0
                  }
                ]
              else
                []
              end
            end)
          else
            []
          end
        else
          []
        end
      end)
    end)
  end
end
