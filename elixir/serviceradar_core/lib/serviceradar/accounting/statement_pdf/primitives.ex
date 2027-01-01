defmodule ServiceRadar.Accounting.StatementPdf.Primitives do
  @moduledoc """
  Low-level PDF 1.4 vector drawing primitives, formatting helpers, and document
  assembler shared by traffic and power statement layouts.
  """

  @page_width 612
  @page_height 792
  @margin_x 42

  def page_width, do: @page_width
  def page_height, do: @page_height
  def margin_x, do: @margin_x

  def polyline_ops(points, x, y, w, h, max_y, slot, {r, g, b}, width) do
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

  def dashed_h_line(x, y, w, h, value, max_y, {r, g, b}, label) do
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

  def rect_fill(x, y, w, h, {r, g, b}) do
    "#{fmt(r)} #{fmt(g)} #{fmt(b)} rg #{fmt(x)} #{fmt(y)} #{fmt(w)} #{fmt(h)} re f\n"
  end

  def rect_stroke(x, y, w, h, {r, g, b}, width) do
    "#{fmt(r)} #{fmt(g)} #{fmt(b)} RG #{fmt(width)} w [] 0 d #{fmt(x)} #{fmt(y)} #{fmt(w)} #{fmt(h)} re S\n"
  end

  def text_line(x, y, font, size, text, {r, g, b}) do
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

  def fmt(n) when is_integer(n), do: Integer.to_string(n)
  def fmt(n) when is_float(n), do: :erlang.float_to_binary(n, decimals: 2)

  def to_float(%Decimal{} = d), do: Decimal.to_float(d)
  def to_float(n) when is_integer(n), do: n * 1.0
  def to_float(n) when is_float(n), do: n
  def to_float(_), do: 0.0

  def format_bps(bps) when bps >= 1_000_000_000,
    do: "#{:erlang.float_to_binary(bps / 1_000_000_000, decimals: 2)} Gbps"

  def format_bps(bps) when bps >= 1_000_000,
    do: "#{:erlang.float_to_binary(bps / 1_000_000, decimals: 2)} Mbps"

  def format_bps(bps) when bps >= 1_000,
    do: "#{:erlang.float_to_binary(bps / 1_000, decimals: 1)} kbps"

  def format_bps(bps), do: "#{round(bps)} bps"

  def format_bytes(bytes) when bytes >= 1_099_511_627_776,
    do: "#{:erlang.float_to_binary(bytes / 1_099_511_627_776, decimals: 2)} TiB"

  def format_bytes(bytes) when bytes >= 1_073_741_824,
    do: "#{:erlang.float_to_binary(bytes / 1_073_741_824, decimals: 2)} GiB"

  def format_bytes(bytes) when bytes >= 1_048_576,
    do: "#{:erlang.float_to_binary(bytes / 1_048_576, decimals: 2)} MiB"

  def format_bytes(bytes), do: "#{round(bytes)} B"

  def format_scale(val, :traffic), do: format_bps(val)
  def format_scale(val, :power), do: "#{:erlang.float_to_binary(val, decimals: 2)} kW"

  def build_pdf(content_stream) when is_binary(content_stream), do: build_pdf([content_stream])

  def build_pdf(pages) when is_list(pages) and pages != [] do
    page_count = length(pages)
    # Object numbering:
    # 1: Catalog, 2: Pages, 3: Font F1, 4: Font F2,
    # then for each page i (0-based): page_obj = 5 + 2*i, stream_obj = 6 + 2*i
    kid_refs = Enum.map_join(0..(page_count - 1), " ", fn idx -> "#{5 + idx * 2} 0 R" end)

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
