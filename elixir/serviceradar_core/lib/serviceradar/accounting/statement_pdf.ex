defmodule ServiceRadar.Accounting.StatementPdf do
  @moduledoc """
  Deterministic pure-Elixir PDF 1.4 vector statement generator.

  Produces self-contained branded traffic (95th-percentile) and datacenter power
  (kWh / peak kW) usage statements with embedded PDF vector graphics (no raster
  PNG chart fallback and no headless browser dependency). Identical inputs yield
  byte-identical PDF output and SHA-256 digests.
  """

  @page_width 612
  @page_height 792
  @margin_x 42

  @doc "Lowercase hex SHA-256 digest of PDF bytes."
  @spec sha256(binary()) :: String.t()
  def sha256(pdf_bytes) when is_binary(pdf_bytes) do
    :sha256 |> :crypto.hash(pdf_bytes) |> Base.encode16(case: :lower)
  end

  @doc """
  Renders a branded vector-chart Traffic Usage Statement PDF.
  """
  @spec render_traffic_statement(map()) :: {binary(), String.t()}
  def render_traffic_statement(data) when is_map(data) do
    account_name = Map.get(data, :account_name, "Traffic Account")
    customer_name = Map.get(data, :customer_name, "Customer")
    period_label = Map.get(data, :period_label, "Billing Period")
    method = Map.get(data, :calculation_method, "max_in_out_5m")
    commitment_bps = Map.get(data, :commitment_bps, 0)
    p95_billable_bps = Map.get(data, :p95_billable_bps, 0)
    p95_in_bps = Map.get(data, :p95_in_bps, 0)
    p95_out_bps = Map.get(data, :p95_out_bps, 0)
    overage_bps = Map.get(data, :overage_bps, 0)
    headroom_bps = Map.get(data, :headroom_bps, 0)
    total_in_bytes = Map.get(data, :total_in_bytes, 0)
    total_out_bytes = Map.get(data, :total_out_bytes, 0)
    observed = Map.get(data, :observed_bucket_count, 0)
    expected = Map.get(data, :expected_bucket_count, observed)
    incomplete = Map.get(data, :incomplete_bucket_count, 0)
    series = Map.get(data, :series, [])
    history = Map.get(data, :history, [])
    ports = Map.get(data, :ports, [])

    {first_page_ports, overflow_ports} = Enum.split(ports, 6)
    total_ports = length(ports)

    page1_ops =
      IO.iodata_to_binary([
        brand_header(
          "ServiceRadar Traffic Usage Statement",
          "#{customer_name} - #{account_name}",
          period_label
        ),
        summary_cards(
          [
            {"95th Billable", format_bps(p95_billable_bps)},
            {"Commitment (CDR)", format_bps(commitment_bps)},
            {if(overage_bps > 0, do: "Overage", else: "Headroom"),
             format_bps(if(overage_bps > 0, do: overage_bps, else: headroom_bps))},
            {"Total Transfer", format_bytes(total_in_bytes + total_out_bytes)}
          ],
          680
        ),
        text_line(
          @margin_x,
          608,
          "Helvetica-Bold",
          10,
          "5-Minute Aggregated Throughput vs CDR & 95th Percentile",
          {0.1, 0.14, 0.2}
        ),
        vector_line_chart(
          @margin_x,
          448,
          @page_width - @margin_x * 2,
          148,
          series,
          commitment_bps,
          p95_billable_bps,
          :traffic
        ),
        text_line(
          @margin_x,
          424,
          "Helvetica-Bold",
          10,
          "12-Period Historical Billable Comparison",
          {0.1, 0.14, 0.2}
        ),
        vector_bar_chart(
          @margin_x,
          306,
          @page_width - @margin_x * 2,
          106,
          history,
          :p95_billable_bps
        ),
        transfer_breakdown_section(272, [
          {"Inbound 95th", format_bps(p95_in_bps), "Total Inbound", format_bytes(total_in_bytes)},
          {"Outbound 95th", format_bps(p95_out_bps), "Total Outbound",
           format_bytes(total_out_bytes)},
          {"Method", method, "Bucket Coverage",
           "#{observed}/#{expected} (incomplete: #{incomplete})"}
        ]),
        ports_table(
          first_page_ports,
          182,
          if(total_ports > 6,
            do: "Member Ports (1-#{length(first_page_ports)} of #{total_ports})",
            else: "Member Ports"
          )
        ),
        footer(
          "Generated deterministically by ServiceRadar Accounting Engine | Method: #{method} | Buckets: #{observed}/#{expected} (incomplete #{incomplete})"
        )
      ])

    continuation_pages =
      overflow_ports
      |> Enum.chunk_every(32)
      |> Enum.with_index()
      |> Enum.map(fn {chunk, chunk_idx} ->
        start_num = 6 + chunk_idx * 32 + 1
        end_num = start_num + length(chunk) - 1

        IO.iodata_to_binary([
          brand_header(
            "ServiceRadar Traffic Usage Statement",
            "#{customer_name} - #{account_name}",
            "#{period_label} | Page #{chunk_idx + 2}"
          ),
          ports_table(
            chunk,
            668,
            "Member Ports Continued (#{start_num}-#{end_num} of #{total_ports})"
          ),
          footer(
            "Generated deterministically by ServiceRadar Accounting Engine | Member Ports #{start_num}-#{end_num} of #{total_ports}"
          )
        ])
      end)

    pdf = build_pdf([page1_ops | continuation_pages])
    {pdf, sha256(pdf)}
  end

  @doc """
  Renders a branded vector-chart Datacenter Power Usage Statement PDF.
  """
  @spec render_power_statement(map()) :: {binary(), String.t()}
  def render_power_statement(data) when is_map(data) do
    account_name = Map.get(data, :account_name, "Power Feed")
    customer_name = Map.get(data, :customer_name, "Customer")
    period_label = Map.get(data, :period_label, "Billing Period")
    scope_label = "#{Map.get(data, :scope_kind, "rack")}: #{Map.get(data, :scope_ref, "-")}"
    total_kwh = to_float(Map.get(data, :total_kwh, 0))
    peak_kw = to_float(Map.get(data, :peak_kw, 0))
    avg_kw = to_float(Map.get(data, :avg_kw, 0))
    commitment_kw = to_float(Map.get(data, :commitment_kw, 0))
    overage_kw = to_float(Map.get(data, :overage_kw, 0))
    imbalance_pct = to_float(Map.get(data, :phase_imbalance_pct, 0))
    observed = Map.get(data, :observed_bucket_count, 0)
    expected = Map.get(data, :expected_bucket_count, observed)
    series = Map.get(data, :series, [])
    history = Map.get(data, :history, [])

    ops =
      IO.iodata_to_binary([
        brand_header(
          "ServiceRadar Power Usage Statement",
          "#{customer_name} - #{account_name}",
          "#{period_label} | #{scope_label}"
        ),
        summary_cards(
          [
            {"Total Energy", "#{Float.round(total_kwh, 2)} kWh"},
            {"Peak Demand", "#{Float.round(peak_kw, 2)} kW"},
            {"Commitment", "#{Float.round(commitment_kw, 2)} kW"},
            {"Overage / Imbalance",
             "#{Float.round(overage_kw, 2)} kW / #{Float.round(imbalance_pct, 1)}%"}
          ],
          680
        ),
        text_line(
          @margin_x,
          608,
          "Helvetica-Bold",
          10,
          "Power Demand (kW) vs Commitment & Peak",
          {0.1, 0.14, 0.2}
        ),
        vector_line_chart(
          @margin_x,
          448,
          @page_width - @margin_x * 2,
          148,
          series,
          commitment_kw,
          peak_kw,
          :power
        ),
        text_line(
          @margin_x,
          424,
          "Helvetica-Bold",
          10,
          "12-Period Energy (kWh) History",
          {0.1, 0.14, 0.2}
        ),
        vector_bar_chart(@margin_x, 306, @page_width - @margin_x * 2, 106, history, :total_kwh),
        transfer_breakdown_section(272, [
          {"Average Load", "#{Float.round(avg_kw, 2)} kW", "Peak Demand",
           "#{Float.round(peak_kw, 2)} kW"},
          {"Phase Imbalance", "#{Float.round(imbalance_pct, 2)}%", "Bucket Coverage",
           "#{observed}/#{expected}"}
        ]),
        footer(
          "Generated deterministically by ServiceRadar Power Accounting Engine | Scope: #{scope_label} | Buckets: #{observed}/#{expected}"
        )
      ])

    pdf = build_pdf(ops)
    {pdf, sha256(pdf)}
  end

  defp brand_header(title, subtitle, period_label) do
    [
      rect_fill(0, @page_height - 76, @page_width, 76, {0.07, 0.12, 0.22}),
      rect_fill(0, @page_height - 79, @page_width, 3, {0.12, 0.56, 0.94}),
      text_line(@margin_x, @page_height - 34, "Helvetica-Bold", 18, title, {1, 1, 1}),
      text_line(@margin_x, @page_height - 56, "Helvetica", 10, subtitle, {0.8, 0.86, 0.94}),
      text_line(
        @page_width - 190,
        @page_height - 56,
        "Helvetica",
        9,
        period_label,
        {0.72, 0.82, 0.95}
      )
    ]
  end

  defp summary_cards(cards, top_y) do
    count = length(cards)
    total_w = @page_width - @margin_x * 2
    gap = 10
    card_w = (total_w - gap * (count - 1)) / count
    card_h = 52
    y = top_y - card_h

    cards
    |> Enum.with_index()
    |> Enum.map(fn {{label, value}, idx} ->
      x = @margin_x + idx * (card_w + gap)

      [
        rect_fill(x, y, card_w, card_h, {0.95, 0.97, 0.99}),
        rect_stroke(x, y, card_w, card_h, {0.82, 0.86, 0.92}, 0.6),
        text_line(x + 10, y + 34, "Helvetica", 8, label, {0.38, 0.44, 0.52}),
        text_line(x + 10, y + 14, "Helvetica-Bold", 12, value, {0.07, 0.12, 0.22})
      ]
    end)
  end

  defp vector_line_chart(x, y, w, h, series, commitment_val, ref_val, mode) do
    points = normalize_series_points(series, mode)

    max_raw =
      [commitment_val, ref_val | Enum.flat_map(points, fn {a, b} -> [a, b] end)]
      |> Enum.map(&to_float/1)
      |> Enum.max(fn -> 1.0 end)

    max_y = if max_raw <= 0.0, do: 1.0, else: max_raw * 1.15

    grid =
      for i <- 0..4 do
        gy = y + h * i / 4
        "0.86 0.89 0.93 RG 0.5 w #{fmt(x)} #{fmt(gy)} m #{fmt(x + w)} #{fmt(gy)} l S\n"
      end

    in_path = polyline_ops(points, x, y, w, h, max_y, :first, {0.08, 0.48, 0.88}, 1.5)

    out_path =
      if mode == :traffic do
        polyline_ops(points, x, y, w, h, max_y, :second, {0.09, 0.68, 0.45}, 1.3)
      else
        ""
      end

    cdr_line = dashed_h_line(x, y, w, h, commitment_val, max_y, {0.86, 0.22, 0.22}, "CDR/Commit")

    ref_line =
      dashed_h_line(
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
      rect_fill(x, y, w, h, {0.985, 0.99, 0.995}),
      grid,
      rect_stroke(x, y, w, h, {0.75, 0.80, 0.88}, 0.75),
      in_path,
      out_path,
      cdr_line,
      ref_line,
      text_line(
        x + 6,
        y + h - 12,
        "Helvetica",
        7,
        "Max scale: #{format_scale(max_y, mode)}",
        {0.35, 0.4, 0.48}
      )
    ]
  end

  defp vector_bar_chart(x, y, w, h, history, key) do
    bars = Enum.take(history, -12)

    max_val =
      bars
      |> Enum.map(fn row -> to_float(Map.get(row, key, 0)) end)
      |> Enum.max(fn -> 1.0 end)

    max_y = if max_val <= 0.0, do: 1.0, else: max_val * 1.15
    slot_w = if bars == [], do: w, else: w / max(length(bars), 1)
    bar_w = max(8.0, slot_w * 0.62)

    rendered_bars =
      bars
      |> Enum.with_index()
      |> Enum.map(fn {row, idx} ->
        val = to_float(Map.get(row, key, 0))
        bh = val / max_y * (h - 18)
        bx = x + idx * slot_w + (slot_w - bar_w) / 2
        label = Map.get(row, :label, "P#{idx + 1}")

        [
          rect_fill(bx, y + 14, bar_w, max(bh, 1.5), {0.14, 0.52, 0.86}),
          text_line(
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
      rect_fill(x, y, w, h, {0.985, 0.99, 0.995}),
      rect_stroke(x, y, w, h, {0.75, 0.80, 0.88}, 0.75),
      rendered_bars
    ]
  end

  defp transfer_breakdown_section(top_y, rows) do
    row_h = 22
    w = @page_width - @margin_x * 2

    rows
    |> Enum.with_index()
    |> Enum.map(fn {{k1, v1, k2, v2}, idx} ->
      ry = top_y - idx * row_h

      [
        rect_fill(
          @margin_x,
          ry,
          w,
          row_h,
          if(rem(idx, 2) == 0, do: {0.96, 0.97, 0.99}, else: {1, 1, 1})
        ),
        rect_stroke(@margin_x, ry, w, row_h, {0.86, 0.89, 0.93}, 0.5),
        text_line(@margin_x + 8, ry + 7, "Helvetica-Bold", 8, k1, {0.25, 0.3, 0.38}),
        text_line(@margin_x + 110, ry + 7, "Helvetica", 8, v1, {0.07, 0.12, 0.22}),
        text_line(@margin_x + w / 2 + 8, ry + 7, "Helvetica-Bold", 8, k2, {0.25, 0.3, 0.38}),
        text_line(@margin_x + w / 2 + 110, ry + 7, "Helvetica", 8, v2, {0.07, 0.12, 0.22})
      ]
    end)
  end

  defp ports_table([], top_y, _heading) do
    text_line(
      @margin_x,
      top_y,
      "Helvetica",
      8,
      "No individual member ports recorded.",
      {0.42, 0.47, 0.55}
    )
  end

  defp ports_table(ports, top_y, heading) do
    w = @page_width - @margin_x * 2

    header = [
      text_line(@margin_x, top_y + 14, "Helvetica-Bold", 10, heading, {0.1, 0.14, 0.2}),
      rect_fill(@margin_x, top_y - 6, w, 18, {0.14, 0.2, 0.32}),
      text_line(@margin_x + 8, top_y, "Helvetica-Bold", 8, "Device UID", {1, 1, 1}),
      text_line(@margin_x + 185, top_y, "Helvetica-Bold", 8, "Interface", {1, 1, 1}),
      text_line(@margin_x + 355, top_y, "Helvetica-Bold", 8, "Label", {1, 1, 1}),
      text_line(@margin_x + 465, top_y, "Helvetica-Bold", 8, "Capacity", {1, 1, 1})
    ]

    rows =
      ports
      |> Enum.with_index()
      |> Enum.map(fn {port, idx} ->
        ry = top_y - 24 - idx * 17
        cap = Map.get(port, :capacity_bps)

        [
          rect_stroke(@margin_x, ry, w, 17, {0.86, 0.89, 0.93}, 0.5),
          text_line(
            @margin_x + 8,
            ry + 5,
            "Helvetica",
            7.5,
            to_string(Map.get(port, :device_uid, "-")),
            {0.1, 0.14, 0.2}
          ),
          text_line(
            @margin_x + 185,
            ry + 5,
            "Helvetica",
            7.5,
            to_string(Map.get(port, :interface_uid, "-")),
            {0.1, 0.14, 0.2}
          ),
          text_line(
            @margin_x + 355,
            ry + 5,
            "Helvetica",
            7.5,
            to_string(Map.get(port, :label, "-")),
            {0.1, 0.14, 0.2}
          ),
          text_line(
            @margin_x + 465,
            ry + 5,
            "Helvetica",
            7.5,
            if(is_number(cap), do: format_bps(cap), else: "-"),
            {0.1, 0.14, 0.2}
          )
        ]
      end)

    [header, rows]
  end

  defp footer(text) do
    [
      "0.82 0.86 0.92 RG 0.5 w #{fmt(@margin_x)} 44 m #{fmt(@page_width - @margin_x)} 44 l S\n",
      text_line(@margin_x, 30, "Helvetica", 7.5, text, {0.42, 0.48, 0.56})
    ]
  end

  defp normalize_series_points([], _mode), do: [{0.0, 0.0}, {0.0, 0.0}]

  defp normalize_series_points([single], mode),
    do: normalize_series_points([single, single], mode)

  defp normalize_series_points(series, :traffic) do
    Enum.map(series, fn point ->
      {to_float(Map.get(point, :in_bps, 0)), to_float(Map.get(point, :out_bps, 0))}
    end)
  end

  defp normalize_series_points(series, :power) do
    Enum.map(series, fn point ->
      {to_float(Map.get(point, :kw, Map.get(point, :value, 0))), 0.0}
    end)
  end

  defp polyline_ops(points, x, y, w, h, max_y, slot, {r, g, b}, width) do
    count = max(length(points) - 1, 1)

    cmds =
      points
      |> Enum.with_index()
      |> Enum.map(fn {{v1, v2}, idx} ->
        val = if slot == :first, do: v1, else: v2
        px = x + w * idx / count
        py = y + min(val / max_y, 1.0) * h
        op = if idx == 0, do: "m", else: "l"
        "#{fmt(px)} #{fmt(py)} #{op} "
      end)

    "#{fmt(r)} #{fmt(g)} #{fmt(b)} RG #{fmt(width)} w [] 0 d #{IO.iodata_to_binary(cmds)}S\n"
  end

  defp dashed_h_line(x, y, w, h, value, max_y, {r, g, b}, label) do
    v = to_float(value)

    if v <= 0.0 do
      ""
    else
      ly = y + min(v / max_y, 1.0) * h

      [
        "#{fmt(r)} #{fmt(g)} #{fmt(b)} RG 1.0 w [4 3] 0 d #{fmt(x)} #{fmt(ly)} m #{fmt(x + w)} #{fmt(ly)} l S [] 0 d\n",
        text_line(x + w - 74, ly + 3, "Helvetica-Bold", 6.8, label, {r, g, b})
      ]
    end
  end

  defp rect_fill(x, y, w, h, {r, g, b}) do
    "#{fmt(r)} #{fmt(g)} #{fmt(b)} rg #{fmt(x)} #{fmt(y)} #{fmt(w)} #{fmt(h)} re f\n"
  end

  defp rect_stroke(x, y, w, h, {r, g, b}, width) do
    "#{fmt(r)} #{fmt(g)} #{fmt(b)} RG #{fmt(width)} w [] 0 d #{fmt(x)} #{fmt(y)} #{fmt(w)} #{fmt(h)} re S\n"
  end

  defp text_line(x, y, font, size, text, {r, g, b}) do
    font_ref = if font == "Helvetica-Bold", do: "/F2", else: "/F1"
    escaped = pdf_escape(to_string(text))

    "BT #{fmt(r)} #{fmt(g)} #{fmt(b)} rg #{font_ref} #{fmt(size)} Tf #{fmt(x)} #{fmt(y)} Td (#{escaped}) Tj ET\n"
  end

  defp pdf_escape(str) do
    str
    |> String.replace(~r/[^\x20-\x7E]/, " ")
    |> String.replace("\\", "\\\\")
    |> String.replace("(", "\\(")
    |> String.replace(")", "\\)")
  end

  defp fmt(n) when is_integer(n), do: Integer.to_string(n)
  defp fmt(n) when is_float(n), do: :erlang.float_to_binary(n, decimals: 2)

  defp to_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float(n) when is_integer(n), do: n * 1.0
  defp to_float(n) when is_float(n), do: n
  defp to_float(_), do: 0.0

  defp format_bps(bps) when bps >= 1_000_000_000,
    do: "#{:erlang.float_to_binary(bps / 1_000_000_000, decimals: 2)} Gbps"

  defp format_bps(bps) when bps >= 1_000_000,
    do: "#{:erlang.float_to_binary(bps / 1_000_000, decimals: 2)} Mbps"

  defp format_bps(bps) when bps >= 1_000,
    do: "#{:erlang.float_to_binary(bps / 1_000, decimals: 1)} kbps"

  defp format_bps(bps), do: "#{round(bps)} bps"

  defp format_bytes(bytes) when bytes >= 1_099_511_627_776,
    do: "#{:erlang.float_to_binary(bytes / 1_099_511_627_776, decimals: 2)} TiB"

  defp format_bytes(bytes) when bytes >= 1_073_741_824,
    do: "#{:erlang.float_to_binary(bytes / 1_073_741_824, decimals: 2)} GiB"

  defp format_bytes(bytes) when bytes >= 1_048_576,
    do: "#{:erlang.float_to_binary(bytes / 1_048_576, decimals: 2)} MiB"

  defp format_bytes(bytes), do: "#{round(bytes)} B"

  defp format_scale(val, :traffic), do: format_bps(val)
  defp format_scale(val, :power), do: "#{:erlang.float_to_binary(val, decimals: 2)} kW"

  defp build_pdf(content_stream) when is_binary(content_stream), do: build_pdf([content_stream])

  defp build_pdf(pages) when is_list(pages) and pages != [] do
    page_count = length(pages)
    # Object numbering:
    # 1: Catalog, 2: Pages, 3: Font F1, 4: Font F2,
    # then for each page i (0-based): page_obj = 5 + 2*i, stream_obj = 6 + 2*i
    kid_refs =
      Enum.map_join(0..(page_count - 1), " ", fn idx -> "#{5 + idx * 2} 0 R" end)

    base_objs = [
      "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
      "2 0 obj\n<< /Type /Pages /Kids [#{kid_refs}] /Count #{page_count} >>\nendobj\n",
      "3 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n",
      "4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>\nendobj\n"
    ]

    page_objs =
      pages
      |> Enum.with_index()
      |> Enum.flat_map(fn {content_stream, idx} ->
        page_num = 5 + idx * 2
        stream_num = page_num + 1

        [
          "#{page_num} 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 #{@page_width} #{@page_height}] " <>
            "/Resources << /Font << /F1 3 0 R /F2 4 0 R >> >> /Contents #{stream_num} 0 R >>\nendobj\n",
          "#{stream_num} 0 obj\n<< /Length #{byte_size(content_stream)} >>\nstream\n#{content_stream}endstream\nendobj\n"
        ]
      end)

    objs = base_objs ++ page_objs

    header = "%PDF-1.4\n"

    {body, offsets} =
      Enum.reduce(objs, {header, [0]}, fn obj, {acc, offs} ->
        {acc <> obj, offs ++ [byte_size(acc)]}
      end)

    xref_offset = byte_size(body)
    count = length(objs) + 1

    xref_entries =
      offsets
      |> Enum.with_index()
      |> Enum.map_join("", fn {off, idx} ->
        flag = if idx == 0, do: "65535 f \n", else: "00000 n \n"
        String.pad_leading(Integer.to_string(off), 10, "0") <> " " <> flag
      end)

    body <>
      "xref\n0 #{count}\n" <>
      xref_entries <>
      "trailer\n<< /Size #{count} /Root 1 0 R >>\nstartxref\n#{xref_offset}\n%%EOF\n"
  end
end
