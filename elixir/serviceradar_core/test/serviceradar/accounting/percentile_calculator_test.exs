defmodule ServiceRadar.Accounting.PercentileCalculatorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Accounting.BillingAccount
  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.TrafficService

  @base_unix 1_735_689_600
  @base_dt DateTime.from_unix!(@base_unix)

  test "spec oracle: 20 observed buckets (rank 19), 1m/5m polling, zero-member exclusion, partial bucket, unrelated port exclusion" do
    samples =
      Enum.flat_map(0..19, fn b ->
        bucket_ts = @base_unix + b * 300

        unrelated = [
          %{
            timestamp: bucket_ts,
            port_key: "rtr-9:eth99",
            in_bps: 99_000_000_000,
            out_bps: 99_000_000_000
          }
        ]

        cond do
          b == 19 ->
            port1_samples(bucket_ts, 6_000_000_000, 1_000_000_000) ++
              [
                %{
                  timestamp: bucket_ts,
                  port_key: "rtr-2:eth0",
                  in_bps: 4_000_000_000,
                  out_bps: 500_000_000
                }
              ] ++ unrelated

          b == 10 ->
            port1_samples(bucket_ts, 1_000_000_000, 200_000_000) ++ unrelated

          true ->
            port1_samples(bucket_ts, 600_000_000, 150_000_000) ++
              [
                %{
                  timestamp: bucket_ts,
                  port_key: "rtr-2:eth0",
                  in_bps: 400_000_000,
                  out_bps: 100_000_000
                }
              ] ++ unrelated
        end
      end)

    assert {:ok, result} =
             PercentileCalculator.compute(samples,
               calculation_method: "max_in_out_5m",
               commitment_bps: 5_000_000_000,
               member_ports: ["rtr-1:eth0", "rtr-2:eth0"],
               expected_bucket_count: 21
             )

    assert result.observed_bucket_count == 20
    assert result.expected_bucket_count == 21
    assert result.incomplete_bucket_count == 1
    assert result.p95_billable_bps == 1_000_000_000
    assert result.overage_bps == 0
    assert result.headroom_bps == 4_000_000_000
  end

  test "separate inbound and outbound rows average independently without artificial cross-direction zeros" do
    samples = [
      %{timestamp: @base_unix, port_key: "edge-1:xe-0/0/0", in_octets_delta: 37_500_000},
      %{timestamp: @base_unix, port_key: "edge-1:xe-0/0/0", out_octets_delta: 37_500_000}
    ]

    assert {:ok, result} = PercentileCalculator.compute(samples)
    assert result.p95_in_bps == 1_000_000
    assert result.p95_out_bps == 1_000_000
    assert result.total_in_bytes == 37_500_000
    assert result.total_out_bytes == 37_500_000
  end

  test "derives rates from cumulative counters with elapsed time, 32-bit wrap, 64-bit wrap, and reset suppression" do
    # 300s interval with 37_500_000 octet increment => 1_000_000 bps.
    # Followed by a counter reset (large drop without plausible wrap) which must be suppressed.
    samples = [
      %{
        timestamp: @base_unix - 300,
        port_key: "rtr-1:et0",
        in_octets: 1_000_000_000,
        counter_width: 64
      },
      %{
        timestamp: @base_unix,
        port_key: "rtr-1:et0",
        in_octets: 1_037_500_000,
        counter_width: 64
      },
      %{timestamp: @base_unix + 300, port_key: "rtr-1:et0", in_octets: 100, counter_width: 64}
    ]

    assert {:ok, result} =
             PercentileCalculator.compute(samples,
               window_start: @base_dt,
               window_end: DateTime.shift(@base_dt, minute: 10)
             )

    assert result.observed_bucket_count == 1
    assert result.p95_in_bps == 1_000_000

    # 32-bit wrap across 2^32 boundary in 60s: delta = 60_000_000 octets => 1_000_000 octets/s
    wrapped_rate =
      PercentileCalculator.counter_rate(10_000_000, 4_244_967_296, 60, counter_width: 32)

    assert_in_delta wrapped_rate, 1_000_000.0, 0.001

    # 64-bit wrap with producer plausibility ceiling
    wrapped_64 =
      PercentileCalculator.counter_rate(500, 18_446_744_073_709_551_116, 10,
        counter_width: 64,
        max_rate_per_second: 1_000_000.0
      )

    assert_in_delta wrapped_64, 100.0, 0.001

    # Counter reset without plausible wrap returns nil
    assert PercentileCalculator.counter_rate(100, 5_000_000_000, 60, counter_width: 64) == nil

    # 32-bit counter drop across an explicit reset_anchor change MUST be suppressed (even though wrap looks plausible)
    assert PercentileCalculator.counter_rate(10_000, 4_000_000_000, 60,
             counter_width: 32,
             previous_reset_anchor: "boot-1",
             reset_anchor: "boot-2"
           ) == nil

    # Same 32-bit wrap with unchanged reset_anchor is salvaged
    assert is_float(
             PercentileCalculator.counter_rate(10_000, 4_000_000_000, 60,
               counter_width: 32,
               previous_reset_anchor: "boot-1",
               reset_anchor: "boot-1"
             )
           )

    # In-memory counter path suppresses reset_anchor change even across a missed-probe gap (nil anchor in between)
    reboot_samples = [
      %{
        timestamp: @base_unix - 300,
        port_key: "rtr-1:et0",
        in_octets: 3_900_000_000,
        counter_width: 32,
        reset_anchor: "boot-1"
      },
      %{
        timestamp: @base_unix,
        port_key: "rtr-1:et0",
        in_octets: 4_000_000_000,
        counter_width: 32,
        reset_anchor: nil
      },
      %{
        timestamp: @base_unix + 300,
        port_key: "rtr-1:et0",
        in_octets: 10_000,
        counter_width: 32,
        reset_anchor: "boot-2"
      }
    ]

    assert {:ok, reboot_res} =
             PercentileCalculator.compute(reboot_samples,
               window_start: @base_dt,
               window_end: DateTime.shift(@base_dt, minute: 10)
             )

    assert reboot_res.observed_bucket_count == 1
    assert reboot_res.p95_in_bps == round(100_000_000 * 8 / 300)
  end

  test "fractional-second intervals follow one shared millisecond-truncated elapsed contract" do
    # 60.0005s elapsed truncates to 60.000s (matching StarRocks TIMESTAMPDIFF(MILLISECOND, ...) / 1000.0
    # and CNPG FLOOR(EXTRACT(EPOCH FROM ...) * 1000) / 1000.0): 7_500_000 octets / 60.0s * 8 = 1_000_000 bps.
    t0 = ~U[2026-11-01 00:00:00.000000Z]
    t1 = ~U[2026-11-01 00:01:00.000500Z]

    samples = [
      %{timestamp: t0, port_key: "rtr-1:et0", in_octets: 1_000, counter_width: 64},
      %{timestamp: t1, port_key: "rtr-1:et0", in_octets: 7_501_000, counter_width: 64}
    ]

    assert {:ok, res} = PercentileCalculator.compute(samples)
    assert res.p95_in_bps == 1_000_000
  end

  test "preserves fractional rates across buckets before rounding total transfer bytes" do
    # 100 buckets of 0.4 bps => 40 bps * 300s / 8 = 1500 bytes (would be 0 if each bucket rounded to 0 bps first)
    samples =
      for b <- 0..99 do
        %{timestamp: @base_unix + b * 300, port_key: "rtr-1:et0", in_bps: 0.4, out_bps: 0.4}
      end

    assert {:ok, result} = PercentileCalculator.compute(samples)
    assert result.total_in_bytes == 1_500
    assert result.total_out_bytes == 1_500
  end

  test "supports all four canonical directional selection modes and rejects unsupported methods" do
    samples = [
      %{timestamp: @base_unix, port_key: "p1", in_bps: 1_000, out_bps: 3_000},
      %{timestamp: @base_unix + 300, port_key: "p1", in_bps: 2_000, out_bps: 500}
    ]

    assert {:ok, %{p95_billable_bps: 3_000}} =
             PercentileCalculator.compute(samples, calculation_method: "max_in_out_5m")

    assert {:ok, %{p95_billable_bps: 4_000}} =
             PercentileCalculator.compute(samples, calculation_method: "combined_5m")

    assert {:ok, %{p95_billable_bps: 2_000}} =
             PercentileCalculator.compute(samples, calculation_method: "in_only_5m")

    assert {:ok, %{p95_billable_bps: 3_000}} =
             PercentileCalculator.compute(samples, calculation_method: "out_only_5m")

    assert {:error, {:invalid_method, "percentile_approx"}} =
             PercentileCalculator.compute([], calculation_method: "percentile_approx")
  end

  test "rejects malformed timestamps instead of substituting current time" do
    assert {:error, {:invalid_timestamp, "not-a-timestamp"}} =
             PercentileCalculator.compute([
               %{timestamp: "not-a-timestamp", port_key: "p1", in_bps: 1_000}
             ])
  end

  test "normalizes indexed SNMP metric names such as ifHCInOctets::ifindex:7" do
    assert PercentileCalculator.normalize_metric_name("ifHCInOctets::ifindex:7") == "ifHCInOctets"
    assert PercentileCalculator.normalize_metric_name("ifHCOutOctets") == "ifHCOutOctets"
  end

  test "validate_aligned_window and validate_finalizable_window enforce positive 5-minute UTC completed boundaries" do
    start_dt = ~U[2026-11-01 00:00:00Z]
    end_dt = ~U[2026-11-01 01:00:00Z]

    assert :ok = TrafficService.validate_aligned_window(start_dt, end_dt)
    assert :ok = TrafficService.validate_finalizable_window(start_dt, end_dt, end_dt)

    assert {:error, :future_period_window} =
             TrafficService.validate_finalizable_window(
               start_dt,
               end_dt,
               ~U[2026-11-01 00:30:00Z]
             )

    assert {:error, :invalid_period_window} =
             TrafficService.validate_aligned_window(end_dt, start_dt)

    assert {:error, :invalid_period_window} =
             TrafficService.validate_aligned_window(start_dt, start_dt)

    assert {:error, :unaligned_period_window} =
             TrafficService.validate_aligned_window(~U[2026-11-01 00:01:00Z], end_dt)

    assert {:error, :unaligned_period_window} =
             TrafficService.validate_aligned_window(~U[2026-11-01 00:00:00.123456Z], end_dt)
  end

  test "dual_axis_interface_series requires device_uid, propagates errors, and rejects malformed timestamps" do
    start_dt = ~U[2026-11-01 00:00:00Z]
    end_dt = ~U[2026-11-01 01:00:00Z]

    assert {:error, :missing_device_uid} =
             TrafficService.dual_axis_interface_series("ifindex:7", start_dt, end_dt)

    assert {:error, :missing_device_uid} =
             TrafficService.dual_axis_interface_series("ifindex:7", start_dt, end_dt,
               device_uid: "   "
             )

    assert {:error, :db_timeout} =
             TrafficService.dual_axis_interface_series("eth0", start_dt, end_dt,
               device_uid: "rtr-1.example.net",
               backend: :cnpg,
               cnpg_query_fn: fn sql, params ->
                 assert sql =~ "device_id = $1"
                 assert sql =~ "tags->>'interface_uid' = $2"

                 assert sql =~
                          "FLOOR(EXTRACT(EPOCH FROM (timestamp - previous_timestamp)) * 1000)"

                 assert sql =~ "previous_reset_anchor"
                 assert Enum.at(params, 0) == "rtr-1.example.net"
                 assert Enum.at(params, 1) == "eth0"
                 {:error, :db_timeout}
               end
             )

    assert {:error, {:invalid_timestamp, "bad-ts"}} =
             TrafficService.dual_axis_interface_series("eth0", start_dt, end_dt,
               device_uid: "rtr-1.example.net",
               backend: :starrocks,
               starrocks_query_fn: fn _sql ->
                 {:ok, %{rows: [["bad-ts", "ifHCInOctets::ifindex:1", 100.0]]}}
               end
             )

    assert {:ok, result} =
             TrafficService.dual_axis_interface_series("eth0", start_dt, end_dt,
               device_uid: "rtr-1.example.net",
               backend: :starrocks,
               starrocks_query_fn: fn sql ->
                 assert sql =~ "device_id = 'rtr-1.example.net'"
                 assert sql =~ "get_json_string(tags, '$.interface_uid') = 'eth0'"
                 assert sql =~ "previous_reset_anchor"
                 refute sql =~ "LIKE '%eth0%'"

                 {:ok,
                  %{
                    rows: [
                      ["2026-11-01 00:00:00", "ifHCInOctets::ifindex:7", 125_000.0],
                      ["2026-11-01 00:00:00", "ifInErrors::ifindex:7", 0.5]
                    ]
                  }}
               end
             )

    assert result.device_uid == "rtr-1.example.net"
    assert [%{in_bps: 1_000_000, in_errors_per_sec: 0.5}] = result.points
  end

  test "aggregate_backbone aligns per-link Now to the latest common bucket" do
    samples = [
      %{
        timestamp: @base_unix,
        port_key: "core-a:et1",
        in_bps: 1_000_000_000,
        out_bps: 200_000_000
      },
      %{
        timestamp: @base_unix + 300,
        port_key: "core-b:et1",
        in_bps: 2_000_000_000,
        out_bps: 400_000_000
      }
    ]

    agg =
      PercentileCalculator.aggregate_backbone(samples, member_ports: ["core-a:et1", "core-b:et1"])

    link_a = Enum.find(agg.links, &(&1.port_key == "core-a:et1"))
    link_b = Enum.find(agg.links, &(&1.port_key == "core-b:et1"))

    assert link_a.now_in_bps == 0
    assert link_a.now_out_bps == 0
    assert link_b.now_in_bps == 2_000_000_000
    assert link_b.now_out_bps == 400_000_000
    assert agg.combined.now_in_bps == link_a.now_in_bps + link_b.now_in_bps
    assert agg.combined.now_out_bps == link_a.now_out_bps + link_b.now_out_bps
  end

  test "aggregate_backbone returns per-link time series for stacked charts alongside combined summary" do
    samples = [
      %{timestamp: @base_unix, port_key: "core-a:et1", in_bps: 1_000, out_bps: 200},
      %{timestamp: @base_unix, port_key: "core-b:et1", in_bps: 500, out_bps: 100},
      %{timestamp: @base_unix + 300, port_key: "core-a:et1", in_bps: 2_000, out_bps: 400},
      %{timestamp: @base_unix + 300, port_key: "core-b:et1", in_bps: 1_000, out_bps: 200}
    ]

    agg =
      PercentileCalculator.aggregate_backbone(samples, member_ports: ["core-a:et1", "core-b:et1"])

    assert length(agg.links) == 2
    assert Enum.all?(agg.links, fn link -> length(link.series) == 2 end)
    assert agg.combined.now_in_bps == 3_000
    assert agg.combined.max_in_bps == 3_000
    assert agg.combined.avg_in_bps == 2_250
  end

  test "transfer totals weight partial boundary buckets by requested window overlap for combined and per-link series" do
    window_start = ~U[2026-11-01 10:02:00Z]
    window_end = ~U[2026-11-01 10:07:00Z]

    samples = [
      %{
        timestamp: ~U[2026-11-01 10:03:00Z],
        port_key: "core-a:et1",
        in_bps: 6_000_000,
        out_bps: 3_000_000
      },
      %{
        timestamp: ~U[2026-11-01 10:03:00Z],
        port_key: "core-b:et1",
        in_bps: 2_000_000,
        out_bps: 1_000_000
      },
      %{
        timestamp: ~U[2026-11-01 10:06:00Z],
        port_key: "core-a:et1",
        in_bps: 6_000_000,
        out_bps: 3_000_000
      },
      %{
        timestamp: ~U[2026-11-01 10:06:00Z],
        port_key: "core-b:et1",
        in_bps: 2_000_000,
        out_bps: 1_000_000
      }
    ]

    assert {:ok, calc} =
             PercentileCalculator.compute(samples,
               member_ports: ["core-a:et1", "core-b:et1"],
               window_start: window_start,
               window_end: window_end
             )

    assert calc.observed_bucket_count == 2
    assert calc.total_in_bytes == 300_000_000
    assert calc.total_out_bytes == 150_000_000

    agg =
      PercentileCalculator.aggregate_backbone(samples,
        member_ports: ["core-a:et1", "core-b:et1"],
        window_start: window_start,
        window_end: window_end
      )

    assert agg.combined.total_in_bytes == 300_000_000
    assert agg.combined.total_out_bytes == 150_000_000

    link_a = Enum.find(agg.links, &(&1.port_key == "core-a:et1"))
    link_b = Enum.find(agg.links, &(&1.port_key == "core-b:et1"))
    assert link_a.total_in_bytes == 225_000_000
    assert link_a.total_out_bytes == 112_500_000
    assert link_b.total_in_bytes == 75_000_000
    assert link_b.total_out_bytes == 37_500_000
  end

  test "phase_imbalance_pct computes exact 3-phase deviation" do
    assert PercentileCalculator.phase_imbalance_pct([10.0, 10.0, 10.0]) == 0.0
    assert PercentileCalculator.phase_imbalance_pct([10.0, 10.0, 13.0]) == 18.182
    assert PercentileCalculator.phase_imbalance_pct([12.0]) == 0.0
  end

  test "CNPG and StarRocks SQL builders target real timeseries_metrics columns and restrict members" do
    member_ports = [
      %{device_uid: "rtr-1.example.net", interface_uid: "eth1", if_index: 7},
      %{device_uid: "rtr-2.example.net", interface_uid: "eth2", if_index: nil}
    ]

    for method <- PercentileCalculator.valid_methods() do
      cnpg_sql = PercentileCalculator.cnpg_percentile_sql(method)

      sr_sql =
        PercentileCalculator.starrocks_percentile_sql(method,
          member_ports: member_ports,
          lookback_start: DateTime.shift(@base_dt, minute: -15),
          period_start: @base_dt,
          period_end: DateTime.shift(@base_dt, hour: 1)
        )

      assert cnpg_sql =~ "platform.timeseries_metrics"
      assert cnpg_sql =~ "platform.billing_port_members"
      assert cnpg_sql =~ "split_part(tm.metric_name, '::', 1)"
      assert cnpg_sql =~ "percentile_disc(0.95)"
      assert cnpg_sql =~ "previous_reset_anchor"
      assert cnpg_sql =~ "fallback_if_index"
      assert cnpg_sql =~ "NULLIF(TRIM(tm.tags->>'interface_uid'), '') IS NULL"
      assert cnpg_sql =~ "FLOOR(EXTRACT(EPOCH FROM (timestamp - previous_timestamp)) * 1000)"
      refute cnpg_sql =~ "AVG(in_bps)"
      refute cnpg_sql =~ "percentile_cont"
      refute cnpg_sql =~ "percentile_approx"

      assert sr_sql =~ "serviceradar.timeseries_metrics"
      assert sr_sql =~ "split_part(metric_name, '::', 1)"
      assert sr_sql =~ "ROW_NUMBER()"
      assert sr_sql =~ "CEIL(0.95 * bucket_n)"
      assert sr_sql =~ "previous_reset_anchor"
      assert sr_sql =~ "TIMESTAMPDIFF(MILLISECOND, previous_timestamp, `timestamp`) / 1000.0"
      assert sr_sql =~ "NULLIF(TRIM(get_json_string(tags, '$.interface_uid')), '') = 'eth2'"

      assert sr_sql =~
               "NULLIF(TRIM(get_json_string(tags, '$.interface_uid')), '') IS NULL AND if_index = 7"

      refute sr_sql =~ "if_index = 0"
      refute sr_sql =~ "AVG(in_bps)"
      refute sr_sql =~ "percentile_cont"
      refute sr_sql =~ "percentile_approx"
    end
  end

  test "finalize_period rejects unaligned and future windows before querying database" do
    account = %BillingAccount{
      id: Ecto.UUID.generate(),
      name: "Unaligned-Test",
      customer_name: "Example LLC",
      calculation_method: "max_in_out_5m",
      commitment_bps: 1_000_000,
      rate_per_mbps: Decimal.new("1.0"),
      port_members: []
    }

    assert {:error, :unaligned_period_window} =
             TrafficService.finalize_period(
               account,
               ~U[2026-11-01 00:02:00Z],
               ~U[2026-11-01 01:02:00Z],
               now: ~U[2026-12-01 00:00:00Z]
             )

    assert {:error, :future_period_window} =
             TrafficService.finalize_period(
               account,
               ~U[2026-11-01 00:00:00Z],
               ~U[2026-12-01 00:00:00Z],
               now: ~U[2026-11-15 12:00:00Z]
             )
  end

  defp port1_samples(bucket_ts, in_bps, out_bps) do
    for offset <- [0, 60, 120, 180, 240] do
      %{timestamp: bucket_ts + offset, port_key: "rtr-1:eth0", in_bps: in_bps, out_bps: out_bps}
    end
  end
end
