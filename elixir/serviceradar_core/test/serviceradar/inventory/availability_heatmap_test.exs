defmodule ServiceRadar.Inventory.AvailabilityHeatmapTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.AvailabilityHeatmap

  test "carries forward quiet days and excludes uncovered history from uptime denominator" do
    # 365-day window ending 2026-12-31T23:59:59Z -> covered starts 60 days ago (inclusive)
    as_of = ~U[2026-12-31 23:59:59Z]
    day_0_covered = ~U[2026-11-02 00:00:00Z]
    # Day 30 of the 60 covered days (2026-12-01) has a 54-minute outage (96.25% -> ge_95 band)
    outage_start = ~U[2026-12-01 10:00:00Z]
    outage_end = ~U[2026-12-01 10:54:00Z]

    transitions = [
      %{changed_at: day_0_covered, to_state: "available", from_state: "unknown"},
      %{changed_at: outage_start, to_state: "unavailable", from_state: "available"},
      %{changed_at: outage_end, to_state: "available", from_state: "unavailable"}
    ]

    heatmap =
      AvailabilityHeatmap.build(transitions,
        days: 365,
        as_of: as_of,
        device_uid: "sr:leaf-lon1-01",
        backend: :starrocks
      )

    assert heatmap.backend == :starrocks
    assert heatmap.days == 365
    assert length(heatmap.buckets) == 365
    assert heatmap.covered_days == 60
    assert heatmap.unknown_days == 305
    assert heatmap.total_downtime_seconds == 54 * 60

    outage_bucket = Enum.find(heatmap.buckets, &(&1.date == "2026-12-01"))
    assert outage_bucket.band == "ge_95"
    assert outage_bucket.downtime_seconds == 54 * 60
    assert outage_bucket.covered == true

    quiet_bucket = Enum.find(heatmap.buckets, &(&1.date == "2026-12-30"))
    assert quiet_bucket.band == "100"
    assert quiet_bucket.uptime_pct == 100.0
    assert quiet_bucket.covered == true

    uncovered_bucket = Enum.find(heatmap.buckets, &(&1.date == "2026-06-01"))
    assert uncovered_bucket.band == "unknown"
    assert uncovered_bucket.uptime_pct == nil
    assert uncovered_bucket.covered == false

    # Denominator is strictly the 60 covered days, excluding 305 unknown days.
    assert heatmap.aggregate_uptime_pct > 99.9
    assert heatmap.aggregate_uptime_pct < 100.0
  end

  test "classifies daily uptime bands across Observium-parity thresholds" do
    assert AvailabilityHeatmap.classify_band(nil, 0) == "unknown"
    assert AvailabilityHeatmap.classify_band(100.0, 86_400) == "100"
    assert AvailabilityHeatmap.classify_band(99.95, 86_400) == "ge_99_9"
    assert AvailabilityHeatmap.classify_band(99.5, 86_400) == "ge_99"
    assert AvailabilityHeatmap.classify_band(96.25, 86_400) == "ge_95"
    assert AvailabilityHeatmap.classify_band(94.9, 86_400) == "lt_95"
  end

  test "handles midnight-spanning unavailable intervals accurately across UTC days" do
    as_of = ~U[2026-12-03 23:59:59Z]

    transitions = [
      %{changed_at: ~U[2026-12-01 00:00:00Z], to_state: "available"},
      %{changed_at: ~U[2026-12-02 22:00:00Z], to_state: "unavailable"},
      %{changed_at: ~U[2026-12-03 06:00:00Z], to_state: "available"}
    ]

    heatmap = AvailabilityHeatmap.build(transitions, days: 3, as_of: as_of, backend: :cnpg)

    [day1, day2, day3] = heatmap.buckets
    assert day1.band == "100"
    assert day2.downtime_seconds == 2 * 3600
    assert day2.band == "lt_95"
    assert day3.downtime_seconds == 6 * 3600
    assert day3.band == "lt_95"
  end

  test "ignores caller initial_state and non-canonical state spellings" do
    as_of = ~U[2026-12-03 23:59:59Z]

    transitions = [
      %{changed_at: ~U[2026-12-01 00:00:00Z], to_state: "up"},
      %{changed_at: ~U[2026-12-02 00:00:00Z], to_state: true},
      %{changed_at: ~U[2026-12-03 00:00:00Z], to_state: "down"}
    ]

    heatmap =
      AvailabilityHeatmap.build(transitions,
        days: 3,
        as_of: as_of,
        backend: :cnpg,
        initial_state: "available"
      )

    assert heatmap.covered_days == 0
    assert heatmap.unknown_days == 3
    assert heatmap.aggregate_uptime_pct == nil
    assert Enum.all?(heatmap.buckets, &(&1.band == "unknown"))
  end
end
