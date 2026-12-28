use super::*;

#[test]
fn cusum_drift_reports_the_sustained_level_in_metric_units() {
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 2.0,
        h_confirm_mult: 1.0,
        drift_confirm_window: 10,
        drift_min_effect: 0.5,
        drift_clear_slots: 6,
        drift_adopt_after_samples: 10_000,
        episode_update_interval_secs: 10_000,
        reopen_cooldown_secs: 1,
        drift_residual_clip: 100.0,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    // A shift to 115 with a little jitter: the emitted level must be the mean of
    // the raw values over the run, in metric units, not a sigma reconstruction.
    let mut opened = None;
    for (i, ts) in (31..60u64).enumerate() {
        let v = if i % 2 == 0 { 114.0 } else { 116.0 };
        let tv = engine
            .evaluate_transition("s", v, ts, always_drift_profile())
            .expect("verdict");
        if let Some(drift) = tv.cusum_drift {
            assert_eq!(drift.transition, AnomalyTransition::Open);
            opened = Some(drift);
            break;
        }
    }
    let drift = opened.expect("a sustained shift opens a drift episode");
    assert!(
        (drift.target - 100.0).abs() < 1.5,
        "target is the anchor, got {}",
        drift.target
    );
    assert!(
        (drift.level - 115.0).abs() < 1.0,
        "level must be the mean raw value over the run, got {}",
        drift.level
    );
}

#[test]
fn cusum_anchor_waits_for_a_mature_window_before_arming() {
    // Default arming: the anchor is captured only once the rolling window is full
    // (window_size samples), never on the first min_samples of a cold start.
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 2.0,
        h_confirm_mult: 1.0,
        drift_confirm_window: 10,
        drift_min_effect: 0.5,
        drift_clear_slots: 6,
        drift_adopt_after_samples: 10_000,
        episode_update_interval_secs: 10_000,
        reopen_cooldown_secs: 1,
        drift_residual_clip: 100.0,
        ..EngineConfig::default()
    };
    assert_eq!(drift_anchor_min_samples(&cfg), cfg.window_size);
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    // The same +15 shift that opens a drift within a handful of samples once the
    // anchor is armed must stay silent while the window is still filling.
    for ts in 31..50u64 {
        let tv = engine
            .evaluate_transition("s", 115.0, ts, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "no drift may open before the anchor is armed at window_size samples (ts {ts})"
        );
    }
}

#[test]
fn delayed_pre_reset_readings_cannot_poison_a_rate_across_restart() {
    const SECOND: u64 = 1_000_000_000;
    for width in [32, 64] {
        for delay in [0, 1, 9] {
            for restart in [false, true] {
                let mut engine = DetectorEngine::new(EngineConfig::default());
                assert_eq!(
                    engine.normalize_counter("sample", 900.0, SECOND, "old", width),
                    None
                );
                assert_eq!(
                    engine.normalize_counter("sample", 8.0, 12 * SECOND, "new", width),
                    None
                );
                assert_eq!(
                    engine.normalize_counter("sample", 950.0, (12 - delay) * SECOND, "old", width),
                    None
                );
                if restart {
                    let saved = engine.export_checkpoint();
                    engine = DetectorEngine::new(EngineConfig::default());
                    engine.restore_checkpoint(saved, 13 * SECOND, 30 * SECOND);
                }
                assert_eq!(
                    engine.normalize_counter("sample", 18.0, 14 * SECOND, "new", width),
                    Some(5.0),
                    "width={width}, delay={delay}, restart={restart}"
                );
            }
        }
    }
}

#[test]
fn checkpoint_age_is_bounded_in_both_time_directions() {
    for timestamp in [1, 49, 50, 100, 150, 151, 1000] {
        let mut engine = DetectorEngine::new(EngineConfig::default());
        engine.evaluate("gauge", 8.0, timestamp, SeriesProfile::default());
        engine.normalize_counter("counter", 8.0, timestamp, "boot", 64);
        let mut restored = DetectorEngine::new(EngineConfig::default());
        let count = restored.restore_checkpoint(engine.export_checkpoint(), 100, 50);
        let valid = (50..=150).contains(&timestamp);
        assert_eq!(count, usize::from(valid), "timestamp={timestamp}");
        assert_eq!(
            restored
                .normalize_counter("counter", 10.0, 2000, "boot", 64)
                .is_some(),
            valid,
            "timestamp={timestamp}"
        );
    }
}
