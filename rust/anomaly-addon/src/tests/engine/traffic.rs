use super::*;

#[test]
fn harness_quiet_interface_burst_bounds_score_severity_and_episode_count() {
    const SEC: u64 = 1_000_000_000;

    let cfg = EngineConfig {
        window_size: 50,
        min_samples: 30,
        drift_anchor_min_samples: 30,
        n_sigma: 1.0e12,
        confirm_slots: 1,
        max_series: 10,
        cusum_h: 2.0,
        h_confirm_mult: 1.0,
        drift_confirm_window: 10,
        drift_min_effect: 0.5,
        drift_clear_slots: 3,
        drift_adopt_after_samples: 10_000,
        episode_update_interval_secs: 1_000_000,
        ..EngineConfig::default()
    };
    let profile = SeriesProfile {
        drift_mode: DriftMode::Always,
        drift_min_cv: 0.05,
        ..SeriesProfile::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    let resource = MetricResource {
        agent_id: "agent-snmp".to_string(),
        host_id: "snmp-poller".to_string(),
        device_id: "switch-a".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "ifHCOutOctets".to_string(),
        metric_type: "snmp.interface".to_string(),
        ..Default::default()
    };
    let series_key = "quiet-interface-if4";

    for slot in 0..30u64 {
        let value = if slot % 2 == 0 { 0.0 } else { 0.01 };
        let tv = engine
            .evaluate_transition(series_key, value, slot * SEC, profile)
            .expect("verdict");
        assert!(tv.cusum_drift.is_none());
    }

    let mut records = Vec::new();
    for slot in 30..36u64 {
        let observed_at_unix_nano = slot * SEC;
        let tv = engine
            .evaluate_transition(series_key, 1_000_000.0, observed_at_unix_nano, profile)
            .expect("verdict");
        if let Some(drift) = tv.cusum_drift {
            let point = MetricPoint {
                value: tv.verdict.sample_value,
                observed_at_unix_nano,
                if_index: 4,
                ..Default::default()
            };
            let record =
                cusum_drift_record(&resource, &metric, &point, series_key, &tv.verdict, drift);
            records.push(addon_sdk::ocsf::decode(&record.payload).unwrap());
        }
    }

    for slot in 36..39u64 {
        let observed_at_unix_nano = slot * SEC;
        let tv = engine
            .evaluate_transition(series_key, 0.0, observed_at_unix_nano, profile)
            .expect("verdict");
        if let Some(drift) = tv.cusum_drift {
            let point = MetricPoint {
                value: tv.verdict.sample_value,
                observed_at_unix_nano,
                if_index: 4,
                ..Default::default()
            };
            let record =
                cusum_drift_record(&resource, &metric, &point, series_key, &tv.verdict, drift);
            records.push(addon_sdk::ocsf::decode(&record.payload).unwrap());
        }
    }

    assert!(
        !records.is_empty(),
        "the burst should still produce a bounded drift record"
    );
    assert_eq!(
        records
            .iter()
            .filter(|event| event["transition"] == "open")
            .count(),
        1,
        "quiet-interface burst should mint at most one open episode"
    );
    assert!(
        records.iter().all(|event| event["anomaly"]["score"]
            .as_f64()
            .is_some_and(|score| score <= 50.0)),
        "all persisted drift scores must be capped at 50: {records:?}"
    );
    assert!(
        records.iter().all(|event| event["severity_id"] != 5),
        "edge drift must never mint Critical by itself: {records:?}"
    );
}

/// A recurring bulk transfer on an interface (the shape that paged ~100 times a
/// day per device on demo): a 6-sample burst every 30 minutes over a quiet
/// baseline. With the recent-burst envelope the series opens at most once; the
/// same series WITHOUT the envelope reopens on every burst (the control that
/// proves the envelope is what changed). A burst three times the recent
/// magnitude still opens.
#[test]
fn harness_periodic_burst_interface_opens_once_then_stays_silent() {
    const MINUTE_NS: u64 = 60 * 1_000_000_000;
    const CYCLE: u64 = 30;
    const CYCLES: u64 = 12;

    fn periodic_value(slot: u64) -> f64 {
        let phase = slot % CYCLE;
        if (20..26).contains(&phase) {
            700_000.0
        } else {
            14_000.0 + ((slot % 7) as f64) * 500.0
        }
    }

    fn run(profile: SeriesProfile) -> (Vec<u64>, usize) {
        let cfg = EngineConfig {
            window_size: 300,
            min_samples: 30,
            n_sigma: 3.0,
            confirm_slots: 5,
            max_series: 10,
            episode_update_interval_secs: 1_000_000,
            ..EngineConfig::default()
        };
        let mut engine = DetectorEngine::new(cfg);
        let series = "periodic-burst-if4";
        let mut opens = Vec::new();

        for slot in 0..(CYCLE * CYCLES) {
            if let Some(tv) =
                engine.evaluate_transition(series, periodic_value(slot), slot * MINUTE_NS, profile)
                && tv.transition == AnomalyTransition::Open
            {
                opens.push(slot);
            }
        }

        // A burst three times the recent envelope must still confirm.
        let mut tall_opens = 0;
        for slot in (CYCLE * CYCLES)..(CYCLE * CYCLES + 6) {
            if let Some(tv) =
                engine.evaluate_transition(series, 2_100_000.0, slot * MINUTE_NS, profile)
                && tv.transition == AnomalyTransition::Open
            {
                tall_opens += 1;
            }
        }

        (opens, tall_opens)
    }

    let metric = Metric {
        name: "ifHCInOctets".to_string(),
        metric_type: "snmp.interface".to_string(),
        ..Default::default()
    };
    let enveloped = counter_series_profile(&metric);
    assert!(
        enveloped.burst_envelope.is_some(),
        "interface byte rates enable the burst envelope by default"
    );
    let control = SeriesProfile {
        burst_envelope: None,
        ..enveloped
    };

    let (control_opens, _) = run(control);
    assert!(
        control_opens.len() >= 3,
        "control: without the envelope the recurring burst must keep reopening (got {control_opens:?})"
    );

    let (opens, tall_opens) = run(enveloped);
    assert!(
        opens.len() <= 1,
        "recurring bursts within the recent envelope must not keep reopening (opens at {opens:?})"
    );
    assert_eq!(
        tall_opens, 1,
        "a burst 3x the recent envelope must still open"
    );
}

#[test]
fn harness_diurnal_interface_without_baseline_stays_bounded_and_adopts_a_shift() {
    const MINUTE_NS: u64 = 60 * 1_000_000_000;
    const SLOTS_PER_DAY: u64 = 24 * 60;
    const DIURNAL_DAYS: u64 = 3;

    let mut engine = DetectorEngine::new(EngineConfig::default());
    let profile = counter_series_profile(&Metric {
        name: "ifOutUcastPkts".to_string(),
        metric_type: "snmp.interface".to_string(),
        ..Default::default()
    });
    let series_key = "diurnal-interface-if49";
    let mut open_count = 0_u64;
    let mut adopted_clear_count = 0_u64;
    let mut max_stored_score = 0.0_f64;
    let resource = MetricResource {
        agent_id: "agent-snmp".to_string(),
        host_id: "snmp-poller".to_string(),
        device_id: "switch-a".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "ifOutUcastPkts".to_string(),
        metric_type: "snmp.interface".to_string(),
        ..Default::default()
    };

    // Production-like interface traffic: quiet nights around 15 pkt/s and a
    // daytime ramp/plateau between 40 and 75 pkt/s. No seasonal baseline is
    // installed, so only the rolling spike path may emit an episode.
    for slot in 0..(DIURNAL_DAYS * SLOTS_PER_DAY) {
        let minute = slot % SLOTS_PER_DAY;
        let value = match minute {
            0..=359 | 1_200..=1_439 => 15.0 + (slot % 3) as f64,
            360..=719 => 40.0 + (minute - 360) as f64 * (35.0 / 359.0),
            720..=959 => 75.0,
            _ => 75.0 - (minute - 960) as f64 * (35.0 / 239.0),
        };
        let tv = engine
            .evaluate_transition(series_key, value, slot * MINUTE_NS, profile)
            .expect("diurnal verdict");
        if tv.transition == AnomalyTransition::Open {
            open_count = open_count.saturating_add(1);
        }
    }

    assert!(
        open_count <= DIURNAL_DAYS,
        "ordinary diurnal traffic must stay bounded to <= one spike episode/day, saw {open_count}"
    );

    // A stable, non-saturated level shift must not remain anomalous forever.
    // The production interface profile adopts after 300 continuously anomalous
    // samples, then the rebuilt baseline must remain quiet at the new level.
    let shift_start = DIURNAL_DAYS * SLOTS_PER_DAY;
    for offset in 0..420u64 {
        let tv = engine
            .evaluate_transition(
                series_key,
                10_000.0,
                (shift_start + offset) * MINUTE_NS,
                profile,
            )
            .expect("sustained-shift verdict");
        if tv.transition == AnomalyTransition::Open {
            open_count = open_count.saturating_add(1);
        }
        if tv.transition == AnomalyTransition::Clear
            && tv.clear_reason == Some(SpikeClearReason::Adopted)
        {
            adopted_clear_count = adopted_clear_count.saturating_add(1);
        }
        if tv.transition != AnomalyTransition::None {
            let point = MetricPoint {
                value: tv.verdict.sample_value,
                observed_at_unix_nano: (shift_start + offset) * MINUTE_NS,
                if_index: 49,
                ..Default::default()
            };
            let record = verdict_record(
                &resource,
                &metric,
                &point,
                series_key,
                &tv.verdict,
                tv.transition,
                tv.episode,
            );
            let event: serde_json::Value =
                addon_sdk::ocsf::decode(&record.payload).expect("spike OCSF payload");
            max_stored_score = max_stored_score.max(
                event["anomaly"]["score"]
                    .as_f64()
                    .expect("stored anomaly score"),
            );
        }
    }

    assert_eq!(
        adopted_clear_count, 1,
        "the sustained level shift must clear exactly once through spike adoption"
    );
    assert!(
        open_count <= DIURNAL_DAYS + 1,
        "the diurnal run plus one sustained shift must remain episode-bounded, saw {open_count} opens"
    );
    assert!(
        max_stored_score <= 50.0,
        "stored spike evidence must stay bounded at 50, saw {max_stored_score}"
    );
}

#[test]
fn harness_regime_change_adopts_once_then_stays_silent_for_seven_days() {
    const SLOT_NS: u64 = 30 * 1_000_000_000;
    const SLOTS_PER_DAY: u64 = 24 * 60 * 2;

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
        drift_clear_slots: 10_000,
        drift_adopt_after_samples: 600,
        episode_update_interval_secs: 1_000_000,
        reopen_cooldown_secs: 600,
        anchor_max_age_secs: 1_000_000,
        ..EngineConfig::default()
    };
    let mut engine = DetectorEngine::new(cfg);
    let profile = SeriesProfile {
        min_std_floor: 1.0,
        drift_mode: DriftMode::Always,
        ..SeriesProfile::default()
    };

    for slot in 0..30u64 {
        let value = 100.0 + if slot % 2 == 0 { 1.0 } else { -1.0 };
        let tv = engine
            .evaluate_transition("regime", value, slot * SLOT_NS, profile)
            .expect("verdict");
        assert!(tv.cusum_drift.is_none());
    }

    let mut open_count = 0_u64;
    let mut adopted_clear_count = 0_u64;
    let mut adopted_at_slot = None;
    let end_slot = 30 + (SLOTS_PER_DAY * 8);

    for slot in 30..end_slot {
        let tv = engine
            .evaluate_transition("regime", 115.0, slot * SLOT_NS, profile)
            .expect("verdict");

        if let Some(drift) = tv.cusum_drift {
            if adopted_at_slot.is_some() {
                panic!("adopted regime level reopened after adoption at slot {slot}: {drift:?}");
            }

            if drift.transition == AnomalyTransition::Open {
                open_count = open_count.saturating_add(1);
            }
            if drift.clear_reason == Some(DriftClearReason::Adopted) {
                adopted_clear_count = adopted_clear_count.saturating_add(1);
                adopted_at_slot = Some(slot);
            }
        }

        if let Some(adopted_at) = adopted_at_slot
            && slot.saturating_sub(adopted_at) >= SLOTS_PER_DAY * 7
        {
            break;
        }
    }

    assert_eq!(open_count, 1, "a benign regime change should open once");
    assert_eq!(
        adopted_clear_count, 1,
        "a benign regime change should clear once via adoption"
    );
    assert!(
        adopted_at_slot.is_some(),
        "persistent +3 sigma regime change should be adopted"
    );
}
