defmodule ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics.Sections do
  @moduledoc false

  import ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics.Common, only: [format_error: 1]

  alias ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics.Query
  alias ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics.ReferenceLines
  alias ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics.Series

  # The longest window SRQL accepts is 395 days, which is 395 daily buckets.
  @metrics_limit 400
  # 24h at 5m buckets is 288 points per core; keep CPU above the SRQL default cap.
  @cpu_metrics_limit 20_000
  @disk_metrics_limit @metrics_limit
  @metrics_query_concurrency 4
  @metrics_query_timeout_ms 15_000

  def load_metric_sections(_srql_module, [], _scope, _opts), do: []

  def load_metric_sections(srql_module, filter_tokens, scope, opts) do
    reference_lines = ReferenceLines.sysmon_reference_lines(filter_tokens, scope, opts)
    query_opts = metric_query_opts(opts)

    cpu_overall_query =
      Query.timeseries_metric_query(
        "sysmon.cpu",
        "cpu.usage_percent",
        filter_tokens,
        nil,
        Keyword.get(opts, :metrics_limit, @metrics_limit),
        query_opts
      )

    cpu_per_core_query =
      Query.timeseries_metric_query(
        "sysmon.cpu",
        "cpu.usage_percent",
        filter_tokens,
        "core_id",
        Keyword.get(opts, :cpu_metrics_limit, @cpu_metrics_limit),
        Keyword.put(query_opts, :agg, "max")
      )

    memory_query =
      Query.timeseries_metric_query(
        "sysmon.memory",
        "memory.used_percent",
        filter_tokens,
        nil,
        Keyword.get(opts, :metrics_limit, @metrics_limit),
        query_opts
      )

    disk_query =
      Query.timeseries_metric_query(
        "sysmon.disk",
        "disk.used_percent",
        filter_tokens,
        nil,
        Keyword.get(opts, :disk_metrics_limit, @disk_metrics_limit),
        query_opts
      )

    [cpu_overall_result, cpu_per_core_result, memory_result, disk_result] =
      run_queries(srql_module, [cpu_overall_query, cpu_per_core_query, memory_query, disk_query], scope)

    Enum.filter(
      [
        build_cpu_section(
          cpu_overall_query,
          cpu_overall_result,
          cpu_per_core_result,
          Map.get(reference_lines, :cpu, []),
          opts
        ),
        build_single_series_section(
          memory_query,
          memory_result,
          "memory",
          "Memory",
          "used_percent",
          Map.get(reference_lines, :memory, []),
          opts
        ),
        build_single_series_section(
          disk_query,
          disk_result,
          "disk",
          "Disk",
          "used_percent",
          Map.get(reference_lines, :disk, []),
          opts
        )
      ],
      & &1
    )
  end

  defp run_queries(srql_module, queries, scope) do
    queries
    |> Task.async_stream(
      fn query ->
        try do
          srql_module.query(query, %{scope: scope})
        rescue
          error -> {:error, error}
        catch
          :exit, reason -> {:error, reason}
          kind, reason -> {:error, {kind, reason}}
        end
      end,
      max_concurrency: @metrics_query_concurrency,
      ordered: true,
      timeout: @metrics_query_timeout_ms,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, reason} -> {:error, reason}
    end)
  end

  defp build_cpu_section(overall_query, overall_result, core_result, reference_lines, opts) do
    base = section_base("cpu", "CPU", "#{window_label(opts)} · overall utilization", overall_query)

    case {overall_result, core_result} do
      {{:ok, %{"results" => overall_results}}, {:ok, %{"results" => core_results}}}
      when is_list(overall_results) and is_list(core_results) and (overall_results != [] or core_results != []) ->
        overall_rows =
          overall_results
          |> Series.normalize_metric_results("usage_percent")
          |> overall_cpu_rows()

        core_rows = Series.normalize_metric_results(core_results, "usage_percent")
        display_rows = Series.hottest_series_rows(core_rows, "core_id", "usage_percent")

        overall_viz = Series.timeseries_viz("usage_percent", "series")
        core_viz = Series.timeseries_viz("usage_percent", "core_id")

        panels =
          Series.build_metric_panels(
            %{"results" => overall_rows, "viz" => overall_viz},
            overall_rows,
            "series",
            reference_lines
          ) ++
            (%{"results" => display_rows, "viz" => core_viz}
             |> Series.build_metric_panels(display_rows, "core_id", reference_lines)
             |> Series.title_timeseries_panels("Top cores"))

        %{
          base
          | subtitle: cpu_display_subtitle(core_rows, opts),
            panels: panels,
            header_value: Series.latest_metric_value(overall_rows, "usage_percent"),
            header_stats: Series.metric_stats(overall_rows, "usage_percent")
        }

      {{:ok, %{"results" => overall_results}}, {:ok, %{"results" => core_results}}}
      when is_list(overall_results) and is_list(core_results) ->
        base

      {{:error, reason}, _} ->
        %{base | error: "CPU overall SRQL error: #{format_error(reason)}"}

      {_, {:error, reason}} ->
        %{base | error: "CPU core SRQL error: #{format_error(reason)}"}

      {{:ok, other}, _} ->
        %{base | error: "unexpected CPU overall SRQL response: #{inspect(other)}"}

      {_, {:ok, other}} ->
        %{base | error: "unexpected CPU core SRQL response: #{inspect(other)}"}
    end
  end

  defp build_single_series_section(query, result, key, title, value_field, reference_lines, opts) do
    base = section_base(key, title, "#{window_label(opts)} · used percent", query)

    case result do
      {:ok, %{"results" => results}} when is_list(results) and results != [] ->
        normalized = Series.normalize_metric_results(results, value_field)
        viz = Series.timeseries_viz(value_field, nil)
        panels = Series.build_metric_panels(%{"results" => normalized, "viz" => viz}, normalized, nil, reference_lines)

        %{
          base
          | panels: panels,
            header_value: Series.latest_metric_value(normalized, value_field),
            header_stats: Series.metric_stats(normalized, value_field)
        }

      {:ok, %{"results" => results}} when is_list(results) ->
        base

      {:ok, other} ->
        %{base | error: "unexpected SRQL response: #{inspect(other)}"}

      {:error, reason} ->
        %{base | error: "SRQL error: #{format_error(reason)}"}
    end
  end

  defp section_base(key, title, subtitle, query) do
    %{
      key: key,
      title: title,
      subtitle: subtitle,
      query: query,
      panels: [],
      error: nil,
      header_value: nil,
      header_stats: nil
    }
  end

  defp overall_cpu_rows(rows) when is_list(rows) do
    Enum.map(rows, fn
      row when is_map(row) -> Map.put(row, "series", "Overall utilization")
      row -> row
    end)
  end

  defp cpu_display_subtitle(rows, opts) when is_list(rows) do
    subtitle =
      Series.sysmon_display_subtitle(rows, "core_id", "core", "cores",
        prefix: "overall + ",
        window_label: window_label(opts)
      )

    # The hourly rollup has no per-core series, so the core panels are read
    # from raw samples and stop where those do, while the overall line runs the
    # whole window. Say so rather than let one subtitle describe both.
    if Query.beyond_raw_retention?(Keyword.get(opts, :time_range, "last_24h")) do
      subtitle <> " · per-core detail only as far back as raw samples are kept"
    else
      subtitle
    end
  end

  defp metric_query_opts(opts) do
    time_range = Keyword.get(opts, :time_range, "last_24h")

    [
      time_range: time_range,
      bucket: resolve_bucket(opts, time_range)
    ]
  end

  # An explicit :bucket wins (the anomaly-detail zoom pins it); otherwise size
  # the bucket from the selected range so short windows render fine points.
  defp resolve_bucket(opts, time_range) do
    Keyword.get(opts, :bucket) || Query.bucket_for_time_range(time_range)
  end

  defp window_label(opts) do
    Keyword.get(opts, :window_label, default_window_label(opts))
  end

  defp default_window_label(opts) do
    time_range = Keyword.get(opts, :time_range, "last_24h")

    "#{range_label(to_string(time_range))} · #{resolve_bucket(opts, time_range)} buckets"
  end

  # An absolute range is an SRQL token, not something to show a person. Its
  # bounds are rendered beside the window controls, in the viewer's timezone.
  defp range_label("[" <> _), do: "custom range"
  defp range_label(range), do: String.replace(range, "_", " ")
end
