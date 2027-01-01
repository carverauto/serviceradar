defmodule ServiceRadarWebNG.Devices.OpticalAndHardware.TelemetryTrends do
  @moduledoc false

  alias ServiceRadarWebNG.Devices.OpticalAndHardware.Support

  def load_cpu_trends(srql_module, scope, device_uid, resources) do
    escaped = Support.escape_srql(device_uid)
    page_size = Support.optical_history_page_size()
    max_pages = Support.max_optical_history_pages()

    query =
      ~s(in:timeseries_metrics metric_type:sysmon.cpu metric_name:cpu.usage_percent device_id:"#{escaped}" ) <>
        "time:last_24h bucket:1h agg:avg series:core_id sort:timestamp:asc limit:#{page_size}"

    sysmon_cores =
      case Support.paginate_optical_series(srql_module, query, %{scope: scope}, [], max_pages) do
        {:ok, results} when is_list(results) and results != [] ->
          build_cpu_core_cards(results)

        _ ->
          []
      end

    if sysmon_cores == [] do
      load_resource_trends(srql_module, scope, device_uid, resources, "cpu")
    else
      sysmon_cores
    end
  end

  def load_memory_trends(srql_module, scope, device_uid, resources) do
    load_resource_trends(srql_module, scope, device_uid, resources, "memory")
  end

  def load_memory_breakdown(srql_module, scope, device_uid, resources) do
    escaped = Support.escape_srql(device_uid)
    query = ~s(in:memory_metrics device_id:"#{escaped}" time:last_1h sort:timestamp:desc limit:1)

    case Support.safe_srql_query(srql_module, query, scope) do
      {:ok, %{"results" => [row | _]}} when is_map(row) ->
        extract_memory_breakdown(row)

      _ ->
        memory_breakdown_from_resources(resources)
    end
  end

  defp load_resource_trends(srql_module, scope, device_uid, resources, category) do
    matching = Enum.filter(resources, &(&1.category == category))

    if matching == [] do
      []
    else
      escaped = Support.escape_srql(device_uid)
      page_size = Support.optical_history_page_size()
      max_pages = Support.max_optical_history_pages()

      res_query =
        ~s(in:timeseries_metrics device_id:"#{escaped}" metric_name:hardware.resource.utilization_pct ) <>
          "time:last_24h bucket:1h agg:avg series:tags.oid_index sort:timestamp:asc limit:#{page_size}"

      history_by_key =
        case Support.paginate_optical_series(srql_module, res_query, %{scope: scope}, [], max_pages) do
          {:ok, rows} -> group_series_values(rows)
          _ -> %{}
        end

      hr_cpu_by_idx =
        if category == "cpu" do
          hr_query =
            ~s(in:timeseries_metrics device_id:"#{escaped}" metric_name:hrProcessorLoad ) <>
              "time:last_24h bucket:1h agg:avg series:tags.oid_index sort:timestamp:asc limit:#{page_size}"

          case Support.paginate_optical_series(
                 srql_module,
                 hr_query,
                 %{scope: scope},
                 [],
                 max_pages
               ) do
            {:ok, rows} -> group_series_values(rows)
            _ -> %{}
          end
        else
          %{}
        end

      Enum.map(matching, fn r ->
        fallback_pct =
          if is_number(r.utilization_pct), do: Float.round(r.utilization_pct * 1.0, 1), else: 0.0

        series =
          case Map.get(history_by_key, r.resource_key) do
            [_ | _] = pts ->
              Enum.take(pts, -24)

            _ ->
              idx = String.replace_prefix(r.resource_key, "cpu_core_", "")

              case Map.get(hr_cpu_by_idx, idx) do
                [_ | _] = pts -> Enum.take(pts, -24)
                _ -> [fallback_pct]
              end
          end

        current =
          case List.last(series) do
            val when is_number(val) -> Float.round(val * 1.0, 1)
            _ -> fallback_pct
          end

        %{label: r.name, resource_key: r.resource_key, current_pct: current, series: series}
      end)
    end
  end

  defp group_series_values(rows) do
    rows
    |> Enum.reduce(%{}, fn row, acc ->
      series_key = Support.blank_to_nil(row["series"])
      val = Support.numeric_value(row["value"] || row["avg"])

      if is_binary(series_key) and is_number(val) do
        Map.update(acc, series_key, [val * 1.0], &[val * 1.0 | &1])
      else
        acc
      end
    end)
    |> Map.new(fn {k, rev_vals} -> {k, Enum.reverse(rev_vals)} end)
  end

  defp build_cpu_core_cards(results) do
    results
    |> Enum.reduce(%{}, fn row, acc ->
      tags = row["tags"] || %{}

      core =
        Support.blank_to_nil(row["series"]) ||
          Support.blank_to_nil(row["core_id"]) ||
          Support.blank_to_nil(tags["core_id"]) ||
          Support.blank_to_nil(tags["cpu"]) ||
          "CPU"

      val = Support.numeric_value(row["value"] || row["avg"])

      if is_number(val) do
        core_str = to_string(core)

        label =
          case core_str do
            "CPU" -> "CPU"
            "core" <> _ = l -> l
            "Core " <> _ = l -> l
            other -> "Core #{other}"
          end

        Map.update(acc, {cpu_sort_key(core_str), label}, [val * 1.0], &[val * 1.0 | &1])
      else
        acc
      end
    end)
    |> Enum.map(fn {{sort_key, label}, rev_series} ->
      series = rev_series |> Enum.reverse() |> Enum.take(-24)

      current =
        series |> List.last() |> then(&if(is_number(&1), do: Float.round(&1, 1), else: 0.0))

      {sort_key, %{label: label, current_pct: current, series: series}}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp cpu_sort_key(str) do
    case Integer.parse(str) do
      {n, ""} -> {0, n, str}
      _ -> {1, 0, str}
    end
  end

  defp extract_memory_breakdown(row) do
    total = Support.numeric_value(row["total_bytes"])
    used_pct = Support.numeric_value(row["usage_percent"] || row["used_percent"])

    cond do
      is_number(total) and total > 0 ->
        used = Support.numeric_value(row["used_bytes"]) || 0.0
        buffers = Support.numeric_value(row["buffered_bytes"] || row["buffers_bytes"]) || 0.0
        cached = Support.numeric_value(row["cached_bytes"]) || 0.0
        free = Support.numeric_value(row["free_bytes"]) || max(0.0, total - used - buffers - cached)
        swap_total = Support.numeric_value(row["swap_total_bytes"]) || 0.0
        swap_used = Support.numeric_value(row["swap_used_bytes"]) || 0.0

        %{
          used_pct: pct_of(used, total),
          buffers_pct: pct_of(buffers, total),
          cached_pct: pct_of(cached, total),
          free_pct: pct_of(free, total),
          swap_pct: if(swap_total > 0, do: pct_of(swap_used, swap_total), else: 0.0)
        }

      is_number(used_pct) ->
        clamped = used_pct |> max(0.0) |> min(100.0) |> Float.round(1)

        %{
          used_pct: clamped,
          buffers_pct: 0.0,
          cached_pct: 0.0,
          free_pct: Float.round(100.0 - clamped, 1),
          swap_pct: 0.0
        }

      true ->
        nil
    end
  end

  defp memory_breakdown_from_resources(resources) do
    case Enum.find(resources, &(&1.category == "memory" and is_number(&1.utilization_pct))) do
      nil ->
        nil

      res ->
        used = res.utilization_pct |> max(0.0) |> min(100.0) |> Float.round(1)

        %{
          used_pct: used,
          buffers_pct: 0.0,
          cached_pct: 0.0,
          free_pct: Float.round(100.0 - used, 1),
          swap_pct: 0.0
        }
    end
  end

  defp pct_of(part, total) when is_number(part) and is_number(total) and total > 0 do
    (part / total * 100.0) |> max(0.0) |> min(100.0) |> Float.round(1)
  end

  defp pct_of(_, _), do: 0.0
end
