defmodule ServiceRadar.Accounting.PercentileCalculatorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Accounting.PercentileCalculator

  @base_unix 1_735_689_600

  test "spec scenario: 1m and 5m polling, zero-member exclusion, partial bucket, exact ceil(0.95*N)" do
    # 20 observed buckets + 1 zero-member bucket (expected = 21).
    # Buckets 0..18: total summed mean max(in,out) = 1 Gbps (port 1: 600 Mbps x 5 samples, port 2: 400 Mbps x 1 sample).
    # Bucket 10 is partial: port 2 missing -> port 1 supplies 1 Gbps alone.
    # Bucket 19: spike to 10 Gbps (port 1: 6 Gbps, port 2: 4 Gbps).
    # Bucket 20: zero-member bucket (excluded from N).
    samples =
      Enum.flat_map(0..19, fn b ->
        bucket_ts = @base_unix + b * 300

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
              ]

          b == 10 ->
            # Partial bucket: only port 1 reports (5x 1-minute samples at 1 Gbps).
            port1_samples(bucket_ts, 1_000_000_000, 200_000_000)

          true ->
            port1_samples(bucket_ts, 600_000_000, 150_000_000) ++
              [
                %{
                  timestamp: bucket_ts,
                  port_key: "rtr-2:eth0",
                  in_bps: 400_000_000,
                  out_bps: 100_000_000
                }
              ]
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

  test "supports all four canonical directional selection modes" do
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
  end

  test "converts octet deltas to bps over 300-second buckets" do
    # 37_500_000 bytes * 8 / 300s = 1_000_000 bps (1 Mbps)
    samples = [
      %{
        timestamp: @base_unix,
        port_key: "edge-1:xe-0/0/0",
        in_octets_delta: 37_500_000,
        out_octets_delta: 18_750_000
      }
    ]

    assert {:ok, result} = PercentileCalculator.compute(samples)
    assert result.p95_in_bps == 1_000_000
    assert result.p95_out_bps == 500_000
    assert result.total_in_bytes == 37_500_000
    assert result.total_out_bytes == 18_750_000
  end

  test "rejects unsupported calculation methods" do
    assert {:error, {:invalid_method, "percentile_approx"}} =
             PercentileCalculator.compute([], calculation_method: "percentile_approx")
  end

  test "CNPG and StarRocks SQL builders use exact discrete nearest-rank and forbid approximate/continuous" do
    for method <- PercentileCalculator.valid_methods() do
      cnpg_sql = PercentileCalculator.cnpg_percentile_sql(method)
      sr_sql = PercentileCalculator.starrocks_percentile_sql(method)

      assert cnpg_sql =~ "percentile_disc(0.95)"
      refute cnpg_sql =~ "percentile_cont"
      refute cnpg_sql =~ "percentile_approx"

      assert sr_sql =~ "ROW_NUMBER()"
      assert sr_sql =~ "CEIL(0.95 * bucket_n)"
      refute sr_sql =~ "percentile_cont"
      refute sr_sql =~ "percentile_approx"
    end
  end

  test "aggregate_backbone computes per-link and combined Now/Avg/Max/95th/Total" do
    samples = [
      %{timestamp: @base_unix, port_key: "core-a:et1", in_bps: 1_000, out_bps: 200},
      %{timestamp: @base_unix, port_key: "core-b:et1", in_bps: 500, out_bps: 100},
      %{timestamp: @base_unix + 300, port_key: "core-a:et1", in_bps: 2_000, out_bps: 400},
      %{timestamp: @base_unix + 300, port_key: "core-b:et1", in_bps: 1_000, out_bps: 200}
    ]

    agg =
      PercentileCalculator.aggregate_backbone(samples, member_ports: ["core-a:et1", "core-b:et1"])

    assert length(agg.links) == 2
    assert agg.combined.now_in_bps == 3_000
    assert agg.combined.max_in_bps == 3_000
    assert agg.combined.avg_in_bps == 2_250
  end

  test "phase_imbalance_pct computes exact 3-phase deviation" do
    assert PercentileCalculator.phase_imbalance_pct([10.0, 10.0, 10.0]) == 0.0
    assert PercentileCalculator.phase_imbalance_pct([10.0, 10.0, 13.0]) == 18.182
    assert PercentileCalculator.phase_imbalance_pct([12.0]) == 0.0
  end

  defp port1_samples(bucket_ts, in_bps, out_bps) do
    for offset <- [0, 60, 120, 180, 240] do
      %{timestamp: bucket_ts + offset, port_key: "rtr-1:eth0", in_bps: in_bps, out_bps: out_bps}
    end
  end
end
