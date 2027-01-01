defmodule ServiceRadar.Accounting.StatementPdfAndDispatchTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Accounting.BillingAccount
  alias ServiceRadar.Accounting.PeriodCloseWorker
  alias ServiceRadar.Accounting.PowerBillingAccount
  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.StatementPdf
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Identity.RBAC.Catalog, as: RBACCatalog
  alias ServiceRadar.Jobs.CoreCrontab

  @base_dt ~U[2026-11-01 00:00:00Z]

  test "traffic statement PDF produces valid PDF 1.4 vector structure with independently verified SHA-256" do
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

    {pdf, sha} = StatementPdf.render_traffic_statement(payload)
    independent_sha = :sha256 |> :crypto.hash(pdf) |> Base.encode16(case: :lower)

    assert sha == independent_sha
    assert String.starts_with?(pdf, "%PDF-1.4\n")
    assert pdf =~ "/Type /Pages /Kids [5 0 R] /Count 1"
    assert pdf =~ "xref\n"
    assert pdf =~ "startxref\n"
    assert String.ends_with?(pdf, "%%EOF\n")
    assert pdf =~ "[4 3] 0 d"
    assert pdf =~ "Transit-Customer-A"
    assert pdf =~ "20/21"
    refute pdf =~ "/Subtype /Image"
  end

  test "traffic statement PDF paginates member ports beyond 6 without dropping any billed port" do
    ports =
      for i <- 1..9 do
        %{
          device_uid: "edge-#{i}.example.net",
          interface_uid: "et-0/0/#{i}",
          label: "Link #{i}",
          capacity_bps: 10_000_000_000
        }
      end

    {pdf, _sha} =
      StatementPdf.render_traffic_statement(%{
        account_name: "MultiPort-Customer",
        customer_name: "Example Backbone Corp",
        period_label: "2026-11-01 to 2026-12-01",
        ports: ports
      })

    assert pdf =~ "/Count 2"
    assert pdf =~ "Member Ports \\(1-6 of 9\\)"
    assert pdf =~ "Member Ports Continued \\(7-9 of 9\\)"

    for i <- 1..9 do
      assert pdf =~ "edge-#{i}.example.net"
      assert pdf =~ "et-0/0/#{i}"
    end
  end

  test "power statement PDF renders deterministic vector demand chart with independent SHA-256" do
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
        history: [
          %{label: "2026-10", total_kwh: 1100.0},
          %{label: "2026-11", total_kwh: 1245.5}
        ]
      })

    assert sha == :sha256 |> :crypto.hash(pdf) |> Base.encode16(case: :lower)
    assert pdf =~ "ServiceRadar Power Usage Statement"
    assert pdf =~ "DC1-A1"
    assert pdf =~ "[4 3] 0 d"
  end

  test "StatementStore.fetch_verified rejects tampered bytes" do
    bytes = "%PDF-1.4\ntampered-test\n%%EOF\n"
    expected = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    assert {:ok, ^bytes} =
             StatementStore.fetch_verified("ref/ok.pdf", expected,
               get_fn: fn _ -> {:ok, bytes} end
             )

    assert {:error, :digest_mismatch} =
             StatementStore.fetch_verified("ref/bad.pdf", expected,
               get_fn: fn _ -> {:ok, bytes <> "x"} end
             )
  end

  test "send_statement_email dispatches verified artifact, uses canonical subject, and persists dispatch audit" do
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
    fixed_now = ~U[2026-12-01 00:05:00Z]

    assert {:ok, audit} =
             StatementDispatch.send_statement_email(
               period,
               ["billing@example.net", "noc@example.net"],
               notes: "November statement",
               now: fixed_now,
               get_fn: fn _ref -> {:ok, pdf_bytes} end,
               mailer_fn: fn email ->
                 send(parent, {:sent_email, email})
                 {:ok, %{id: "msg-1"}}
               end,
               record_dispatch_fn: fn recorded_period, recorded_at, _actor ->
                 send(parent, {:recorded_dispatch, recorded_period.id, recorded_at})
                 :ok
               end
             )

    assert audit.statement_sha256 == sha
    assert audit.recipients == ["billing@example.net", "noc@example.net"]

    assert_receive {:sent_email, email1}
    assert_receive {:sent_email, email2}
    assert email1.to == [{"", "billing@example.net"}]
    assert email2.to == [{"", "noc@example.net"}]
    assert email1.subject == "ServiceRadar Usage Statement - 2026-11-01 to 2026-12-01"
    assert email2.subject == "ServiceRadar Usage Statement - 2026-11-01 to 2026-12-01"
    assert length(email1.attachments) == 1
    assert hd(email1.attachments).data == pdf_bytes
    assert_receive {:recorded_dispatch, "00000000-0000-4000-8000-000000000001", ^fixed_now}
  end

  test "validate_recipients and validate_notes reject CRLF injection, non-strings, blanks, and object notes" do
    assert {:error, :invalid_recipient_email} =
             StatementDispatch.validate_recipients(["ok@example.net\r\nBcc: evil@example.net"])

    assert {:error, :invalid_recipient_email} =
             StatementDispatch.validate_recipients(["ok@example.net", 123])

    assert {:error, :invalid_recipient_email} =
             StatementDispatch.validate_recipients(["ok@example.net", "   "])

    assert {:error, :invalid_notes} =
             StatementDispatch.validate_notes(%{"unexpected" => "object"})

    assert {:error, :invalid_notes} = StatementDispatch.validate_notes(["list"])
    assert {:ok, ""} = StatementDispatch.validate_notes(nil)
    assert {:ok, "ok"} = StatementDispatch.validate_notes("  ok  ")

    period = %{
      id: "00000000-0000-4000-8000-000000000002",
      period_start: @base_dt,
      period_end: DateTime.shift(@base_dt, day: 30),
      status: "closed",
      statement_artifact_ref: "accounting/traffic/acct-1/2026-11.pdf",
      statement_sha256: "abc"
    }

    assert {:error, :invalid_notes} =
             StatementDispatch.send_statement_email(period, ["ok@example.net"],
               notes: %{"bad" => 1}
             )
  end

  test "PowerService averages repeated polls of one meter per bucket and sums distinct meters" do
    # 5 readings of 12 kW from ONE meter inside the same 5-minute bucket = 12 kW = 1.0 kWh (NOT 5.0 kWh).
    repeated_single_meter =
      for sec <- [0, 60, 120, 180, 240] do
        %{timestamp: DateTime.shift(@base_dt, second: sec), meter_key: "pdu-1", kw: 12.0}
      end

    calc_single = PowerService.compute_power_period(repeated_single_meter, 15.0, kwh_rate: 0.20)
    assert Decimal.equal?(calc_single.peak_kw, Decimal.from_float(12.0))
    assert Decimal.equal?(calc_single.total_kwh, Decimal.from_float(1.0))

    # Two distinct meters each reporting 12 kW in the same 5-minute bucket = 24 kW = 2.0 kWh.
    two_meters =
      repeated_single_meter ++
        [%{timestamp: @base_dt, meter_key: "pdu-2", kw: 12.0}]

    calc_two = PowerService.compute_power_period(two_meters, 20.0, kwh_rate: 0.20)
    assert Decimal.equal?(calc_two.peak_kw, Decimal.from_float(24.0))
    assert Decimal.equal?(calc_two.total_kwh, Decimal.from_float(2.0))
    assert Decimal.equal?(calc_two.overage_kw, Decimal.from_float(4.0))
  end

  test "PowerService device_power_overview consumes APC pdu_phase, Vertiv kW/kVA units, rectifier/inverter/bypass, and propagates backend errors" do
    readings = [
      %{
        metric_name: "lgpPwrInputVoltage",
        value: 208.0,
        unit: "V",
        metadata: %{"power_subsystem" => "input", "power_phase" => "A", "power_unit" => "V"}
      },
      %{
        metric_name: "lgpPwrRectifierState",
        value: 1.0,
        metadata: %{"power_subsystem" => "rectifier"}
      },
      %{
        metric_name: "lgpPwrInverterState",
        value: 1.0,
        metadata: %{"power_subsystem" => "inverter"}
      },
      %{
        metric_name: "lgpPwrBypassVoltage",
        value: 207.5,
        unit: "V",
        metadata: %{"power_subsystem" => "bypass", "power_phase" => "A", "power_unit" => "V"}
      },
      %{
        metric_name: "rPDU2PhaseStatusCurrent",
        value: 10.0,
        unit: "A",
        metadata: %{"power_subsystem" => "pdu_phase", "power_phase" => "A", "power_unit" => "A"}
      },
      %{
        metric_name: "rPDU2PhaseStatusCurrent",
        value: 10.0,
        unit: "A",
        metadata: %{"power_subsystem" => "pdu_phase", "power_phase" => "B", "power_unit" => "A"}
      },
      %{
        metric_name: "rPDU2PhaseStatusCurrent",
        value: 13.0,
        unit: "A",
        metadata: %{"power_subsystem" => "pdu_phase", "power_phase" => "C", "power_unit" => "A"}
      },
      %{
        metric_name: "lgpPwrOutputActivePowerKw",
        value: 16.2,
        unit: "kW",
        metadata: %{"power_subsystem" => "output", "power_phase" => "A", "power_unit" => "kW"}
      },
      %{
        metric_name: "lgpPwrOutputApparentPowerKva",
        value: 18.0,
        unit: "kVA",
        metadata: %{"power_subsystem" => "output", "power_phase" => "A", "power_unit" => "kVA"}
      },
      %{
        metric_name: "upsEstimatedChargeRemaining",
        value: 100.0,
        metadata: %{"power_subsystem" => "battery"}
      },
      %{
        metric_name: "rPDU2DeviceStatusEnergy",
        value: 1200.0,
        scale: 0.1,
        unit: "kWh",
        metadata: %{
          "power_subsystem" => "output",
          "power_phase" => "total",
          "power_unit" => "kWh",
          "data_type" => "counter"
        }
      }
    ]

    assert {:ok, overview} =
             PowerService.device_power_overview("ups-1.example.net", readings: readings)

    assert length(overview.input_phases) == 1
    assert length(overview.bypass_phases) == 1
    assert length(overview.output_phases) == 4
    assert overview.rectifier["lgpPwrRectifierState"] == 1.0
    assert overview.inverter["lgpPwrInverterState"] == 1.0
    assert overview.phase_imbalance_pct == 18.182

    phase_a = Enum.find(overview.output_phases, &(&1.phase == "A"))
    assert phase_a.power_kw == 16.2
    assert phase_a.power_w == 16_200.0
    assert phase_a.apparent_kva == 18.0
    assert phase_a.apparent_va == 18_000.0

    total_phase = Enum.find(overview.output_phases, &(&1.phase == "total"))
    assert total_phase.energy_kwh == 120.0

    # Backend query selects scale, applies counter-only scaling, propagates errors, and uses canonical telemetry_class only
    assert {:ok, sr_overview} =
             PowerService.device_power_overview("ups-1.example.net",
               backend: :starrocks,
               starrocks_query_fn: fn sql ->
                 assert sql =~ "COALESCE(scale, 1.0) AS scale"
                 assert sql =~ "get_json_string(metadata, '$.telemetry_class') = 'power'"
                 refute sql =~ "LIKE 'ups%'"

                 {:ok,
                  %{
                    rows: [
                      [
                        "rPDU2DeviceStatusEnergy",
                        1200.0,
                        "kWh",
                        %{
                          "power_subsystem" => "output",
                          "power_phase" => "total",
                          "power_unit" => "kWh",
                          "data_type" => "counter"
                        },
                        %{},
                        "2026-11-01 00:05:00",
                        0.1
                      ],
                      [
                        "rPDU2DeviceStatusPower",
                        12.0,
                        "kW",
                        %{
                          "power_subsystem" => "output",
                          "power_phase" => "total",
                          "power_unit" => "kW",
                          "data_type" => "gauge"
                        },
                        %{},
                        "2026-11-01 00:05:00",
                        0.01
                      ]
                    ]
                  }}
               end
             )

    sr_total = Enum.find(sr_overview.output_phases, &(&1.phase == "total"))
    assert sr_total.energy_kwh == 120.0
    assert sr_total.power_kw == 12.0

    assert {:error, :starrocks_unavailable} =
             PowerService.device_power_overview("ups-1.example.net",
               backend: :starrocks,
               starrocks_query_fn: fn _sql -> {:error, :starrocks_unavailable} end
             )
  end

  test "PowerService.finalize_period rejects reversed, unaligned, and future period windows" do
    account = %PowerBillingAccount{
      id: Ecto.UUID.generate(),
      name: "Cage-Test",
      customer_name: "Example Colo",
      scope_kind: "cage",
      scope_ref: "DC1-C1",
      commitment_kw: Decimal.new("10.0"),
      kwh_rate: Decimal.new("0.15"),
      demand_kw_rate: Decimal.new("5.0")
    }

    assert {:error, :invalid_period_window} =
             PowerService.finalize_period(
               account,
               ~U[2026-11-02 00:00:00Z],
               ~U[2026-11-01 00:00:00Z],
               now: ~U[2026-12-01 00:00:00Z]
             )

    assert {:error, :invalid_period_window} =
             PowerService.finalize_period(account, @base_dt, @base_dt,
               now: ~U[2026-12-01 00:00:00Z]
             )

    assert {:error, :unaligned_period_window} =
             PowerService.finalize_period(
               account,
               ~U[2026-11-01 00:01:00Z],
               ~U[2026-11-01 01:01:00Z],
               now: ~U[2026-12-01 00:00:00Z]
             )

    assert {:error, :future_period_window} =
             PowerService.finalize_period(
               account,
               ~U[2026-11-01 00:00:00Z],
               ~U[2026-12-01 00:00:00Z],
               now: ~U[2026-11-15 12:00:00Z]
             )
  end

  test "BillingAccount and PowerBillingAccount enforce billing_day within 1..28" do
    for bad_day <- [0, 29, 31, -1] do
      traffic_cs =
        BillingAccount
        |> Ash.Changeset.for_create(:create, %{
          name: "Traffic-Day-#{bad_day}",
          customer_name: "Example Transit",
          billing_day: bad_day
        })

      refute traffic_cs.valid?

      power_cs =
        PowerBillingAccount
        |> Ash.Changeset.for_create(:create, %{
          name: "Power-Day-#{bad_day}",
          customer_name: "Example Colo",
          scope_ref: "DC1-A1",
          billing_day: bad_day
        })

      refute power_cs.valid?
    end

    valid_power_cs =
      PowerBillingAccount
      |> Ash.Changeset.for_create(:create, %{
        name: "Power-Day-28",
        customer_name: "Example Colo",
        scope_ref: "DC1-A1",
        billing_day: 28
      })

    assert valid_power_cs.valid?
  end

  test "PeriodCloseWorker uses ObanSupport and rejects removed legacy job payloads" do
    assert {~U[2025-12-01 00:00:00Z], ~U[2026-01-01 00:00:00Z]} =
             PeriodCloseWorker.monthly_window_for_date(~D[2026-01-01], 1)

    assert {~U[2026-10-15 00:00:00Z], ~U[2026-11-15 00:00:00Z]} =
             PeriodCloseWorker.monthly_window_for_date(~D[2026-11-15], 15)

    assert {:error, :oban_unavailable} =
             PeriodCloseWorker.enqueue_email_dispatch("traffic", Ecto.UUID.generate(),
               available_fun: fn -> false end
             )

    assert {:ok, job} =
             PeriodCloseWorker.enqueue_close(
               "traffic",
               Ecto.UUID.generate(),
               ~U[2026-10-15 00:00:00Z],
               ~U[2026-11-15 00:00:00Z],
               available_fun: fn -> true end,
               insert_fun: fn changeset -> {:ok, changeset} end
             )

    assert job.changes.args["mode"] == "close"
    assert job.changes.args["account_type"] == "traffic"

    assert_raise FunctionClauseError, fn ->
      PeriodCloseWorker.perform(%Oban.Job{
        args: %{
          "billing_account_id" => Ecto.UUID.generate(),
          "period_start" => "2026-10-15T00:00:00Z",
          "period_end" => "2026-11-15T00:00:00Z"
        }
      })
    end

    assert_raise FunctionClauseError, fn ->
      PeriodCloseWorker.perform(%Oban.Job{
        args: %{
          "power_billing_account_id" => Ecto.UUID.generate(),
          "period_start" => "2026-10-15T00:00:00Z",
          "period_end" => "2026-11-15T00:00:00Z"
        }
      })
    end

    entries = CoreCrontab.cron_entries(fn _k, default -> default end)

    assert Enum.any?(entries, fn
             {_cron, PeriodCloseWorker, opts} ->
               Keyword.get(opts, :args) == %{"mode" => "sweep"}

             _ ->
               false
           end)
  end

  test "RBAC catalog restricts accounting.view to operator and admin roles (excluding viewer)" do
    viewer_perms = RBACCatalog.permissions_for_role(:viewer)
    operator_perms = RBACCatalog.permissions_for_role(:operator)
    admin_perms = RBACCatalog.permissions_for_role(:admin)

    refute RBACCatalog.holds?(viewer_perms, "accounting.view")
    assert RBACCatalog.holds?(operator_perms, "accounting.view")
    assert RBACCatalog.holds?(admin_perms, "accounting.view")
  end
end
