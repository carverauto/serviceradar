defmodule ServiceRadar.Accounting.AccountingPersistenceDBTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Accounting.BackboneCapacityGroup
  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.PeriodCloseWorker
  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Repo

  @moduletag :integration

  @base_dt ~U[2026-11-01 00:00:00Z]

  test "CNPG percentile_disc and StarRocks ROW_NUMBER+CEIL SQL match 20-bucket rank-19 oracle identically across all methods and ignore renumbered if_index" do
    actor = SystemActor.system(:accounting_db_test)

    {:ok, account} =
      TrafficService.create_account(
        %{
          name: "Transit-Oracle-#{System.unique_integer([:positive])}",
          customer_name: "Example Transit Corp",
          calculation_method: "max_in_out_5m",
          commitment_bps: 5_000_000_000,
          rate_per_mbps: Decimal.new("1.25"),
          recipient_emails: ["billing@example.net"]
        },
        actor: actor
      )

    {:ok, _m1} =
      TrafficService.add_port_member(
        account.id,
        %{
          "device_uid" => "rtr-1.example.net",
          "interface_uid" => "eth1",
          "if_index" => 7,
          "label" => "Uplink 1",
          "capacity_bps" => 10_000_000_000
        },
        actor: actor
      )

    {:ok, _m2} =
      TrafficService.add_port_member(
        account.id,
        %{
          "device_uid" => "rtr-2.example.net",
          "interface_uid" => "eth2",
          "label" => "Uplink 2",
          "capacity_bps" => 10_000_000_000
        },
        actor: actor
      )

    # Seed predecessor samples at base_dt - 60s / -300s plus 20 aligned 5m buckets:
    # Port 1 (rtr-1/eth1, if_index 7): polled every 1 minute (5 samples/bucket).
    # Port 2 (rtr-2/eth2): polled every 5 minutes (1 sample/bucket).
    # Buckets 0..18: rtr-1 600 Mbps + rtr-2 400 Mbps = 1 Gbps (out: 250 Mbps).
    # Bucket 10: partial (rtr-1 alone at 1 Gbps; rtr-2 missing -> 0 bps).
    # Bucket 19: spike (rtr-1 6 Gbps + rtr-2 4 Gbps = 10 Gbps).
    # Bucket 20 (100..105m): zero-member empty bucket excluded from N=20.
    # Unrelated port rtr-9/eth99 AND replacement port rtr-1/eth9 sharing if_index=7 at 50 Gbps MUST be excluded.
    @base_dt
    |> DateTime.shift(minute: -1)
    |> insert_counter_row("rtr-1.example.net", 7, "eth1", "ifHCInOctets::ifindex:7", 1_000.0)

    @base_dt
    |> DateTime.shift(minute: -1)
    |> insert_counter_row("rtr-1.example.net", 7, "eth1", "ifHCOutOctets::ifindex:7", 1_000.0)

    @base_dt
    |> DateTime.shift(minute: -5)
    |> insert_counter_row("rtr-2.example.net", nil, "eth2", "ifHCInOctets", 1_000.0)

    @base_dt
    |> DateTime.shift(minute: -5)
    |> insert_counter_row("rtr-2.example.net", nil, "eth2", "ifHCOutOctets", 1_000.0)

    @base_dt
    |> DateTime.shift(minute: -5)
    |> insert_counter_row("rtr-9.example.net", 99, "eth99", "ifHCInOctets::ifindex:99", 1_000.0)

    @base_dt
    |> DateTime.shift(minute: -5)
    |> insert_counter_row("rtr-1.example.net", 7, "eth9", "ifHCInOctets::ifindex:7", 1_000.0)

    Enum.reduce(0..19, {1_000.0, 1_000.0, 1_000.0, 1_000.0, 1_000.0, 1_000.0}, fn b,
                                                                                 {c1_in, c1_out,
                                                                                  c2_in, c2_out,
                                                                                  c9, crepl} ->
      {d1_in_per_min, d1_out_per_min, d2_in, d2_out} =
        cond do
          b == 19 -> {45_000_000_000.0, 7_500_000_000.0, 150_000_000_000.0, 18_750_000_000.0}
          b == 10 -> {7_500_000_000.0, 1_500_000_000.0, nil, nil}
          true -> {4_500_000_000.0, 1_125_000_000.0, 15_000_000_000.0, 3_750_000_000.0}
        end

      {c1_in_next, c1_out_next} =
        Enum.reduce(0..4, {c1_in, c1_out}, fn m, {acc_in, acc_out} ->
          ts_1m = DateTime.shift(@base_dt, minute: b * 5 + m)
          next_in = acc_in + d1_in_per_min
          next_out = acc_out + d1_out_per_min

          insert_counter_row(
            ts_1m,
            "rtr-1.example.net",
            7,
            "eth1",
            "ifHCInOctets::ifindex:7",
            next_in
          )

          insert_counter_row(
            ts_1m,
            "rtr-1.example.net",
            7,
            "eth1",
            "ifHCOutOctets::ifindex:7",
            next_out
          )

          {next_in, next_out}
        end)

      ts = DateTime.shift(@base_dt, minute: b * 5)

      {c2_in_next, c2_out_next} =
        if d2_in do
          next_in = c2_in + d2_in
          next_out = c2_out + d2_out
          insert_counter_row(ts, "rtr-2.example.net", nil, "eth2", "ifHCInOctets", next_in)
          insert_counter_row(ts, "rtr-2.example.net", nil, "eth2", "ifHCOutOctets", next_out)
          {next_in, next_out}
        else
          {c2_in, c2_out}
        end

      c9_next = c9 + 1_875_000_000_000.0

      insert_counter_row(
        ts,
        "rtr-9.example.net",
        99,
        "eth99",
        "ifHCInOctets::ifindex:99",
        c9_next
      )

      crepl_next = crepl + 1_875_000_000_000.0

      insert_counter_row(
        ts,
        "rtr-1.example.net",
        7,
        "eth9",
        "ifHCInOctets::ifindex:7",
        crepl_next
      )

      {c1_in_next, c1_out_next, c2_in_next, c2_out_next, c9_next, crepl_next}
    end)

    {:ok, loaded_account} = TrafficService.get_account(account.id, actor: actor)
    period_end = DateTime.shift(@base_dt, minute: 105)
    close_now = DateTime.shift(period_end, minute: 5)
    lookback_start = DateTime.shift(@base_dt, second: -PercentileCalculator.lookback_seconds())

    member_ports = [
      %{device_uid: "rtr-1.example.net", interface_uid: "eth1", if_index: 7},
      %{device_uid: "rtr-2.example.net", interface_uid: "eth2", if_index: nil}
    ]

    install_pg_starrocks_shims!()

    for method <- PercentileCalculator.valid_methods() do
      cnpg_sql = PercentileCalculator.cnpg_percentile_sql(method)

      {:ok, %{rows: [cnpg_row]}} =
        Repo.query(cnpg_sql, [lookback_start, @base_dt, period_end, Ecto.UUID.dump!(account.id)])

      sr_sql =
        PercentileCalculator.starrocks_percentile_sql(method,
          table: "platform.timeseries_metrics",
          member_ports: member_ports,
          lookback_start: lookback_start,
          period_start: @base_dt,
          period_end: period_end
        )

      {:ok, %{rows: [sr_row]}} = execute_starrocks_sql_on_pg(sr_sql)

      assert Enum.map(sr_row, &to_int/1) == Enum.map(cnpg_row, &to_int/1),
             "CNPG and StarRocks percentile outputs diverged for #{method}"
    end

    assert {:ok, period} =
             TrafficService.finalize_period(loaded_account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
               now: close_now,
               enqueue_auto_email: false
             )

    assert period.status == "closed"
    assert period.observed_bucket_count == 20
    assert period.expected_bucket_count == 21
    assert period.incomplete_bucket_count == 1
    assert period.p95_billable_bps == 1_000_000_000
    assert period.overage_bps == 0
    assert period.headroom_bps == 4_000_000_000

    # End-to-end StarRocks backend finalization on a fresh account with unloaded port_members
    {:ok, sr_account} =
      TrafficService.create_account(
        %{
          name: "Transit-SR-Oracle-#{System.unique_integer([:positive])}",
          customer_name: "Example StarRocks Transit",
          calculation_method: "max_in_out_5m",
          commitment_bps: 5_000_000_000,
          rate_per_mbps: Decimal.new("1.25"),
          recipient_emails: ["billing@example.net"],
          auto_email_on_close: true
        },
        actor: actor
      )

    # Empty-port account MUST be rejected instead of persisting an immutable zero statement
    assert {:error, :no_active_ports} =
             TrafficService.finalize_period(sr_account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
               now: close_now,
               enqueue_auto_email: false
             )

    {:ok, _} =
      TrafficService.add_port_member(
        sr_account.id,
        %{"device_uid" => "rtr-1.example.net", "interface_uid" => "eth1", "if_index" => 7},
        actor: actor
      )

    {:ok, _} =
      TrafficService.add_port_member(
        sr_account.id,
        %{"device_uid" => "rtr-2.example.net", "interface_uid" => "eth2"},
        actor: actor
      )

    # Pass sr_account with UNLOADED port_members: finalize_period loads them and propagates Oban enqueue failure
    assert {:error, :oban_unavailable} =
             TrafficService.finalize_period(sr_account, @base_dt, period_end,
               actor: actor,
               backend: :starrocks,
               now: close_now,
               starrocks_query_fn: &execute_starrocks_sql_on_pg/1,
               available_fun: fn -> false end
             )

    # Retrying finalize_period on the already-closed period enqueues the pending auto-email dispatch
    parent = self()

    assert {:ok, sr_period} =
             TrafficService.finalize_period(sr_account, @base_dt, period_end,
               actor: actor,
               backend: :starrocks,
               now: close_now,
               starrocks_query_fn: &execute_starrocks_sql_on_pg/1,
               available_fun: fn -> true end,
               insert_fun: fn job ->
                 send(parent, {:enqueued_dispatch, job.changes.args})
                 {:ok, job}
               end
             )

    assert sr_period.p95_billable_bps == period.p95_billable_bps
    assert sr_period.observed_bucket_count == period.observed_bucket_count
    assert sr_period.incomplete_bucket_count == period.incomplete_bucket_count
    assert sr_period.total_in_bytes == period.total_in_bytes
    assert sr_period.total_out_bytes == period.total_out_bytes

    assert_receive {:enqueued_dispatch,
                    %{
                      "mode" => "dispatch_email",
                      "account_type" => "traffic",
                      "period_id" => dispatched_id
                    }}

    assert dispatched_id == sr_period.id

    # Verify real StatementStore schemaless DB read + SHA-256 verification
    assert {:ok, pdf_bytes} =
             StatementStore.fetch_verified(period.statement_artifact_ref, period.statement_sha256)

    assert String.starts_with?(pdf_bytes, "%PDF-1.4\n")

    # Idempotent re-finalization returns the exact same closed period
    assert {:ok, again} =
             TrafficService.finalize_period(loaded_account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
               now: close_now,
               enqueue_auto_email: false
             )

    assert again.id == period.id

    # Closed billing period DB trigger rejects mutation and deletion
    assert_raise Postgrex.Error, ~r/immutable/, fn ->
      Repo.query!("UPDATE platform.billing_periods SET p95_billable_bps = 0 WHERE id = $1", [
        Ecto.UUID.dump!(period.id)
      ])
    end

    assert_raise Postgrex.Error, ~r/immutable/, fn ->
      Repo.query!("DELETE FROM platform.billing_periods WHERE id = $1", [
        Ecto.UUID.dump!(period.id)
      ])
    end

    # Email dispatch updates email_dispatched_at cleanly (allowed by trigger)
    assert {:ok, _audit} =
             StatementDispatch.send_statement_email(
               period,
               ["billing@example.net"],
               actor: actor,
               mailer_fn: fn _email -> {:ok, %{id: "msg-db-1"}} end
             )

    {:ok, reloaded} = TrafficService.get_period(period.id, actor: actor)
    assert reloaded.email_dispatched_at
  end

  test "BackboneCapacityGroup validates members.ports shape and duplicate identities" do
    actor = SystemActor.system(:accounting_db_test)

    assert {:error, _} =
             TrafficService.create_backbone_group(
               %{
                 name: "Bad-Ports-#{System.unique_integer([:positive])}",
                 members: %{"ports" => ["eth0"]}
               },
               actor: actor
             )

    assert {:error, _} =
             TrafficService.create_backbone_group(
               %{
                 name: "Dup-Ports-#{System.unique_integer([:positive])}",
                 members: %{
                   "ports" => [
                     %{"device_uid" => "rtr-1.example.net", "interface_uid" => "eth0"},
                     %{"device_uid" => "rtr-1.example.net", "interface_uid" => "eth0"}
                   ]
                 }
               },
               actor: actor
             )

    assert {:ok, %BackboneCapacityGroup{}} =
             TrafficService.create_backbone_group(
               %{
                 name: "Valid-Ports-#{System.unique_integer([:positive])}",
                 members: %{
                   "ports" => [
                     %{
                       "device_uid" => "rtr-1.example.net",
                       "interface_uid" => "eth0",
                       "if_index" => 1
                     }
                   ]
                 }
               },
               actor: actor
             )
  end

  test "PowerService avoids competing-representation double counting, pro-rates energy gaps across buckets, scales overview counters, and enforces billing_day constraint" do
    actor = SystemActor.system(:accounting_db_test)

    {:ok, account} =
      PowerService.create_billing_account(
        %{
          name: "Cage-DB-#{System.unique_integer([:positive])}",
          customer_name: "Example Colo Corp",
          scope_kind: "cage",
          scope_ref: "DC1-A1",
          target_device_uids: ["pdu-db-1.example.net"],
          commitment_kw: Decimal.new("10.0"),
          kwh_rate: Decimal.new("0.15"),
          demand_kw_rate: Decimal.new("10.0")
        },
        actor: actor
      )

    # Insert 5 repeated polls of 12 kW device total PLUS competing 3x 4 kW phase readings inside one 5-minute bucket
    # Must bill 12.0 kW / 1.0 kWh (NEVER 24.0 kW / 2.0 kWh)
    for sec <- [0, 60, 120, 180, 240] do
      ts = DateTime.shift(@base_dt, second: sec)

      insert_power_row(ts, "pdu-db-1.example.net", "rPDU2DeviceStatusPower", 12.0, "kW", 0.01, %{
        "telemetry_class" => "power",
        "power_subsystem" => "output",
        "power_phase" => "total",
        "power_unit" => "kW",
        "data_type" => "gauge"
      })
    end

    for phase <- ["A", "B", "C"] do
      insert_power_row(
        @base_dt,
        "pdu-db-1.example.net",
        "rPDU2PhaseStatusPower",
        4.0,
        "kW",
        0.01,
        %{
          "telemetry_class" => "power",
          "power_subsystem" => "pdu_phase",
          "power_phase" => phase,
          "power_unit" => "kW",
          "data_type" => "gauge"
        }
      )
    end

    # APC cumulative energy counter with scale 0.1 (raw 1200 -> 120.0 kWh in overview)
    insert_power_row(
      @base_dt,
      "pdu-db-1.example.net",
      "rPDU2DeviceStatusEnergy",
      1200.0,
      "kWh",
      0.1,
      %{
        "telemetry_class" => "power",
        "power_subsystem" => "output",
        "power_phase" => "total",
        "power_unit" => "kWh",
        "data_type" => "counter"
      }
    )

    # Unrelated metric matching "ups%" without telemetry_class = 'power' must be excluded
    Repo.query!(
      """
      INSERT INTO platform.timeseries_metrics
        (timestamp, gateway_id, agent_id, metric_name, metric_type, device_id, value, unit, scale, metadata, series_key)
      VALUES ($1, 'gw-1', 'agent-1', 'upstreamPower', 'snmp', $2, 999000.0, 'W', 1.0, '{}'::jsonb, 'non-power-series')
      """,
      [@base_dt, "pdu-db-1.example.net"]
    )

    period_end = DateTime.shift(@base_dt, minute: 5)
    close_now = DateTime.shift(period_end, minute: 5)

    assert {:ok, period} =
             PowerService.finalize_period(account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
               now: close_now,
               enqueue_auto_email: false
             )

    assert Decimal.equal?(period.peak_kw, Decimal.from_float(12.0))
    assert Decimal.equal?(period.total_kwh, Decimal.from_float(1.0))
    assert Decimal.equal?(period.overage_kw, Decimal.from_float(2.0))

    # Device power overview applies counter scale 0.1 -> 120.0 kWh (not 1200.0 kWh)
    assert {:ok, overview} =
             PowerService.device_power_overview("pdu-db-1.example.net", backend: :cnpg)

    total_out = Enum.find(overview.output_phases, &(&1.phase == "total"))
    assert total_out.energy_kwh == 120.0
    assert total_out.power_kw == 12.0

    # Hourly cumulative energy meter + predecessor before period_start + single 12 kW active-power poll in bucket 0:
    # Energy counter rises 10 kWh across 1 hour (23:30 -> 00:30, 5 kWh inside window; 00:30 -> 01:00, 5 kWh over 30m = 10 kW)
    # Wait: keep it super clean: 23:00 (100 kWh) -> 00:00 (110 kWh) -> 01:00 (120 kWh) = 10 kWh over 12 buckets (10 kW each).
    # Bucket 0 has one 12 kW active-power poll (1.0 kWh); buckets 1..11 use energy fallback (11 * 10/12 kWh at 10 kW).
    {:ok, energy_account} =
      PowerService.create_billing_account(
        %{
          name: "Energy-Gap-#{System.unique_integer([:positive])}",
          customer_name: "Example Energy Colo",
          scope_kind: "rack",
          scope_ref: "DC1-E1",
          target_device_uids: ["pdu-energy-1.example.net"],
          commitment_kw: Decimal.new("15.0"),
          kwh_rate: Decimal.new("0.10"),
          demand_kw_rate: Decimal.new("5.0")
        },
        actor: actor
      )

    energy_meta = %{
      "telemetry_class" => "power",
      "power_subsystem" => "output",
      "power_phase" => "total",
      "power_unit" => "kWh",
      "data_type" => "counter"
    }

    insert_power_row(
      DateTime.shift(@base_dt, hour: -1),
      "pdu-energy-1.example.net",
      "rPDU2DeviceStatusEnergy",
      1000.0,
      "kWh",
      0.1,
      energy_meta
    )

    insert_power_row(
      @base_dt,
      "pdu-energy-1.example.net",
      "rPDU2DeviceStatusEnergy",
      1100.0,
      "kWh",
      0.1,
      energy_meta
    )

    insert_power_row(
      DateTime.shift(@base_dt, hour: 1),
      "pdu-energy-1.example.net",
      "rPDU2DeviceStatusEnergy",
      1200.0,
      "kWh",
      0.1,
      energy_meta
    )

    # One single active-power reading in bucket 0 only (12 kW) must NOT discard buckets 1..11 energy!
    insert_power_row(
      @base_dt,
      "pdu-energy-1.example.net",
      "rPDU2DeviceStatusPower",
      12.0,
      "kW",
      0.01,
      %{
        "telemetry_class" => "power",
        "power_subsystem" => "output",
        "power_phase" => "total",
        "power_unit" => "kW",
        "data_type" => "gauge"
      }
    )

    hour_end = DateTime.shift(@base_dt, hour: 1)

    assert {:ok, energy_period} =
             PowerService.finalize_period(energy_account, @base_dt, hour_end,
               actor: actor,
               backend: :cnpg,
               now: DateTime.shift(hour_end, minute: 5),
               enqueue_auto_email: false
             )

    # Bucket 0: 12 kW -> 1.0 kWh; Buckets 1..11: 10 kW -> 11 * (10/12) = 9.1667 kWh => total 10.1667 kWh, peak 12.0 kW (NOT 120 kW and NOT 1.0 kWh!)
    assert energy_period.observed_bucket_count == 12
    assert Decimal.equal?(energy_period.peak_kw, Decimal.from_float(12.0))
    assert_in_delta Decimal.to_float(energy_period.total_kwh), 10.1667, 0.001

    # Idempotent re-finalization returns the same closed period
    assert {:ok, again} =
             PowerService.finalize_period(account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
               now: close_now,
               enqueue_auto_email: false
             )

    assert again.id == period.id

    # Verify DB check constraints reject invalid billing_day and reversed window directly
    assert_raise Postgrex.Error, ~r/power_billing_accounts_billing_day_check/, fn ->
      Repo.query!(
        """
        INSERT INTO platform.power_billing_accounts (name, customer_name, scope_kind, scope_ref, billing_day)
        VALUES ($1, 'Example Colo', 'cage', 'DC1-BAD', 29)
        """,
        ["Bad-Day-#{System.unique_integer([:positive])}"]
      )
    end

    assert_raise Postgrex.Error, ~r/power_billing_periods_window_check/, fn ->
      Repo.query!(
        """
        INSERT INTO platform.power_billing_periods
          (power_billing_account_id, period_start, period_end, status)
        VALUES ($1, $2, $3, 'open')
        """,
        [Ecto.UUID.dump!(account.id), period_end, @base_dt]
      )
    end

    # Verify PowerTopologyEdge update CRUD round-trip
    {:ok, edge} =
      PowerService.create_topology_edge(
        %{
          source_uid: "ups-db-#{System.unique_integer([:positive])}",
          source_kind: "ups",
          target_uid: "pdu-db-#{System.unique_integer([:positive])}",
          target_kind: "pdu",
          phase: "A",
          rated_kw: Decimal.new("15.0")
        },
        actor: actor
      )

    assert {:ok, updated_edge} =
             PowerService.update_topology_edge(
               edge,
               %{rated_kw: Decimal.new("25.0"), feed: "Feed-A"},
               actor: actor
             )

    assert Decimal.equal?(updated_edge.rated_kw, Decimal.new("25.0"))
    assert updated_edge.feed == "Feed-A"

    # PeriodCloseWorker.run_sweep propagates Oban enqueue failures when matching active accounts exist
    assert {:error, :oban_unavailable} =
             PeriodCloseWorker.run_sweep(%{"date" => "2026-11-01"},
               actor: actor,
               available_fun: fn -> false end
             )

    assert :ok =
             PeriodCloseWorker.run_sweep(%{"date" => "2026-11-01"},
               actor: actor,
               available_fun: fn -> true end,
               insert_fun: fn job -> {:ok, job} end
             )
  end

  defp insert_power_row(ts, device_id, metric_name, value, unit, scale, metadata) do
    Repo.query!(
      """
      INSERT INTO platform.timeseries_metrics
        (timestamp, gateway_id, agent_id, metric_name, metric_type, device_id, value, unit, scale, metadata, series_key)
      VALUES ($1, 'gw-1', 'agent-1', $2, 'snmp', $3, $4, $5, $6, $7, $8)
      """,
      [
        ts,
        metric_name,
        device_id,
        value,
        unit,
        scale,
        metadata,
        "#{device_id}:#{metric_name}:#{Map.get(metadata, "power_phase", "total")}"
      ]
    )
  end

  defp install_pg_starrocks_shims! do
    Repo.query!("""
    CREATE OR REPLACE FUNCTION pg_temp.get_json_string(doc jsonb, path text)
    RETURNS text LANGUAGE sql IMMUTABLE AS $$
      SELECT doc ->> ltrim(path, '$.');
    $$
    """)

    Repo.query!("""
    CREATE OR REPLACE FUNCTION pg_temp.unix_timestamp(ts timestamptz)
    RETURNS double precision LANGUAGE sql IMMUTABLE AS $$
      SELECT extract(epoch FROM ts);
    $$
    """)

    Repo.query!("""
    CREATE OR REPLACE FUNCTION pg_temp.from_unixtime(epoch_s double precision)
    RETURNS timestamp LANGUAGE sql IMMUTABLE AS $$
      SELECT to_timestamp(epoch_s) AT TIME ZONE 'UTC';
    $$
    """)
  end

  defp execute_starrocks_sql_on_pg(sql) do
    adapted =
      sql
      |> String.replace("serviceradar.timeseries_metrics", "platform.timeseries_metrics")
      |> String.replace("`timestamp`", "\"timestamp\"")
      |> String.replace(
        "TIMESTAMPDIFF(MILLISECOND, previous_timestamp, \"timestamp\")",
        "FLOOR(EXTRACT(EPOCH FROM (\"timestamp\" - previous_timestamp)) * 1000)"
      )
      |> String.replace("AS DOUBLE)", "AS DOUBLE PRECISION)")
      |> String.replace("get_json_string(", "pg_temp.get_json_string(")
      |> String.replace("UNIX_TIMESTAMP(", "pg_temp.unix_timestamp(")
      |> String.replace("FROM_UNIXTIME(", "pg_temp.from_unixtime(")

    Repo.query(adapted, [])
  end

  defp to_int(%Decimal{} = d), do: d |> Decimal.round(0) |> Decimal.to_integer()
  defp to_int(n) when is_float(n), do: round(n)
  defp to_int(n) when is_integer(n), do: n

  defp insert_counter_row(ts, device_id, if_index, interface_uid, metric_name, value) do
    Repo.query!(
      """
      INSERT INTO platform.timeseries_metrics
        (timestamp, gateway_id, agent_id, metric_name, metric_type, device_id, value, unit, tags, scale, is_delta, if_index, metadata, series_key, counter_width)
      VALUES ($1, 'gw-1', 'agent-1', $2, 'snmp', $3, $4, 'octets', $5, 1.0, false, $6, '{}'::jsonb, $7, 64)
      """,
      [
        ts,
        metric_name,
        device_id,
        value,
        %{"interface_uid" => interface_uid},
        if_index,
        "#{device_id}:#{interface_uid}:#{metric_name}"
      ]
    )
  end
end
