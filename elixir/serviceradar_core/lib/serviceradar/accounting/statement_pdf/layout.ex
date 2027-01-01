defmodule ServiceRadar.Accounting.StatementPdf.Layout do
  @moduledoc """
  Reusable branded vector layout sections (header, KPI cards, line and bar
  charts, breakdown tables, member port tables, footer) for PDF usage statements.
  """

  alias ServiceRadar.Accounting.StatementPdf.Primitives, as: P

  def brand_header(title, subtitle, period_label) do
    pw = P.page_width()
    ph = P.page_height()
    mx = P.margin_x()

    [
      P.rect_fill(0, ph - 76, pw, 76, {0.07, 0.12, 0.22}),
      P.rect_fill(0, ph - 79, pw, 3, {0.12, 0.56, 0.94}),
      P.text_line(mx, ph - 34, "Helvetica-Bold", 18, title, {1, 1, 1}),
      P.text_line(mx, ph - 56, "Helvetica", 10, subtitle, {0.8, 0.86, 0.94}),
      P.text_line(pw - 190, ph - 56, "Helvetica", 9, period_label, {0.72, 0.82, 0.95})
    ]
  end

  def summary_cards(cards, top_y) do
    mx = P.margin_x()
    count = length(cards)
    total_w = P.page_width() - mx * 2
    gap = 10
    card_w = (total_w - gap * (count - 1)) / count
    card_h = 52
    y = top_y - card_h

    cards
    |> Enum.with_index()
    |> Enum.map(fn {{label, value}, idx} ->
      x = mx + idx * (card_w + gap)

      [
        P.rect_fill(x, y, card_w, card_h, {0.95, 0.97, 0.99}),
        P.rect_stroke(x, y, card_w, card_h, {0.82, 0.86, 0.92}, 0.6),
        P.text_line(x + 10, y + 34, "Helvetica", 8, label, {0.38, 0.44, 0.52}),
        P.text_line(x + 10, y + 14, "Helvetica-Bold", 12, value, {0.07, 0.12, 0.22})
      ]
    end)
  end

  def vector_line_chart(x, y, w, h, series, commitment_val, ref_val, mode) do
    points = normalize_series_points(series, mode)

    max_raw =
      [commitment_val, ref_val | Enum.flat_map(points, fn {a, b} -> [a, b] end)]
      |> Enum.map(&P.to_float/1)
      |> Enum.max(fn -> 1.0 end)

    max_y = if max_raw <= 0.0, do: 1.0, else: max_raw * 1.15

    grid =
      for i <- 0..4 do
        gy = y + h * i / 4
        "0.86 0.89 0.93 RG 0.5 w #{P.fmt(x)} #{P.fmt(gy)} m #{P.fmt(x + w)} #{P.fmt(gy)} l S\n"
      end

    in_path = P.polyline_ops(points, x, y, w, h, max_y, :first, {0.08, 0.48, 0.88}, 1.5)

    out_path =
      if mode == :traffic do
        P.polyline_ops(points, x, y, w, h, max_y, :second, {0.09, 0.68, 0.45}, 1.3)
      else
        ""
      end

    cdr_line =
      P.dashed_h_line(x, y, w, h, commitment_val, max_y, {0.86, 0.22, 0.22}, "CDR/Commit")

    ref_line =
      P.dashed_h_line(
        x,
        y,
        w,
        h,
        ref_val,
        max_y,
        {0.92, 0.55, 0.08},
        if(mode == :traffic, do: "P95", else: "Peak")
      )

    [
      P.rect_fill(x, y, w, h, {0.985, 0.99, 0.995}),
      grid,
      P.rect_stroke(x, y, w, h, {0.75, 0.80, 0.88}, 0.75),
      in_path,
      out_path,
      cdr_line,
      ref_line,
      P.text_line(
        x + 6,
        y + h - 12,
        "Helvetica",
        7,
        "Max scale: #{P.format_scale(max_y, mode)}",
        {0.35, 0.4, 0.48}
      )
    ]
  end

  def vector_bar_chart(x, y, w, h, history, key) do
    bars = Enum.take(history, -12)

    max_val =
      bars
      |> Enum.map(fn row -> P.to_float(Map.get(row, key, 0)) end)
      |> Enum.max(fn -> 1.0 end)

    max_y = if max_val <= 0.0, do: 1.0, else: max_val * 1.15
    slot_w = if bars == [], do: w, else: w / max(length(bars), 1)
    bar_w = max(8.0, slot_w * 0.62)

    rendered_bars =
      bars
      |> Enum.with_index()
      |> Enum.map(fn {row, idx} ->
        val = P.to_float(Map.get(row, key, 0))
        bh = val / max_y * (h - 18)
        bx = x + idx * slot_w + (slot_w - bar_w) / 2
        label = Map.get(row, :label, "P#{idx + 1}")

        [
          P.rect_fill(bx, y + 14, bar_w, max(bh, 1.5), {0.14, 0.52, 0.86}),
          P.text_line(
            bx,
            y + 3,
            "Helvetica",
            6.5,
            String.slice(to_string(label), 0, 7),
            {0.35, 0.4, 0.48}
          )
        ]
      end)

    [
      P.rect_fill(x, y, w, h, {0.985, 0.99, 0.995}),
      P.rect_stroke(x, y, w, h, {0.75, 0.80, 0.88}, 0.75),
      rendered_bars
    ]
  end

  def transfer_breakdown_section(top_y, rows) do
    mx = P.margin_x()
    row_h = 22
    w = P.page_width() - mx * 2

    rows
    |> Enum.with_index()
    |> Enum.map(fn {{k1, v1, k2, v2}, idx} ->
      ry = top_y - idx * row_h

      [
        P.rect_fill(
          mx,
          ry,
          w,
          row_h,
          if(rem(idx, 2) == 0, do: {0.96, 0.97, 0.99}, else: {1, 1, 1})
        ),
        P.rect_stroke(mx, ry, w, row_h, {0.86, 0.89, 0.93}, 0.5),
        P.text_line(mx + 8, ry + 7, "Helvetica-Bold", 8, k1, {0.25, 0.3, 0.38}),
        P.text_line(mx + 110, ry + 7, "Helvetica", 8, v1, {0.07, 0.12, 0.22}),
        P.text_line(mx + w / 2 + 8, ry + 7, "Helvetica-Bold", 8, k2, {0.25, 0.3, 0.38}),
        P.text_line(mx + w / 2 + 110, ry + 7, "Helvetica", 8, v2, {0.07, 0.12, 0.22})
      ]
    end)
  end

  def ports_table([], top_y, _heading) do
    P.text_line(
      P.margin_x(),
      top_y,
      "Helvetica",
      8,
      "No individual member ports recorded.",
      {0.42, 0.47, 0.55}
    )
  end

  def ports_table(ports, top_y, heading) do
    mx = P.margin_x()
    w = P.page_width() - mx * 2

    header = [
      P.text_line(mx, top_y + 14, "Helvetica-Bold", 10, heading, {0.1, 0.14, 0.2}),
      P.rect_fill(mx, top_y - 6, w, 18, {0.14, 0.2, 0.32}),
      P.text_line(mx + 8, top_y, "Helvetica-Bold", 8, "Device UID", {1, 1, 1}),
      P.text_line(mx + 185, top_y, "Helvetica-Bold", 8, "Interface", {1, 1, 1}),
      P.text_line(mx + 355, top_y, "Helvetica-Bold", 8, "Label", {1, 1, 1}),
      P.text_line(mx + 465, top_y, "Helvetica-Bold", 8, "Capacity", {1, 1, 1})
    ]

    rows =
      ports
      |> Enum.with_index()
      |> Enum.map(fn {port, idx} ->
        ry = top_y - 24 - idx * 17
        cap = Map.get(port, :capacity_bps)

        [
          P.rect_stroke(mx, ry, w, 17, {0.86, 0.89, 0.93}, 0.5),
          P.text_line(
            mx + 8,
            ry + 5,
            "Helvetica",
            7.5,
            to_string(Map.get(port, :device_uid, "-")),
            {0.1, 0.14, 0.2}
          ),
          P.text_line(
            mx + 185,
            ry + 5,
            "Helvetica",
            7.5,
            to_string(Map.get(port, :interface_uid, "-")),
            {0.1, 0.14, 0.2}
          ),
          P.text_line(
            mx + 355,
            ry + 5,
            "Helvetica",
            7.5,
            to_string(Map.get(port, :label, "-")),
            {0.1, 0.14, 0.2}
          ),
          P.text_line(
            mx + 465,
            ry + 5,
            "Helvetica",
            7.5,
            if(is_number(cap), do: P.format_bps(cap), else: "-"),
            {0.1, 0.14, 0.2}
          )
        ]
      end)

    [header, rows]
  end

  def footer(text) do
    mx = P.margin_x()

    [
      "0.82 0.86 0.92 RG 0.5 w #{P.fmt(mx)} 44 m #{P.fmt(P.page_width() - mx)} 44 l S\n",
      P.text_line(mx, 30, "Helvetica", 7.5, text, {0.42, 0.48, 0.56})
    ]
  end

  defp normalize_series_points([], _mode), do: [{0.0, 0.0}, {0.0, 0.0}]

  defp normalize_series_points([single], mode),
    do: normalize_series_points([single, single], mode)

  defp normalize_series_points(series, :traffic) do
    Enum.map(series, fn point ->
      {P.to_float(Map.get(point, :in_bps, 0)), P.to_float(Map.get(point, :out_bps, 0))}
    end)
  end

  defp normalize_series_points(series, :power) do
    Enum.map(series, fn point ->
      {P.to_float(Map.get(point, :kw, Map.get(point, :value, 0))), 0.0}
    end)
  end
end
