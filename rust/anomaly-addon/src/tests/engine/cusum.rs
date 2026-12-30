use super::*;

#[test]
fn cusum_latches_at_h_and_confirms_at_h_confirm() {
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
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    let latched = engine
        .evaluate_transition("s", 115.0, 31, always_drift_profile())
        .expect("verdict");
    assert!(
        latched.cusum_drift.is_none(),
        "crossing h only latches pending drift"
    );

    let confirmed = engine
        .evaluate_transition("s", 115.0, 32, always_drift_profile())
        .expect("verdict");
    let drift = confirmed
        .cusum_drift
        .expect("a second push past h_confirm confirms drift");
    assert_eq!(drift.direction, CusumDirection::Up);
    assert!(drift.pos > engine.config().cusum_h * engine.config().h_confirm_mult);
}

#[test]
fn cusum_pending_drift_expires_without_emission() {
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 2.0,
        h_confirm_mult: 10.0,
        drift_confirm_window: 2,
        drift_min_effect: 0.5,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    for ts in 31..=34 {
        let tv = engine
            .evaluate_transition("s", 115.0, ts, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "pending drift must expire silently when h_confirm is not reached"
        );
    }
}

#[test]
fn cusum_drift_episode_opens_once_and_clears_after_recovery() {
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

    let latched = engine
        .evaluate_transition("s", 115.0, 31, always_drift_profile())
        .expect("verdict");
    assert!(latched.cusum_drift.is_none());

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

    for ts in 33..38 {
        let tv = engine
            .evaluate_transition("s", 115.0, ts, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "open drift must not re-open every sample"
        );
    }

    for ts in 38..40 {
        let tv = engine
            .evaluate_transition("s", 100.0, ts, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "recovery must clear only after drift_clear_slots"
        );
    }

    let cleared = engine
        .evaluate_transition("s", 100.0, 40, always_drift_profile())
        .expect("verdict")
        .cusum_drift
        .expect("third recovered sample clears drift");
    assert_eq!(cleared.transition, AnomalyTransition::Clear);
    assert_eq!(cleared.clear_reason, Some(DriftClearReason::Recovered));
    assert_eq!(
        cleared
            .episode
            .expect("clear carries episode metadata")
            .started_at_unix_nano,
        episode_started_at
    );

    engine.evaluate_transition("s", 115.0, 41, always_drift_profile());
    let reopened = engine
        .evaluate_transition("s", 115.0, 42, always_drift_profile())
        .expect("verdict")
        .cusum_drift
        .expect("re-open inside cooldown emits a flapping update");
    assert_eq!(reopened.transition, AnomalyTransition::Update);
    assert_eq!(reopened.update_reason, Some(DriftUpdateReason::Flapping));
    assert_eq!(reopened.reopen_count, 1);
    assert_eq!(
        reopened
            .episode
            .expect("reopen carries episode metadata")
            .started_at_unix_nano,
        episode_started_at,
        "reopen inside cooldown reuses the episode identity"
    );

    for ts in 43..45 {
        let tv = engine
            .evaluate_transition("s", 100.0, ts, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "flapping episode must not immediately re-clear inside cooldown"
        );
    }

    let flap_merged = engine
        .evaluate_transition("s", 100.0, 1_000_000_043, always_drift_profile())
        .expect("verdict")
        .cusum_drift
        .expect("clean signal past cooldown clears flapping episode");
    assert_eq!(flap_merged.transition, AnomalyTransition::Clear);
    assert_eq!(flap_merged.clear_reason, Some(DriftClearReason::FlapMerged));
}

#[test]
fn cusum_ignores_a_short_bump_the_spike_path_owns() {
    // Production drift ratios (h 8, confirm at 1.5h, min effect 2 sigma, 30-sample
    // windows). The rolling spike detector is isolated with an absurd n_sigma so only
    // the drift path can emit.
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 100.0,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 8.0,
        h_confirm_mult: 1.5,
        drift_confirm_window: 30,
        drift_min_effect: 2.0,
        drift_clear_slots: 30,
        drift_adopt_after_samples: 10_000,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    // A three-sample bump at 12, 22 and 12 sigma (the anchor scale here is 5), then
    // the series returns to its stationary level. Unclipped, those three residuals
    // put ~45 sigma of "evidence" into the accumulator and confirmed a sustained
    // drift on the second sample; a bump is the spike path's business, not a level
    // shift.
    for (i, v) in [160.0, 210.0, 160.0].iter().enumerate() {
        let tv = engine
            .evaluate_transition("s", *v, 31 + i as u64, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "a three-sample bump must not open a drift episode (sample {i})"
        );
    }
    for ts in 34..120u64 {
        let v = 100.0 + if ts % 2 == 0 { 1.0 } else { -1.0 };
        let tv = engine
            .evaluate_transition("s", v, ts, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "no drift may open after the bump has passed (ts {ts})"
        );
    }
}

#[test]
fn cusum_open_drift_clears_when_the_accumulator_stops_alarming_despite_blips() {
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
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    let mut opened_at = None;
    for ts in 31..60u64 {
        let tv = engine
            .evaluate_transition("s", 115.0, ts, always_drift_profile())
            .expect("verdict");
        if let Some(drift) = tv.cusum_drift {
            assert_eq!(drift.transition, AnomalyTransition::Open);
            opened_at = Some(ts);
            break;
        }
    }
    let opened_at = opened_at.expect("a sustained +10 sigma shift opens a drift episode");

    // Back at the anchor with a ~2.7 sigma blip every fourth sample. A blip is not a
    // level shift, and it is not enough to re-alarm an accumulator that decays by k
    // every sample, so the episode must clear after drift_clear_slots samples. The
    // old per-sample rule (|residual| < k) reset the recovery count on every blip
    // and left episodes like this open for hours.
    let mut cleared_after = None;
    for i in 0..40u64 {
        let v = if i % 4 == 3 { 104.0 } else { 100.0 };
        let tv = engine
            .evaluate_transition("s", v, opened_at + 1 + i, always_drift_profile())
            .expect("verdict");
        if let Some(drift) = tv.cusum_drift {
            assert_eq!(
                drift.transition,
                AnomalyTransition::Clear,
                "the only emission once the level is back must be the clear"
            );
            assert_eq!(drift.clear_reason, Some(DriftClearReason::Recovered));
            cleared_after = Some(i + 1);
            break;
        }
    }
    let cleared_after = cleared_after.expect("an open drift must clear once the level is back");
    assert!(
        (6..=12).contains(&cleared_after),
        "clear should follow drift_clear_slots recovered samples, took {cleared_after}"
    );
}

#[test]
fn cusum_drift_episode_adopts_new_level_and_reanchors() {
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
        drift_adopt_after_samples: 55,
        episode_update_interval_secs: 10_000,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    warm_stationary(&mut engine);

    assert!(
        engine
            .evaluate_transition("s", 115.0, 31, always_drift_profile())
            .expect("verdict")
            .cusum_drift
            .is_none()
    );
    let opened = engine
        .evaluate_transition("s", 115.0, 32, always_drift_profile())
        .expect("verdict")
        .cusum_drift
        .expect("confirmed drift opens");
    assert_eq!(opened.transition, AnomalyTransition::Open);

    let mut adopted = None;
    for i in 1..=60u64 {
        let tv = engine
            .evaluate_transition("s", 115.0, 32 + i, always_drift_profile())
            .expect("verdict");
        if let Some(drift) = tv.cusum_drift
            && drift.clear_reason == Some(DriftClearReason::Adopted)
        {
            adopted = Some(drift);
            break;
        }
    }

    let adopted = adopted.expect("persistent new level should be adopted and cleared");
    assert_eq!(adopted.transition, AnomalyTransition::Clear);

    for i in 1..=20u64 {
        let tv = engine
            .evaluate_transition("s", 115.0, 100 + i, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "adopted level must not immediately reopen drift"
        );
    }
}

#[test]
fn cusum_anchor_scale_refreshes_from_current_window_without_moving_center() {
    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 10,
        drift_anchor_min_samples: 10,
        n_sigma: 1_000.0,
        cusum_h: 1_000.0,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);

    for ts in 0..12u64 {
        let v = 100.0 + if ts % 2 == 0 { 1.0 } else { -1.0 };
        engine
            .evaluate_transition("s", v, ts, always_drift_profile())
            .expect("verdict");
    }
    let (initial_center, initial_scale) = {
        let checkpoint = engine.export_checkpoint();
        let state = checkpoint
            .series
            .iter()
            .find(|entry| entry.series_key == "s")
            .expect("series checkpoint");
        (
            state.cusum_anchor_mean.expect("cusum anchor mean warmed"),
            state.cusum_anchor_scale.expect("cusum anchor scale warmed"),
        )
    };

    for i in 0..20u64 {
        let v = 100.0 + if i % 2 == 0 { 20.0 } else { -20.0 };
        engine
            .evaluate_transition("s", v, 12 + i, always_drift_profile())
            .expect("verdict");
    }

    let (refreshed_center, refreshed_scale) = {
        let checkpoint = engine.export_checkpoint();
        let state = checkpoint
            .series
            .iter()
            .find(|entry| entry.series_key == "s")
            .expect("series checkpoint");
        (
            state
                .cusum_anchor_mean
                .expect("cusum anchor mean remains present"),
            state
                .cusum_anchor_scale
                .expect("cusum anchor scale remains present"),
        )
    };
    assert_eq!(
        refreshed_center, initial_center,
        "scale refresh must not move the frozen drift center"
    );
    assert!(
        refreshed_scale > initial_scale * 5.0,
        "scale should track the wider current rolling window"
    );
}

#[test]
fn cusum_always_mode_refreshes_idle_anchor_after_max_age() {
    const SEC: u64 = 1_000_000_000;

    let cfg = EngineConfig {
        window_size: 30,
        min_samples: 6,
        drift_anchor_min_samples: 6,
        n_sigma: 1_000.0,
        cusum_h: 1_000_000.0,
        anchor_max_age_secs: 5,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);

    for i in 0..8u64 {
        let v = 100.0 + if i % 2 == 0 { 1.0 } else { -1.0 };
        engine
            .evaluate_transition("s", v, i * SEC, always_drift_profile())
            .expect("verdict");
    }
    let (initial_center, initial_captured_at) = {
        let checkpoint = engine.export_checkpoint();
        let state = checkpoint
            .series
            .iter()
            .find(|entry| entry.series_key == "s")
            .expect("series checkpoint");
        (
            state.cusum_anchor_mean.expect("anchor warmed"),
            state
                .cusum_anchor_captured_at_unix_nano
                .expect("anchor capture timestamp"),
        )
    };

    for i in 8..28u64 {
        let v = 200.0 + if i % 2 == 0 { 1.0 } else { -1.0 };
        let tv = engine
            .evaluate_transition("s", v, i * SEC, always_drift_profile())
            .expect("verdict");
        assert!(
            tv.cusum_drift.is_none(),
            "high thresholds isolate idle anchor refresh from drift emission"
        );
    }

    let checkpoint = engine.export_checkpoint();
    let state = checkpoint
        .series
        .iter()
        .find(|entry| entry.series_key == "s")
        .expect("series checkpoint");
    let refreshed_center = state.cusum_anchor_mean.expect("anchor still present");
    assert!(
        refreshed_center > initial_center + 50.0,
        "idle anchor should refresh to the new rolling level"
    );
    assert!(
        state
            .cusum_anchor_captured_at_unix_nano
            .expect("capture timestamp")
            > initial_captured_at,
        "anchor capture timestamp should advance on idle refresh"
    );
}
