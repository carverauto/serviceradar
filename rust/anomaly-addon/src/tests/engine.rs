// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Crate-internal tests for the edge detector engine: rolling/seasonal scoring,
//! counter rate normalization, episode lifecycle transitions, the saturation
//! profiles, the CUSUM drift detector, and checkpoint round-trips.

use std::collections::HashMap;

use addon_sdk::metric_pb::{Metric, MetricPoint, MetricResource};
use serviceradar_anomaly_core::{HOURS_PER_WEEK, SaturationGate, SeasonalBucket};

use crate::engine::*;
use crate::verdict::{cusum_drift_record, verdict_record};
use serviceradar_anomaly_engine::identity::{metric_class, seasonal_series_key, series_key_for};
use serviceradar_anomaly_engine::metrics_classify::counter_series_profile;

/// The disk saturation profile the add-on assigns to a `sysmon.disk` series:
/// 1-point std floor, 5% CV floor, directional gate above 80%. Kept in the
/// test so the fidelity behavior is pinned even if the add-on defaults move.
fn disk_profile() -> SeriesProfile {
    SeriesProfile {
        min_std_floor: 1.0,
        min_cv: 0.05,
        saturation_gate: Some(SaturationGate {
            directional: true,
            min_value: 80.0,
        }),
        evaluation_interval_ns: None,
        ..SeriesProfile::default()
    }
}

fn cpu_profile() -> SeriesProfile {
    SeriesProfile {
        min_std_floor: 5.0,
        min_cv: 0.10,
        saturation_gate: Some(SaturationGate {
            directional: true,
            min_value: 85.0,
        }),
        evaluation_interval_ns: Some(30 * 1_000_000_000),
        ..SeriesProfile::default()
    }
}

fn always_drift_profile() -> SeriesProfile {
    SeriesProfile {
        drift_mode: DriftMode::Always,
        ..SeriesProfile::default()
    }
}

fn seasonal_only_drift_profile() -> SeriesProfile {
    SeriesProfile {
        drift_mode: DriftMode::DeseasonalizedOnly,
        ..SeriesProfile::default()
    }
}

fn flat_cfg() -> EngineConfig {
    EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        ..EngineConfig::default()
    }
}

/// A detector with CUSUM enabled but otherwise default thresholds. `min_samples`
/// is 30 so the rolling baseline (and the frozen CUSUM anchor) warm on a tight
/// stationary window before any drift ramp begins.
fn cusum_cfg() -> EngineConfig {
    EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 10,
        drift_min_effect: 0.5,
        ..EngineConfig::default()
    }
}

/// Warm a tight, stationary baseline (std ~1) so the CUSUM anchor freezes at
/// roughly (100, 1). Asserts the stationary warmup never drifts.
fn warm_stationary(engine: &mut DetectorEngine) {
    for ts in 0..30u64 {
        let v = 100.0 + if ts % 2 == 0 { 1.0 } else { -1.0 };
        let tv = engine
            .evaluate_transition("s", v, ts, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "a stationary warmup must not raise a drift"
        );
        assert_eq!(tv.transition, AnomalyTransition::None);
    }
}

fn diurnal_10x_value(observed_at_unix_nano: u64) -> f64 {
    let seconds_of_day = (observed_at_unix_nano / 1_000_000_000) % 86_400;
    let phase = 2.0 * std::f64::consts::PI * (seconds_of_day as f64 / 86_400.0);
    10.0 + 90.0 * ((1.0 - phase.cos()) / 2.0)
}

fn diurnal_hour_of_week_profile(scale: f64) -> SeasonalProfile {
    SeasonalProfile::from_buckets((0..HOURS_PER_WEEK).map(|how| {
        let hod = how % 24;
        let midpoint_ns = ((hod as u64 * 3_600) + 1_800) * 1_000_000_000;
        (
            how,
            SeasonalBucket {
                center: diurnal_10x_value(midpoint_ns),
                scale,
                sample_count: 8,
            },
        )
    }))
}

#[test]
fn flat_baseline_then_spike_breaches() {
    let mut engine = DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 10,
        ..EngineConfig::default()
    });

    // Warm a steady baseline with slight noise so stddev > 0.
    for i in 0..30 {
        let v = 100.0 + if i % 2 == 0 { 0.5 } else { -0.5 };
        let verdict = engine
            .evaluate("s1", v, i as u64, SeriesProfile::default())
            .expect("verdict");
        assert!(
            !verdict.anomalous,
            "steady samples must not confirm anomaly"
        );
    }

    // A large spike must breach.
    let verdict = engine
        .evaluate("s1", 10_000.0, 999, SeriesProfile::default())
        .expect("verdict");
    assert!(verdict.breached, "a 100x spike must breach the baseline");
}

#[test]
fn engine_score_matches_anomaly_core_robust_score() {
    // Parity: the edge engine's verdict score must equal anomaly-core's robust
    // median/MAD score over the same window — i.e. edge math == central math,
    // since both call the one shared detector crate.
    use serviceradar_anomaly_core::{RobustStats, robust_score};

    let mut engine = DetectorEngine::new(EngineConfig {
        window_size: 100,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 10,
        ..EngineConfig::default()
    });
    let baseline: Vec<f64> = (0..40).map(|i| 50.0 + (i % 5) as f64).collect();
    for (i, &v) in baseline.iter().enumerate() {
        engine.evaluate("s", v, i as u64, SeriesProfile::default());
    }

    let probe = 80.0;
    let verdict = engine
        .evaluate("s", probe, 999, SeriesProfile::default())
        .expect("verdict");

    // The window at probe time is the 40 clean baseline samples; the rolling
    // signal (the only enabled one) scores via anomaly-core's robust_score. The
    // default profile applies no floors (0.0/0.0), so the edge engine and the
    // bare 5-arg robust_score must produce the identical score.
    let expected = robust_score(probe, RobustStats::from_values(&baseline), 3.0, 0.0, 0.0);
    assert!(
        (verdict.score - expected).abs() < 1e-6,
        "edge score {} must equal anomaly-core robust_score {expected}",
        verdict.score
    );
}

#[test]
fn counter_normalize_warmup_then_rate() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    // First reading is warmup: stored, no rate yet.
    assert_eq!(
        engine.normalize_counter("c", 1_000.0, 0, "boot-1", 64),
        None
    );
    // +1000 over 1s -> 1000/s.
    let rate = engine
        .normalize_counter("c", 2_000.0, 1_000_000_000, "boot-1", 64)
        .expect("rate");
    assert!((rate - 1_000.0).abs() < 1e-9, "rate was {rate}");
}

#[test]
fn counter_reset_lineage_change_drops_then_resumes() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    engine.normalize_counter("c", 5_000.0, 0, "boot-1", 64);
    // Different reset anchor = counter restarted; no rate across the reset.
    assert_eq!(
        engine.normalize_counter("c", 10.0, 1_000_000_000, "boot-2", 64),
        None
    );
    // Normal rate resumes on the new lineage.
    let rate = engine
        .normalize_counter("c", 110.0, 2_000_000_000, "boot-2", 64)
        .expect("rate");
    assert!((rate - 100.0).abs() < 1e-9, "rate was {rate}");
}

#[test]
fn empty_anchor_does_not_clobber_known_reset_lineage() {
    // An empty (unknown) anchor must not wipe the stored anchor, else a later
    // genuine anchor change is missed and a rate is wrongly computed across a
    // reset (the "a" -> "" -> "b" flip).
    let mut engine = DetectorEngine::new(EngineConfig::default());
    engine.normalize_counter("c", 1_000.0, 1_000_000_000, "a", 64); // warmup, anchor "a"
    // An empty-anchor reading rates normally but must PRESERVE the stored "a".
    let rate = engine
        .normalize_counter("c", 2_000.0, 2_000_000_000, "", 64)
        .expect("rate");
    assert!((rate - 1_000.0).abs() < 1e-9, "rate was {rate}");
    // A genuine new lineage "b" is now detected as a reset (drop, re-baseline),
    // because the stored anchor is still "a", not the wiped "".
    assert_eq!(
        engine.normalize_counter("c", 3_000.0, 3_000_000_000, "b", 64),
        None
    );
}

#[test]
fn counter_non_monotonic_time_keeps_baseline() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    engine.normalize_counter("c", 1_000.0, 2_000_000_000, "b", 64);
    // Out-of-order (earlier) reading is dropped WITHOUT advancing state...
    assert_eq!(
        engine.normalize_counter("c", 5_000.0, 1_000_000_000, "b", 64),
        None
    );
    // ...so a later reading rates against the original t=2s / 1000 baseline.
    let rate = engine
        .normalize_counter("c", 4_000.0, 3_000_000_000, "b", 64)
        .expect("rate");
    assert!((rate - 3_000.0).abs() < 1e-9, "rate was {rate}");
}

#[test]
fn counter_future_timestamp_does_not_brick_series() {
    // A single point carrying a bad far-future timestamp must not permanently
    // stall the series. Before the fix, the future ts became the baseline and
    // every later real reading was dropped as "non-monotonic" forever (and the
    // future ts was immune to eviction + survived the checkpoint).
    let mut engine = DetectorEngine::new(EngineConfig::default());
    // Warmup at t = 1s.
    engine.normalize_counter("c", 1_000.0, 1_000_000_000, "b", 64);
    // A point dated ~100h in the future stores as the baseline (over-long gap).
    let far_future = 360_000_000_000_000; // 100h in ns
    assert_eq!(
        engine.normalize_counter("c", 2_000.0, far_future, "b", 64),
        None
    );
    // A real reading at t = 2s is more than COUNTER_MAX_GAP_NS behind the poisoned
    // future baseline, so it re-anchors instead of being dropped forever.
    assert_eq!(
        engine.normalize_counter("c", 3_000.0, 2_000_000_000, "b", 64),
        None
    );
    // Recovery: the next real reading rates against the re-anchored t=2s / 3000
    // baseline. (Without the fix this is still "older" than 100h → None forever.)
    let rate = engine
        .normalize_counter("c", 4_000.0, 3_000_000_000, "b", 64)
        .expect("series should recover, not stay bricked behind the future ts");
    assert!((rate - 1_000.0).abs() < 1e-9, "rate was {rate}");
}

#[test]
fn counter64_decrease_drops_but_advances_state() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    engine.normalize_counter("c", 5_000.0, 0, "b", 64);
    // A 64-bit decrease is not a wrap -> drop the interval...
    assert_eq!(
        engine.normalize_counter("c", 1_000.0, 1_000_000_000, "b", 64),
        None
    );
    // ...but state advanced to 1000, so the next increase rates from there.
    let rate = engine
        .normalize_counter("c", 2_000.0, 2_000_000_000, "b", 64)
        .expect("rate");
    assert!((rate - 1_000.0).abs() < 1e-9, "rate was {rate}");
}

#[test]
fn counter32_wrap_is_salvaged() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    let near_max = COUNTER32_MODULUS - 100.0;
    engine.normalize_counter("c", near_max, 0, "b", 32);
    // Wraps to 50 one second later: delta = 2^32 - near_max + 50 = 150.
    let rate = engine
        .normalize_counter("c", 50.0, 1_000_000_000, "b", 32)
        .expect("rate");
    assert!((rate - 150.0).abs() < 1e-9, "rate was {rate}");
}

#[test]
fn counter32_wrap_drops_when_max_rate_rules_it_out() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    let near_max = COUNTER32_MODULUS - 100.0;
    engine.normalize_counter("c", near_max, 0, "b", 32);
    // The wrapped delta would be 150/s, above the per-sample physical max.
    assert_eq!(
        engine.normalize_counter_with_max_rate("c", 50.0, 1_000_000_000, "b", 32, Some(100.0),),
        None
    );
    // State still advances to the dropped point, so the next increase rates
    // from 50 rather than repeatedly re-evaluating the same wrap.
    let rate = engine
        .normalize_counter("c", 75.0, 2_000_000_000, "b", 32)
        .expect("rate");
    assert!((rate - 25.0).abs() < 1e-9, "rate was {rate}");
}

#[test]
fn counter_increase_drops_when_max_rate_rules_it_out() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    engine.normalize_counter("c", 1_000.0, 0, "b", 64);

    assert_eq!(
        engine.normalize_counter_with_max_rate("c", 10_000.0, 1_000_000_000, "b", 64, Some(100.0),),
        None
    );

    // State still advances to the dropped point, so the next plausible
    // increase rates from 10000 rather than repeatedly scoring the jump.
    let rate = engine
        .normalize_counter_with_max_rate("c", 10_100.0, 2_000_000_000, "b", 64, Some(100.0))
        .expect("rate");
    assert!((rate - 100.0).abs() < 1e-9, "rate was {rate}");
}

#[test]
fn plausible_counter_delta_rejects_non_positive_elapsed() {
    assert_eq!(plausible_counter_delta(100.0, 0.0, None), None);
    assert_eq!(plausible_counter_delta(100.0, -1.0, None), None);
    assert_eq!(plausible_counter_delta(100.0, 0.0, Some(1_000.0)), None);
    assert_eq!(plausible_counter_delta(100.0, -1.0, Some(1_000.0)), None);
}

#[test]
fn unknown_width_decrease_drops() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    engine.normalize_counter("c", 5_000.0, 0, "b", 0);
    assert_eq!(
        engine.normalize_counter_with_max_rate(
            "c",
            1_000.0,
            1_000_000_000,
            "b",
            0,
            Some(COUNTER32_MODULUS),
        ),
        None
    );
}

#[test]
fn counter_drop_counts_track_reason_totals() {
    let mut engine = DetectorEngine::new(EngineConfig::default());

    assert_eq!(engine.normalize_counter("invalid", -1.0, 0, "a", 64), None);
    engine.normalize_counter("c", 1_000.0, 1_000_000_000, "a", 64);
    engine.normalize_counter("c", 10.0, 2_000_000_000, "b", 64);
    engine.normalize_counter("c", 20.0, 1_500_000_000, "b", 64);
    engine.normalize_counter("c", 30.0, 7_203_000_000_000, "b", 64);
    engine.normalize_counter("c", 1.0, 7_204_000_000_000, "b", 64);

    let counts = engine.counter_drop_counts;
    assert_eq!(counts.invalid_sample, 1);
    assert_eq!(counts.warmup, 1);
    assert_eq!(counts.reset_lineage, 1);
    assert_eq!(counts.non_monotonic_time, 1);
    assert_eq!(counts.gap, 1);
    assert_eq!(counts.implausible_delta, 1);
    assert_eq!(counts.total(), 6);
}

#[test]
fn counter_gap_too_large_drops() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    engine.normalize_counter("c", 1_000.0, 0, "b", 64);
    let three_hours = 3 * 60 * 60 * 1_000_000_000_u64;
    assert_eq!(
        engine.normalize_counter("c", 9_999.0, three_hours, "b", 64),
        None
    );
}

#[test]
fn checkpoint_round_trip_rewarms_baseline_and_counter() {
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 100,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg.clone());
    for i in 0..30 {
        let v = 100.0 + if i % 2 == 0 { 0.5 } else { -0.5 };
        engine.evaluate("s1", v, i as u64, SeriesProfile::default());
    }
    // Prime a counter series too.
    engine.normalize_counter("c1", 1_000.0, 10, "boot", 64);

    let checkpoint = engine.export_checkpoint();

    // A fresh engine reseeded from the checkpoint (nothing stale: huge max_age).
    let mut restored = DetectorEngine::new(cfg);
    let n = restored.restore_checkpoint(checkpoint, 100, u64::MAX);
    assert_eq!(n, 1);
    assert_eq!(restored.series_count(), 1);

    // The reseeded baseline scores a spike immediately — no re-warm storm.
    let verdict = restored
        .evaluate("s1", 10_000.0, 999, SeriesProfile::default())
        .expect("verdict");
    assert!(verdict.breached, "reseeded baseline must score a spike");

    // The counter state survived: the next reading rates (it is not warmup).
    let rate = restored.normalize_counter("c1", 2_000.0, 1_000_000_010, "boot", 64);
    assert!(
        rate.is_some(),
        "counter state should re-warm, not re-warmup"
    );
}

#[test]
fn checkpoint_skips_stale_series() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    engine.evaluate("old", 5.0, 0, SeriesProfile::default());
    engine.evaluate("old", 6.0, 1, SeriesProfile::default());
    let checkpoint = engine.export_checkpoint();

    // `now` far ahead with a small max_age: the series is stale and skipped.
    let mut restored = DetectorEngine::new(EngineConfig::default());
    let n = restored.restore_checkpoint(checkpoint, 1_000_000_000_000, 1_000);
    assert_eq!(n, 0);
    assert_eq!(restored.series_count(), 0);
}

mod capacity;
mod checkpoints;
mod cusum;
mod drift_lifecycle;
mod restart;
mod seasonality;
mod traffic;
mod transitions;
