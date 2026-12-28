use super::*;

#[test]
fn harness_checkpointless_restart_storm_is_silent_with_baseline_and_bounded_without() {
    const SLOT_NS: u64 = 30 * 1_000_000_000;
    const SLOTS_PER_DAY: u64 = 24 * 60 * 2;
    const RESTARTS_PER_DAY: u64 = 4;
    const SEGMENT_SLOTS: u64 = SLOTS_PER_DAY / RESTARTS_PER_DAY;

    let cfg = EngineConfig {
        window_size: 240,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 8.0,
        h_confirm_mult: 1.0,
        drift_confirm_window: 300,
        drift_min_effect: 1.0,
        drift_clear_slots: 30,
        drift_adopt_after_samples: 600,
        episode_update_interval_secs: 1_000_000,
        reopen_cooldown_secs: 600,
        anchor_max_age_secs: 1_000_000,
        ..EngineConfig::default()
    };
    let seasonal_profile = SeriesProfile {
        drift_mode: DriftMode::DeseasonalizedOnly,
        ..SeriesProfile::default()
    };

    for restart in 0..RESTARTS_PER_DAY {
        let mut engine = DetectorEngine::new(cfg.clone());
        engine.set_seasonal_baselines(HashMap::from([(
            "diurnal".to_string(),
            diurnal_hour_of_week_profile(12.0),
        )]));

        for offset in 0..SEGMENT_SLOTS {
            let slot = restart * SEGMENT_SLOTS + offset;
            let ts = slot * SLOT_NS;
            let tv = engine
                .evaluate_transition_with_seasonal_key(
                    "diurnal",
                    "diurnal",
                    diurnal_10x_value(ts),
                    ts,
                    seasonal_profile,
                )
                .expect("verdict");
            assert!(
                tv.cusum_drift.is_none(),
                "baseline-covered restart segment {restart} must not drift at slot {slot}"
            );
        }
    }

    let raw_profile = SeriesProfile {
        drift_mode: DriftMode::Always,
        ..SeriesProfile::default()
    };
    let mut raw_open_count = 0_u64;

    for restart in 0..RESTARTS_PER_DAY {
        let mut engine = DetectorEngine::new(cfg.clone());
        for offset in 0..SEGMENT_SLOTS {
            let slot = restart * SEGMENT_SLOTS + offset;
            let ts = slot * SLOT_NS;
            let tv = engine
                .evaluate_transition("diurnal", diurnal_10x_value(ts), ts, raw_profile)
                .expect("verdict");
            if tv
                .cusum_drift
                .is_some_and(|drift| drift.transition == AnomalyTransition::Open)
            {
                raw_open_count = raw_open_count.saturating_add(1);
            }
        }
    }

    assert!(
        raw_open_count <= RESTARTS_PER_DAY,
        "checkpoint-less raw mode should stay bounded to <= one open per restart/day, saw {raw_open_count}"
    );
}

#[test]
fn cusum_reports_downward_drift_on_the_neg_side() {
    // The lower accumulator catches a sustained DOWNWARD drift.
    let mut engine = DetectorEngine::new(cusum_cfg());
    warm_stationary(&mut engine);

    let mut down_seen = false;
    for i in 1..=30u64 {
        let v = 100.0 - 0.4 * i as f64;
        let tv = engine
            .evaluate_transition("s", v, 30 + i, always_drift_profile())
            .expect("verdict");
        if let Some(drift) = tv.cusum_drift {
            assert_eq!(drift.direction, CusumDirection::Down);
            assert!(drift.neg >= drift.pos, "the S- accumulator crossed");
            down_seen = true;
        }
    }
    assert!(down_seen, "a downward drift must alarm on the neg side");
}

#[test]
fn drift_mode_off_is_back_compat_rolling_only() {
    // With drift_mode=off the engine is the prior rolling-only detector: the same
    // ramp produces no drift verdicts and no z-score open (it is the missed case).
    let cfg = EngineConfig { ..cusum_cfg() };
    let mut engine = DetectorEngine::new(cfg);
    let profile = SeriesProfile {
        drift_mode: DriftMode::Off,
        ..SeriesProfile::default()
    };
    for ts in 0..30u64 {
        let v = 100.0 + if ts % 2 == 0 { 1.0 } else { -1.0 };
        engine.evaluate_transition("s", v, ts, profile);
    }
    for i in 1..=30u64 {
        let v = 100.0 + 0.4 * i as f64;
        let tv = engine
            .evaluate_transition("s", v, 30 + i, profile)
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "drift_mode=off must never raise a drift (sample {i})"
        );
        assert_ne!(tv.transition, AnomalyTransition::Open);
    }
}

#[test]
fn cusum_deseasonalized_only_stays_silent_without_a_baseline() {
    let mut engine = DetectorEngine::new(cusum_cfg());
    for ts in 0..30u64 {
        let v = 100.0 + if ts % 2 == 0 { 1.0 } else { -1.0 };
        engine.evaluate_transition("s", v, ts, seasonal_only_drift_profile());
    }
    for i in 1..=120u64 {
        let v = 100.0 + 0.4 * i as f64;
        let tv = engine
            .evaluate_transition("s", v, 30 + i, seasonal_only_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "deseasonalized-only drift must not fall back to a raw anchor (sample {i})"
        );
    }
}

#[test]
fn cusum_deseasonalizes_against_the_delivered_seasonal_center() {
    // A series whose elevated steady level matches its delivered hour-of-week
    // center is NORMAL for the hour and must NOT drift, even though the same level
    // measured against the (lower) rolling anchor WOULD accumulate a drift. The
    // warm-up is wide enough that the elevated level never breaches the z-score,
    // so the only thing that can speak is the CUSUM — and the seasonal target is
    // what silences it.
    let cfg = EngineConfig {
        n_sigma: 100.0,
        ..cusum_cfg()
    };
    let elevated = 135.0;

    // Wide warm-up (std ~30) so `elevated` is a sub-z move, then a steady run AT
    // the elevated level.
    let warm = |engine: &mut DetectorEngine, profile: SeriesProfile| {
        for ts in 0..30u64 {
            let v = if ts % 2 == 0 { 70.0 } else { 130.0 };
            engine.evaluate("s", v, ts, profile);
        }
    };

    // Rolling anchor only (no seasonal): the elevated steady level drifts UP.
    let mut rolling = DetectorEngine::new(cfg.clone());
    warm(&mut rolling, always_drift_profile());
    let mut rolling_drift = false;
    for i in 1..=120u64 {
        let tv = rolling
            .evaluate_transition("s", elevated, 30 + i, always_drift_profile())
            .expect("verdict");
        assert_ne!(tv.transition, AnomalyTransition::Open, "elevated is sub-z");
        rolling_drift |= tv.cusum_drift.is_some();
    }
    assert!(
        rolling_drift,
        "against the rolling anchor, a sustained elevated level reads as a drift"
    );

    // Same series, but the delivered hour-of-week center IS the elevated level:
    // deseasonalizing makes the residual ~0, so no drift.
    let mut seasonal = DetectorEngine::new(cfg);
    seasonal.set_seasonal_baselines(HashMap::from([(
        "s".to_string(),
        SeasonalProfile::from_buckets((0..HOURS_PER_WEEK).map(|i| {
            (
                i,
                SeasonalBucket {
                    center: elevated,
                    scale: 3.0,
                    sample_count: 8,
                },
            )
        })),
    )]));
    warm(&mut seasonal, seasonal_only_drift_profile());
    for i in 1..=40u64 {
        let tv = seasonal
            .evaluate_transition("s", elevated, 30 + i, seasonal_only_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "a level normal for its hour-of-week must not drift (sample {i})"
        );
    }
}

#[test]
fn cusum_drift_state_survives_checkpoint_restart() {
    let cfg = EngineConfig {
        n_sigma: 100.0,
        h_confirm_mult: 1.0,
        // Lifecycle test: keep the unclipped residual arithmetic these timings assume.
        drift_residual_clip: 100.0,
        drift_confirm_window: 5,
        ..cusum_cfg()
    };
    let mut engine = DetectorEngine::new(cfg.clone());
    warm_stationary(&mut engine);

    // Ramp just short of the alarm so the CUSUM has a partial `S+` accumulation
    // (no alarm yet). The slope is set against the magnitude-aware CUSUM anchor
    // floor (5% of the ~100 center), so the partial accumulation lands just
    // under `h` over these five steps.
    for i in 1..=5u64 {
        let v = 100.0 + 3.3 * i as f64;
        let tv = engine
            .evaluate_transition("s", v, 30 + i, always_drift_profile())
            .expect("verdict");
        assert!(tv.cusum_drift.is_none(), "must not alarm before crossing h");
    }

    let checkpoint = engine.export_checkpoint();
    let snap = checkpoint
        .series
        .iter()
        .find(|c| c.series_key == "s")
        .expect("series checkpoint");
    assert!(
        snap.cusum_anchor_mean.is_some(),
        "anchor mean is checkpointed"
    );
    assert!(
        snap.cusum_anchor_scale.is_some(),
        "anchor scale is checkpointed"
    );
    assert!(
        snap.cusum_anchor_captured_at_unix_nano.is_some(),
        "anchor capture timestamp is checkpointed"
    );
    assert!(
        snap.cusum_pos.unwrap_or(0.0) > 0.0,
        "the partial S+ accumulation is checkpointed"
    );
    assert!(
        snap.cusum_run_samples > 0,
        "the CUSUM run sample count is checkpointed"
    );

    // Reseed a fresh engine and continue the ramp: because the partial
    // accumulation survived, the next step crosses h and alarms. (A restart that
    // dropped the CUSUM state would re-accumulate from zero and not alarm here.)
    let mut restored = DetectorEngine::new(cfg);
    assert_eq!(restored.restore_checkpoint(checkpoint, 1_000, u64::MAX), 1);
    let latched = restored
        .evaluate_transition("s", 100.0 + 3.3 * 6.0, 36, always_drift_profile())
        .expect("verdict");
    assert!(
        latched.cusum_drift.is_none(),
        "the restored CUSUM first latches instead of emitting"
    );
    let confirmed = restored
        .evaluate_transition("s", 100.0 + 3.3 * 7.0, 37, always_drift_profile())
        .expect("verdict");
    let drift = confirmed
        .cusum_drift
        .expect("the restored CUSUM accumulation must confirm promptly");
    assert_eq!(drift.direction, CusumDirection::Up);
}

#[test]
fn cusum_pending_latch_survives_checkpoint_restart() {
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 2.0,
        h_confirm_mult: 1.5,
        // Lifecycle test: keep the unclipped residual arithmetic these timings assume.
        drift_residual_clip: 100.0,
        drift_confirm_window: 5,
        drift_min_effect: 0.5,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg.clone());
    warm_stationary(&mut engine);

    let latched = engine
        .evaluate_transition("s", 115.0, 31, always_drift_profile())
        .expect("verdict");
    assert!(
        latched.cusum_drift.is_none(),
        "crossing h only latches pending drift"
    );

    let checkpoint = engine.export_checkpoint();
    let snap = checkpoint
        .series
        .iter()
        .find(|c| c.series_key == "s")
        .expect("series checkpoint");
    assert_eq!(snap.cusum_pending_direction, Some(CusumDirection::Up));
    assert_eq!(snap.cusum_pending_samples, 0);

    let mut restored = DetectorEngine::new(cfg);
    assert_eq!(restored.restore_checkpoint(checkpoint, 1_000, u64::MAX), 1);

    let confirmed = restored
        .evaluate_transition("s", 115.0, 32, always_drift_profile())
        .expect("verdict");
    let drift = confirmed
        .cusum_drift
        .expect("restored pending latch should confirm instead of relatching");
    assert_eq!(drift.transition, AnomalyTransition::Open);
    assert_eq!(drift.direction, CusumDirection::Up);
}

#[test]
fn open_drift_episode_survives_checkpoint_restart() {
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 2.0,
        h_confirm_mult: 1.0,
        // Lifecycle test: keep the unclipped residual arithmetic these timings assume.
        drift_residual_clip: 100.0,
        drift_confirm_window: 5,
        drift_min_effect: 0.5,
        drift_clear_slots: 3,
        drift_adopt_after_samples: 10_000,
        episode_update_interval_secs: 10_000,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg.clone());
    warm_stationary(&mut engine);

    engine.evaluate_transition("s", 115.0, 31, always_drift_profile());
    let opened = engine
        .evaluate_transition("s", 115.0, 32, always_drift_profile())
        .expect("verdict")
        .cusum_drift
        .expect("confirmed drift opens");
    assert_eq!(opened.transition, AnomalyTransition::Open);
    let episode_started_at = opened
        .episode
        .expect("open carries episode metadata")
        .started_at_unix_nano;

    let checkpoint = engine.export_checkpoint();
    let snap = checkpoint
        .series
        .iter()
        .find(|c| c.series_key == "s")
        .expect("series checkpoint");
    assert!(snap.drift_active);
    assert_eq!(snap.drift_active_direction, Some(CusumDirection::Up));
    assert_eq!(
        snap.drift_episode_started_at_unix_nano,
        Some(episode_started_at)
    );

    let mut restored = DetectorEngine::new(cfg);
    assert_eq!(restored.restore_checkpoint(checkpoint, 1_000, u64::MAX), 1);

    for ts in 33..35 {
        let tv = restored
            .evaluate_transition("s", 100.0, ts, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "restored open drift must clear only after drift_clear_slots"
        );
    }

    let cleared = restored
        .evaluate_transition("s", 100.0, 35, always_drift_profile())
        .expect("verdict")
        .cusum_drift
        .expect("third recovered sample clears restored drift");
    assert_eq!(cleared.transition, AnomalyTransition::Clear);
    assert_eq!(cleared.clear_reason, Some(DriftClearReason::Recovered));
    assert_eq!(
        cleared
            .episode
            .expect("clear carries episode metadata")
            .started_at_unix_nano,
        episode_started_at,
        "restart must not fork a new drift episode"
    );
}
