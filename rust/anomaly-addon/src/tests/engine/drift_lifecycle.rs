use super::*;

#[test]
fn cusum_drift_episode_emits_bounded_heartbeat_update() {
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
        drift_clear_slots: 10_000,
        drift_adopt_after_samples: 10_000,
        episode_update_interval_secs: 1,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    engine.evaluate_transition("s", 115.0, 31, always_drift_profile());
    let opened = engine
        .evaluate_transition("s", 115.0, 32, always_drift_profile())
        .expect("verdict")
        .cusum_drift
        .expect("confirmed drift opens");
    assert_eq!(opened.transition, AnomalyTransition::Open);

    let heartbeat = engine
        .evaluate_transition("s", 115.0, 1_000_000_033, always_drift_profile())
        .expect("verdict")
        .cusum_drift
        .expect("still-open heartbeat emits after interval");
    assert_eq!(heartbeat.transition, AnomalyTransition::Update);
    assert_eq!(heartbeat.update_reason, Some(DriftUpdateReason::Heartbeat));
    assert_eq!(
        heartbeat
            .episode
            .expect("heartbeat carries episode metadata")
            .started_at_unix_nano,
        opened
            .episode
            .expect("open carries episode metadata")
            .started_at_unix_nano
    );
}

#[test]
fn cusum_drift_adoption_is_blocked_while_saturation_gate_is_active() {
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
        drift_clear_slots: 10_000,
        drift_adopt_after_samples: 3,
        episode_update_interval_secs: 10_000,
        ..EngineConfig::default()
    };
    let profile = SeriesProfile {
        min_std_floor: 5.0,
        min_cv: 0.10,
        saturation_gate: Some(SaturationGate {
            directional: true,
            min_value: 85.0,
        }),
        drift_mode: DriftMode::Always,
        ..SeriesProfile::default()
    };
    let mut engine = DetectorEngine::new(cfg);

    for ts in 0..30u64 {
        let v = 20.0 + if ts % 2 == 0 { 1.0 } else { -1.0 };
        engine.evaluate_transition("cpu", v, ts, profile);
    }

    engine.evaluate_transition("cpu", 92.0, 31, profile);
    let opened = engine
        .evaluate_transition("cpu", 92.0, 32, profile)
        .expect("verdict")
        .cusum_drift
        .expect("confirmed saturated drift opens");
    assert_eq!(opened.transition, AnomalyTransition::Open);

    for ts in 33..40 {
        let tv = engine
            .evaluate_transition("cpu", 92.0, ts, profile)
            .expect("verdict");
        assert!(
            !matches!(
                tv.cusum_drift,
                Some(CusumDrift {
                    clear_reason: Some(DriftClearReason::Adopted),
                    ..
                })
            ),
            "saturated CPU level must not be adopted as normal"
        );
    }
}

#[test]
fn cusum_drift_respects_saturation_gate_for_bounded_gauges() {
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        drift_min_effect: 0.5,
        ..EngineConfig::default()
    };
    let profile = SeriesProfile {
        min_std_floor: 5.0,
        min_cv: 0.10,
        saturation_gate: Some(SaturationGate {
            directional: true,
            min_value: 85.0,
        }),
        drift_mode: DriftMode::Always,
        ..SeriesProfile::default()
    };
    let mut engine = DetectorEngine::new(cfg);

    for ts in 0..30u64 {
        let v = 20.0 + if ts % 2 == 0 { 1.0 } else { -1.0 };
        let tv = engine
            .evaluate_transition("cpu", v, ts, profile)
            .expect("verdict");
        assert!(tv.cusum_drift.is_none());
    }

    for i in 1..=20u64 {
        let tv = engine
            .evaluate_transition("cpu", 40.0, 30 + i, profile)
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "statistical CPU drift below the saturation gate must stay silent"
        );
    }

    let mut saturated_drift = None;
    for i in 1..=5u64 {
        let tv = engine
            .evaluate_transition("cpu", 92.0, 60 + i, profile)
            .expect("verdict");
        if tv.cusum_drift.is_some() {
            saturated_drift = tv.cusum_drift;
            break;
        }
    }

    let drift = saturated_drift.expect("saturated CPU drift should emit");
    assert_eq!(drift.direction, CusumDirection::Up);
    assert!(drift.magnitude() >= engine.config().drift_min_effect);
}

#[test]
fn cusum_catches_a_slow_leak() {
    // A leak: a slow, sustained upward growth (slower than the drift above). The
    // rolling z-score never trips, but the leak eventually accumulates past h.
    let mut engine = DetectorEngine::new(cusum_cfg());
    warm_stationary(&mut engine);

    let mut leaked = false;
    for i in 1..=120u64 {
        let v = 100.0 + 0.15 * i as f64; // gentle, leak-like growth
        let tv = engine
            .evaluate_transition("s", v, 30 + i, always_drift_profile())
            .expect("verdict");
        assert_ne!(
            tv.transition,
            AnomalyTransition::Open,
            "a slow leak must not trip the point z-score (sample {i})"
        );
        if let Some(drift) = tv.cusum_drift {
            assert_eq!(drift.direction, CusumDirection::Up);
            leaked = true;
        }
    }
    assert!(leaked, "the CUSUM must eventually flag a slow upward leak");
}

#[test]
fn harness_slow_leak_opens_escalates_and_stays_bounded() {
    const HOUR_NS: u64 = 60 * 60 * 1_000_000_000;

    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        drift_confirm_window: 300,
        drift_clear_slots: 10_000,
        drift_adopt_after_samples: 10_000,
        episode_update_interval_secs: 1_000_000,
        anchor_max_age_secs: 1_000_000,
        ..EngineConfig::default()
    };
    let profile = SeriesProfile {
        min_std_floor: 1.0,
        drift_mode: DriftMode::Always,
        ..SeriesProfile::default()
    };
    let mut engine = DetectorEngine::new(cfg);

    for ts in 0..30u64 {
        let tv = engine
            .evaluate_transition("leak", 100.0, ts * HOUR_NS, profile)
            .expect("verdict");
        assert!(tv.cusum_drift.is_none());
    }

    let mut drift_rows = Vec::new();
    let mut open_hour = None;
    let mut high_escalation_hour = None;
    // The effective scale floor for a 100-valued quiet series is ~5 units, so
    // 0.25 units/hour is the requested 0.05 sigma/hour ramp.
    let ramp_per_hour = 0.25;
    for hour in 1..=220u64 {
        let value = 100.0 + ramp_per_hour * hour as f64;
        let tv = engine
            .evaluate_transition("leak", value, (30 + hour) * HOUR_NS, profile)
            .expect("verdict");
        assert_ne!(
            tv.transition,
            AnomalyTransition::Open,
            "the rolling z-score must not own this slow-leak scenario"
        );

        if let Some(drift) = tv.cusum_drift {
            if drift.transition == AnomalyTransition::Open {
                open_hour = Some(hour);
            }
            if drift.update_reason == Some(DriftUpdateReason::SeverityEscalated) {
                high_escalation_hour = Some(hour);
            }
            drift_rows.push(drift);
        }
    }

    assert!(
        open_hour.is_some_and(|hour| hour <= 140),
        "0.05 sigma/hour leak should open within the ARL bound; got {open_hour:?}"
    );
    assert!(
        high_escalation_hour.is_some(),
        "slow leak should eventually emit one Medium-to-High escalation update"
    );
    assert!(
        drift_rows.len() <= 4,
        "slow leak should stay bounded to <=4 drift rows, saw {}",
        drift_rows.len()
    );
    assert_eq!(
        drift_rows
            .iter()
            .filter(|drift| drift.transition == AnomalyTransition::Open)
            .count(),
        1
    );
}

#[test]
fn harness_adversarial_flapper_merges_reopens_and_stays_bounded() {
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
        reopen_cooldown_secs: 1,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    let mut drift_rows = Vec::new();
    for (ts, value) in [
        (31, 115.0),
        (32, 115.0),
        (33, 100.0),
        (34, 100.0),
        (35, 100.0),
        (36, 115.0),
        (37, 115.0),
        (38, 100.0),
        (39, 100.0),
        (40, 100.0),
        (41, 115.0),
        (42, 115.0),
        (43, 100.0),
        (44, 100.0),
        (45, 100.0),
        (1_000_000_045, 100.0),
    ] {
        let tv = engine
            .evaluate_transition("s", value, ts, always_drift_profile())
            .expect("verdict");
        if let Some(drift) = tv.cusum_drift {
            drift_rows.push(drift);
        }
    }

    assert_eq!(
        drift_rows
            .iter()
            .filter(|drift| drift.transition == AnomalyTransition::Open)
            .count(),
        1,
        "threshold flapping must not mint a new open for every oscillation"
    );
    assert!(
        drift_rows
            .iter()
            .any(|drift| drift.transition == AnomalyTransition::Update
                && drift.update_reason == Some(DriftUpdateReason::Flapping)
                && drift.reopen_count > 0),
        "rapid reopen should be folded into the existing episode as flapping"
    );
    assert!(
        drift_rows.iter().any(|drift| {
            drift.transition == AnomalyTransition::Clear
                && drift.clear_reason == Some(DriftClearReason::FlapMerged)
        }),
        "stable recovery after flapping should clear with a flap-merged reason"
    );

    let episode_started_at = drift_rows
        .first()
        .and_then(|drift| drift.episode)
        .map(|episode| episode.started_at_unix_nano)
        .expect("first drift row carries episode");
    assert!(
        drift_rows
            .iter()
            .filter_map(|drift| drift.episode)
            .all(|episode| episode.started_at_unix_nano == episode_started_at),
        "flapping transitions should reuse one episode identity"
    );
    assert!(
        drift_rows.len() <= 4,
        "oscillating threshold flapper should stay bounded to <=4 drift rows, saw {}",
        drift_rows.len()
    );
}
