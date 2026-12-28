use super::*;

#[test]
fn delivered_seasonal_baseline_deseasonalizes_against_hour_of_week() {
    // The whole point of pushing the central hour-of-week baseline core->edge:
    // a sample that is HIGH in absolute terms but NORMAL for its hour-of-week
    // bucket must NOT be flagged, while a sample that breaches its bucket IS —
    // i.e. the delivered `seasonal_baseline` actually feeds the verdict.
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 10,
        ..EngineConfig::default()
    };

    // This series' peak-hour center is HIGH (70%) with a robust dispersion of
    // 3 in metric units, backed by 8 weeks of history. Fill every hour-of-week
    // bucket so any sample timestamp resolves to a usable baseline.
    let bucket = SeasonalBucket {
        center: 70.0,
        scale: 3.0,
        sample_count: 8,
    };
    let profile = SeasonalProfile::from_buckets((0..HOURS_PER_WEEK).map(|i| (i, bucket)));

    // 1) Back-compat / contrast: with NO baseline delivered, a fresh series has
    //    no ready signal, so even a large value is not confirmed anomalous. The
    //    delivered baseline is what enables the seasonal detection below.
    let mut bare = DetectorEngine::new(cfg.clone());
    let bare_verdict = bare
        .evaluate("s", 200.0, 0, SeriesProfile::default())
        .expect("verdict");
    assert_eq!(bare_verdict.state, "insufficient_baseline");
    assert!(!bare_verdict.anomalous, "no baseline -> nothing to breach");

    let mut engine = DetectorEngine::new(cfg);
    engine.set_seasonal_baselines(HashMap::from([
        ("s".to_string(), profile.clone()),
        ("s2".to_string(), profile),
    ]));
    assert_eq!(engine.seasonal_series_count(), 2);

    // 2) A sample HIGH in absolute terms (72%) but NORMAL for its hour-of-week
    //    bucket (center 70) must NOT be flagged. The series is fresh, so the
    //    only ready signal is the delivered seasonal one.
    let normal = engine
        .evaluate("s", 72.0, 0, SeriesProfile::default())
        .expect("verdict");
    let seasonal = normal
        .signals
        .iter()
        .find(|signal| signal.name == "seasonal")
        .expect("delivered baseline must produce a seasonal signal");
    assert!(
        seasonal.ready,
        "the delivered baseline must make the seasonal signal ready"
    );
    assert!(
        !seasonal.breached,
        "72 is normal for a center-70 hour (score {})",
        seasonal.score
    );
    assert!(
        !normal.anomalous,
        "a high-but-seasonally-normal sample must not be flagged"
    );

    // 3) A sample that BREACHES its hour-of-week bucket (200% vs center 70) IS
    //    flagged — the delivered seasonal_baseline drives the verdict.
    let breach = engine
        .evaluate("s2", 200.0, 0, SeriesProfile::default())
        .expect("verdict");
    let seasonal = breach
        .signals
        .iter()
        .find(|signal| signal.name == "seasonal")
        .expect("seasonal signal");
    assert!(
        seasonal.breached,
        "200 breaches a center-70 bucket (score {})",
        seasonal.score
    );
    assert!(
        breach.anomalous,
        "a sample breaching its seasonal bucket must be flagged"
    );
}

#[test]
fn seasonal_baseline_ignored_when_bucket_history_too_thin() {
    // A bucket backed by too little history (below min_bucket_samples) is not
    // trusted: the series stays on the rolling-only path (back-compat), so a
    // fresh series with no rolling window yields no ready signal.
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 10,
        ..EngineConfig::default()
    };
    let thin = SeasonalBucket {
        center: 70.0,
        scale: 3.0,
        sample_count: 1, // below DEFAULT_SEASONAL_MIN_BUCKET_SAMPLES (4)
    };
    let profile = SeasonalProfile::from_buckets((0..HOURS_PER_WEEK).map(|i| (i, thin)));

    let mut engine = DetectorEngine::new(cfg);
    engine.set_seasonal_baselines(HashMap::from([("s".to_string(), profile)]));

    let verdict = engine
        .evaluate("s", 200.0, 0, SeriesProfile::default())
        .expect("verdict");
    assert_eq!(
        verdict.state, "insufficient_baseline",
        "a thin-history bucket must not feed the seasonal signal"
    );
    assert!(!verdict.anomalous);
}

#[test]
fn global_floor_override_only_raises_never_lowers_gauge_default() {
    // The global override takes a max with the per-class floor: a tiny override
    // cannot weaken the disk gauge's 1.0 built-in floor.
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        min_std_floor: Some(0.001),
        min_cv: Some(0.0001),
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    for i in 0..40 {
        let v = 1.36 + if i % 2 == 0 { 0.01 } else { -0.01 };
        assert!(
            !engine
                .evaluate("disk", v, i as u64, disk_profile())
                .expect("verdict")
                .breached,
            "a weak global override must not weaken the disk floor"
        );
    }
}

#[test]
fn harness_diurnal_sinusoid_requires_deseasonalized_drift() {
    const SLOT_NS: u64 = 30 * 1_000_000_000;
    const SLOTS_PER_DAY: u64 = 24 * 60 * 2;
    const DAYS: u64 = 14;
    const TOTAL_SLOTS: u64 = SLOTS_PER_DAY * DAYS;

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
        reopen_cooldown_secs: 7_200,
        anchor_max_age_secs: 1_000_000,
        ..EngineConfig::default()
    };

    let mut deseasonalized = DetectorEngine::new(cfg.clone());
    deseasonalized.set_seasonal_baselines(HashMap::from([(
        "diurnal".to_string(),
        diurnal_hour_of_week_profile(12.0),
    )]));
    let seasonal_profile = SeriesProfile {
        drift_mode: DriftMode::DeseasonalizedOnly,
        ..SeriesProfile::default()
    };

    for slot in 0..TOTAL_SLOTS {
        let ts = slot * SLOT_NS;
        let value = diurnal_10x_value(ts);
        let tv = deseasonalized
            .evaluate_transition_with_seasonal_key(
                "diurnal",
                "diurnal",
                value,
                ts,
                seasonal_profile,
            )
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "delivered hour-of-week baseline must silence clean diurnal drift at slot {slot}"
        );
    }

    let mut always = DetectorEngine::new(cfg);
    let always_profile = SeriesProfile {
        drift_mode: DriftMode::Always,
        ..SeriesProfile::default()
    };
    let mut always_open_count = 0_u64;
    let mut always_adopted_clears = 0_u64;

    for slot in 0..TOTAL_SLOTS {
        let ts = slot * SLOT_NS;
        let value = diurnal_10x_value(ts);
        let tv = always
            .evaluate_transition("diurnal", value, ts, always_profile)
            .expect("verdict");

        if let Some(drift) = tv.cusum_drift {
            if drift.transition == AnomalyTransition::Open {
                always_open_count = always_open_count.saturating_add(1);
            }
            if drift.clear_reason == Some(DriftClearReason::Adopted) {
                always_adopted_clears = always_adopted_clears.saturating_add(1);
            }
        }
    }

    assert!(
        always_open_count <= 2 * DAYS,
        "always-on raw mode should be bounded by adoption to <=2 opens/day, saw {always_open_count}"
    );
    assert!(
        always_adopted_clears > 0,
        "always-on raw mode must use adoption instead of paying an infinite annuity"
    );

    let legacy_anchor = diurnal_10x_value(0);
    let legacy_scale = 10.0;
    let legacy_h = 5.0;
    let legacy_false_positive_ratio = (0..TOTAL_SLOTS)
        .filter(|slot| {
            let residual =
                (diurnal_10x_value(*slot * SLOT_NS) - legacy_anchor).abs() / legacy_scale;
            residual > legacy_h
        })
        .count() as f64
        / TOTAL_SLOTS as f64;

    assert!(
        (0.42..=0.74).contains(&legacy_false_positive_ratio),
        "legacy frozen-anchor raw CUSUM sentinel should document the 42-74% FP band, got {legacy_false_positive_ratio:.3}"
    );
}

#[test]
fn harness_seasonal_interface_shift_opens_exactly_one_drift_episode() {
    const SLOT_NS: u64 = 30 * 1_000_000_000;
    const SLOTS_PER_DAY: u64 = 24 * 60 * 2;
    const MIDDAY_SLOT: u64 = 12 * 60 * 2;
    const CLEAN_UNTIL_SLOT: u64 = SLOTS_PER_DAY + MIDDAY_SLOT;
    const SHIFT_SLOTS: u64 = 120;

    let cfg = EngineConfig {
        window_size: 240,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 1.0e12,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 8.0,
        h_confirm_mult: 1.0,
        drift_confirm_window: 300,
        drift_min_effect: 1.0,
        drift_clear_slots: 10_000,
        drift_adopt_after_samples: 10_000,
        episode_update_interval_secs: 1_000_000,
        drift_escalate_after_secs: 1_000_000,
        reopen_cooldown_secs: 600,
        anchor_max_age_secs: 1_000_000,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    let profile = SeriesProfile {
        drift_mode: DriftMode::DeseasonalizedOnly,
        drift_min_cv: 0.05,
        ..SeriesProfile::default()
    };
    let resource = MetricResource {
        agent_id: "agent-snmp".to_string(),
        host_id: "snmp-poller".to_string(),
        device_id: "sr:router-1".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "ifOutUcastPkts".to_string(),
        metric_type: "snmp.interface".to_string(),
        unit: "packets/s".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        if_index: 4,
        interface_uid: "ifindex:4".to_string(),
        ..Default::default()
    };
    let class = metric_class(&metric);
    let seasonal_key = seasonal_series_key(&resource, class, &metric, &point);
    let detector_key = series_key_for(&resource, &metric, &point);
    assert_eq!(seasonal_key, "sr:router-1|ifOutUcastPkts|4");
    assert_ne!(
        seasonal_key, detector_key,
        "interface seasonal baselines are delivered by device|metric|if_index, not detector key"
    );

    engine.set_seasonal_baselines(HashMap::from([(
        seasonal_key.clone(),
        diurnal_hour_of_week_profile(12.0),
    )]));

    for slot in 0..CLEAN_UNTIL_SLOT {
        let ts = slot * SLOT_NS;
        let tv = engine
            .evaluate_transition_with_seasonal_key(
                &detector_key,
                &seasonal_key,
                diurnal_10x_value(ts),
                ts,
                profile,
            )
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "clean interface diurnal data must not drift at slot {slot}"
        );
    }

    let mut drift_rows = Vec::new();
    for slot in CLEAN_UNTIL_SLOT..(CLEAN_UNTIL_SLOT + SHIFT_SLOTS) {
        let ts = slot * SLOT_NS;
        let tv = engine
            .evaluate_transition_with_seasonal_key(
                &detector_key,
                &seasonal_key,
                diurnal_10x_value(ts) * 2.0,
                ts,
                profile,
            )
            .expect("verdict");

        if let Some(drift) = tv.cusum_drift {
            drift_rows.push(drift);
        }
    }

    assert_eq!(
        drift_rows.len(),
        1,
        "sustained 2x interface shift should emit one lifecycle row, got {drift_rows:?}"
    );
    let opened = drift_rows[0];
    assert_eq!(opened.transition, AnomalyTransition::Open);
    assert_eq!(opened.direction, CusumDirection::Up);
    assert!(
        opened.episode.is_some(),
        "the open transition must carry episode metadata"
    );
}

#[test]
fn cusum_catches_slow_drift_the_point_zscore_misses() {
    // The crux: a gentle upward ramp where the rolling z-score's mean tracks the
    // drift (so each sample is sub-threshold and never confirms an anomaly), yet
    // the CUSUM anchored to the frozen warm-up baseline accumulates the
    // standardized residual until it crosses h and alarms — a DRIFT the point
    // z-score structurally misses.
    let mut engine = DetectorEngine::new(cusum_cfg());
    warm_stationary(&mut engine);

    let mut drift_seen = false;
    let mut any_open = false;
    for i in 1..=30u64 {
        let v = 100.0 + 0.4 * i as f64;
        let tv = engine
            .evaluate_transition("s", v, 30 + i, always_drift_profile())
            .expect("verdict");
        if tv.transition == AnomalyTransition::Open {
            any_open = true;
        }
        if let Some(drift) = tv.cusum_drift {
            drift_seen = true;
            assert_eq!(
                drift.direction,
                CusumDirection::Up,
                "an upward ramp drifts up"
            );
            assert!(
                drift.pos.max(drift.neg) > engine.config().cusum_h,
                "the raw accumulator crossed h"
            );
            assert!(
                drift.magnitude() >= engine.config().drift_min_effect,
                "the bounded shift estimate passes the effect gate"
            );
            // The gated drift only fires where the z-score itself did NOT breach —
            // i.e. exactly the case the point detector misses.
            assert!(
                !tv.verdict.breached,
                "the drift must report what the z-score missed, not a breach"
            );
        }
    }

    assert!(
        drift_seen,
        "the anchored CUSUM must alarm on a slow drift the point z-score misses"
    );
    assert!(
        !any_open,
        "the point z-score must NOT have confirmed the gradual ramp"
    );
}

#[test]
fn cusum_default_effect_gate_suppresses_tiny_persistent_shift() {
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    for i in 1..=300u64 {
        let tv = engine
            .evaluate_transition("s", 103.0, 30 + i, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "a ~0.6-sigma sustained shift must stay below default drift_min_effect"
        );
    }
}
