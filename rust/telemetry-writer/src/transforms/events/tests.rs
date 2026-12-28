// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

use super::*;
use crate::arena::{ScratchArena, SinkFormat, TableRowSink};
use crate::tables::{DatasetId, TableId};
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};
use serde_json::Value;
use snapshot_client::SnapshotRegistry;

fn make_sinks() -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksNdJson, 4096, 16))
        .collect()
}

fn base_msg<'a>(subject: &'a str, payload: &'a [u8]) -> MessageView<'a> {
    MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream: "EVENTS",
        stream_seq: 1,
        ingest_identity: "agent:a1",
        ingest_agent_id: "a1",
        ingest_partition: "default",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: 1_750_000_000_000_000,
    }
}

#[test]
fn events_rejects_metric_payload_and_writes_34_columns() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let metric_msg = base_msg(
        "events.ocsf",
        br#"{"schema":"serviceradar.metric.v1","id":"1"}"#,
    );
    let res = transform_events(
        DatasetId::Events,
        &metric_msg,
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert!(matches!(res, TransformOutcome::DeadLetter { .. }));

    let valid = br#"{"id":"evt-1","time":"2026-01-02T03:04:05Z","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1,"severity_id":3,"message":"hello"}"#;
    let msg = base_msg("events.ocsf", valid);
    let res = transform_events(
        DatasetId::Events,
        &msg,
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);

    let sink = sink_for(&mut sinks, TableId::Events).unwrap();
    assert_eq!(sink.row_count(), 1);
    let row: Value = serde_json::from_slice(sink.bytes()).unwrap();
    assert_eq!(
        row.as_object().unwrap().len(),
        TableId::Events.starrocks_columns().len()
    );
}

#[test]
fn pdns_requires_class_4003() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let wrong =
        br#"{"id":"1","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1}"#;
    for name in [
        "pdns.ocsf",
        "pdns.ocsf.v1.b017.example",
        "pdns.ocsf.example",
    ] {
        let res = crate::transforms::dispatch_dataset(
            DatasetId::PowerDns,
            &base_msg(name, wrong),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert!(
            matches!(res, TransformOutcome::DeadLetter { reason, .. } if reason == "non_dns_event_on_pdns")
        );
        assert_eq!(sinks[TableId::Events.index()].row_count(), 0);
    }

    let ok = br#"{"id":"1","class_uid":4003,"category_uid":4,"type_uid":400301,"activity_id":1}"#;
    let res = transform_events(
        DatasetId::PowerDns,
        &base_msg("pdns.ocsf", ok),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
}

#[test]
fn horizon_projects_outage_and_republishes_fresh() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let payload = br#"{
        "id":"h1","time":"2025-06-15T10:00:00Z","class_uid":1008,"category_uid":1,
        "type_uid":100801,"activity_id":1,"log_name":"horizon.outage",
        "unmapped":{"outage_id":"out-1","entity_type":"prefix","entity_key":"203.0.113.0/24","covering_prefix":"203.0.113.0/24","status":"active"}
    }"#;
    let mut msg = base_msg("events.horizon", payload);
    msg.received_at_us = parse_timestamp_micros("2025-06-15T10:00:10Z").unwrap();
    out.processing_time_us = Some(msg.received_at_us);

    let res = transform_events(
        DatasetId::Events,
        &msg,
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(
        sink_for(&mut sinks, TableId::HorizonOutages)
            .unwrap()
            .row_count(),
        1
    );
    assert_eq!(out.republishes.len(), 1);
    assert_eq!(
        out.republishes[0].subject,
        "serviceradar.horizon.outages.prefix"
    );

    out.clear();
    out.processing_time_us = Some(msg.received_at_us + 3_600_000_000);
    let res = transform_events(
        DatasetId::Events,
        &msg,
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert!(out.republishes.is_empty());
    let events = &sinks[TableId::Events.index()];
    let rows = events.slices();
    assert_eq!(rows.len(), 2);
    assert_eq!(
        &events.bytes()[..rows[0].end],
        &events.bytes()[rows[1].start..]
    );
}

#[test]
fn falco_attributes_and_decomposes_findings() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(
        &reg,
        "device_attribution",
        br#"{"agents":[{"agent_id":"a1","device_uid":"sr:example"}]}"#,
    );
    for (tag, class, expected) in [
        ("vuln", None, 2002),
        ("cis", None, 2003),
        ("runtime", None, 2004),
        ("vuln", Some("2003"), 2003),
    ] {
        let payload = serde_json::to_vec(&serde_json::json!({
            "hostname":"node.example.com","rule":"Example","priority":"Warning","class_uid":class,
            "tags":[tag,"mitre_execution","T1059"],"output_fields":{"proc.name":"example"}
        }))
        .unwrap();
        let mut sinks = make_sinks();
        let mut out = TransformOutputs::default();
        transform_falco(
            &base_msg("falco.logs", &payload),
            &ctx_for(&reg),
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap();
        let row: Value =
            serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
        assert_eq!(row["class_uid"], expected);
        assert_eq!(json_col(&row, "device")["uid"], "sr:example");
        assert_eq!(json_col(&row, "observables")[0]["name"], "node.example.com");
        let meta = json_col(&row, "metadata");
        assert_eq!(meta["finding_info"]["title"], "Example");
        assert_eq!(meta["attacks"][0]["technique"]["uid"], "T1059");
        assert_eq!(meta["attacks"][0]["tactic"]["uid"], "TA0002");
        assert_eq!(
            meta["security_signal"]["diagnostics"]["process"]["name"],
            "example"
        );
    }
}

#[test]
fn falco_writes_logs_events_and_service_catalog() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let payload = br#"{"rule":"Terminal shell in container","priority":"Critical","output":"shell spawned","hostname":"node-01","time":"2026-01-02T03:04:05Z","output_fields":{"proc.name":"bash"}}"#;
    let res = transform_falco(
        &base_msg("falco.logs", payload),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(sink_for(&mut sinks, TableId::Logs).unwrap().row_count(), 1);
    assert_eq!(
        sink_for(&mut sinks, TableId::Events).unwrap().row_count(),
        1
    );
    assert_eq!(out.state_inputs.len(), 1);
    let log_row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Logs).unwrap().bytes()).unwrap();
    let evt_row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
    assert_eq!(
        log_row.as_object().unwrap().len(),
        TableId::Logs.starrocks_columns().len()
    );
    assert_eq!(
        evt_row.as_object().unwrap().len(),
        TableId::Events.starrocks_columns().len()
    );
}

fn ctx_for(reg: &SnapshotRegistry) -> TransformContext<'_> {
    TransformContext {
        snapshots: reg,
        starrocks_enabled: true,
        msg_idx: 0,
    }
}

fn run(dataset: DatasetId, subject: &str, payload: &[u8]) -> (TransformOutcome, Option<Value>) {
    let reg = SnapshotRegistry::new();
    let ctx = ctx_for(&reg);
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = crate::transforms::dispatch_dataset(
        dataset,
        &base_msg(subject, payload),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    let sink = sink_for(&mut sinks, TableId::Events).unwrap();
    let row = (sink.row_count() == 1).then(|| serde_json::from_slice(sink.bytes()).unwrap());
    (res, row)
}

fn json_col(row: &Value, key: &str) -> Value {
    match &row[key] {
        Value::String(s) => serde_json::from_str(s).unwrap(),
        other => other.clone(),
    }
}

#[test]
fn ocsf_normalizes_non_container_fields_and_out_of_range_ints() {
    let payload = br#"{"id":"evt-2","time":"2026-01-02T03:04:05Z","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1,"severity_id":99999999999,"metadata":"plain","observables":"[{\"name\":\"ip\",\"value\":\"192.0.2.7\"}]","raw_data":42}"#;
    let (res, row) = run(DatasetId::Events, "events.ocsf", payload);
    assert_eq!(res, TransformOutcome::Stored);
    let row = row.unwrap();
    assert_eq!(json_col(&row, "metadata"), serde_json::json!({}));
    assert_eq!(
        json_col(&row, "observables"),
        serde_json::json!([{"name":"ip","value":"192.0.2.7"}])
    );
    assert_eq!(row["severity_id"], 1);
    assert!(row["raw_data"].is_null());
}

#[test]
fn ocsf_out_of_range_class_uid_is_missing_required() {
    let payload = br#"{"id":"evt-3","class_uid":4294967296,"category_uid":1,"type_uid":100801,"activity_id":1}"#;
    let (res, row) = run(DatasetId::Events, "events.ocsf", payload);
    assert!(row.is_none());
    match res {
        TransformOutcome::DeadLetter { reason, .. } => {
            assert_eq!(reason, "missing_required_ocsf_fields")
        }
        other => panic!("expected dead letter, got {other:?}"),
    }
}

#[test]
fn ocsf_rejects_non_object_payload() {
    let (res, row) = run(DatasetId::Events, "events.ocsf", b"[1,2]");
    assert!(matches!(res, TransformOutcome::DeadLetter { .. }));
    assert!(row.is_none());
}

#[test]
fn axis_normalizes_mac_and_records_payload_in_unmapped() {
    let payload = br#"{"topic":"tns1:Device/IO/Port","timestamp":"2026-01-02T03:04:05Z","mac":"00-00-5e-00-53-01","ip":"192.0.2.10","message":{"source":{"port":"1"},"data":{"state":"1"}}}"#;
    let (res, row) = run(
        DatasetId::AxisMqtt,
        "mqtt.events.axis.site01.cam01.io",
        payload,
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row = row.unwrap();
    assert_eq!(json_col(&row, "device")["mac"], "00005E005301");
    let unmapped = json_col(&row, "unmapped");
    assert_eq!(unmapped["axis_mqtt_payload"]["mac"], "00-00-5e-00-53-01");
    assert_eq!(unmapped["notification"]["topic"], "tns1:Device/IO/Port");
    assert_eq!(
        unmapped["notification"]["timestamp"],
        "2026-01-02T03:04:05Z"
    );
    assert!(unmapped["notification"]["serial"].is_null());
    assert_eq!(
        unmapped["notification"]["source"],
        serde_json::json!({"port":"1"})
    );
}

#[test]
fn axis_mac_falls_back_to_serial() {
    let payload = br#"{"topic":"tns1:Device/IO/Port","serial":"00005e0053ba","message":{"data":{"state":"0"}}}"#;
    let (res, row) = run(
        DatasetId::AxisMqtt,
        "mqtt.events.axis.site01.cam02.io",
        payload,
    );
    assert_eq!(res, TransformOutcome::Stored);
    let device = json_col(&row.unwrap(), "device");
    assert_eq!(device["mac"], "00005E0053BA");
    assert_eq!(device["serial"], "00005e0053ba");
}

#[test]
fn axis_rejects_non_object_source() {
    let payload = br#"{"topic":"tns1:Device/IO/Port","message":{"source":"cam","data":{}}}"#;
    let (res, row) = run(
        DatasetId::AxisMqtt,
        "mqtt.events.axis.site01.cam03.io",
        payload,
    );
    assert!(matches!(res, TransformOutcome::DeadLetter { .. }));
    assert!(row.is_none());
}

#[test]
fn falco_rejects_array_payload_and_keeps_payload_as_unmapped() {
    let (res, row) = run(DatasetId::Falco, "falco.logs", br#"[{"rule":"x"}]"#);
    assert!(matches!(res, TransformOutcome::DeadLetter { .. }));
    assert!(row.is_none());

    let payload = br#"{"rule":"Read sensitive file","priority":"Warning","output":"file opened","hostname":"host01.example.com","time":"2026-01-02T03:04:05Z"}"#;
    let (res, row) = run(DatasetId::Falco, "falco.logs", payload);
    assert_eq!(res, TransformOutcome::Stored);
    let unmapped = json_col(&row.unwrap(), "unmapped");
    assert_eq!(unmapped["rule"], "Read sensitive file");
    assert_eq!(unmapped["hostname"], "host01.example.com");
}

fn assert_is_uuid_v7_with_ts(id: &str, expected_ts_ms: u64) {
    assert_eq!(id.len(), 36, "expected canonical UUID length: {id}");
    assert_eq!(&id[14..15], "7", "expected UUIDv7 version nibble: {id}");
    assert!(
        matches!(id.as_bytes()[19], b'8' | b'9' | b'a' | b'b'),
        "expected RFC 9562 variant nibble: {id}"
    );
    let ts_prefix = format!("{expected_ts_ms:012x}");
    let actual_ts = format!("{}{}", &id[0..8], &id[9..13]);
    assert_eq!(actual_ts, ts_prefix, "UUIDv7 timestamp mismatch: {id}");
}

#[test]
fn ocsf_preserves_valid_uuid_v7_and_converts_legacy_uuid_v4() {
    let v7 = "019b1000-177b-7e95-84aa-aea84f94fc1f";
    let v7_payload = format!(
        r#"{{"id":"{v7}","time":"2026-01-02T03:04:05Z","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1}}"#
    );
    let (res, row) = run(DatasetId::Events, "events.ocsf", v7_payload.as_bytes());
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(row.unwrap()["id"].as_str().unwrap(), v7);

    let legacy_a = "00000000-0000-4000-8000-000000000123";
    let legacy_b = "00000000-0000-4000-8000-000000000124";
    let ts_str = "2026-01-02T03:04:05Z";
    let expected_ms =
        crate::transforms::ids::timestamp_ms_from_micros(parse_timestamp_micros(ts_str).unwrap());
    let payload_a = format!(
        r#"{{"id":"{legacy_a}","time":"{ts_str}","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1}}"#
    );
    let payload_b = format!(
        r#"{{"id":"{legacy_b}","time":"{ts_str}","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1}}"#
    );
    let (_, row_a1) = run(DatasetId::Events, "events.ocsf", payload_a.as_bytes());
    let (_, row_a2) = run(DatasetId::Events, "events.ocsf", payload_a.as_bytes());
    let (_, row_b) = run(DatasetId::Events, "events.ocsf", payload_b.as_bytes());
    let id_a1 = row_a1.unwrap()["id"].as_str().unwrap().to_owned();
    let id_a2 = row_a2.unwrap()["id"].as_str().unwrap().to_owned();
    let id_b = row_b.unwrap()["id"].as_str().unwrap().to_owned();
    assert_ne!(id_a1, legacy_a);
    assert_eq!(id_a1, id_a2);
    assert_ne!(id_a1, id_b);
    assert_is_uuid_v7_with_ts(&id_a1, expected_ms);
    assert_is_uuid_v7_with_ts(&id_b, expected_ms);
}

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

fn apply_test_snapshot(reg: &SnapshotRegistry, name: &str, bytes: &[u8]) {
    let manifest = snapshot_client::SnapshotManifest {
        name: name.to_owned(),
        version: 1,
        sha256: snapshot_client::sha256_hex(bytes),
        published_at_ns: 1_750_000_000_000_000_000,
        storage: snapshot_client::SnapshotStorage::Kv {
            bucket: "TEST".to_owned(),
            key: name.to_owned(),
        },
    };
    reg.apply_snapshot_bytes(&manifest, bytes).unwrap();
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

mod inventory;
