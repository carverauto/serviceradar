defmodule ServiceRadarWebNGWeb.DeviceLive.IndexData.Telemetry do
  @moduledoc false

  alias ServiceRadarWebNGWeb.DeviceLive.ICMPData

  @sparkline_device_cap 200
  @sparkline_points_per_device 20
  @sparkline_min_points 2
  @sparkline_bucket "5m"
  @sparkline_window "last_1h"
  # The same bucket and window in milliseconds, for placing points in time.
  @sparkline_bucket_ms 5 * 60 * 1000
  @sparkline_window_ms 60 * 60 * 1000
  @sparkline_threshold_ms 100.0
  @presence_window "last_24h"
  @presence_bucket "24h"
  @presence_device_cap 200

  def icmp_sparklines(scope, devices) do
    load_icmp_sparklines(srql_module(), devices, scope)
  end

  def metric_presence(scope, devices) do
    load_metric_presence(srql_module(), devices, scope)
  end

  defp load_icmp_sparklines(srql_module, devices, scope) do
    device_uids =
      devices
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn row -> Map.get(row, "uid") || Map.get(row, "id") end)
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.take(@sparkline_device_cap)

    if device_uids == [] do
      {%{}, nil}
    else
      case ICMPData.load(srql_module, device_uids, scope,
             time_range: @sparkline_window,
             bucket: @sparkline_bucket,
             aggregate: :avg,
             limit: min(length(device_uids) * @sparkline_points_per_device, 4000)
           ) do
        {:ok, rows} ->
          {build_icmp_sparklines(rows), nil}

        {:error, reason} ->
          {%{}, format_error(reason)}
      end
    end
  end

  defp load_metric_presence(srql_module, devices, scope) do
    device_uids =
      devices
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn row -> Map.get(row, "uid") || Map.get(row, "id") end)
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.take(@presence_device_cap)

    if device_uids == [] do
      {%{}, %{}}
    else
      list = Enum.map_join(device_uids, ",", &escape_list_value/1)
      limit = min(length(device_uids) * 3, 2000)

      snmp_query =
        Enum.join(
          [
            "in:snmp_metrics",
            "uid:(#{list})",
            "time:#{@presence_window}",
            "bucket:#{@presence_bucket}",
            "agg:count",
            "series:uid",
            "limit:#{limit}"
          ],
          " "
        )

      sysmon_query =
        Enum.join(
          [
            "in:timeseries_metrics",
            "metric_type:\"sysmon.cpu\"",
            "uid:(#{list})",
            "time:#{@presence_window}",
            "bucket:#{@presence_bucket}",
            "agg:count",
            "series:uid",
            "limit:#{limit}"
          ],
          " "
        )

      [snmp_presence, sysmon_presence] =
        [snmp_query, sysmon_query]
        |> Task.async_stream(
          fn query ->
            try do
              case srql_module.query(query, %{scope: scope}) do
                {:ok, %{"results" => rows}} -> presence_from_downsample(rows)
                _ -> %{}
              end
            rescue
              _ -> %{}
            end
          end,
          max_concurrency: 2,
          ordered: true,
          timeout: :infinity
        )
        |> Enum.map(fn
          {:ok, presence} -> presence
          _ -> %{}
        end)

      {snmp_presence, sysmon_presence}
    end
  end

  defp escape_list_value(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> then(&"\"#{&1}\"")
  end

  defp presence_from_downsample(rows) when is_list(rows) do
    rows
    |> Enum.filter(&is_map/1)
    |> Enum.reduce(%{}, fn row, acc ->
      series = Map.get(row, "series")
      value = Map.get(row, "value")

      if is_binary(series) and series != "" and is_number(value) and value > 0 do
        Map.put(acc, series, true)
      else
        acc
      end
    end)
  end

  defp presence_from_downsample(_), do: %{}

  defp build_icmp_sparklines(rows) when is_list(rows) do
    window_end_ms = System.system_time(:millisecond)

    rows
    |> Enum.filter(&is_map/1)
    |> Enum.reduce(%{}, &accumulate_icmp_point/2)
    |> Map.new(fn {device_uid, points} ->
      {device_uid, icmp_sparkline_data(points, window_end_ms)}
    end)
  end

  defp build_icmp_sparklines(_), do: %{}

  defp accumulate_icmp_point(row, acc) do
    device_uid = Map.get(row, "series") || Map.get(row, "uid") || Map.get(row, "device_id")
    timestamp = Map.get(row, "timestamp")
    value_ms = latency_ms(Map.get(row, "value"))

    if is_binary(device_uid) and value_ms > 0 do
      Map.update(
        acc,
        device_uid,
        [%{ts: timestamp, v: value_ms}],
        fn existing -> existing ++ [%{ts: timestamp, v: value_ms}] end
      )
    else
      acc
    end
  end

  defp icmp_sparkline_data(points, window_end_ms) do
    points =
      points
      |> Enum.sort_by(fn p -> p.ts end)
      |> Enum.take(-@sparkline_points_per_device)

    values = Enum.map(points, & &1.v)
    latest_ms = List.last(values) || 0.0
    tone = icmp_tone(latest_ms)
    title = icmp_title(points, latest_ms)
    sparse = length(values) < @sparkline_min_points

    title =
      if sparse,
        do: title <> " · Insufficient history for a trend in the last hour",
        else: title

    %{
      points: values,
      segments: sparkline_segments(points, window_end_ms),
      latest_ms: latest_ms,
      tone: tone,
      title: title,
      sparse: sparse
    }
  end

  # Downsampling returns only buckets that hold data, so a point's place in the
  # list says nothing about its time. Each point is placed at its fraction of
  # the window, and the line breaks where buckets are missing, so an hour with
  # one early probe and one late probe does not look like a steady hour.
  # A single empty 5m bucket (delta == 2x) is tolerated because 5m sweeps jitter
  # across 5m clock boundaries; gaps of 15m or more (2+ missing buckets) still split.
  # `nil` when a timestamp cannot be read; the sparkline then spaces by index.
  defp sparkline_segments(points, window_end_ms) do
    window_start_ms = window_end_ms - @sparkline_window_ms

    placed =
      Enum.map(points, fn %{ts: ts, v: value} ->
        with true <- is_binary(ts),
             {:ok, dt, _offset} <- DateTime.from_iso8601(ts) do
          {DateTime.to_unix(dt, :millisecond), value}
        else
          _ -> nil
        end
      end)

    if Enum.any?(placed, &is_nil/1) do
      nil
    else
      placed
      |> Enum.chunk_while(
        [],
        fn
          {ms, _value} = point, [{previous_ms, _} | _] = segment when ms - previous_ms > 2 * @sparkline_bucket_ms ->
            {:cont, Enum.reverse(segment), [point]}

          point, segment ->
            {:cont, [point | segment]}
        end,
        fn
          [] -> {:cont, []}
          segment -> {:cont, Enum.reverse(segment), []}
        end
      )
      |> Enum.map(fn segment ->
        Enum.map(segment, fn {ms, value} -> {window_fraction(ms, window_start_ms), value} end)
      end)
    end
  end

  defp window_fraction(ms, window_start_ms) do
    offset = min(max(ms - window_start_ms, 0), @sparkline_window_ms)
    offset / @sparkline_window_ms
  end

  defp icmp_tone(latest_ms) do
    cond do
      latest_ms >= @sparkline_threshold_ms -> "warning"
      latest_ms > 0 -> "success"
      true -> "ghost"
    end
  end

  defp icmp_title(points, latest_ms) do
    case List.last(points) do
      %{ts: ts} when is_binary(ts) -> "ICMP #{format_ms(latest_ms)} · #{ts}"
      _ -> "ICMP #{format_ms(latest_ms)}"
    end
  end

  defp latency_ms(value) when is_float(value) or is_integer(value) do
    raw = if is_integer(value), do: value * 1.0, else: value
    if raw > 1_000_000.0, do: raw / 1_000_000.0, else: raw
  end

  defp latency_ms(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {parsed, ""} -> latency_ms(parsed)
      _ -> 0.0
    end
  end

  defp latency_ms(_), do: 0.0

  defp format_error(%Jason.DecodeError{} = err), do: Exception.message(err)
  defp format_error(%ArgumentError{} = err), do: Exception.message(err)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp format_ms(value) when is_float(value) do
    :erlang.float_to_binary(value, decimals: 1) <> "ms"
  end

  defp format_ms(value) when is_integer(value), do: Integer.to_string(value) <> "ms"
  defp format_ms(_), do: "—"

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end
end
