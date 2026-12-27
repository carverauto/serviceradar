use std::borrow::Cow;

use serde_json::{Value, json};
use serviceradar_telemetry_proto::state_input;
use sha2::{Digest, Sha256};

use super::*;
use crate::tables::DatasetId;
use crate::transforms::events::transform_events;
use crate::transforms::logs::nul;

fn zen_bundle_digest(stream: &str, subject: &str, key: &str, jdm: &str) -> String {
    const SCHEMA: &str = "serviceradar.zen.ruleset.v1";
    let mut hash = Sha256::new();
    for s in [SCHEMA, stream, subject, key, jdm] {
        hash.update(s.len().to_string().as_bytes());
        hash.update(b":");
        hash.update(s.as_bytes());
    }
    format!("sha256:{}", hex::encode(hash.finalize()))
}

#[test]
fn nul_helpers_borrow_clean_inputs_and_replace_nul_otherwise() {
    let clean = "clean-utf8-λ";
    let clean_cow = nul::replace_nul_cow(clean);
    assert!(matches!(clean_cow, Cow::Borrowed(_)));
    assert!(std::ptr::eq(clean_cow.as_ref(), clean));

    let clean_json = r#"{"service":"svc-a","msg":"ok"}"#;
    let clean_json_cow = nul::replace_json_nul_cow(clean_json);
    assert!(matches!(clean_json_cow, Cow::Borrowed(_)));
    assert!(std::ptr::eq(clean_json_cow.as_ref(), clean_json));

    assert_eq!(nul::replace_nul_cow("a\0b\0"), "a\u{FFFD}b\u{FFFD}");
    assert_eq!(
        nul::replace_json_nul_cow(r#"{"a":"x\u0000y","lit":"\\u0000","odd":"\\\u0000"}"#),
        "{\"a\":\"x\u{FFFD}y\",\"lit\":\"\\\\u0000\",\"odd\":\"\\\\\u{FFFD}\"}"
    );
}

#[test]
fn json_log_replaces_nul_in_text_keys_and_values_and_keeps_literal_escape() {
    let payload = br#"{"service_name":"svc\u0000a","body":"bad\u0000msg","attributes":{"k\u00001":"v\u00001","lit":"\\u0000"}}"#;
    let mut sinks = ndjson_sinks();
    assert_eq!(
        run(&msg("logs.auth.sshd", payload), &mut sinks),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(row["service_name"], "svc\u{FFFD}a");
    assert_eq!(row["body"], "bad\u{FFFD}msg");
    assert_eq!(row["attributes"]["k\u{FFFD}1"], "v\u{FFFD}1");
    assert_eq!(row["attributes"]["lit"], "\\u0000");
    assert!(row["attributes"].get("k\u{0000}1").is_none());
}

#[test]
fn otlp_log_replaces_nul_bytes_across_columns_and_attributes() {
    let mut record = Vec::new();
    pb::fixed64(1, 1_700_000_000_000_000_000, &mut record);
    pb::str(3, "ERR\0OR", &mut record);
    pb::bytes(5, &pb::any_str("before\0after"), &mut record);
    pb::bytes(6, &pb::kv_str("detail", "x\0y"), &mut record);
    let mut resource = Vec::new();
    pb::bytes(1, &pb::kv_str("service.name", "svc\0otlp"), &mut resource);
    let mut scope_logs = Vec::new();
    pb::bytes(2, &record, &mut scope_logs);
    let mut rl = Vec::new();
    pb::bytes(1, &resource, &mut rl);
    pb::bytes(2, &scope_logs, &mut rl);
    let mut req = Vec::new();
    pb::bytes(1, &rl, &mut req);

    let mut sinks = ndjson_sinks();
    assert_eq!(
        run(&msg("logs.otel", &req), &mut sinks),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(row["severity_text"], "ERR\u{FFFD}OR");
    assert_eq!(row["body"], "before\u{FFFD}after");
    assert_eq!(row["service_name"], "svc\u{FFFD}otlp");
    assert_eq!(row["attributes"]["detail"], "x\u{FFFD}y");
    assert_eq!(
        row["resource_attributes"]["service.name"],
        "svc\u{FFFD}otlp"
    );
}

#[test]
fn promotion_alert_request_replaces_nul_in_alert_fields_and_config() {
    let reg = SnapshotRegistry::new();
    let rules = json!({
        "promotion_rules": [{
            "rule_id": "promo-nul-test",
            "name": "Alert\0Title",
            "match": {"subject_prefix": "logs.auth."},
            "event": {
                "severity_id": 4,
                "alert": {
                    "enabled": true,
                    "title": "Cfg\0Title",
                    "description": "Cfg\0Desc"
                }
            }
        }]
    });
    apply_test_snapshot(&reg, "rule_set", &serde_json::to_vec(&rules).unwrap());
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let payload = br#"{"service_name":"app\u0000svc","body":"boom\u0000here"}"#;
    let mut sinks = ndjson_sinks();
    let mut out = TransformOutputs::default();
    assert_eq!(
        transform(
            &msg("logs.auth.sshd", payload),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let alert_req = out
        .state_inputs
        .iter()
        .find_map(|s| match s.payload.as_ref() {
            Some(state_input::Payload::PromotionAlertRequest(r)) => Some(r),
            _ => None,
        })
        .expect("expected PromotionAlertRequest");
    assert_eq!(alert_req.title, "Alert\u{FFFD}Title");
    assert_eq!(alert_req.description, "boom\u{FFFD}here");
    assert_eq!(alert_req.service_name, "app\u{FFFD}svc");
    let cfg: Value = serde_json::from_str(&alert_req.alert_config_json).unwrap();
    assert_eq!(cfg["title"], "Cfg\u{FFFD}Title");
    assert_eq!(cfg["description"], "Cfg\u{FFFD}Desc");
}

#[test]
fn ocsf_event_replaces_nul_in_text_json_and_default_raw_data() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let payload = br#"{"id":"019bc186-e5d0-706b-bc94-0d3c741db8fc","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1,"message":"ev\u0000msg","metadata":{"note":"m\u0000v","lit":"\\u0000"}}"#;
    let mut sinks = ndjson_sinks();
    let mut out = TransformOutputs::default();
    assert_eq!(
        transform_events(
            DatasetId::Events,
            &msg("events.ocsf.test", payload),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::Events)[0];
    assert_eq!(row["message"], "ev\u{FFFD}msg");
    assert_eq!(row["metadata"]["note"], "m\u{FFFD}v");
    assert_eq!(row["metadata"]["lit"], "\\u0000");
    let raw = row["raw_data"].as_str().unwrap();
    assert!(raw.contains("ev\u{FFFD}msg") && raw.contains("m\u{FFFD}v"));
    assert!(!raw.contains("ev\\u0000msg") && !raw.contains("m\\u0000v"));
    assert!(raw.contains(r#"\\u0000"#));
}

#[test]
fn trapd_json_payload_with_partial_decode_and_varbinds_preserves_all_fields() {
    let varbind_empty = json!({
        "oid": "1.3.6.1.2.1.31.1.1.1.18.7",
        "value": "OCTET STRING: ",
        "type": "OCTET STRING"
    });
    let varbind_bin = json!({
        "oid": "1.3.6.1.2.1.2.2.1.6.7",
        "value": "OCTET STRING: 0x02005e100001",
        "type": "OCTET STRING",
        "raw": "02005e100001"
    });
    let payload = serde_json::to_vec(&json!({
        "source": "192.0.2.10:50162",
        "source_ip": "192.0.2.10",
        "version": "V1",
        "body": "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.10: 0x02005e100001",
        "varbinds": [varbind_empty, varbind_bin],
        "attributes": {
            "snmp": {
                "pdu_type": "trap-v1",
                "trap": {"oid": "1.3.6.1.6.3.1.1.5.3"},
                "uptime": 4242,
                "enterprise": "1.3.6.1.4.1.99999.7",
                "agent_address": "192.0.2.7",
                "generic_trap": 2,
                "specific_trap": 0,
                "partial": true,
                "undecoded_varbind": 3,
                "undecoded_bytes": 40
            }
        }
    }))
    .unwrap();

    // Without zen_bundle: trapd metadata and partial-decode flags are preserved verbatim.
    let mut sinks_plain = ndjson_sinks();
    assert_eq!(
        run(&msg("logs.snmp", &payload), &mut sinks_plain),
        TransformOutcome::Stored
    );
    let snmp_plain = &rows(&sinks_plain, TableId::Logs)[0]["attributes"]["snmp"];
    assert_eq!(snmp_plain["pdu_type"], "trap-v1");
    assert_eq!(snmp_plain["trap"]["oid"], "1.3.6.1.6.3.1.1.5.3");
    assert_eq!(snmp_plain["uptime"], 4242);
    assert_eq!(snmp_plain["partial"], true);
    assert_eq!(snmp_plain["undecoded_varbind"], 3);
    assert_eq!(snmp_plain["undecoded_bytes"], 40);
    assert!(snmp_plain.get("community").is_none());

    // With snmp_severity zen_bundle: varbinds (including raw hex), trap_oid, and detail are
    // projected beside all trapd metadata and partial-decode fields.
    let snmp_jdm = serde_json::to_string(&json!({
        "nodes": [
            {"id": "inputNode", "type": "inputNode", "name": "Request", "position": {"x": 80, "y": 150}},
            {
                "id": "setSeverity",
                "type": "expressionNode",
                "name": "Set SNMP Severity",
                "position": {"x": 300, "y": 150},
                "content": {
                    "expressions": [
                        {"id": "exprSnmpSource", "key": "attributes.snmp.source", "value": "source"},
                        {"id": "exprSnmpVersion", "key": "attributes.snmp.version", "value": "version"},
                        {"id": "exprSnmpVarbinds", "key": "attributes.snmp.varbinds", "value": "varbinds"},
                        {"id": "exprTrapOid", "key": "attributes.snmp.trap_oid", "value": "raw = attributes.snmp.trap.oid ?? (filter(varbinds ?? [], #.oid == '1.3.6.1.6.3.1.1.4.1.0' or #.oid == '.1.3.6.1.6.3.1.1.4.1.0')[0] ?? {}).value ?? ''; extract(raw, '^[^:]+:\\s*(.+)$')[1] ?? raw"},
                        {"id": "exprDetail", "key": "attributes.snmp.detail", "value": "raw = (filter(varbinds ?? [], #.oid != '1.3.6.1.2.1.1.3.0' and #.oid != '.1.3.6.1.2.1.1.3.0' and #.oid != '1.3.6.1.6.3.1.1.4.1.0' and #.oid != '.1.3.6.1.6.3.1.1.4.1.0' and #.oid != '1.3.6.1.6.3.18.1.4.0' and #.oid != '.1.3.6.1.6.3.18.1.4.0' and not matches(#.value ?? '', '^(TIMETICKS|COUNTER32|COUNTER64|INTEGER|UNSIGNED32|BOOLEAN|NULL)\\b') and not matches(trim(#.value ?? ''), '^\\d+$') and not matches(trim(#.value ?? ''), '^(OCTET STRING:)?$'))[0] ?? {}).value ?? ''; extract(raw, '^[^:]+:\\s*(.+)$')[1] ?? raw"},
                        {"id": "expr2", "key": "source", "value": "'snmp'"},
                        {"id": "expr3", "key": "service_name", "value": "'snmp'"}
                    ]
                }
            },
            {"id": "outputNode", "type": "outputNode", "name": "Response", "position": {"x": 560, "y": 150}}
        ],
        "edges": [
            {"id": "e1", "sourceId": "inputNode", "targetId": "setSeverity", "type": "edge"},
            {"id": "e2", "sourceId": "setSeverity", "targetId": "outputNode", "type": "edge"},
            {"id": "e3", "sourceId": "inputNode", "targetId": "outputNode", "type": "edge"}
        ]
    }))
    .unwrap();
    let digest = zen_bundle_digest("TEST", "logs.snmp", "snmp_severity", &snmp_jdm);
    let bundle = serde_json::to_vec(&json!({
        "bundles": [{
            "schema": "serviceradar.zen.ruleset.v1",
            "stream_name": "TEST",
            "subject": "logs.snmp",
            "rules": [{"key": "snmp_severity", "jdm": snmp_jdm}],
            "digest": digest
        }]
    }))
    .unwrap();
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(&reg, "zen_bundle", &bundle);
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut sinks = ndjson_sinks();
    assert_eq!(
        transform(
            &msg("logs.snmp", &payload),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut TransformOutputs::default()
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(row["source"], "snmp");
    assert_eq!(row["service_name"], "snmp");
    assert_eq!(row["source_ip"], "192.0.2.10");
    let snmp = &row["attributes"]["snmp"];
    assert_eq!(snmp["source"], "192.0.2.10:50162");
    assert_eq!(snmp["version"], "V1");
    assert_eq!(snmp["trap_oid"], "1.3.6.1.6.3.1.1.5.3");
    assert_eq!(snmp["detail"], "0x02005e100001");
    assert_eq!(snmp["varbinds"], json!([varbind_empty, varbind_bin]));
    assert_eq!(snmp["pdu_type"], "trap-v1");
    assert_eq!(snmp["trap"]["oid"], "1.3.6.1.6.3.1.1.5.3");
    assert_eq!(snmp["uptime"], 4242);
    assert_eq!(snmp["enterprise"], "1.3.6.1.4.1.99999.7");
    assert_eq!(snmp["agent_address"], "192.0.2.7");
    assert_eq!(snmp["generic_trap"], 2);
    assert_eq!(snmp["specific_trap"], 0);
    assert_eq!(snmp["partial"], true);
    assert_eq!(snmp["undecoded_varbind"], 3);
    assert_eq!(snmp["undecoded_bytes"], 40);
    assert!(snmp.get("community").is_none());
}
