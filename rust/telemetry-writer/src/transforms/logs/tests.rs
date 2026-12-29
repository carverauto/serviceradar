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

//! Regression tests for the `logs` transform and shared OTLP wire helpers.
//! All payloads are hand-built synthetic protobuf.

use serde_json::Value;
use serviceradar_telemetry_proto::CandidateKind;
use snapshot_client::SnapshotRegistry;

use super::helpers::derive_log_row_uuid;
use super::{candidate_kind, transform, wire};
use crate::arena::{ScratchArena, SinkFormat, TableRowSink};
use crate::tables::TableId;
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};

pub(crate) mod pb;

pub(crate) fn ndjson_sinks() -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksNdJson, 8192, 16))
        .collect()
}

pub(crate) fn rows(sinks: &[TableRowSink], table: TableId) -> Vec<Value> {
    let sink = sinks.iter().find(|s| s.table() == table).unwrap();
    sink.slices()
        .iter()
        .map(|sl| serde_json::from_slice(&sink.bytes()[sl.start..sl.end]).unwrap())
        .collect()
}
pub(crate) fn msg<'a>(subject: &'a str, payload: &'a [u8]) -> MessageView<'a> {
    MessageView {
        subject,
        payload,
        nats_msg_id: Some("test-msg-1"),
        stream: "TEST",
        stream_seq: 7,
        ingest_identity: "",
        ingest_agent_id: "",
        ingest_partition: "",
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

fn run(m: &MessageView<'_>, sinks: &mut [TableRowSink]) -> TransformOutcome {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut out = TransformOutputs::default();
    transform(m, &ctx, &mut arena, sinks, &mut out).unwrap()
}

/// `ExportLogsServiceRequest` whose `ResourceLogs` and `ScopeLogs` put the
/// repeated child (field 2) before the context message (field 1).
fn swapped_order_request(record: &[u8]) -> Vec<u8> {
    let mut scope = Vec::new();
    pb::str(1, "scope.example", &mut scope);
    pb::str(2, "1.2.3", &mut scope);
    let mut scope_logs = Vec::new();
    pb::bytes(2, record, &mut scope_logs);
    pb::bytes(1, &scope, &mut scope_logs);
    let mut resource = Vec::new();
    pb::bytes(1, &pb::kv_str("service.name", "svc-swapped"), &mut resource);
    let mut resource_logs = Vec::new();
    pb::bytes(2, &scope_logs, &mut resource_logs);
    pb::bytes(1, &resource, &mut resource_logs);
    let mut req = Vec::new();
    pb::bytes(1, &resource_logs, &mut req);
    req
}
#[test]
fn otlp_resource_and_scope_apply_when_children_precede_them_on_the_wire() {
    let mut record = Vec::new();
    pb::fixed64(1, 1_700_000_000_000_000_000, &mut record);
    pb::bytes(5, &pb::any_str("hello"), &mut record);
    let req = swapped_order_request(&record);
    let mut sinks = ndjson_sinks();
    assert_eq!(
        run(&msg("logs.otel", &req), &mut sinks),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(row["service_name"], "svc-swapped");
    assert_eq!(row["scope_name"], "scope.example");
    assert_eq!(row["scope_version"], "1.2.3");
    assert_eq!(row["resource_attributes"]["service.name"], "svc-swapped");
    assert_eq!(row["ingest_agent_id"], "");
    assert_eq!(row["ingest_partition"], "");
    assert_eq!(row["body"], "hello");
}
#[test]
fn otlp_record_decode_errors_dead_letter() {
    let mut record = Vec::new();
    pb::bytes(6, &[0x0a, 0x05, b'k'], &mut record);
    let req = swapped_order_request(&record);
    let mut sinks = ndjson_sinks();
    let out = run(&msg("logs.otel", &req), &mut sinks);
    assert!(
        matches!(
            out,
            TransformOutcome::DeadLetter { ref reason, .. }
                if reason == "invalid_otlp_logs_protobuf"
        ),
        "{out:?}"
    );
    assert_eq!(rows(&sinks, TableId::Logs).len(), 0);
}

#[test]
fn snmp_trap_rows_store_empty_agent_id_not_null() {
    let mut record = Vec::new();
    pb::fixed64(1, 1_700_000_000_000_000_000, &mut record);
    let req = swapped_order_request(&record);
    let compressed = zstd::encode_all(req.as_slice(), 1).unwrap();
    let mut m = msg("traps.snmp.v1.site01.b001", &compressed);
    m.log_schema = Some("otlp-normalized-v1");
    m.ingest_agent_id = "agent-ignored";
    let mut sinks = ndjson_sinks();
    assert_eq!(run(&m, &mut sinks), TransformOutcome::Stored);
    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(row["ingest_agent_id"], "");
    assert_eq!(row["ingest_partition"], "site01");
}

#[test]
fn any_value_repeated_oneof_is_last_wins() {
    let mut any = Vec::new();
    pb::str(1, "first", &mut any);
    pb::uint(3, 7, &mut any);
    let mut parent = Vec::new();
    pb::bytes(1, &pb::kv("k", &any), &mut parent);
    let mut dst = String::new();
    wire::write_kv_fields_json(&parent, 1, None, None, &mut dst).unwrap();
    assert_eq!(dst, r#"{"k":7}"#);
    assert_eq!(wire::any_value_as_str(&any), None);

    let mut body = String::from("prefix:");
    let mut any2 = Vec::new();
    pb::uint(3, 1, &mut any2);
    pb::str(1, "final", &mut any2);
    assert!(wire::write_any_value_body(&any2, &mut body).unwrap());
    assert_eq!(body, "prefix:final");
}

#[test]
fn nested_kvlist_inherits_sorted_key_order() {
    let mut inner = Vec::new();
    pb::bytes(1, &pb::kv_str("zeta", "1"), &mut inner);
    pb::bytes(1, &pb::kv_str("alpha", "2"), &mut inner);
    let mut nested_any = Vec::new();
    pb::bytes(6, &inner, &mut nested_any);
    let mut parent = Vec::new();
    pb::bytes(7, &pb::kv("outer", &nested_any), &mut parent);

    let mut sorted = String::new();
    wire::write_sorted_kv_slices_json(&parent, 7, &mut sorted, 0).unwrap();
    assert_eq!(sorted, r#"{"outer":{"alpha":"2","zeta":"1"}}"#);

    let mut unsorted = String::new();
    wire::write_kv_fields_json(&parent, 7, None, None, &mut unsorted).unwrap();
    assert_eq!(unsorted, r#"{"outer":{"zeta":"1","alpha":"2"}}"#);
}

#[test]
fn fallback_row_uuid_hashes_record_bytes_not_length() {
    let ts_ms = 1_750_000_000_000u64;
    let a = derive_log_row_uuid(ts_ms, None, 0, b"record-aaaa");
    let b = derive_log_row_uuid(ts_ms, None, 0, b"record-bbbb");
    let later = derive_log_row_uuid(ts_ms + 10, None, 0, b"record-aaaa");
    assert_ne!(a, b);
    assert_eq!(a, derive_log_row_uuid(ts_ms, None, 0, b"record-aaaa"));
    assert_eq!(a[6] >> 4, 7);
    assert_eq!(a[8] >> 6, 0b10);
    assert!(a < later);
}

#[test]
fn recovery_matches_map_to_recovery_candidate_kind() {
    assert_eq!(candidate_kind(true), CandidateKind::RecoveryMatch);
    assert_eq!(candidate_kind(false), CandidateKind::Match);
}

#[test]
fn oversized_service_catalog_key_uses_digest_instead_of_truncating() {
    let long_a = "a".repeat(300);
    let long_b = format!("{}b", "a".repeat(299));
    let mut out = TransformOutputs::default();
    let m = msg("logs.otel", b"");
    wire::emit_service_catalog_observation(&m, "logs", &long_a, &mut out);
    wire::emit_service_catalog_observation(&m, "logs", &long_b, &mut out);
    wire::emit_service_catalog_observation(&m, "logs", &long_a, &mut out);
    assert_eq!(out.state_inputs.len(), 2);
    let k0 = &out.state_inputs[0].idempotency_key;
    let k1 = &out.state_inputs[1].idempotency_key;
    assert!(
        k0.starts_with("svccat:sha256:") && k0.len() == 14 + 64,
        "{k0}"
    );
    assert_ne!(k0, k1);
}

#[test]
fn otel_ids_normalize_hex_text_double_hex_raw_and_base64() {
    let mut out = [0u8; 16];
    let raw = [0x01u8, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef];
    let expected = Some("0123456789abcdef");
    assert_eq!(wire::normalize_span_id(&raw, &mut out), expected);
    assert_eq!(
        wire::normalize_span_id(b"0123456789ABCDEF", &mut out),
        expected
    );
    let double = b"30313233343536373839616263646566";
    assert_eq!(wire::normalize_span_id(double, &mut out), expected);
    assert_eq!(wire::normalize_span_id(b"ASNFZ4mrze8=", &mut out), expected);
    assert_eq!(wire::normalize_span_id(&[0u8; 8], &mut out), None);
    assert_eq!(wire::normalize_span_id(b"not-an-id", &mut out), None);
}

#[test]
fn wire_error_dead_letter_reason_distinguishes_row_rejection() {
    use crate::arena::RowError;
    let rejected = wire::WireError::from(RowError::NotInRow).into_dead_letter("invalid_protobuf");
    assert!(matches!(
        rejected,
        TransformOutcome::DeadLetter { ref reason, .. } if reason == "row_rejected"
    ));
    let malformed = wire::WireError::new("truncated").into_dead_letter("invalid_protobuf");
    assert_eq!(
        malformed,
        TransformOutcome::DeadLetter {
            reason: "invalid_protobuf".to_owned(),
            detail: "truncated".to_owned(),
        }
    );
}

#[test]
fn missing_sender_timestamps_derive_stable_uuid_v7_from_received_at() {
    let json_payload = br#"{"service_name":"app.example.com","body":"no timestamp"}"#;
    let json_msg = msg("logs.auth.sshd", json_payload);
    let mut json_sinks_a = ndjson_sinks();
    let mut json_sinks_b = ndjson_sinks();
    assert_eq!(run(&json_msg, &mut json_sinks_a), TransformOutcome::Stored);
    assert_eq!(run(&json_msg, &mut json_sinks_b), TransformOutcome::Stored);
    let jr_a = &rows(&json_sinks_a, TableId::Logs)[0];
    let jr_b = &rows(&json_sinks_b, TableId::Logs)[0];
    let j_id = jr_a["id"].as_str().unwrap();
    assert_eq!(j_id, jr_b["id"].as_str().unwrap());
    assert_eq!(&j_id[14..15], "7");
    assert!(matches!(j_id.as_bytes()[19], b'8' | b'9' | b'a' | b'b'));
    assert_eq!(
        format!("{}{}", &j_id[0..8], &j_id[9..13]),
        format!("{:012x}", 1_750_000_000_000u64)
    );
    assert_eq!(jr_a["timestamp"], jr_a["created_at"]);
    assert_eq!(jr_a["observed_timestamp"], jr_a["created_at"]);
    let malformed = run(&msg("logs.syslog", b"hi"), &mut ndjson_sinks());
    assert!(matches!(malformed, TransformOutcome::DeadLetter { .. }));
    let mut record = Vec::new();
    pb::bytes(5, &pb::any_str("otlp no timestamp"), &mut record);
    let req = swapped_order_request(&record);
    for (subject, schema) in [
        ("logs.otel", None),
        ("logs.custom", None),
        ("events.otlp.logs", None),
        ("collectorlogs", None),
        ("logs.v1.b005.custom", None),
        ("logs.normalized.syslog", Some("otlp-normalized-v1")),
    ] {
        let mut m = msg(subject, &req);
        m.log_schema = schema;
        m.content_type =
            (subject != "logs.otel" && schema.is_none()).then_some("application/x-protobuf");
        let mut sinks_a = ndjson_sinks();
        let mut sinks_b = ndjson_sinks();
        assert_eq!(run(&m, &mut sinks_a), TransformOutcome::Stored);
        assert_eq!(run(&m, &mut sinks_b), TransformOutcome::Stored);
        let r_a = &rows(&sinks_a, TableId::Logs)[0];
        let r_b = &rows(&sinks_b, TableId::Logs)[0];
        let id = r_a["id"].as_str().unwrap();
        assert_eq!(id, r_b["id"].as_str().unwrap());
        assert_eq!(&id[14..15], "7");
        assert!(matches!(id.as_bytes()[19], b'8' | b'9' | b'a' | b'b'));
        assert_eq!(
            format!("{}{}", &id[0..8], &id[9..13]),
            format!("{:012x}", 1_750_000_000_000u64)
        );
        assert_eq!(r_a["timestamp"], r_a["created_at"]);
        assert_eq!(r_a["observed_timestamp"], r_a["created_at"]);
    }
}

#[test]
fn uncommitted_seen_keys_do_not_suppress_retry_until_committed() {
    let mut out1 = TransformOutputs::default();
    let m = msg("logs.otel", b"");
    wire::emit_service_catalog_observation(&m, "logs", "svc-retry-test", &mut out1);
    assert_eq!(out1.state_inputs.len(), 1);
    assert_eq!(out1.pending_seen_keys.len(), 1);

    // Retry before commit_seen_keys -> must NOT suppress.
    let mut out2 = TransformOutputs::default();
    wire::emit_service_catalog_observation(&m, "logs", "svc-retry-test", &mut out2);
    assert_eq!(out2.state_inputs.len(), 1);

    // Commit staged keys -> subsequent delivery IS suppressed.
    crate::transforms::commit_seen_keys(&out2.pending_seen_keys);
    let mut out3 = TransformOutputs::default();
    wire::emit_service_catalog_observation(&m, "logs", "svc-retry-test", &mut out3);
    assert!(out3.state_inputs.is_empty());
    assert!(out3.pending_seen_keys.is_empty());

    let later = MessageView {
        received_at_us: m.received_at_us + 60_000_000,
        ..m
    };
    wire::emit_service_catalog_observation(&later, "logs", "svc-retry-test", &mut out3);
    assert_eq!(out3.state_inputs.len(), 1);
    assert_ne!(
        out3.state_inputs[0].idempotency_key,
        out1.state_inputs[0].idempotency_key
    );
}

#[test]
fn leaf_source_domain_disambiguates_identical_stream_and_sequence() {
    let info_a = crate::transforms::extract_leaf_source_header([(
        "Nats-Stream-Source",
        "events:DOMAIN_A 1",
    )])
    .unwrap();
    let info_b = crate::transforms::extract_leaf_source_header([(
        "Nats-Stream-Source",
        "events:DOMAIN_B 1",
    )])
    .unwrap();
    assert_eq!(info_a.stream, "events");
    assert_eq!(info_a.domain, Some("DOMAIN_A"));
    assert_eq!(info_b.stream, "events");
    assert_eq!(info_b.domain, Some("DOMAIN_B"));

    let mut m_a = msg("logs.auth.sshd", br#"{"body":"same"}"#);
    m_a.nats_msg_id = None;
    m_a.leaf_source = Some(info_a);
    let mut m_b = msg("logs.auth.sshd", br#"{"body":"same"}"#);
    m_b.nats_msg_id = None;
    m_b.leaf_source = Some(info_b);

    let mut id_a = wire::StackStr::<256>::new();
    let mut id_b = wire::StackStr::<256>::new();
    let s_a = wire::format_msg_identity(&m_a, &mut id_a).unwrap();
    let s_b = wire::format_msg_identity(&m_b, &mut id_b).unwrap();
    assert_ne!(s_a, s_b);
    assert_eq!(s_a, "seq:DOMAIN_A:events:1");
    assert_eq!(s_b, "seq:DOMAIN_B:events:1");

    let uuid_a = derive_log_row_uuid(1_750_000_000_000, Some(s_a), 0, b"same");
    let uuid_b = derive_log_row_uuid(1_750_000_000_000, Some(s_b), 0, b"same");
    assert_ne!(uuid_a, uuid_b);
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
fn log_candidates_honor_inline_max_bytes_and_defer_oversized() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(&reg, "settings", br#"{"candidate_inline_max_bytes":460}"#);

    let rule_json = serde_json::json!({
        "log_rules": [{
            "rule_id": "log-rule-1",
            "rule_revision": 1,
            "name": "log-rule-1",
            "enabled": true,
            "priority": 50,
            "signal": "log",
            "match": {
                "attribute_equals": {"body":"matched","service_name":"inner"},
                "service_name": "svc-a",
                "body_contains": "authentication failed"
            },
            "group_by": ["service_name"]
        }]
    });
    let rule_bytes = serde_json::to_vec(&rule_json).unwrap();
    apply_test_snapshot(&reg, "rule_set", &rule_bytes);

    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut out = TransformOutputs::default();
    let mut sinks = ndjson_sinks();
    let payload = serde_json::to_vec(&serde_json::json!({
        "attributes":{"body":"matched","service_name":"inner"},
        "service_name":"svc-a","severity_text":"ERROR","body":"authentication failed ".repeat(50)
    }))
    .unwrap();
    let m = msg("logs.auth.sshd", &payload);
    let mut arena = ScratchArena::with_defaults();
    for _ in 0..8 {
        out.clear();
        assert!(out.candidate_pool.len() <= 1);
        assert_eq!(
            transform(&m, &ctx, &mut arena, &mut sinks, &mut out).unwrap(),
            TransformOutcome::Stored
        );
        assert_eq!(out.deferred_candidates.len(), 1);
    }
    assert!(out.candidates.is_empty());
    let [c] = out.deferred_candidates.as_slice() else {
        panic!("expected one reference")
    };
    assert!(
        c.truncated_to_reference
            && c.inline_payload_json.is_empty()
            && prost::Message::encoded_len(c) <= 460
    );
    assert_eq!(
        serde_json::from_str::<Value>(&c.rule_read_fields_json).unwrap(),
        serde_json::json!({
            "attributes.body":"matched","attributes.service_name":"inner","service_name":"svc-a","group.service_name":"inner"
        })
    );
}

#[test]
fn json_log_preserves_host_in_resource_attributes_without_changing_service_precedence() {
    let cases = [
        (
            "rfc5424 keeps application_name as service_name and stores host.name",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "host": "switch01.example.com",
                "application_name": "net-daemon",
                "body": "port state changed"
            }),
            "net-daemon",
            Some("switch01.example.com"),
            None,
        ),
        (
            "rfc3164 falls back to host for service_name and stores host.name",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "host": "switch01.example.com",
                "body": "link up"
            }),
            "switch01.example.com",
            Some("switch01.example.com"),
            None,
        ),
        (
            "existing resource_attributes host.name is preserved",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "host": "switch01.example.com",
                "application_name": "net-daemon",
                "resource_attributes": {
                    "host.name": "core01.example.com"
                },
                "body": "keep existing host.name"
            }),
            "net-daemon",
            Some("core01.example.com"),
            None,
        ),
        (
            "existing resource_attributes host_name is retained while populating host.name",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "hostname": "switch01.example.com",
                "application_name": "net-daemon",
                "resource_attributes": {
                    "host_name": "core02.example.com"
                },
                "body": "keep existing host_name"
            }),
            "net-daemon",
            Some("switch01.example.com"),
            Some("core02.example.com"),
        ),
        (
            "empty host falls back to valid hostname",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "host": "",
                "hostname": "switch01.example.com",
                "application_name": "net-daemon",
                "body": "empty host fallback"
            }),
            "net-daemon",
            Some("switch01.example.com"),
            None,
        ),
        (
            "sentinel host '-' falls back to valid hostname",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "host": "-",
                "hostname": "switch01.example.com",
                "application_name": "net-daemon",
                "body": "dash sentinel fallback"
            }),
            "net-daemon",
            Some("switch01.example.com"),
            None,
        ),
        (
            "sentinel host 'unknown' falls back to valid hostname",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "host": "unknown",
                "hostname": "switch02.example.com",
                "application_name": "net-daemon",
                "body": "unknown sentinel fallback"
            }),
            "net-daemon",
            Some("switch02.example.com"),
            None,
        ),
        (
            "empty host and hostname omit resource_attributes host.name",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "host": "",
                "hostname": "",
                "application_name": "net-daemon",
                "body": "empty hostname"
            }),
            "net-daemon",
            None,
            None,
        ),
        (
            "whitespace-only hostname omits resource_attributes host.name",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "hostname": "   ",
                "application_name": "net-daemon",
                "body": "whitespace hostname"
            }),
            "net-daemon",
            None,
            None,
        ),
        (
            "sentinel '-' hostname omits resource_attributes host.name",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "host": "-",
                "application_name": "net-daemon",
                "body": "dash sentinel hostname"
            }),
            "net-daemon",
            None,
            None,
        ),
        (
            "sentinel 'unknown' hostname omits resource_attributes host.name",
            serde_json::json!({
                "source": "syslog",
                "source_ip": "192.0.2.10",
                "hostname": "unknown",
                "application_name": "net-daemon",
                "body": "unknown sentinel hostname"
            }),
            "net-daemon",
            None,
            None,
        ),
    ];

    for (label, payload, expected_service, expected_host_dot, expected_host_underscore) in cases {
        let bytes = serde_json::to_vec(&payload).unwrap();
        let mut sinks = ndjson_sinks();
        assert_eq!(
            run(&msg("logs.external.gelf", &bytes), &mut sinks),
            TransformOutcome::Stored,
            "{label}"
        );
        let row = &rows(&sinks, TableId::Logs)[0];
        assert_eq!(row["source"], "syslog", "{label}");
        assert_eq!(row["source_ip"], "192.0.2.10", "{label}");
        assert_eq!(row["service_name"], expected_service, "{label}");
        assert_eq!(
            row["resource_attributes"]
                .get("host.name")
                .and_then(Value::as_str),
            expected_host_dot,
            "{label}: {row}"
        );
        assert_eq!(
            row["resource_attributes"]
                .get("host_name")
                .and_then(Value::as_str),
            expected_host_underscore,
            "{label}: {row}"
        );
    }
}

mod collector_e2e;
mod nul_and_snmp;
mod promotions;
