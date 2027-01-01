defmodule ServiceRadar.Accounting.PercentileCalculator.Backbone do
  @moduledoc """
  Multi-port backbone capacity rollups producing per-link time series and
  combined `Now`/`Avg`/`Max`/`95th`/`Total` summaries.
  """

  alias ServiceRadar.Accounting.PercentileCalculator.Buckets

  def aggregate_backbone(samples, opts \\ []) when is_list(samples) do
    method = Keyword.get(opts, :calculation_method, "max_in_out_5m")
    member_ports = opts |> Keyword.get(:member_ports, []) |> Enum.uniq()
    window_start = Keyword.get(opts, :window_start)
    window_end = Keyword.get(opts, :window_end)

    compute_opts = [
      calculation_method: method,
      window_start: window_start,
      window_end: window_end
    ]

    {:ok, combined} =
      Buckets.compute(samples, Keyword.put(compute_opts, :member_ports, member_ports))

    last_combined = List.last(combined.series)
    latest_bucket_ts = last_combined && last_combined.bucket_start

    by_port =
      samples
      |> Enum.group_by(& &1.port_key)
      |> Map.new(fn {port_key, port_samples} ->
        {:ok, stats} =
          Buckets.compute(port_samples, Keyword.put(compute_opts, :member_ports, [port_key]))

        latest_entry =
          if latest_bucket_ts do
            Enum.find(stats.series, &(&1.bucket_start == latest_bucket_ts))
          end

        {port_key,
         %{
           port_key: port_key,
           now_in_bps: if(latest_entry, do: latest_entry.in_bps, else: 0),
           now_out_bps: if(latest_entry, do: latest_entry.out_bps, else: 0),
           avg_in_bps: stats.avg_in_bps,
           avg_out_bps: stats.avg_out_bps,
           max_in_bps: stats.max_in_bps,
           max_out_bps: stats.max_out_bps,
           p95_in_bps: stats.p95_in_bps,
           p95_out_bps: stats.p95_out_bps,
           p95_billable_bps: stats.p95_billable_bps,
           total_in_bytes: stats.total_in_bytes,
           total_out_bytes: stats.total_out_bytes,
           series: stats.series
         }}
      end)

    %{
      calculation_method: method,
      series: combined.series,
      links:
        Enum.map(
          if(member_ports == [], do: Map.keys(by_port), else: member_ports),
          fn key -> Map.get(by_port, key, empty_link_summary(key)) end
        ),
      combined: %{
        now_in_bps: if(last_combined, do: last_combined.in_bps, else: 0),
        now_out_bps: if(last_combined, do: last_combined.out_bps, else: 0),
        avg_in_bps: combined.avg_in_bps,
        avg_out_bps: combined.avg_out_bps,
        max_in_bps: combined.max_in_bps,
        max_out_bps: combined.max_out_bps,
        p95_in_bps: combined.p95_in_bps,
        p95_out_bps: combined.p95_out_bps,
        p95_billable_bps: combined.p95_billable_bps,
        total_in_bytes: combined.total_in_bytes,
        total_out_bytes: combined.total_out_bytes,
        observed_bucket_count: combined.observed_bucket_count,
        expected_bucket_count: combined.expected_bucket_count,
        incomplete_bucket_count: combined.incomplete_bucket_count
      }
    }
  end

  defp empty_link_summary(port_key) do
    %{
      port_key: port_key,
      now_in_bps: 0,
      now_out_bps: 0,
      avg_in_bps: 0,
      avg_out_bps: 0,
      max_in_bps: 0,
      max_out_bps: 0,
      p95_in_bps: 0,
      p95_out_bps: 0,
      p95_billable_bps: 0,
      total_in_bytes: 0,
      total_out_bytes: 0,
      series: []
    }
  end
end
