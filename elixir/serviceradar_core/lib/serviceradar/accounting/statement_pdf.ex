defmodule ServiceRadar.Accounting.StatementPdf do
  @moduledoc """
  Deterministic pure-Elixir PDF 1.4 vector statement generator.

  Produces self-contained branded traffic (95th-percentile) and datacenter power
  (kWh / peak kW) usage statements with embedded PDF vector graphics (no raster
  PNG chart fallback and no headless browser dependency). Identical inputs yield
  byte-identical PDF output and SHA-256 digests.
  """

  alias ServiceRadar.Accounting.StatementPdf.Layout
  alias ServiceRadar.Accounting.StatementPdf.Primitives, as: P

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

    mx = P.margin_x()
    chart_w = P.page_width() - mx * 2
    {first_page_ports, overflow_ports} = Enum.split(ports, 6)
    total_ports = length(ports)

    page1_ops =
      IO.iodata_to_binary([
        Layout.brand_header(
          "ServiceRadar Traffic Usage Statement",
          "#{customer_name} - #{account_name}",
          period_label
        ),
        Layout.summary_cards(
          [
            {"95th Billable", P.format_bps(p95_billable_bps)},
            {"Commitment (CDR)", P.format_bps(commitment_bps)},
            {if(overage_bps > 0, do: "Overage", else: "Headroom"),
             P.format_bps(if(overage_bps > 0, do: overage_bps, else: headroom_bps))},
            {"Total Transfer", P.format_bytes(total_in_bytes + total_out_bytes)}
          ],
          680
        ),
        P.text_line(
          mx,
          608,
          "Helvetica-Bold",
          10,
          "5-Minute Aggregated Throughput vs CDR & 95th Percentile",
          {0.1, 0.14, 0.2}
        ),
        Layout.vector_line_chart(
          mx,
          448,
          chart_w,
          148,
          series,
          commitment_bps,
          p95_billable_bps,
          :traffic
        ),
        P.text_line(
          mx,
          424,
          "Helvetica-Bold",
          10,
          "12-Period Historical Billable Comparison",
          {0.1, 0.14, 0.2}
        ),
        Layout.vector_bar_chart(mx, 306, chart_w, 106, history, :p95_billable_bps),
        Layout.transfer_breakdown_section(272, [
          {"Inbound 95th", P.format_bps(p95_in_bps), "Total Inbound",
           P.format_bytes(total_in_bytes)},
          {"Outbound 95th", P.format_bps(p95_out_bps), "Total Outbound",
           P.format_bytes(total_out_bytes)},
          {"Method", method, "Bucket Coverage",
           "#{observed}/#{expected} (incomplete: #{incomplete})"}
        ]),
        Layout.ports_table(
          first_page_ports,
          182,
          if(total_ports > 6,
            do: "Member Ports (1-#{length(first_page_ports)} of #{total_ports})",
            else: "Member Ports"
          )
        ),
        Layout.footer(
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
          Layout.brand_header(
            "ServiceRadar Traffic Usage Statement",
            "#{customer_name} - #{account_name}",
            "#{period_label} | Page #{chunk_idx + 2}"
          ),
          Layout.ports_table(
            chunk,
            668,
            "Member Ports Continued (#{start_num}-#{end_num} of #{total_ports})"
          ),
          Layout.footer(
            "Generated deterministically by ServiceRadar Accounting Engine | Member Ports #{start_num}-#{end_num} of #{total_ports}"
          )
        ])
      end)

    pdf = P.build_pdf([page1_ops | continuation_pages])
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
    total_kwh = P.to_float(Map.get(data, :total_kwh, 0))
    peak_kw = P.to_float(Map.get(data, :peak_kw, 0))
    avg_kw = P.to_float(Map.get(data, :avg_kw, 0))
    commitment_kw = P.to_float(Map.get(data, :commitment_kw, 0))
    overage_kw = P.to_float(Map.get(data, :overage_kw, 0))
    imbalance_pct = P.to_float(Map.get(data, :phase_imbalance_pct, 0))
    observed = Map.get(data, :observed_bucket_count, 0)
    expected = Map.get(data, :expected_bucket_count, observed)
    series = Map.get(data, :series, [])
    history = Map.get(data, :history, [])

    mx = P.margin_x()
    chart_w = P.page_width() - mx * 2

    ops =
      IO.iodata_to_binary([
        Layout.brand_header(
          "ServiceRadar Power Usage Statement",
          "#{customer_name} - #{account_name}",
          "#{period_label} | #{scope_label}"
        ),
        Layout.summary_cards(
          [
            {"Total Energy", "#{Float.round(total_kwh, 2)} kWh"},
            {"Peak Demand", "#{Float.round(peak_kw, 2)} kW"},
            {"Commitment", "#{Float.round(commitment_kw, 2)} kW"},
            {"Overage / Imbalance",
             "#{Float.round(overage_kw, 2)} kW / #{Float.round(imbalance_pct, 1)}%"}
          ],
          680
        ),
        P.text_line(
          mx,
          608,
          "Helvetica-Bold",
          10,
          "Power Demand (kW) vs Commitment & Peak",
          {0.1, 0.14, 0.2}
        ),
        Layout.vector_line_chart(mx, 448, chart_w, 148, series, commitment_kw, peak_kw, :power),
        P.text_line(
          mx,
          424,
          "Helvetica-Bold",
          10,
          "12-Period Energy (kWh) History",
          {0.1, 0.14, 0.2}
        ),
        Layout.vector_bar_chart(mx, 306, chart_w, 106, history, :total_kwh),
        Layout.transfer_breakdown_section(272, [
          {"Average Load", "#{Float.round(avg_kw, 2)} kW", "Peak Demand",
           "#{Float.round(peak_kw, 2)} kW"},
          {"Phase Imbalance", "#{Float.round(imbalance_pct, 2)}%", "Bucket Coverage",
           "#{observed}/#{expected}"}
        ]),
        Layout.footer(
          "Generated deterministically by ServiceRadar Power Accounting Engine | Scope: #{scope_label} | Buckets: #{observed}/#{expected}"
        )
      ])

    pdf = P.build_pdf(ops)
    {pdf, sha256(pdf)}
  end
end
