use super::*;

#[tokio::test]
async fn one_busy_core_does_not_emit_host_cpu_aggregate_open() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 2,
        max_series: 20,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let start = 1_812_456_000_000_000_000_u64;
    let sample_time = |slot: u64| start + (slot * 30 * 1_000_000_000);
    let mostly_idle = [(0, 25.0), (1, 25.0), (2, 25.0), (3, 25.0)];

    for ts in 1..=8 {
        let frame = metric_feed_frame_from_batch(
            ts,
            sysmon_cpu_multi_core_batch(&mostly_idle, sample_time(ts)),
        );
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }
    assert_no_batch(&mut rx);

    let one_busy = [(0, 95.0), (1, 25.0), (2, 25.0), (3, 25.0)];
    for ts in 9..=11 {
        let frame = metric_feed_frame_from_batch(
            ts,
            sysmon_cpu_multi_core_batch(&one_busy, sample_time(ts)),
        );
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }

    let batch = rx
        .try_recv()
        .expect("single busy core emits per-core event");
    assert_eq!(batch.records.len(), 1);
    let event: serde_json::Value = addon_sdk::ocsf::decode(&batch.records[0].payload).unwrap();
    assert_eq!(event["source_identity"]["tags"]["core_id"], "0");
    assert!(
        event["source_identity"]["series_key"]
            .as_str()
            .expect("series key")
            .contains(&tag_component("core_id", "0"))
    );
    assert_no_batch(&mut rx);
}

#[tokio::test]
async fn host_wide_cpu_saturation_emits_critical_eligible_host_aggregate() {
    let engine = Arc::new(Mutex::new(DetectorEngine::new(EngineConfig {
        window_size: 50,
        min_samples: 5,
        n_sigma: 3.0,
        confirm_slots: 2,
        max_series: 20,
        critical_min_duration_secs: 1,
        ..EngineConfig::default()
    })));
    let (tx, mut rx) = broadcast::channel(8);
    let telemetry_drops = telemetry_drop_counters();
    let scoring_health = Arc::new(Mutex::new(ScoringHealth::default()));
    let start = 1_812_456_000_000_000_000_u64;
    let sample_time = |slot: u64| start + (slot * 30 * 1_000_000_000);
    let idle = [(0, 25.0), (1, 25.0), (2, 25.0), (3, 25.0)];
    let saturated = [(0, 95.0), (1, 95.0), (2, 95.0), (3, 95.0)];

    for ts in 1..=8 {
        let frame =
            metric_feed_frame_from_batch(ts, sysmon_cpu_multi_core_batch(&idle, sample_time(ts)));
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }
    assert_no_batch(&mut rx);

    for ts in 9..=11 {
        let frame = metric_feed_frame_from_batch(
            ts,
            sysmon_cpu_multi_core_batch(&saturated, sample_time(ts)),
        );
        process_frame(&engine, &tx, &telemetry_drops, &scoring_health, &frame).await;
    }

    let batch = rx.try_recv().expect("host-wide saturation emits events");
    let events = batch
        .records
        .iter()
        .map(|record| addon_sdk::ocsf::decode(&record.payload).expect("OCSF protobuf"))
        .collect::<Vec<_>>();
    let host = events
        .iter()
        .find(|event| event["source_identity"]["tags"].get("core_id").is_none())
        .expect("host aggregate event");

    assert_eq!(events.len(), 5);
    assert_eq!(host["severity_id"], 5);
    assert_eq!(host["anomaly"]["sample_value"], 95.0);
    assert_eq!(
        host["source_identity"]["series_key"],
        [
            "v2".to_string(),
            safe_component("partition", "demo"),
            safe_component("identity", "device-a"),
            safe_component("metric", "cpu.usage_percent"),
        ]
        .join("|")
    );
}
