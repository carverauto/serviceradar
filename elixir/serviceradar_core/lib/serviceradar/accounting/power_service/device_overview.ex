defmodule ServiceRadar.Accounting.PowerService.DeviceOverview do
  @moduledoc false

  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.PowerService.Support
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Repo

  @doc """
  Returns structured 3-phase UPS/PDU power overview for `device_uid` read from
  the active telemetry backend (StarRocks when enabled, CNPG otherwise).
  """
  @spec device_power_overview(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def device_power_overview(device_uid, opts \\ []) when is_binary(device_uid) do
    with {:ok, readings} <- fetch_latest_power_readings(device_uid, opts) do
      input_phases = group_phase_metrics(readings, ["input"])
      output_phases = group_phase_metrics(readings, ["output", "pdu_phase"])
      bypass_phases = group_phase_metrics(readings, ["bypass"])
      battery = summarize_subsystem(readings, "battery")
      dc_bus = summarize_subsystem(readings, "dc_bus")
      rectifier = summarize_subsystem(readings, "rectifier")
      inverter = summarize_subsystem(readings, "inverter")

      output_phase_currents =
        output_phases
        |> Enum.filter(&(&1.phase in ["A", "B", "C"]))
        |> Enum.map(&Map.get(&1, :current_a))
        |> Enum.filter(&is_number/1)

      phase_currents =
        if length(output_phase_currents) >= 2 do
          output_phase_currents
        else
          input_phases
          |> Enum.filter(&(&1.phase in ["A", "B", "C"]))
          |> Enum.map(&Map.get(&1, :current_a))
          |> Enum.filter(&is_number/1)
        end

      imbalance = PercentileCalculator.phase_imbalance_pct(phase_currents)

      {:ok,
       %{
         device_uid: device_uid,
         backend: Atom.to_string(Support.active_backend(opts)),
         input_phases: input_phases,
         rectifier: rectifier,
         dc_bus: dc_bus,
         inverter: inverter,
         bypass_phases: bypass_phases,
         battery: battery,
         output_phases: output_phases,
         phase_imbalance_pct: imbalance
       }}
    end
  end

  defp fetch_latest_power_readings(device_uid, opts) do
    res =
      case Support.active_backend(opts) do
        :starrocks ->
          sql = """
          SELECT metric_name, value, unit, metadata, tags, `timestamp`, COALESCE(scale, 1.0) AS scale
          FROM #{StarRocksEnv.table("timeseries_metrics")}
          WHERE metric_type = 'snmp'
            AND device_id = '#{Support.escape_sql(device_uid)}'
            AND get_json_string(metadata, '$.telemetry_class') = 'power'
          ORDER BY `timestamp` DESC
          LIMIT 250
          """

          query_fn = Keyword.get(opts, :starrocks_query_fn, &StarRocksQuery.execute/1)
          query_fn.(sql)

        :cnpg ->
          sql = """
          SELECT metric_name, value, unit, metadata, tags, timestamp, COALESCE(scale, 1.0) AS scale
          FROM platform.timeseries_metrics
          WHERE metric_type = 'snmp'
            AND device_id = $1
            AND metadata->>'telemetry_class' = 'power'
          ORDER BY timestamp DESC
          LIMIT 250
          """

          query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)
          query_fn.(sql, [device_uid])
      end

    with {:ok, %{rows: rows}} <- res do
      rows
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        {name, val, unit, meta, tags, ts, scale} =
          case row do
            [n, v, u, m, t, ts_val, sc] -> {n, v, u, m, t, ts_val, sc}
            [n, v, u, m, t, ts_val] -> {n, v, u, m, t, ts_val, 1.0}
          end

        case Support.parse_telemetry_datetime(ts) do
          {:ok, dt} ->
            reading = %{
              metric_name: name,
              value: Support.to_float(val),
              scale: Support.parse_scale(scale),
              unit: unit,
              metadata: Support.merge_meta(meta, tags),
              timestamp: dt
            }

            {:cont, {:ok, [reading | acc]}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp group_phase_metrics(readings, subsystems) when is_list(subsystems) do
    readings
    |> Enum.filter(fn r ->
      sub = get_in(r, [:metadata, "power_subsystem"])
      name = String.downcase(to_string(Map.get(r, :metric_name, "")))

      sub in subsystems or
        (is_nil(sub) and Enum.any?(subsystems, &String.contains?(name, &1)))
    end)
    |> Enum.sort_by(fn r ->
      ts_us =
        case Map.get(r, :timestamp) do
          %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
          _ -> 0
        end

      norm_name =
        r
        |> Map.get(:metric_name, "")
        |> to_string()
        |> PercentileCalculator.normalize_metric_name()
        |> String.downcase()

      {-ts_us, norm_name}
    end)
    |> Enum.reduce(%{}, fn item, latest_by_sensor ->
      meta = Map.get(item, :metadata) || %{}
      phase = Map.get(meta, "power_phase") || "total"

      norm_name =
        item
        |> Map.get(:metric_name, "")
        |> to_string()
        |> PercentileCalculator.normalize_metric_name()
        |> String.downcase()

      unit =
        String.downcase(to_string(Map.get(meta, "power_unit") || Map.get(item, :unit) || ""))

      val = Support.normalize_power_value(Map.get(item, :value, 0), Map.get(item, :scale), meta)
      meter_scope = Support.extract_meter_scope(meta, norm_name, phase)

      case classify_overview_metric(norm_name, unit, val) do
        {kind, normalized_val} ->
          Map.put_new(latest_by_sensor, {phase, meter_scope, kind}, normalized_val)

        nil ->
          latest_by_sensor
      end
    end)
    |> Enum.group_by(
      fn {{phase, _meter_scope, _kind}, _val} -> phase end,
      fn {{_phase, _meter_scope, kind}, val} -> {kind, val} end
    )
    |> Enum.sort_by(fn {phase, _} -> phase end)
    |> Enum.map(fn {phase, entries} ->
      entries
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce(%{phase: phase}, fn {kind, vals}, acc ->
        apply_phase_metric_aggregate(acc, kind, vals)
      end)
    end)
  end

  defp classify_overview_metric(name, unit, val) do
    cond do
      String.contains?(name, "voltage") or unit == "v" ->
        {:voltage_v, val}

      String.contains?(name, "current") or unit == "a" ->
        {:current_a, val}

      String.contains?(name, "powerfactor") or unit == "pf" ->
        {:power_factor, val}

      String.contains?(name, "apparent") or unit in ["va", "kva"] ->
        va = if unit == "kva" or String.contains?(name, "kva"), do: val * 1000.0, else: val
        {:apparent_va, va}

      String.contains?(name, "percentload") or String.contains?(name, "loadpct") or
          (String.contains?(name, "load") and unit == "pct") ->
        {:load_pct, val}

      String.contains?(name, "frequency") or unit == "hz" ->
        {:frequency_hz, val}

      Support.energy_metric?(name, unit) ->
        kwh =
          if unit == "wh" and not String.contains?(name, "kwh"), do: val / 1000.0, else: val

        {:energy_kwh, kwh}

      Support.active_power_metric?(name, unit) ->
        {:active_power_kw, Support.to_kw(val, name, unit)}

      true ->
        nil
    end
  end

  defp apply_phase_metric_aggregate(acc, :voltage_v, vals) do
    Map.put(acc, :voltage_v, Float.round(Enum.sum(vals) / length(vals), 2))
  end

  defp apply_phase_metric_aggregate(acc, :current_a, vals) do
    Map.put(acc, :current_a, Float.round(Enum.sum(vals), 3))
  end

  defp apply_phase_metric_aggregate(acc, :power_factor, vals) do
    Map.put(acc, :power_factor, Float.round(Enum.sum(vals) / length(vals), 3))
  end

  defp apply_phase_metric_aggregate(acc, :apparent_va, vals) do
    va = Enum.sum(vals)

    acc
    |> Map.put(:apparent_va, Float.round(va, 2))
    |> Map.put(:apparent_kva, Float.round(va / 1000.0, 3))
  end

  defp apply_phase_metric_aggregate(acc, :load_pct, vals) do
    Map.put(acc, :load_pct, Float.round(Enum.sum(vals) / length(vals), 2))
  end

  defp apply_phase_metric_aggregate(acc, :frequency_hz, vals) do
    Map.put(acc, :frequency_hz, Float.round(Enum.sum(vals) / length(vals), 2))
  end

  defp apply_phase_metric_aggregate(acc, :energy_kwh, vals) do
    Map.put(acc, :energy_kwh, Float.round(Enum.sum(vals), 3))
  end

  defp apply_phase_metric_aggregate(acc, :active_power_kw, vals) do
    kw = Enum.sum(vals)

    acc
    |> Map.put(:power_w, Float.round(kw * 1000.0, 2))
    |> Map.put(:power_kw, Float.round(kw, 3))
  end

  defp summarize_subsystem(readings, subsystem) do
    readings
    |> Enum.filter(fn r ->
      sub = get_in(r, [:metadata, "power_subsystem"])
      name = String.downcase(to_string(Map.get(r, :metric_name, "")))
      sub == subsystem or (is_nil(sub) and String.contains?(name, subsystem))
    end)
    |> Enum.reduce(%{}, fn item, acc ->
      val =
        Support.normalize_power_value(
          Map.get(item, :value, 0),
          Map.get(item, :scale),
          Map.get(item, :metadata, %{})
        )

      Map.put_new(acc, Map.get(item, :metric_name), val)
    end)
  end
end
