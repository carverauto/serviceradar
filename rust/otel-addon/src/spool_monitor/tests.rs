use super::*;

fn sample(pct: f64, eviction: bool, now: u64) -> Sample {
    Sample {
        utilization_pct: pct,
        eviction_active: eviction,
        now_secs: now,
    }
}

#[test]
fn rises_once_past_warn_threshold_without_per_sample_spam() {
    let mut machine = ThresholdMachine::default();
    assert_eq!(machine.observe(sample(50.0, false, 0)), None);
    let emit = machine.observe(sample(81.0, false, 30)).expect("rise");
    assert_eq!(emit.kind, EmitKind::Rise);
    assert_eq!(emit.state, SpoolState::Warn);
    assert_eq!(emit.previous, SpoolState::Ok);
    // Staying warm emits nothing (heartbeat not yet due).
    assert_eq!(machine.observe(sample(83.0, false, 60)), None);
    assert_eq!(machine.observe(sample(88.0, false, 90)), None);
}

#[test]
fn warn_clears_with_hysteresis() {
    let mut machine = ThresholdMachine::default();
    machine.observe(sample(85.0, false, 0)).expect("rise");
    // 78% is below the 80% rise threshold but above the 75% clear
    // threshold: still warn, no flapping.
    assert_eq!(machine.observe(sample(78.0, false, 30)), None);
    let emit = machine.observe(sample(74.0, false, 60)).expect("clear");
    assert_eq!(emit.kind, EmitKind::Clear);
    assert_eq!(emit.state, SpoolState::Ok);
    assert_eq!(emit.previous, SpoolState::Warn);
}

#[test]
fn critical_rises_at_95_and_steps_down_through_warn() {
    let mut machine = ThresholdMachine::default();
    let emit = machine.observe(sample(96.0, false, 0)).expect("rise");
    assert_eq!(emit.kind, EmitKind::Rise);
    assert_eq!(emit.state, SpoolState::Critical);
    assert_eq!(emit.previous, SpoolState::Ok);
    // 92% is below 95 but above the 90% clear threshold: still critical.
    assert_eq!(machine.observe(sample(92.0, false, 30)), None);
    let emit = machine.observe(sample(89.0, false, 60)).expect("clear");
    assert_eq!(emit.kind, EmitKind::Clear);
    assert_eq!(emit.state, SpoolState::Warn);
    let emit = machine.observe(sample(60.0, false, 90)).expect("clear");
    assert_eq!(emit.kind, EmitKind::Clear);
    assert_eq!(emit.state, SpoolState::Ok);
}

#[test]
fn critical_clears_straight_to_ok_when_pressure_vanishes() {
    let mut machine = ThresholdMachine::default();
    machine.observe(sample(99.0, false, 0)).expect("rise");
    let emit = machine.observe(sample(10.0, false, 30)).expect("clear");
    assert_eq!(emit.state, SpoolState::Ok);
    assert_eq!(emit.previous, SpoolState::Critical);
}

#[test]
fn active_eviction_is_critical_even_at_low_utilization() {
    // Eviction below max_bytes means the free-disk floor is bounding:
    // utilization alone must not mask data loss.
    let mut machine = ThresholdMachine::default();
    let emit = machine.observe(sample(40.0, true, 0)).expect("rise");
    assert_eq!(emit.kind, EmitKind::Rise);
    assert_eq!(emit.state, SpoolState::Critical);
    // Eviction continuing keeps it critical without re-emitting.
    assert_eq!(machine.observe(sample(40.0, true, 30)), None);
    // Eviction stopping at low utilization clears.
    let emit = machine.observe(sample(40.0, false, 60)).expect("clear");
    assert_eq!(emit.kind, EmitKind::Clear);
    assert_eq!(emit.state, SpoolState::Ok);
}

#[test]
fn heartbeat_fires_only_while_elevated_and_only_when_due() {
    let mut machine = ThresholdMachine::with_heartbeat(300);
    machine.observe(sample(85.0, false, 1_000)).expect("rise");
    assert_eq!(machine.observe(sample(85.0, false, 1_299)), None);
    let emit = machine
        .observe(sample(85.0, false, 1_301))
        .expect("heartbeat");
    assert_eq!(emit.kind, EmitKind::Heartbeat);
    assert_eq!(emit.state, SpoolState::Warn);
    // The heartbeat resets the timer.
    assert_eq!(machine.observe(sample(85.0, false, 1_400)), None);
    let emit = machine
        .observe(sample(85.0, false, 1_602))
        .expect("second heartbeat");
    assert_eq!(emit.kind, EmitKind::Heartbeat);

    // Never a heartbeat in the ok state.
    machine.observe(sample(10.0, false, 1_700)).expect("clear");
    assert_eq!(machine.observe(sample(10.0, false, 9_999)), None);
}

#[test]
fn ocsf_event_payload_carries_required_fields_and_usage_attributes() {
    let snap = SpoolUsageSnapshot {
        spool_bytes_used: 220 * 1024 * 1024,
        spool_max_bytes: 256 * 1024 * 1024,
        utilization_pct: 85.94,
        free_disk_bytes: Some(700 * 1024 * 1024),
        min_free_disk_bytes: 512 * 1024 * 1024,
        evicted: EvictionCounters {
            traces: 3,
            logs: 2,
            metrics: 1,
            derived_metrics: 0,
            other: 0,
        },
        spool_dir: "/var/lib/serviceradar/otel-spool".to_string(),
    };
    let emit = Emit {
        kind: EmitKind::Rise,
        state: SpoolState::Warn,
        previous: SpoolState::Ok,
    };
    let event = build_spool_usage_event(emit, &snap, "evt-1", 1_750_000_000_000_000_000);

    // The five fields db-event-writer's parseOCSFEvent requires non-zero.
    assert_eq!(event["id"], "evt-1");
    assert_eq!(event["class_uid"], 1008);
    assert_eq!(event["category_uid"], 1);
    assert_eq!(event["type_uid"], 100801);
    assert_eq!(event["activity_id"], 1);

    assert_eq!(event["severity_id"], 3);
    assert_eq!(event["severity"], "Medium");
    assert_eq!(event["status_code"], "otel_spool_warn");
    assert_eq!(event["log_name"], "otel.spool");
    assert_eq!(event["log_provider"], "otel-collector");
    assert_eq!(event["time"], 1_750_000_000_000_000_000i64);
    assert!(event["message"].as_str().unwrap().contains("85.9%"));

    let unmapped = &event["unmapped"];
    assert_eq!(unmapped["addon_id"], "otel-collector");
    assert_eq!(unmapped["event_kind"], "rise");
    assert_eq!(unmapped["state"], "warn");
    assert_eq!(unmapped["previous_state"], "ok");
    assert_eq!(unmapped["spool_bytes_used"], 220 * 1024 * 1024);
    assert_eq!(unmapped["spool_max_bytes"], 256 * 1024 * 1024);
    assert_eq!(unmapped["utilization_pct"], 85.9);
    assert_eq!(unmapped["free_disk_bytes"], 700 * 1024 * 1024);
    assert_eq!(unmapped["min_free_disk_bytes"], 512 * 1024 * 1024);
    assert_eq!(unmapped["evicted_records"]["traces"], 3);
    assert_eq!(unmapped["evicted_records"]["logs"], 2);
    assert_eq!(unmapped["evicted_records"]["metrics"], 1);
    assert_eq!(unmapped["evicted_records"]["derived_metrics"], 0);
    assert_eq!(unmapped["evicted_records"]["total"], 6);
    assert_eq!(unmapped["spool_dir"], "/var/lib/serviceradar/otel-spool");
}

#[test]
fn free_disk_bytes_serializes_null_when_unprobeable() {
    let snap = SpoolUsageSnapshot {
        spool_bytes_used: 0,
        spool_max_bytes: 1,
        utilization_pct: 0.0,
        free_disk_bytes: None,
        min_free_disk_bytes: 0,
        evicted: EvictionCounters::default(),
        spool_dir: String::new(),
    };
    let emit = Emit {
        kind: EmitKind::Clear,
        state: SpoolState::Ok,
        previous: SpoolState::Warn,
    };
    let event = build_spool_usage_event(emit, &snap, "evt-2", 1);
    assert!(event["unmapped"]["free_disk_bytes"].is_null());
    assert_eq!(event["severity_id"], 1);
}

#[test]
fn spool_usage_batch_is_an_ocsf_event_record_from_this_addon() {
    let snap = SpoolUsageSnapshot {
        spool_bytes_used: 10,
        spool_max_bytes: 100,
        utilization_pct: 10.0,
        free_disk_bytes: Some(1_000),
        min_free_disk_bytes: 500,
        evicted: EvictionCounters::default(),
        spool_dir: "/tmp/spool".to_string(),
    };
    let emit = Emit {
        kind: EmitKind::Heartbeat,
        state: SpoolState::Critical,
        previous: SpoolState::Critical,
    };
    let batch = spool_usage_batch(emit, &snap, "9.9.9");

    let source = batch.source.expect("source set");
    assert_eq!(source.source_type, ADDON_ID);
    assert_eq!(batch.records.len(), 1);
    let record = &batch.records[0];
    assert_eq!(
        record.payload_kind,
        addon_sdk::pb::TelemetryPayloadKind::OcsfEvent as i32
    );
    let parsed_event_id = Uuid::parse_str(&record.event_id).expect("event_id is a valid UUID");
    assert_eq!(parsed_event_id.get_version(), Some(uuid::Version::SortRand));
    assert!(record.event_time_unix_nano > 0);

    let event: Value = addon_sdk::ocsf::decode(&record.payload).unwrap();
    assert_eq!(event["id"], record.event_id.as_str());
    assert_eq!(event["class_uid"], 1008);
    assert_eq!(event["unmapped"]["event_kind"], "heartbeat");
    assert_eq!(event["unmapped"]["state"], "critical");

    // Schema metadata mirrors the other OCSF-producing add-ons.
    assert_eq!(
        record
            .metadata
            .get(addon_sdk::SIGNAL_SCHEMA_METADATA_PRODUCER_ID)
            .map(String::as_str),
        Some("otel-collector")
    );
    assert_eq!(
        record
            .metadata
            .get(addon_sdk::SIGNAL_SCHEMA_METADATA_PAYLOAD_KIND)
            .map(String::as_str),
        Some("ocsf_event")
    );
}
