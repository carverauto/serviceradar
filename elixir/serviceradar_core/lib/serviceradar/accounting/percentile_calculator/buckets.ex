defmodule ServiceRadar.Accounting.PercentileCalculator.Buckets do
  @moduledoc """
  Aligned 5-minute UTC bucket aggregation and exact discrete nearest-rank
  95th-percentile computation over per-port inbound and outbound mean rates.
  """

  alias ServiceRadar.Accounting.PercentileCalculator.CounterRate

  @bucket_seconds 300
  @valid_methods ~w(max_in_out_5m combined_5m in_only_5m out_only_5m)

  def bucket_seconds, do: @bucket_seconds
  def valid_methods, do: @valid_methods

  def compute(samples, opts \\ []) when is_list(samples) do
    method = Keyword.get(opts, :calculation_method, "max_in_out_5m")

    if method in @valid_methods do
      commitment_bps = opts |> Keyword.get(:commitment_bps, 0) |> round_non_neg()
      member_ports = opts |> Keyword.get(:member_ports, []) |> MapSet.new()
      member_filter? = MapSet.size(member_ports) > 0
      expected_members = if member_filter?, do: MapSet.size(member_ports), else: 0
      window_start = Keyword.get(opts, :window_start)
      window_end = Keyword.get(opts, :window_end)

      with {:ok, normalized} <- normalize_and_rate_samples(samples, window_start, window_end) do
        port_buckets = build_port_buckets(normalized, member_ports, member_filter?)

        float_buckets =
          port_buckets
          |> Enum.group_by(fn {{bucket_ts, _port_key}, _rates} -> bucket_ts end)
          |> Enum.sort_by(fn {bucket_ts, _entries} -> bucket_ts end)
          |> Enum.map(fn {bucket_ts, entries} ->
            in_bps_f = entries |> Enum.map(fn {_k, {port_in, _}} -> port_in end) |> Enum.sum()
            out_bps_f = entries |> Enum.map(fn {_k, {_, port_out}} -> port_out end) |> Enum.sum()
            observed_members = length(entries)
            incomplete? = expected_members > 0 and observed_members < expected_members
            selected_f = select_direction(in_bps_f, out_bps_f, method)

            %{
              bucket_start: bucket_ts,
              timestamp: bucket_ts |> DateTime.from_unix!() |> DateTime.to_iso8601(),
              in_bps_f: in_bps_f,
              out_bps_f: out_bps_f,
              selected_bps_f: selected_f,
              in_bps: round_non_neg(in_bps_f),
              out_bps: round_non_neg(out_bps_f),
              selected_bps: round_non_neg(selected_f),
              observed_members: observed_members,
              incomplete?: incomplete?
            }
          end)

        observed_count = length(float_buckets)

        expected_count =
          case Keyword.get(opts, :expected_bucket_count) do
            n when is_integer(n) and n >= observed_count -> n
            _ -> observed_count
          end

        incomplete_count = Enum.count(float_buckets, & &1.incomplete?)

        in_floats = Enum.map(float_buckets, & &1.in_bps_f)
        out_floats = Enum.map(float_buckets, & &1.out_bps_f)
        selected_floats = Enum.map(float_buckets, & &1.selected_bps_f)

        p95_in = exact_p95(in_floats)
        p95_out = exact_p95(out_floats)
        p95_billable = exact_p95(selected_floats)

        total_in_bytes = sum_window_bytes(float_buckets, :in_bps_f, window_start, window_end)
        total_out_bytes = sum_window_bytes(float_buckets, :out_bps_f, window_start, window_end)

        {:ok,
         %{
           calculation_method: method,
           commitment_bps: commitment_bps,
           p95_in_bps: p95_in,
           p95_out_bps: p95_out,
           p95_billable_bps: p95_billable,
           avg_in_bps: average_non_neg(in_floats),
           avg_out_bps: average_non_neg(out_floats),
           max_in_bps: max_non_neg(in_floats),
           max_out_bps: max_non_neg(out_floats),
           total_in_bytes: total_in_bytes,
           total_out_bytes: total_out_bytes,
           overage_bps: max(0, p95_billable - commitment_bps),
           headroom_bps: max(0, commitment_bps - p95_billable),
           observed_bucket_count: observed_count,
           expected_bucket_count: expected_count,
           incomplete_bucket_count: incomplete_count,
           series:
             Enum.map(float_buckets, &Map.drop(&1, [:in_bps_f, :out_bps_f, :selected_bps_f]))
         }}
      end
    else
      {:error, {:invalid_method, method}}
    end
  end

  def exact_p95([]), do: 0

  def exact_p95(values) when is_list(values) do
    sorted = Enum.sort(values)
    n = length(sorted)
    rank = div(95 * n + 99, 100)
    index = max(0, min(n - 1, rank - 1))

    sorted
    |> Enum.at(index)
    |> round_non_neg()
  end

  defp sum_window_bytes(buckets, key, window_start, window_end) do
    buckets
    |> Enum.reduce(0.0, fn b, acc ->
      overlap_s = bucket_overlap_seconds(b.bucket_start, window_start, window_end)
      acc + Map.fetch!(b, key) * overlap_s / 8.0
    end)
    |> round_non_neg()
  end

  defp normalize_and_rate_samples(samples, window_start, window_end) do
    with {:ok, parsed} <- parse_sample_timestamps(samples) do
      {counter_samples, direct_samples} =
        Enum.split_with(parsed, fn s ->
          is_number(Map.get(s, :in_octets)) or is_number(Map.get(s, :out_octets))
        end)

      rated_counters = CounterRate.derive_in_memory_counter_rates(counter_samples)
      {:ok, filter_window(direct_samples ++ rated_counters, window_start, window_end)}
    end
  end

  defp parse_sample_timestamps(samples) do
    samples
    |> Enum.reduce_while({:ok, []}, fn sample, {:ok, acc} ->
      case to_unix_microseconds(Map.get(sample, :timestamp)) do
        {:ok, unix_us} ->
          unix = Integer.floor_div(unix_us, 1_000_000)

          {:cont, {:ok, [sample |> Map.put(:_unix, unix) |> Map.put(:_unix_us, unix_us) | acc]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp filter_window(samples, nil, nil), do: samples

  defp filter_window(samples, window_start, window_end) do
    start_us = if window_start, do: DateTime.to_unix(window_start, :microsecond)
    end_us = if window_end, do: DateTime.to_unix(window_end, :microsecond)

    Enum.filter(samples, fn s ->
      (is_nil(start_us) or s._unix_us >= start_us) and
        (is_nil(end_us) or s._unix_us < end_us)
    end)
  end

  defp bucket_overlap_seconds(_bucket_ts, nil, nil), do: @bucket_seconds * 1.0

  defp bucket_overlap_seconds(bucket_ts, window_start, window_end) do
    bucket_start_us = bucket_ts * 1_000_000
    bucket_end_us = (bucket_ts + @bucket_seconds) * 1_000_000

    win_start_us =
      if window_start, do: DateTime.to_unix(window_start, :microsecond), else: bucket_start_us

    win_end_us =
      if window_end, do: DateTime.to_unix(window_end, :microsecond), else: bucket_end_us

    max(0, min(bucket_end_us, win_end_us) - max(bucket_start_us, win_start_us)) / 1_000_000.0
  end

  defp build_port_buckets(samples, member_ports, member_filter?) do
    samples
    |> Enum.filter(fn sample ->
      not member_filter? or MapSet.member?(member_ports, sample.port_key)
    end)
    |> Enum.group_by(fn sample ->
      {div(sample._unix, @bucket_seconds) * @bucket_seconds, sample.port_key}
    end)
    |> Enum.reduce(%{}, fn {key, port_samples}, acc ->
      in_rates = Enum.flat_map(port_samples, &extract_rate(&1, :in))
      out_rates = Enum.flat_map(port_samples, &extract_rate(&1, :out))

      if in_rates == [] and out_rates == [] do
        acc
      else
        mean_in = if in_rates == [], do: 0.0, else: Enum.sum(in_rates) / length(in_rates)
        mean_out = if out_rates == [], do: 0.0, else: Enum.sum(out_rates) / length(out_rates)
        Map.put(acc, key, {mean_in, mean_out})
      end
    end)
  end

  defp extract_rate(sample, :in) do
    elapsed = Map.get(sample, :elapsed_seconds) || @bucket_seconds

    cond do
      is_number(Map.get(sample, :in_bps)) ->
        [max(sample.in_bps * 1.0, 0.0)]

      is_number(Map.get(sample, :in_octets_delta)) and elapsed > 0 ->
        [max(sample.in_octets_delta * 8.0 / elapsed, 0.0)]

      true ->
        []
    end
  end

  defp extract_rate(sample, :out) do
    elapsed = Map.get(sample, :elapsed_seconds) || @bucket_seconds

    cond do
      is_number(Map.get(sample, :out_bps)) ->
        [max(sample.out_bps * 1.0, 0.0)]

      is_number(Map.get(sample, :out_octets_delta)) and elapsed > 0 ->
        [max(sample.out_octets_delta * 8.0 / elapsed, 0.0)]

      true ->
        []
    end
  end

  defp to_unix_microseconds(%DateTime{} = dt), do: {:ok, DateTime.to_unix(dt, :microsecond)}

  defp to_unix_microseconds(%NaiveDateTime{} = ndt),
    do: {:ok, ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond)}

  defp to_unix_microseconds(unix) when is_integer(unix), do: {:ok, unix * 1_000_000}

  defp to_unix_microseconds(bin) when is_binary(bin) do
    case DateTime.from_iso8601(bin) do
      {:ok, dt, _} -> {:ok, DateTime.to_unix(dt, :microsecond)}
      _ -> {:error, {:invalid_timestamp, bin}}
    end
  end

  defp to_unix_microseconds(other), do: {:error, {:invalid_timestamp, other}}

  defp select_direction(in_bps, out_bps, "max_in_out_5m"), do: max(in_bps, out_bps)
  defp select_direction(in_bps, out_bps, "combined_5m"), do: in_bps + out_bps
  defp select_direction(in_bps, _out_bps, "in_only_5m"), do: in_bps
  defp select_direction(_in_bps, out_bps, "out_only_5m"), do: out_bps

  defp average_non_neg([]), do: 0

  defp average_non_neg(values),
    do: values |> Enum.sum() |> Kernel./(length(values)) |> round_non_neg()

  defp max_non_neg([]), do: 0
  defp max_non_neg(values), do: values |> Enum.max() |> round_non_neg()

  defp round_non_neg(value) when is_number(value), do: value |> max(0) |> round()
  defp round_non_neg(_), do: 0
end
