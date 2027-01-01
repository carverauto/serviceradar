defmodule ServiceRadarWebNGWeb.AccountingLive.Charts do
  @moduledoc false

  @in_stack_palette ["#2563eb", "#3b82f6", "#0284c7", "#6366f1", "#0ea5e9", "#1d4ed8"]
  @out_stack_palette ["#059669", "#10b981", "#14b8a6", "#16a34a", "#0d9488", "#047857"]

  def stacked_link_layers(%{series: [], links: _}), do: []

  def stacked_link_layers(%{series: combined_series, links: links}) when is_list(combined_series) and is_list(links) do
    buckets = Enum.map(combined_series, & &1.bucket_start)
    count = length(buckets)

    max_in = combined_series |> Enum.map(& &1.in_bps) |> Enum.max(fn -> 1 end)
    max_out = combined_series |> Enum.map(& &1.out_bps) |> Enum.max(fn -> 1 end)
    scale_max = max(max(max_in, max_out), 1)

    xs =
      case count do
        1 ->
          [20.0, 620.0]

        n ->
          Enum.map(0..(n - 1), fn idx -> Float.round(20.0 + 600.0 * idx / (n - 1), 1) end)
      end

    zero_vec = List.duplicate(0.0, length(xs))

    {layers, _in_acc, _out_acc} =
      links
      |> Enum.with_index()
      |> Enum.reduce({[], zero_vec, zero_vec}, fn {link, idx}, {acc, base_in, base_out} ->
        by_bucket = Map.new(link.series || [], &{&1.bucket_start, &1})

        raw_in = Enum.map(buckets, fn b -> Map.get(by_bucket, b, %{in_bps: 0}).in_bps * 1.0 end)
        raw_out = Enum.map(buckets, fn b -> Map.get(by_bucket, b, %{out_bps: 0}).out_bps * 1.0 end)

        vals_in = if count == 1, do: [hd(raw_in), hd(raw_in)], else: raw_in
        vals_out = if count == 1, do: [hd(raw_out), hd(raw_out)], else: raw_out

        top_in = Enum.zip_with(base_in, vals_in, &(&1 + &2))
        top_out = Enum.zip_with(base_out, vals_out, &(&1 + &2))

        in_points = build_stack_polygon(xs, base_in, top_in, scale_max, :up)
        out_points = build_stack_polygon(xs, base_out, top_out, scale_max, :down)

        layer = %{
          port_key: link.port_key,
          in_color: Enum.at(@in_stack_palette, rem(idx, length(@in_stack_palette))),
          out_color: Enum.at(@out_stack_palette, rem(idx, length(@out_stack_palette))),
          in_points: in_points,
          out_points: out_points
        }

        {[layer | acc], top_in, top_out}
      end)

    Enum.reverse(layers)
  end

  def stacked_link_layers(_), do: []

  defp build_stack_polygon(xs, base_vals, top_vals, scale_max, direction) do
    y_fn =
      case direction do
        :up -> fn v -> Float.round(85.0 - v / scale_max * 70.0, 1) end
        :down -> fn v -> Float.round(85.0 + v / scale_max * 70.0, 1) end
      end

    top_coords = Enum.zip_with(xs, top_vals, fn x, v -> "#{x},#{y_fn.(v)}" end)

    base_coords =
      xs |> Enum.zip_with(base_vals, fn x, v -> "#{x},#{y_fn.(v)}" end) |> Enum.reverse()

    Enum.join(top_coords ++ base_coords, " ")
  end

  def period_bars(periods) do
    ordered = periods |> Enum.reverse() |> Enum.take(-13)
    max_bps = ordered |> Enum.map(& &1.p95_billable_bps) |> Enum.max(fn -> 1 end) |> max(1)
    slot_w = 600 / max(length(ordered), 1)
    bar_w = max(12.0, slot_w * 0.62)

    ordered
    |> Enum.with_index()
    |> Enum.map(fn {p, idx} ->
      h = max(3.0, p.p95_billable_bps / max_bps * 92.0)

      %{
        x: Float.round(20 + idx * slot_w + (slot_w - bar_w) / 2, 1),
        y: Float.round(102.0 - h, 1),
        w: Float.round(bar_w, 1),
        h: Float.round(h, 1),
        bps: p.p95_billable_bps,
        overage?: p.overage_bps > 0,
        label: p.period_start |> DateTime.to_date() |> Date.to_iso8601() |> String.slice(0, 7)
      }
    end)
  end

  def backbone_utilization_pct(%{combined: %{p95_billable_bps: p95, max_in_bps: max_in, max_out_bps: max_out}}) do
    peak = max(max_in, max_out)

    if peak > 0 do
      Float.round(min(100.0, p95 / peak * 100.0), 1)
    else
      0.0
    end
  end

  def backbone_utilization_pct(_), do: 0.0

  def arc_svg_path(pct) do
    clamped = max(0.0, min(100.0, pct * 1.0))
    angle = :math.pi() * (1.0 - clamped / 100.0)
    x = Float.round(50.0 + 40.0 * :math.cos(angle), 2)
    y = Float.round(50.0 - 40.0 * :math.sin(angle), 2)
    "M 10 50 A 40 40 0 0 1 #{x} #{y}"
  end

  def series_polyline(series, key, width, height, pad_x, pad_y) do
    vals = Enum.map(series, &Map.get(&1, key, 0))
    max_v = vals |> Enum.max(fn -> 1 end) |> max(1)
    count = max(length(vals) - 1, 1)

    vals
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {val, idx} ->
      px = Float.round(pad_x + width * idx / count, 1)
      py = Float.round(pad_y + height - val / max_v * height, 1)
      "#{px},#{py}"
    end)
  end

  def dual_axis_error_polyline(points, width, height, pad_x, pad_y) do
    vals =
      Enum.map(points, fn p ->
        Map.get(p, :in_errors_per_sec, 0.0) + Map.get(p, :out_errors_per_sec, 0.0) +
          Map.get(p, :in_discards_per_sec, 0.0) + Map.get(p, :out_discards_per_sec, 0.0)
      end)

    max_v = vals |> Enum.max(fn -> 1.0 end) |> max(0.001)
    count = max(length(vals) - 1, 1)

    vals
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {val, idx} ->
      px = Float.round(pad_x + width * idx / count, 1)
      py = Float.round(pad_y + height - val / max_v * height, 1)
      "#{px},#{py}"
    end)
  end

  def format_bps(bps) when is_integer(bps) and bps >= 1_000_000_000, do: "#{Float.round(bps / 1_000_000_000, 2)} Gbps"

  def format_bps(bps) when is_integer(bps) and bps >= 1_000_000, do: "#{Float.round(bps / 1_000_000, 2)} Mbps"

  def format_bps(bps) when is_integer(bps) and bps >= 1_000, do: "#{Float.round(bps / 1_000, 1)} kbps"

  def format_bps(bps) when is_integer(bps), do: "#{bps} bps"
  def format_bps(_), do: "0 bps"

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_099_511_627_776,
    do: "#{Float.round(bytes / 1_099_511_627_776, 2)} TiB"

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 2)} GiB"

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576, do: "#{Float.round(bytes / 1_048_576, 2)} MiB"

  def format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  def format_bytes(_), do: "0 B"
end
