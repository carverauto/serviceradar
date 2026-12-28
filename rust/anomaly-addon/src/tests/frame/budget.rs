use super::*;

#[tokio::test]
async fn process_frame_budget_sheds_with_accounted_rollup_and_storm_entry() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 20,
        emission_budget_per_tick: 2,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let series = ["s0", "s1", "s2", "s3", "s4"];

    for ts in 1..=8 {
        let warm: Vec<_> = series.iter().map(|series| (*series, 100.0)).collect();
        process_frame(
            &engine,
            &tx,
            &telemetry_drops,
            &scoring_health,
            &metric_feed_frame_from_batch(ts, multi_series_custom_batch(&warm, ts)),
        )
        .await;
    }
    assert_no_batch(&mut rx);

    let high: Vec<_> = series.iter().map(|series| (*series, 1_000.0)).collect();
    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &metric_feed_frame_from_batch(9, multi_series_custom_batch(&high, 9)),
    )
    .await;

    let batch = rx.try_recv().expect("telemetry batch");
    assert_eq!(batch.records.len(), 3, "2 opens + 1 emission shed rollup");
    let events: Vec<serde_json::Value> = batch
        .records
        .iter()
        .map(|record| addon_sdk::ocsf::decode(&record.payload).expect("OCSF protobuf"))
        .collect();
    let anomaly_count = events
        .iter()
        .filter(|event| event["event_type"].as_str() == Some("anomaly"))
        .count();
    let rollup = events
        .iter()
        .find(|event| event["status_code"].as_str() == Some("anomaly_emission_shed"))
        .expect("emission shed rollup");

    assert_eq!(anomaly_count, 2);
    assert_eq!(rollup["unmapped"]["detected_transitions"], 5);
    assert_eq!(rollup["unmapped"]["emitted_transitions"], 2);
    assert_eq!(rollup["unmapped"]["budget_shed"], 3);
    assert_eq!(rollup["unmapped"]["accounted_transitions"], 3);
    assert_eq!(rollup["unmapped"]["storm_entered"], true);
}

#[tokio::test]
async fn sustained_sysmon_cpu_spike_emits_one_open_then_one_clear_with_episode_window() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 2,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let start = 1_812_456_000_000_000_000_u64;
    let sample_time = |slot: u64| start + (slot * 30 * 1_000_000_000);

    for ts in 1..=8 {
        let frame =
            metric_feed_frame_from_batch(ts, sysmon_cpu_core_batch(1, 25.0, sample_time(ts)));
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }
    assert_no_batch(&mut rx);

    for ts in 9..=11 {
        let frame =
            metric_feed_frame_from_batch(ts, sysmon_cpu_core_batch(1, 95.0, sample_time(ts)));
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }

    let open = recv_single_event(&mut rx);
    assert_no_batch(&mut rx);
    let expected_open_time = sample_time(10);

    assert_eq!(open["status"], "open");
    assert_eq!(open["anomaly"]["state"], "anomaly_open");
    assert_eq!(open["time"], (expected_open_time / 1_000_000) as i64);
    assert_eq!(open["anomaly"]["observed_at_unix_nano"], expected_open_time);
    assert_eq!(
        open["anomaly"]["episode_started_at_unix_nano"],
        sample_time(9)
    );
    assert_eq!(
        open["anomaly"]["episode_ended_at_unix_nano"],
        expected_open_time
    );
    assert_eq!(open["anomaly"]["episode_peak_value"], 95.0);
    assert_eq!(open["anomaly"]["episode_peak_at_unix_nano"], sample_time(9));
    assert_eq!(open["anomaly"]["consecutive_anomalous"], 2);
    assert!(
        !open["anomaly"]["signals"]
            .as_array()
            .expect("signals array")
            .is_empty()
    );
    assert_eq!(open["device_uid"], "device-a");
    assert_eq!(open["device_id"], "device-a");
    assert_eq!(open["source_identity"]["agent_id"], "agent-a");
    assert_eq!(open["source_identity"]["host_id"], "host-a");
    assert_eq!(open["source_identity"]["device_id"], "device-a");
    assert_eq!(open["source_identity"]["partition"], "demo");
    assert_eq!(open["source_identity"]["metric_name"], "cpu.usage_percent");
    assert_eq!(open["source_identity"]["metric_class"], "sysmon.cpu");
    assert_eq!(
        open["source_identity"]["series_key"],
        [
            "v2".to_string(),
            safe_component("partition", "demo"),
            safe_component("identity", "device-a"),
            safe_component("metric", "cpu.usage_percent"),
            tag_component("core_id", "1"),
            tag_component("label", "cpu1"),
        ]
        .join("|")
    );
    assert_eq!(open["source_identity"]["tags"]["core_id"], "1");
    assert_eq!(open["source_identity"]["tags"]["label"], "cpu1");

    for ts in 12..=14 {
        let frame =
            metric_feed_frame_from_batch(ts, sysmon_cpu_core_batch(1, 25.0, sample_time(ts)));
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }

    let clear = recv_single_event(&mut rx);
    assert_no_batch(&mut rx);
    let expected_clear_time = sample_time(13);

    assert_eq!(clear["status"], "inactive");
    assert_eq!(clear["anomaly"]["state"], "anomaly_clear");
    assert_eq!(clear["anomaly"]["detector_state"], "clean");
    assert_eq!(clear["time"], (expected_clear_time / 1_000_000) as i64);
    assert_eq!(
        clear["anomaly"]["observed_at_unix_nano"],
        expected_clear_time
    );
    assert_eq!(
        clear["anomaly"]["episode_started_at_unix_nano"],
        sample_time(9)
    );
    assert_eq!(
        clear["anomaly"]["episode_ended_at_unix_nano"],
        expected_clear_time
    );
    assert_eq!(clear["anomaly"]["episode_peak_value"], 95.0);
    assert_eq!(
        clear["anomaly"]["episode_peak_at_unix_nano"],
        sample_time(9)
    );
}

#[tokio::test]
async fn short_cpu_spike_inside_one_evaluation_slot_does_not_open() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 2,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let start = 1_812_456_000_000_000_000_u64;
    let sample_time = |seconds: u64| start + (seconds * 1_000_000_000);

    // Warm enough completed CPU evaluation slots. CPU points are max-aggregated
    // into 30s slots before the detector sees them.
    for slot in 1..=8 {
        let ts = slot * 30;
        let frame =
            metric_feed_frame_from_batch(slot, sysmon_cpu_core_batch(1, 25.0, sample_time(ts)));
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }
    assert_no_batch(&mut rx);

    // Multiple high-frequency points inside one 30s CPU slot are one anomalous
    // evaluation slot, not enough to satisfy confirm_slots=2.
    for offset in [1, 5, 10, 20, 29] {
        let frame = metric_feed_frame_from_batch(
            100 + offset,
            sysmon_cpu_core_batch(1, 97.0, sample_time(9 * 30 + offset)),
        );
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }

    // Advancing into following clean slots evaluates the spike slot once, then
    // resets the pending confirmation before it can open.
    for slot in [10, 11] {
        let frame = metric_feed_frame_from_batch(
            slot,
            sysmon_cpu_core_batch(1, 25.0, sample_time(slot * 30)),
        );
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }

    assert_no_batch(&mut rx);
}

#[tokio::test]
async fn recurring_cpu_spikes_separated_by_clean_slots_do_not_accumulate_confirmation() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 2,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let start = 1_812_456_000_000_000_000_u64;
    let sample_time = |slot: u64| start + (slot * 30 * 1_000_000_000);

    for ts in 1..=8 {
        let frame =
            metric_feed_frame_from_batch(ts, sysmon_cpu_core_batch(1, 25.0, sample_time(ts)));
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }
    assert_no_batch(&mut rx);

    // These are recurring, visible CPU peaks, but each peak is only one completed
    // CPU evaluation slot. The clean slot between peaks resets pending
    // confirmation, so normal periodic bursts do not accumulate into an open
    // anomaly.
    for (feed_id, slot, value) in [
        (100, 9, 97.0),
        (101, 10, 25.0),
        (102, 11, 97.0),
        (103, 12, 25.0),
        (104, 13, 97.0),
        (105, 14, 25.0),
        (106, 15, 25.0),
    ] {
        let frame = metric_feed_frame_from_batch(
            feed_id,
            sysmon_cpu_core_batch(1, value, sample_time(slot)),
        );
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }

    assert_no_batch(&mut rx);
}

#[tokio::test]
async fn process_frame_does_not_emit_raw_cusum_drift_without_a_baseline() {
    // End-to-end through the production frame path: a gentle upward ramp the
    // rolling z-score absorbs into its mean must not produce raw/frozen-anchor
    // drift when the metric class has no delivered seasonal baseline.
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 30,
        n_sigma: 3.0,
        confirm_slots: 1,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(128);
    let telemetry_drops = telemetry_drop_counters();

    // Warm a tight stationary baseline so the CUSUM anchor freezes at ~(100, 1).
    for ts in 0..30u64 {
        let v = 100.0 + if ts % 2 == 0 { 1.0 } else { -1.0 };
        process_anomaly_value(&engine, &tx, &telemetry_drops, v, ts + 1).await;
    }
    // Gentle ramp: each step is sub-threshold for the rolling z-score.
    for i in 1..=30u64 {
        let v = 100.0 + 0.4 * i as f64;
        process_anomaly_value(&engine, &tx, &telemetry_drops, v, 30 + i).await;
    }

    let mut methods = Vec::new();
    let mut drift_event: Option<serde_json::Value> = None;
    while let Ok(batch) = rx.try_recv() {
        for record in batch.records {
            let event: serde_json::Value = addon_sdk::ocsf::decode(&record.payload).unwrap();
            let method = event["detector_method"]
                .as_str()
                .unwrap_or_default()
                .to_string();
            if method == "cusum_drift" && drift_event.is_none() {
                drift_event = Some(event.clone());
            }
            methods.push(method);
        }
    }

    assert!(
        !methods.iter().any(|m| m == "rolling_robust_zscore"),
        "the point z-score must NOT have flagged the gradual ramp (it missed it)"
    );
    assert!(
        drift_event.is_none(),
        "raw drift without a baseline must stay silent, saw methods: {methods:?}"
    );
}

#[tokio::test]
async fn multi_core_cpu_points_do_not_count_as_consecutive_samples_for_one_series() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 2,
        max_series: 10,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let start = 1_812_456_000_000_000_000_u64;
    let sample_time = |slot: u64| start + (slot * 30 * 1_000_000_000);

    for ts in 1..=8 {
        let frame =
            metric_feed_frame_from_batch(ts, sysmon_cpu_debug_spike_batch(25.0, sample_time(ts)));
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }

    let first_spike =
        metric_feed_frame_from_batch(9, sysmon_cpu_debug_spike_batch(95.0, sample_time(9)));
    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &first_spike,
    )
    .await;
    assert_no_batch(&mut rx);

    let second_spike =
        metric_feed_frame_from_batch(10, sysmon_cpu_debug_spike_batch(95.0, sample_time(10)));
    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &second_spike,
    )
    .await;
    assert_no_batch(&mut rx);

    let third_spike =
        metric_feed_frame_from_batch(11, sysmon_cpu_debug_spike_batch(95.0, sample_time(11)));
    process_frame(
        &engine,
        &tx,
        &telemetry_drops,
        &scoring_health,
        &third_spike,
    )
    .await;

    let batch = rx.try_recv().expect("sustained spike emits one batch");
    assert_eq!(batch.records.len(), 5);

    let events = batch
        .records
        .iter()
        .map(|record| addon_sdk::ocsf::decode(&record.payload).expect("OCSF protobuf"))
        .collect::<Vec<_>>();
    let series_keys = events
        .iter()
        .map(|event| {
            event["source_identity"]["series_key"]
                .as_str()
                .unwrap()
                .to_string()
        })
        .collect::<std::collections::BTreeSet<_>>();
    let host_events = events
        .iter()
        .filter(|event| event["source_identity"]["tags"].get("core_id").is_none())
        .collect::<Vec<_>>();
    let per_core_events = events
        .iter()
        .filter(|event| event["source_identity"]["tags"].get("core_id").is_some())
        .count();

    assert_eq!(series_keys.len(), 5);
    assert_eq!(per_core_events, 4);
    assert_eq!(host_events.len(), 1);
    assert_eq!(
        host_events[0]["source_identity"]["series_key"],
        [
            "v2".to_string(),
            safe_component("partition", "demo"),
            safe_component("identity", "device-a"),
            safe_component("metric", "cpu.usage_percent"),
        ]
        .join("|")
    );
}
