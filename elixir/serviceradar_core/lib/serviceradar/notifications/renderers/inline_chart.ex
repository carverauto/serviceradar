defmodule ServiceRadar.Notifications.Renderers.InlineChart do
  @moduledoc """
  Generates self-contained, XSS-safe inline SVG metric sparklines/trend charts
  and highlighted syslog/event match context blocks for HTML alert emails.

  All labels and log lines are strictly HTML-escaped; SVG coordinates are
  computed solely from numeric inputs.
  """

  @width 480
  @height 120
  @pad_x 28
  @pad_y 16

  @doc """
  Renders an inline SVG trend chart for a list of numeric metric samples.
  Returns `nil` when `series` is empty.
  """
  @spec render_svg(list(), keyword()) :: String.t() | nil
  def render_svg(series, opts \\ [])
  def render_svg([], _opts), do: nil

  def render_svg(series, opts) when is_list(series) do
    values =
      series
      |> Enum.map(&sample_value/1)
      |> Enum.filter(&is_number/1)

    if values == [] do
      nil
    else
      title = Keyword.get(opts, :title, "Metric Trend")
      unit = Keyword.get(opts, :unit, "")
      threshold = Keyword.get(opts, :threshold)
      stroke = Keyword.get(opts, :color, "#2563eb")

      all_vals = if is_number(threshold), do: [threshold | values], else: values
      min_v = Enum.min(all_vals)
      max_v = Enum.max(all_vals)
      range = max_v - min_v

      plot_w = @width - @pad_x * 2
      plot_h = @height - @pad_y * 2
      count = max(length(values) - 1, 1)

      y_for = fn val ->
        if range > 0 do
          @pad_y + plot_h - (val - min_v) / range * plot_h
        else
          @pad_y + plot_h / 2
        end
      end

      points =
        values
        |> Enum.with_index()
        |> Enum.map_join(" ", fn {val, idx} ->
          px = @pad_x + plot_w * idx / count
          py = y_for.(val)
          "#{fmt(px)},#{fmt(py)}"
        end)

      threshold_line =
        if is_number(threshold) do
          ty = y_for.(threshold)

          ~s{<line x1="#{@pad_x}" y1="#{fmt(ty)}" x2="#{@width - @pad_x}" y2="#{fmt(ty)}" stroke="#dc2626" stroke-width="1.2" stroke-dasharray="4 3" />} <>
            ~s{<text x="#{@width - @pad_x - 4}" y="#{fmt(max(ty - 3, 10))}" text-anchor="end" font-size="9" fill="#dc2626">threshold #{escape(format_num(threshold, unit))}</text>}
        else
          ""
        end

      escaped_title = escape(title)
      latest = List.last(values)

      ~s{<figure class="serviceradar-metric-chart" style="margin:12px 0;padding:8px;border:1px solid #e2e8f0;border-radius:6px;background:#f8fafc;">} <>
        ~s{<figcaption style="font-size:12px;font-weight:600;color:#0f172a;margin-bottom:4px;">#{escaped_title} (latest: #{escape(format_num(latest, unit))})</figcaption>} <>
        ~s{<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 #{@width} #{@height}" width="100%" height="#{@height}" role="img" aria-label="#{escaped_title}">} <>
        ~s{<rect x="#{@pad_x}" y="#{@pad_y}" width="#{plot_w}" height="#{plot_h}" fill="#ffffff" stroke="#cbd5e1" stroke-width="0.75" />} <>
        threshold_line <>
        ~s{<polyline fill="none" stroke="#{escape(stroke)}" stroke-width="2" points="#{points}" />} <>
        ~s{<text x="#{@pad_x + 2}" y="#{@pad_y + 10}" font-size="9" fill="#475569">#{escape(format_num(max_v, unit))}</text>} <>
        ~s{<text x="#{@pad_x + 2}" y="#{@height - @pad_y - 3}" font-size="9" fill="#475569">#{escape(format_num(min_v, unit))}</text>} <>
        ~s{</svg></figure>}
    end
  end

  @doc """
  Renders highlighted syslog/event match context lines with strict HTML escaping.
  """
  @spec render_syslog_context(list(), keyword()) :: String.t() | nil
  def render_syslog_context(lines, opts \\ [])
  def render_syslog_context([], _opts), do: nil

  def render_syslog_context(lines, opts) when is_list(lines) do
    heading = Keyword.get(opts, :heading, "Surrounding Syslog / Event Context")

    items =
      Enum.map_join(lines, "\n", fn entry ->
        {ts, line, match?} = normalize_entry(entry)
        bg = if match?, do: "#fef3c7", else: "#f8fafc"

        border =
          if match?, do: "border-left:3px solid #d97706;", else: "border-left:3px solid #cbd5e1;"

        weight = if match?, do: "font-weight:600;", else: ""

        ts_html =
          if ts == "",
            do: "",
            else: "<span style=\"color:#64748b;margin-right:8px;\">#{escape(ts)}</span>"

        "<div style=\"padding:4px 8px;background:#{bg};#{border}#{weight}font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px;color:#0f172a;white-space:pre-wrap;\">#{ts_html}#{escape(line)}</div>"
      end)

    ~s(<section class="serviceradar-syslog-context" style="margin:12px 0;border:1px solid #e2e8f0;border-radius:6px;overflow:hidden;">) <>
      "<div style=\"padding:6px 10px;background:#e2e8f0;font-size:11px;font-weight:700;color:#1e293b;text-transform:uppercase;letter-spacing:0.04em;\">#{escape(heading)}</div>" <>
      items <>
      "</section>"
  end

  defp sample_value(n) when is_number(n), do: n * 1.0
  defp sample_value(%{value: v}) when is_number(v), do: v * 1.0
  defp sample_value(%{"value" => v}) when is_number(v), do: v * 1.0
  defp sample_value(_), do: nil

  defp normalize_entry(line) when is_binary(line), do: {"", line, false}

  defp normalize_entry(entry) when is_map(entry) do
    ts = entry |> Map.get(:timestamp, Map.get(entry, "timestamp", "")) |> to_string()
    msg = entry |> Map.get(:message, Map.get(entry, "message", "")) |> to_string()
    match? = Map.get(entry, :matched, Map.get(entry, "matched", false)) == true
    {ts, msg, match?}
  end

  defp normalize_entry(other), do: {"", to_string(other), false}

  defp format_num(val, ""), do: :erlang.float_to_binary(val * 1.0, decimals: 2)
  defp format_num(val, unit), do: "#{:erlang.float_to_binary(val * 1.0, decimals: 2)} #{unit}"

  defp fmt(val), do: :erlang.float_to_binary(val * 1.0, decimals: 1)

  defp escape(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end
