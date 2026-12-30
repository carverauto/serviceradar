use super::*;

#[test]
fn restore_checkpoint_caps_counter_state() {
    let checkpoint = EngineCheckpoint {
        series: Vec::new(),
        counters: vec![
            CounterCheckpoint {
                series_key: "c1".to_string(),
                value: 1_000.0,
                timestamp: 1,
                reset_anchor: "boot".to_string(),
            },
            CounterCheckpoint {
                series_key: "c2".to_string(),
                value: 2_000.0,
                timestamp: 2,
                reset_anchor: "boot".to_string(),
            },
            CounterCheckpoint {
                series_key: "c3".to_string(),
                value: 3_000.0,
                timestamp: 3,
                reset_anchor: "boot".to_string(),
            },
        ],
    };
    let mut restored = DetectorEngine::new(EngineConfig {
        max_series: 2,
        ..EngineConfig::default()
    });

    assert_eq!(restored.restore_checkpoint(checkpoint, 4, u64::MAX), 0);
    assert_eq!(restored.counter_count(), 2);
    let restored_counters = restored.export_checkpoint().counters;
    assert!(!restored_counters.iter().any(|c| c.series_key == "c1"));
    assert!(restored_counters.iter().any(|c| c.series_key == "c2"));
    assert!(restored_counters.iter().any(|c| c.series_key == "c3"));
}

#[test]
fn restore_checkpoint_caps_series_state_by_freshness() {
    let checkpoint = EngineCheckpoint {
        series: vec![
            SeriesCheckpoint {
                series_key: "oldest".to_string(),
                window_tail: vec![1.0],
                consecutive_anomalous: 0,
                consecutive_clean: 0,
                active_anomalous: false,
                pending_episode_started_at_unix_nano: None,
                pending_episode_peak_value: None,
                pending_episode_peak_at_unix_nano: None,
                active_episode_started_at_unix_nano: None,
                active_episode_peak_value: None,
                active_episode_peak_at_unix_nano: None,
                raw_tail: Vec::new(),
                spike_active_samples: 0,
                spike_last_emitted_at_unix_nano: None,
                spike_last_cleared_at_unix_nano: None,
                spike_last_episode_started_at_unix_nano: None,
                spike_reopen_count: 0,
                aggregation_slot_start_unix_nano: None,
                aggregation_slot_value: None,
                aggregation_slot_peak_at_unix_nano: None,
                cusum_anchor_mean: None,
                cusum_anchor_scale: None,
                cusum_anchor_captured_at_unix_nano: None,
                cusum_pos: None,
                cusum_neg: None,
                cusum_run_samples: 0,
                cusum_run_residual_sum: 0.0,
                cusum_run_value_sum: 0.0,
                cusum_pending_direction: None,
                cusum_pending_samples: 0,
                drift_active: false,
                drift_active_direction: None,
                drift_episode_started_at_unix_nano: None,
                drift_episode_peak_value: None,
                drift_episode_peak_at_unix_nano: None,
                drift_episode_peak_shift: 0.0,
                drift_peak_severity_band: 0,
                drift_active_samples: 0,
                drift_clear_samples: 0,
                drift_active_residual_sum: 0.0,
                drift_active_value_sum: 0.0,
                drift_last_emitted_at_unix_nano: None,
                drift_last_cleared_at_unix_nano: None,
                drift_last_episode_started_at_unix_nano: None,
                drift_reopen_count: 0,
                last_non_clear_emitted_at_unix_nano: None,
                last_observed_at_unix_nano: 1,
            },
            SeriesCheckpoint {
                series_key: "freshest".to_string(),
                window_tail: vec![3.0],
                consecutive_anomalous: 0,
                consecutive_clean: 0,
                active_anomalous: false,
                pending_episode_started_at_unix_nano: None,
                pending_episode_peak_value: None,
                pending_episode_peak_at_unix_nano: None,
                active_episode_started_at_unix_nano: None,
                active_episode_peak_value: None,
                active_episode_peak_at_unix_nano: None,
                raw_tail: Vec::new(),
                spike_active_samples: 0,
                spike_last_emitted_at_unix_nano: None,
                spike_last_cleared_at_unix_nano: None,
                spike_last_episode_started_at_unix_nano: None,
                spike_reopen_count: 0,
                aggregation_slot_start_unix_nano: None,
                aggregation_slot_value: None,
                aggregation_slot_peak_at_unix_nano: None,
                cusum_anchor_mean: None,
                cusum_anchor_scale: None,
                cusum_anchor_captured_at_unix_nano: None,
                cusum_pos: None,
                cusum_neg: None,
                cusum_run_samples: 0,
                cusum_run_residual_sum: 0.0,
                cusum_run_value_sum: 0.0,
                cusum_pending_direction: None,
                cusum_pending_samples: 0,
                drift_active: false,
                drift_active_direction: None,
                drift_episode_started_at_unix_nano: None,
                drift_episode_peak_value: None,
                drift_episode_peak_at_unix_nano: None,
                drift_episode_peak_shift: 0.0,
                drift_peak_severity_band: 0,
                drift_active_samples: 0,
                drift_clear_samples: 0,
                drift_active_residual_sum: 0.0,
                drift_active_value_sum: 0.0,
                drift_last_emitted_at_unix_nano: None,
                drift_last_cleared_at_unix_nano: None,
                drift_last_episode_started_at_unix_nano: None,
                drift_reopen_count: 0,
                last_non_clear_emitted_at_unix_nano: None,
                last_observed_at_unix_nano: 3,
            },
            SeriesCheckpoint {
                series_key: "middle".to_string(),
                window_tail: vec![2.0],
                consecutive_anomalous: 0,
                consecutive_clean: 0,
                active_anomalous: false,
                pending_episode_started_at_unix_nano: None,
                pending_episode_peak_value: None,
                pending_episode_peak_at_unix_nano: None,
                active_episode_started_at_unix_nano: None,
                active_episode_peak_value: None,
                active_episode_peak_at_unix_nano: None,
                raw_tail: Vec::new(),
                spike_active_samples: 0,
                spike_last_emitted_at_unix_nano: None,
                spike_last_cleared_at_unix_nano: None,
                spike_last_episode_started_at_unix_nano: None,
                spike_reopen_count: 0,
                aggregation_slot_start_unix_nano: None,
                aggregation_slot_value: None,
                aggregation_slot_peak_at_unix_nano: None,
                cusum_anchor_mean: None,
                cusum_anchor_scale: None,
                cusum_anchor_captured_at_unix_nano: None,
                cusum_pos: None,
                cusum_neg: None,
                cusum_run_samples: 0,
                cusum_run_residual_sum: 0.0,
                cusum_run_value_sum: 0.0,
                cusum_pending_direction: None,
                cusum_pending_samples: 0,
                drift_active: false,
                drift_active_direction: None,
                drift_episode_started_at_unix_nano: None,
                drift_episode_peak_value: None,
                drift_episode_peak_at_unix_nano: None,
                drift_episode_peak_shift: 0.0,
                drift_peak_severity_band: 0,
                drift_active_samples: 0,
                drift_clear_samples: 0,
                drift_active_residual_sum: 0.0,
                drift_active_value_sum: 0.0,
                drift_last_emitted_at_unix_nano: None,
                drift_last_cleared_at_unix_nano: None,
                drift_last_episode_started_at_unix_nano: None,
                drift_reopen_count: 0,
                last_non_clear_emitted_at_unix_nano: None,
                last_observed_at_unix_nano: 2,
            },
        ],
        counters: Vec::new(),
    };
    let mut restored = DetectorEngine::new(EngineConfig {
        max_series: 2,
        ..EngineConfig::default()
    });

    assert_eq!(restored.restore_checkpoint(checkpoint, 4, u64::MAX), 2);
    assert_eq!(restored.series_count(), 2);
    let restored_series = restored.export_checkpoint().series;
    assert!(!restored_series.iter().any(|s| s.series_key == "oldest"));
    assert!(restored_series.iter().any(|s| s.series_key == "middle"));
    assert!(restored_series.iter().any(|s| s.series_key == "freshest"));
}

#[test]
fn stale_state_eviction_reclaims_capacity_for_fresh_series_and_counter() {
    let mut engine = DetectorEngine::new(EngineConfig {
        max_series: 1,
        ..EngineConfig::default()
    });
    assert!(
        engine
            .evaluate("old-series", 1.0, 0, SeriesProfile::default())
            .is_some()
    );
    assert_eq!(
        engine.normalize_counter("old-counter", 1_000.0, 0, "boot", 64),
        None
    );
    assert_eq!(engine.series_count(), 1);
    assert_eq!(engine.counter_count(), 1);

    let fresh_ts = STATE_EVICTION_MAX_AGE_NS + 1;
    assert!(
        engine
            .evaluate("fresh-series", 2.0, fresh_ts, SeriesProfile::default())
            .is_some(),
        "stale detector state should be evicted before dropping a fresh series"
    );
    assert_eq!(engine.series_count(), 1);
    assert_eq!(engine.counter_count(), 0);

    assert_eq!(
        engine.normalize_counter("fresh-counter", 2_000.0, fresh_ts, "boot", 64),
        None,
        "first fresh counter reading should be admitted as warmup"
    );
    assert_eq!(engine.counter_count(), 1);
    assert_eq!(engine.dropped_at_capacity, 0);
}

#[test]
fn benign_disk_jitter_never_breaches() {
    // Live false-fire: disk used_percent hovering at ~1.36% with ~0.01 jitter.
    // The std floor tames the denominator AND the saturation gate's 80% floor
    // suppresses any breach at this benign level. No sample may breach.
    let mut engine = DetectorEngine::new(flat_cfg());
    for i in 0..40 {
        let v = 1.36 + if i % 2 == 0 { 0.01 } else { -0.01 };
        let verdict = engine
            .evaluate("disk", v, i as u64, disk_profile())
            .expect("verdict");
        assert!(
            !verdict.breached,
            "benign disk jitter at sample {i} must never breach (got score {})",
            verdict.score
        );
    }
    // Even a sharp *relative* jump that is still absolutely benign (1.36% ->
    // 5%) is suppressed by the 80% absolute floor.
    let verdict = engine
        .evaluate("disk", 5.0, 100, disk_profile())
        .expect("verdict");
    assert!(
        !verdict.breached,
        "a still-benign 5% disk must not breach (absolute floor), score {}",
        verdict.score
    );
}

#[test]
fn benign_memory_and_percore_cpu_never_breach() {
    // Memory ~6.4% and a CPU core briefly at 18%: both benign, both below
    // their absolute floors. Neither may breach.
    let mut mem_engine = DetectorEngine::new(flat_cfg());
    let mem_profile = disk_profile(); // same shape (80% floor) as memory
    for i in 0..40 {
        let v = 6.4 + if i % 2 == 0 { 0.05 } else { -0.05 };
        assert!(
            !mem_engine
                .evaluate("mem", v, i as u64, mem_profile)
                .expect("verdict")
                .breached,
            "benign memory must not breach"
        );
    }

    let mut cpu_engine = DetectorEngine::new(flat_cfg());
    // Warm a low core, then a brief jump to 18% — well under the 85% floor.
    for i in 0..40 {
        let v = 4.0 + if i % 2 == 0 { 1.0 } else { -1.0 };
        cpu_engine.evaluate("core0", v, i as u64, cpu_profile());
    }
    let verdict = cpu_engine
        .evaluate("core0", 18.0, 100, cpu_profile())
        .expect("verdict");
    assert!(
        !verdict.breached,
        "a core briefly at 18% must not page (absolute floor), score {}",
        verdict.score
    );
}

#[test]
fn disk_rising_to_saturation_still_breaches() {
    // No false negative: a disk genuinely climbing toward full clears both the
    // std floor and the 80% absolute floor, and the move is upward, so the
    // directional gate lets it breach.
    let mut engine = DetectorEngine::new(flat_cfg());
    for i in 0..40 {
        let v = 40.0 + if i % 2 == 0 { 0.5 } else { -0.5 };
        engine.evaluate("disk", v, i as u64, disk_profile());
    }
    let verdict = engine
        .evaluate("disk", 95.0, 100, disk_profile())
        .expect("verdict");
    assert!(
        verdict.breached,
        "a disk climbing to 95% must still breach, score {}",
        verdict.score
    );
}

#[test]
fn gauge_downward_excursion_is_suppressed_but_upward_fires() {
    // Directional gate: from a steady high level, a large *drop* never breaches
    // (utilization easing is not an incident), while a large *rise* toward the
    // ceiling does. Both excursions are large-z; only direction differs.
    let mut down = DetectorEngine::new(flat_cfg());
    for i in 0..40 {
        let v = 92.0 + if i % 2 == 0 { 0.5 } else { -0.5 };
        down.evaluate("disk", v, i as u64, disk_profile());
    }
    // Drop to 75% then back is suppressed; even 82% (above the 80% floor, so
    // the *direction* gate is what blocks it) downward => suppressed.
    let drop = down.evaluate("disk", 82.0, 100, disk_profile()).expect("v");
    assert!(
        !drop.breached,
        "a downward disk move must not breach (directional), score {}",
        drop.score
    );

    // Upward from a lower, tight baseline to the ceiling clears the floored
    // denominator and the direction gate.
    let mut up = DetectorEngine::new(flat_cfg());
    for i in 0..40 {
        let v = 85.0 + if i % 2 == 0 { 0.2 } else { -0.2 };
        up.evaluate("disk", v, i as u64, disk_profile());
    }
    let rise = up.evaluate("disk", 100.0, 100, disk_profile()).expect("v");
    assert!(
        rise.breached,
        "an upward disk move toward full must breach, score {}",
        rise.score
    );
}

#[test]
fn counter_series_stays_purely_z_based() {
    // A rate-normalized counter / interface series uses the DEFAULT profile
    // (no gate, no floors). A real z-spike — in EITHER direction and at ANY
    // magnitude — must still breach: the saturation gate must not touch it.
    let mut engine = DetectorEngine::new(flat_cfg());
    for i in 0..40 {
        let v = 100.0 + if i % 2 == 0 { 1.0 } else { -1.0 };
        engine.evaluate("rate", v, i as u64, SeriesProfile::default());
    }
    // A flood (10x) on a low-magnitude rate (no absolute ceiling) breaches.
    let verdict = engine
        .evaluate("rate", 1_000.0, 100, SeriesProfile::default())
        .expect("verdict");
    assert!(
        verdict.breached,
        "a real rate flood must still breach a counter series, score {}",
        verdict.score
    );
}

#[test]
fn std_floor_suppresses_wiggle_but_not_a_real_spike() {
    // A near-constant non-gauge series (default profile carries no floor) would
    // over-fire, so this exercises the floor via a global override: a tiny
    // wiggle is tamed, but a genuinely large spike on the SAME series still
    // breaches (the floor lifts the denominator, it does not cap the score).
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        min_std_floor: Some(1.0),
        min_cv: Some(0.05),
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    // Near-constant ~50.0 with sub-0.05 jitter -> tiny nonzero stddev.
    for i in 0..40 {
        let v = 50.0 + if i % 2 == 0 { 0.02 } else { -0.02 };
        let verdict = engine
            .evaluate("flat", v, i as u64, SeriesProfile::default())
            .expect("verdict");
        assert!(
            !verdict.breached,
            "a sub-floor wiggle must not breach (sample {i}), score {}",
            verdict.score
        );
    }
    // A genuine 50 -> 200 spike still clears the floored denominator.
    let verdict = engine
        .evaluate("flat", 200.0, 100, SeriesProfile::default())
        .expect("verdict");
    assert!(
        verdict.breached,
        "a real spike must still breach despite the floor, score {}",
        verdict.score
    );
}
