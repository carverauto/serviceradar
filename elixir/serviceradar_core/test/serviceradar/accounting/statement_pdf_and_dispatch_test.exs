defmodule ServiceRadar.Accounting.StatementPdfAndDispatchTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Accounting.StatementStore

  @base_dt ~U[2026-11-01 00:00:00Z]

  test "traffic statement PDF is deterministic, vector-based, and digest-verified" do
    payload = %{
      account_name: "Transit-Customer-A",
      customer_name: "Example Transit LLC",
      period_label: "2026-11-01 to 2026-12-01",
      calculation_method: "max_in_out_5m",
      commitment_bps: 5_000_000_000,
      p95_in_bps: 3_200_000_000,
      p95_out_bps: 1_900_000_000,
      p95_billable_bps: 3_200_000_000,
      overage_bps: 0,
      headroom_bps: 1_800_000_000,
      total_in_bytes: 1_000_000_000_000,
      total_out_bytes: 500_000_000_000,
      observed_bucket_count: 20,
      expected_bucket_count: 21,
      incomplete_bucket_count: 1,
      series: [
        %{in_bps: 1_000_000_000, out_bps: 500_000_000},
        %{in_bps: 3_200_000_000, out_bps: 1_900_000_000}
      ],
      history: [%{label: "2026-10", p95_billable_bps: 2_800_000_000}],
      ports: [
        %{
          device_uid: "edge-1.example.net",
          interface_uid: "xe-0/0/0",
          label: "Transit A",
          capacity_bps: 10_000_000_000
        }
      ]
    }

    {pdf1, sha1} = StatementPdf.render_traffic_statement(payload)
    {pdf2, sha2} = StatementPdf.render_traffic_statement(payload)

    assert pdf1 == pdf2
    assert sha1 == sha2
    assert String.starts_with?(pdf1, "%PDF-1.4\n")
    assert pdf1 =~ "%%EOF"
    assert pdf1 =~ "[4 3] 0 d"
    assert pdf1 =~ "Transit-Customer-A"
    assert pdf1 =~ "20/21"
    refute pdf1 =~ "/Subtype /Image"
  end

  test "power statement PDF renders deterministic vector demand chart" do
    {pdf, sha} =
      StatementPdf.render_power_statement(%{
        account_name: "Cage-A1",
        customer_name: "Example Colo Corp",
        scope_kind: "cage",
        scope_ref: "DC1-A1",
        period_label: "2026-11-01 to 2026-12-01",
        total_kwh: 1245.5,
        peak_kw: 18.2,
        avg_kw: 12.1,
        commitment_kw: 15.0,
        overage_kw: 3.2,
        phase_imbalance_pct: 4.5,
        observed_bucket_count: 100,
        expected_bucket_count: 100,
        series: [%{kw: 11.2}, %{kw: 18.2}],
        history: [%{label: "2026-10", total_kwh: 1100.0}]
      })

    assert byte_size(sha) == 64
    assert pdf =~ "ServiceRadar Power Usage Statement"
    assert pdf =~ "DC1-A1"
    assert pdf =~ "[4 3] 0 d"
  end

  test "StatementStore.fetch_verified rejects tampered bytes" do
    bytes = "%PDF-1.4\ntampered-test\n%%EOF\n"
    expected = StatementPdf.sha256(bytes)

    assert {:ok, ^bytes} =
             StatementStore.fetch_verified("ref/ok.pdf", expected,
               get_fn: fn _ -> {:ok, bytes} end
             )

    assert {:error, :digest_mismatch} =
             StatementStore.fetch_verified("ref/bad.pdf", expected,
               get_fn: fn _ -> {:ok, bytes <> "x"} end
             )
  end

  test "send_statement_email dispatches verified artifact to multiple recipients without raw telemetry" do
    {pdf_bytes, sha} =
      StatementPdf.render_traffic_statement(%{
        account_name: "Transit-Customer-A",
        customer_name: "Example Transit LLC",
        period_label: "2026-11-01 to 2026-12-01"
      })

    period = %{
      id: "00000000-0000-4000-8000-000000000001",
      period_start: @base_dt,
      period_end: DateTime.shift(@base_dt, day: 30),
      status: "closed",
      statement_artifact_ref: "accounting/traffic/acct-1/2026-11.pdf",
      statement_sha256: sha
    }

    parent = self()

    assert {:ok, audit} =
             StatementDispatch.send_statement_email(
               period,
               ["billing@example.net", "noc@example.net"],
               notes: "November statement",
               persist_audit?: false,
               get_fn: fn _ref -> {:ok, pdf_bytes} end,
               mailer_fn: fn email ->
                 send(parent, {:sent_email, email})
                 {:ok, %{id: "msg-1"}}
               end
             )

    assert audit.statement_sha256 == sha
    assert audit.recipients == ["billing@example.net", "noc@example.net"]
    assert_receive {:sent_email, email}
    assert length(email.attachments) == 1
    assert hd(email.attachments).data == pdf_bytes
  end

  test "validate_recipients rejects CRLF header injection" do
    assert {:error, :invalid_recipient_email} =
             StatementDispatch.validate_recipients(["ok@example.net\r\nBcc: evil@example.net"])
  end

  test "PowerService computes kWh energy, peak kW demand, and device 3-phase overview" do
    # 12 buckets at 12 kW each = 1 hour -> 12 kWh total.
    samples =
      for i <- 0..11 do
        %{timestamp: DateTime.shift(@base_dt, minute: i * 5), kw: 12.0}
      end

    calc =
      PowerService.compute_power_period(samples, 10.0,
        kwh_rate: 0.15,
        demand_kw_rate: 10.0,
        phase_currents: [10.0, 10.0, 13.0]
      )

    assert Decimal.equal?(calc.total_kwh, Decimal.from_float(12.0))
    assert Decimal.equal?(calc.peak_kw, Decimal.from_float(12.0))
    assert Decimal.equal?(calc.overage_kw, Decimal.from_float(2.0))
    assert calc.observed_bucket_count == 12

    readings = [
      %{
        metric_name: "upsInputVoltage",
        value: 208.0,
        metadata: %{"power_subsystem" => "input", "power_phase" => "A"}
      },
      %{
        metric_name: "upsOutputCurrent",
        value: 10.0,
        metadata: %{"power_subsystem" => "output", "power_phase" => "A"}
      },
      %{
        metric_name: "upsOutputCurrent",
        value: 10.0,
        metadata: %{"power_subsystem" => "output", "power_phase" => "B"}
      },
      %{
        metric_name: "upsOutputCurrent",
        value: 13.0,
        metadata: %{"power_subsystem" => "output", "power_phase" => "C"}
      },
      %{
        metric_name: "upsEstimatedChargeRemaining",
        value: 100.0,
        metadata: %{"power_subsystem" => "battery"}
      }
    ]

    assert {:ok, overview} =
             PowerService.device_power_overview("ups-1.example.net", readings: readings)

    assert length(overview.input_phases) == 1
    assert length(overview.output_phases) == 3
    assert overview.phase_imbalance_pct == 18.182
    assert overview.battery["upsEstimatedChargeRemaining"] == 100.0
  end
end
