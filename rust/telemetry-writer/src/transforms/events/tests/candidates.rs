// Licensed under the Apache License, Version 2.0

use super::*;

#[test]
fn falco_preserves_uuid_v7_converts_v4_and_uses_received_at_fallback() {
    let v7 = "019b1000-177b-7e95-84aa-aea84f94fc1f";
    let v7_payload = format!(
        r#"{{"uuid":"{v7}","rule":"Rule A","priority":"Warning","output":"hit","time":"2026-01-02T03:04:05Z"}}"#
    );
    let (res, row) = run(DatasetId::Falco, "falco.logs", v7_payload.as_bytes());
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(row.unwrap()["id"].as_str().unwrap(), v7);

    let legacy = "00000000-0000-4000-8000-000000000123";
    let no_ts_payload = format!(r#"{{"uuid":"{legacy}","rule":"Rule B","priority":"Warning"}}"#);
    let (_, row_1) = run(DatasetId::Falco, "falco.logs", no_ts_payload.as_bytes());
    let (_, row_2) = run(DatasetId::Falco, "falco.logs", no_ts_payload.as_bytes());
    let id_1 = row_1.unwrap()["id"].as_str().unwrap().to_owned();
    let id_2 = row_2.unwrap()["id"].as_str().unwrap().to_owned();
    assert_ne!(id_1, legacy);
    assert_eq!(id_1, id_2);
    assert_is_uuid_v7_with_ts(&id_1, 1_750_000_000_000);
}

#[test]
fn event_candidates_honor_inline_max_bytes_populate_read_fields_and_defer() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(&reg, "settings", br#"{"candidate_inline_max_bytes":400}"#);

    let rule_json = serde_json::json!({
        "event_rules": [{
            "rule_id": "evt-rule-1", "alert":{"title":"{attributes.detail}"},
            "rule_revision": 1,
            "name": "evt-rule-1",
            "enabled": true,
            "priority": 50,
            "signal": "event",
            "match": {
                "subject_prefix": "events.ocsf",
                "attribute_equals": { "link_state": "down", "body":"inner" },
                "body_contains":"link down"
            },
            "group_by": ["link_state"]
        }]
    });
    apply_test_snapshot(&reg, "rule_set", &serde_json::to_vec(&rule_json).unwrap());

    let ctx = ctx_for(&reg);
    let mut out = TransformOutputs::default();
    let mut sinks = make_sinks();
    let payload = br#"{"id":"evt-9","time":"2026-01-02T03:04:05Z","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1,"source":"snmp","log_name":"events.ocsf","message":"link down on ge-0/0/1","unmapped":{"log_attributes":{"link_state":"down","body":"inner","detail":"example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail example interface detail "}}}"#;
    let mut arena = ScratchArena::with_defaults();
    let msg = base_msg("events.ocsf", payload);
    assert_eq!(
        transform_events(
            DatasetId::Events,
            &msg,
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    assert!(out.candidates.is_empty());
    assert_eq!(out.deferred_candidates.len(), 1);
    let cand = &out.deferred_candidates[0];
    assert!(cand.truncated_to_reference);
    assert!(cand.inline_payload_json.is_empty());
    let read_fields: Value = serde_json::from_str(&cand.rule_read_fields_json).unwrap();
    assert_eq!(
        read_fields,
        serde_json::json!({
            "attributes.link_state":"down","attributes.body":"inner","group.link_state":"down",
            "subject_prefix":"events.ocsf","body":"link down on ge-0/0/1"
        })
    );
    assert!(prost::Message::encoded_len(cand) <= 400);
    let event = serde_json::from_slice(payload).unwrap();
    for _ in 0..8 {
        out.clear();
        assert_eq!(out.candidate_pool.len(), 1);
        helpers::emit_event_candidates(
            &ctx,
            "019b1000-177b-7e95-84aa-aea84f94fc1f",
            msg.received_at_us,
            &event,
            &mut out,
        );
        assert_eq!(out.deferred_candidates.len(), 1);
    }
}

#[test]
fn axis_ws_event_applies_topic_classification_and_state() {
    let cases = [
        (
            "axis-camera",
            "tns1:VideoSource/Tampering",
            serde_json::json!({"tampering": true}),
            4,
            "High",
            "high",
            "AXIS event: tns1:VideoSource/Tampering (active)",
        ),
        (
            "axis-camera",
            "tns1:VideoSource/Tampering",
            serde_json::json!({"tampering": "false"}),
            1,
            "Informational",
            "informational",
            "AXIS event: tns1:VideoSource/Tampering (cleared)",
        ),
        (
            "axis-camera",
            "tns1:RuleEngine/CellMotionDetector/Motion",
            serde_json::json!({}),
            2,
            "Low",
            "low",
            "AXIS event: tns1:RuleEngine/CellMotionDetector/Motion",
        ),
        (
            "axis-camera",
            "tns1:VideoSource/Tampering",
            serde_json::json!({"active": null, "triggered": 0}),
            1,
            "Informational",
            "informational",
            "AXIS event: tns1:VideoSource/Tampering (cleared)",
        ),
        (
            "other-provider",
            "tns1:VideoSource/Tampering",
            serde_json::json!({"tampering": true}),
            3,
            "Medium",
            "medium",
            "original message",
        ),
    ];

    for (provider, topic, data, exp_sev_id, exp_sev, exp_level, exp_msg) in cases {
        let payload = serde_json::to_vec(&serde_json::json!({
            "id": "evt-axis-ws",
            "time": "2026-01-02T03:04:05Z",
            "class_uid": 1008,
            "category_uid": 1,
            "type_uid": 100801,
            "activity_id": 1,
            "severity_id": 3,
            "severity": "Medium",
            "log_level": "medium",
            "message": "original message",
            "log_provider": provider,
            "unmapped": {
                "axis_ws_payload": {
                    "params": {
                        "notification": {
                            "topic": topic,
                            "message": { "data": data }
                        }
                    }
                }
            }
        }))
        .unwrap();
        let (res, row) = run(DatasetId::Events, "events.axis", &payload);
        assert_eq!(res, TransformOutcome::Stored);
        let row = row.unwrap();
        assert_eq!(row["severity_id"], exp_sev_id);
        assert_eq!(row["severity"], exp_sev);
        assert_eq!(row["log_level"], exp_level);
        assert_eq!(row["message"], exp_msg);
    }
}

#[test]
fn axis_mqtt_emits_metadata_envelope_and_falls_back_to_device_attribution_ip() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(
        &reg,
        "axis_mqtt",
        br#"{"mqtt_devices":[{"client_id":"00005E005399","device_uid":"sr:cam-mac-99"}]}"#,
    );
    apply_test_snapshot(
        &reg,
        "device_attribution",
        br#"{"addresses":[{"partition":"default","ip":"192.0.2.77","confirmed":true,"device_uid":"sr:cam-ip-77"}]}"#,
    );
    let ctx = ctx_for(&reg);
    let mut arena = ScratchArena::with_defaults();

    // MAC match in axis_mqtt snapshot wins and metadata envelope matches Elixir.
    let p_mac = br#"{"topic":"tns1:Device/IO/Port","timestamp":"2026-01-02T03:04:05Z","mac":"00:00:5e:00:53:99","ip":"192.0.2.77","message":{"data":{"state":"1"}}}"#;
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let msg = base_msg("mqtt.events.axis.site01.cam99.io", p_mac);
    assert_eq!(
        transform_axis_mqtt(&msg, &ctx, &mut arena, &mut sinks, &mut out).unwrap(),
        TransformOutcome::Stored
    );
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
    assert_eq!(json_col(&row, "device")["uid"], "sr:cam-mac-99");
    let meta = json_col(&row, "metadata");
    assert_eq!(meta["version"], "1.7.0");
    assert_eq!(
        meta["product"],
        serde_json::json!({"vendor_name": "AXIS", "name": "AXIS OS MQTT"})
    );
    assert_eq!(
        meta["logged_time"],
        chrono::DateTime::from_timestamp_micros(msg.received_at_us)
            .unwrap()
            .to_rfc3339_opts(chrono::SecondsFormat::Micros, true)
    );

    // No axis_mqtt match -> falls back to device_attribution confirmed IP.
    let p_ip = br#"{"topic":"tns1:Device/IO/Port","timestamp":"2026-01-02T03:04:05Z","ip":"192.0.2.77","message":{"data":{"state":"1"}}}"#;
    let mut sinks = make_sinks();
    assert_eq!(
        transform_axis_mqtt(
            &base_msg("mqtt.events.axis.site01.cam77.io", p_ip),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut TransformOutputs::default(),
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
    assert_eq!(json_col(&row, "device")["uid"], "sr:cam-ip-77");

    // Neither snapshot matches -> keeps axis:<id> fallback.
    let p_none = br#"{"topic":"tns1:Device/IO/Port","serial":"cam-unmapped","ip":"203.0.113.9","message":{"data":{"state":"1"}}}"#;
    let mut sinks = make_sinks();
    assert_eq!(
        transform_axis_mqtt(
            &base_msg("mqtt.events.axis.site01.cam00.io", p_none),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut TransformOutputs::default(),
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
    assert_eq!(json_col(&row, "device")["uid"], "axis:cam-unmapped");
}

#[test]
fn falco_extracts_agent_id_and_src_endpoint() {
    let p1 = br#"{"rule":"Net connect","priority":"Warning","time":"2026-01-02T03:04:05Z","output_fields":{"service_radar.agent_id":"agent-lab-01","fd.sip":"192.0.2.44"}}"#;
    let (res, row) = run(DatasetId::Falco, "falco.logs", p1);
    assert_eq!(res, TransformOutcome::Stored);
    let row = row.unwrap();
    assert_eq!(row["src_endpoint_ip"], "192.0.2.44");
    assert_eq!(
        json_col(&row, "src_endpoint"),
        serde_json::json!({"ip": "192.0.2.44"})
    );
    assert_eq!(json_col(&row, "unmapped")["falco_agent_id"], "agent-lab-01");

    let p2 = br#"{"rule":"Host alert","priority":"Warning","agent_id":"agent-lab-02","device_ip":"198.51.100.12","time":"2026-01-02T03:04:05Z"}"#;
    let (res, row) = run(DatasetId::Falco, "falco.logs", p2);
    assert_eq!(res, TransformOutcome::Stored);
    let row = row.unwrap();
    assert_eq!(row["src_endpoint_ip"], "198.51.100.12");
    assert_eq!(
        json_col(&row, "src_endpoint"),
        serde_json::json!({"ip": "198.51.100.12"})
    );
    assert_eq!(json_col(&row, "unmapped")["falco_agent_id"], "agent-lab-02");

    // Existing falco_agent_id is preserved as-is without duplicate JSON keys.
    let p3 = br#"{"rule":"Existing","priority":"Warning","falco_agent_id":"agent-existing","agent_id":"agent-other","time":"2026-01-02T03:04:05Z"}"#;
    let reg = SnapshotRegistry::new();
    let ctx = ctx_for(&reg);
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let res = transform_falco(
        &base_msg("falco.logs", p3),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let raw_bytes = sink_for(&mut sinks, TableId::Events).unwrap().bytes();
    let raw_row = std::str::from_utf8(raw_bytes).unwrap();
    // Appears once inside `raw_data` (escaped) and once inside `unmapped` (not twice).
    let unmapped_idx = raw_row.find("\"unmapped\":").unwrap();
    let unmapped_slice = &raw_row[unmapped_idx
        ..raw_row[unmapped_idx..]
            .find('}')
            .map(|i| unmapped_idx + i + 1)
            .unwrap()];
    assert_eq!(unmapped_slice.matches("falco_agent_id").count(), 1);
    let row: Value = serde_json::from_slice(raw_bytes).unwrap();
    assert_eq!(
        json_col(&row, "unmapped")["falco_agent_id"],
        "agent-existing"
    );
    assert!(row["src_endpoint_ip"].is_null());
    assert_eq!(json_col(&row, "src_endpoint"), serde_json::json!({}));
}
