defmodule ServiceRadar.Accounting.AccountingPersistenceDBTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Accounting.BackboneCapacityGroup
  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Repo

  @moduletag :integration

  @base_dt ~U[2026-11-01 00:00:00Z]

  test "CNPG percentile_disc SQL matches 20-bucket rank-19 oracle with indexed metrics, cumulative counters, and unrelated port exclusion" do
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

    # Seed predecessor sample at base_dt - 300s plus 20 aligned 5m buckets:
    # Buckets 0..18: rtr-1 600 Mbps (22_500_000_000 B/300s) + rtr-2 400 Mbps (15_000_000_000 B/300s) = 1 Gbps.
    # Bucket 10: partial (rtr-1 alone at 1 Gbps = 37_500_000_000 B/300s).
    # Bucket 19: spike (rtr-1 6 Gbps + rtr-2 4 Gbps = 10 Gbps).
    # Unrelated port rtr-9/eth99 at 50 Gbps must be excluded.
    @base_dt
    |> DateTime.shift(minute: -5)
    |> insert_counter_row("rtr-1.example.net", 7, "eth1", "ifHCInOctets::ifindex:7", 1_000.0)

    @base_dt
    |> DateTime.shift(minute: -5)
    |> insert_counter_row("rtr-2.example.net", nil, "eth2", "ifHCInOctets", 1_000.0)

    @base_dt
    |> DateTime.shift(minute: -5)
    |> insert_counter_row("rtr-9.example.net", 99, "eth99", "ifHCInOctets::ifindex:99", 1_000.0)

    Enum.reduce(0..19, {1_000.0, 1_000.0, 1_000.0}, fn b, {c1, c2, c9} ->
      ts = DateTime.shift(@base_dt, minute: b * 5)

      {d1, d2} =
        cond do
          b == 19 -> {225_000_000_000.0, 150_000_000_000.0}
          b == 10 -> {37_500_000_000.0, nil}
          true -> {22_500_000_000.0, 15_000_000_000.0}
        end

      c1_next = c1 + d1
      insert_counter_row(ts, "rtr-1.example.net", 7, "eth1", "ifHCInOctets::ifindex:7", c1_next)

      c2_next =
        if d2 do
          next = c2 + d2
          insert_counter_row(ts, "rtr-2.example.net", nil, "eth2", "ifHCInOctets", next)
          next
        else
          c2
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

      {c1_next, c2_next, c9_next}
    end)

    {:ok, loaded_account} = TrafficService.get_account(account.id, actor: actor)
    period_end = DateTime.shift(@base_dt, minute: 105)

    assert {:ok, period} =
             TrafficService.finalize_period(loaded_account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
               enqueue_auto_email: false
             )

    assert period.status == "closed"
    assert period.observed_bucket_count == 20
    assert period.expected_bucket_count == 21
    assert period.incomplete_bucket_count == 1
    assert period.p95_billable_bps == 1_000_000_000
    assert period.overage_bps == 0
    assert period.headroom_bps == 4_000_000_000

    # Verify real StatementStore schemaless DB read + SHA-256 verification
    assert {:ok, pdf_bytes} =
             StatementStore.fetch_verified(period.statement_artifact_ref, period.statement_sha256)

    assert String.starts_with?(pdf_bytes, "%PDF-1.4\n")

    # Idempotent re-finalization returns the exact same closed period
    assert {:ok, again} =
             TrafficService.finalize_period(loaded_account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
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

  test "PowerService finalization reads real telemetry, enforces window constraint, and is idempotent" do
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

    # Insert 5 repeated polls of 12 kW inside one 5-minute bucket (must bill 1.0 kWh, not 5.0 kWh)
    for sec <- [0, 60, 120, 180, 240] do
      ts = DateTime.shift(@base_dt, second: sec)

      Repo.query!(
        """
        INSERT INTO platform.timeseries_metrics
          (timestamp, gateway_id, agent_id, metric_name, metric_type, device_id, value, unit, scale, metadata, series_key)
        VALUES ($1, 'gw-1', 'agent-1', 'rPDU2DeviceStatusPowerWatts', 'snmp', $2, 12000.0, 'W', 1.0, $3, $4)
        """,
        [
          ts,
          "pdu-db-1.example.net",
          %{
            "telemetry_class" => "power",
            "power_subsystem" => "output",
            "power_phase" => "total",
            "power_unit" => "W"
          },
          "power-series-1"
        ]
      )
    end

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

    assert {:ok, period} =
             PowerService.finalize_period(account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
               enqueue_auto_email: false
             )

    assert Decimal.equal?(period.peak_kw, Decimal.from_float(12.0))
    assert Decimal.equal?(period.total_kwh, Decimal.from_float(1.0))
    assert Decimal.equal?(period.overage_kw, Decimal.from_float(2.0))

    # Idempotent re-finalization returns the same closed period
    assert {:ok, again} =
             PowerService.finalize_period(account, @base_dt, period_end,
               actor: actor,
               backend: :cnpg,
               enqueue_auto_email: false
             )

    assert again.id == period.id

    # Verify DB check constraint rejects reversed window directly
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
  end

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
