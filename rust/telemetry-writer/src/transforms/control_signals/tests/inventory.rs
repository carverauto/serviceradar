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

use super::super::kubernetes::{Kind, dispatch};
use super::{base_msg, frames, make_sinks, run_raw_trivy, transform_trivy, trivy_report_input};
use crate::arena::{ScratchArena, SinkFormat, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::sink_for;
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};
use serde_json::json;
use serviceradar_telemetry_proto::state_input::Payload;
use snapshot_client::SnapshotRegistry;

fn direct_msg<'a>(kind: Kind, bytes: &'a [u8]) -> MessageView<'a> {
    let subject = match kind {
        Kind::Nodes => "inventory.k8s.nodes",
        Kind::Endpoints => "inventory.k8s.public_endpoints",
    };
    MessageView {
        ingest_identity: "",
        ingest_agent_id: "",
        ingest_partition: "",
        ..base_msg(subject, bytes)
    }
}

fn check_frame(bytes: &[u8], kind: Kind) -> TransformOutputs {
    let mut out = TransformOutputs::default();
    assert_eq!(
        dispatch(&direct_msg(kind, bytes), kind, &mut out),
        TransformOutcome::Stored
    );
    assert_eq!(out.state_inputs.len(), 1);
    out
}

fn assert_dead_letter(outcome: &TransformOutcome, expected: &str) {
    assert!(
        matches!(outcome, TransformOutcome::DeadLetter { reason, .. } if reason == expected),
        "expected DeadLetter({expected}), got {outcome:?}"
    );
}

fn kv_entry(key: &str, value_bytes: &[u8]) -> Vec<u8> {
    let mut pair = Vec::new();
    frames::bytes(&mut pair, 1, key.as_bytes());
    frames::bytes(&mut pair, 2, value_bytes);
    let mut out = Vec::new();
    frames::bytes(&mut out, 1, &pair);
    out
}

fn kvlist_any(kvlist_bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    frames::bytes(&mut out, 6, kvlist_bytes);
    out
}

fn str_any(s: &str) -> Vec<u8> {
    let mut out = Vec::new();
    frames::bytes(&mut out, 1, s.as_bytes());
    out
}

#[test]
fn state_handoff_preserves_the_frame_and_row_count() {
    let snapshot = json!({
      "cluster_id":"invented-test","generated_at":"2030-01-01T00:00:00.123456Z",
      "nodes":[{"name":"one.example","ready":true},{"name":"two.example"}],
      "endpoints":[
        {"port":443,"ip":"192.0.2.50"},
        {"port":8443,"hostname":"ingress.example"}
      ]
    });
    let nodes = frames::nodes(&snapshot);
    let out = check_frame(&nodes, Kind::Nodes);
    let Some(Payload::K8sNodeSnapshotInput(input)) = &out.state_inputs[0].payload else {
        panic!("expected nodes")
    };
    assert_eq!(input.node_count, 2);
    assert_eq!(input.snapshot_at_ns, 1_893_456_000_123_456_000);
    assert_eq!(input.snapshot_proto, nodes);
    let mut endpoints = frames::endpoints(&snapshot);
    frames::bytes(&mut endpoints, 7, &[24, 80]);
    let out = check_frame(&endpoints, Kind::Endpoints);
    let Some(Payload::K8sPublicEndpointsInput(input)) = &out.state_inputs[0].payload else {
        panic!("expected endpoints")
    };
    assert_eq!(input.endpoint_count, 2);
    assert_eq!(input.source, "direct");
    assert_eq!(input.snapshot_proto, endpoints);
}

#[test]
fn full_snapshots_may_be_empty_but_malformed_frames_never_replace_inventory() {
    let empty = json!({"cluster_id":"synthetic","generated_at":"2030-01-01T00:00:00Z","nodes":[],"endpoints":[]});
    let one = json!({
      "cluster_id":"synthetic","generated_at":"2030-01-01T00:00:00Z",
      "nodes":[{"name":"one.example","ready":true}],
      "endpoints":[{"port":443,"ip":"192.0.2.50"}]
    });
    let nodes = frames::nodes(&empty);
    let endpoints = frames::endpoints(&empty);
    let one_node = frames::nodes(&one);
    let one_endpoint = frames::endpoints(&one);
    for (kind, bytes, populated, other, row, count_field) in [
        (Kind::Nodes, &nodes, &one_node, &endpoints, 4, 5),
        (Kind::Endpoints, &endpoints, &one_endpoint, &nodes, 6, 8),
    ] {
        check_frame(bytes, kind);
        check_frame(populated, kind);
        let mut invalid = bytes.clone();
        frames::bytes(&mut invalid, row, &[10, 20, 65]);
        let mut bad_header = bytes.clone();
        frames::bytes(&mut bad_header, 1, b"invalid");
        let mut dup_count = bytes.clone();
        frames::number(&mut dup_count, count_field, 0);
        let header_only = &bytes[..bytes.len() - 2];
        let mut wrong_count = header_only.to_vec();
        frames::number(&mut wrong_count, count_field, 1);
        for raw in [
            other.as_slice(),
            &invalid,
            &bad_header,
            &dup_count,
            header_only,
            &wrong_count,
            &bytes[..bytes.len() - 1],
            b"{}",
            b"",
        ] {
            let mut out = TransformOutputs::default();
            let outcome = dispatch(&direct_msg(kind, raw), kind, &mut out);
            assert_dead_letter(&outcome, "invalid_k8s_snapshot");
            assert!(out.state_inputs.is_empty());
        }
    }

    for addressless in [
        json!({"cluster_id":"synthetic","generated_at":"2030-01-01T00:00:00Z","endpoints":[{"port":443}]}),
        json!({"cluster_id":"synthetic","generated_at":"2030-01-01T00:00:00Z","endpoints":[{"ip":"   ","hostname":"\t","port":443}]}),
    ] {
        let raw = frames::endpoints(&addressless);
        let mut out = TransformOutputs::default();
        let outcome = dispatch(
            &direct_msg(Kind::Endpoints, &raw),
            Kind::Endpoints,
            &mut out,
        );
        assert_dead_letter(&outcome, "invalid_k8s_snapshot");
        assert!(out.state_inputs.is_empty());
    }
}

pub(super) fn synthetic_trivy(mut value: serde_json::Value) -> serde_json::Value {
    let fields = value.as_object_mut().unwrap();
    for (key, default) in [
        ("cluster_id", "cluster-example"),
        ("event_id", "event-example"),
        ("name", "scan-example"),
        ("observed_at", "2025-06-15T15:06:40Z"),
        ("resource_version", "8"),
        ("uid", "report-01"),
    ] {
        fields.entry(key).or_insert_with(|| default.into());
    }
    value
}

#[test]
fn trivy_rejects_a_json_array() {
    let (res, out) = run_raw_trivy(b"[1,2]");
    assert_dead_letter(&res, "invalid_report_fields");
    assert!(out.state_inputs.is_empty());
}

#[test]
fn nested_reports_remain_binary_through_the_state_queue() {
    let value = json!({"report_kind":"ConfigAuditReport","report":{"report":{"checks":[{"success":false,"severity":"high"},{"success":true,"severity":"critical"}]}}});
    let value = synthetic_trivy(value);
    let bytes = frames::fields(&value);
    let (result, out) = run_raw_trivy(&bytes);
    assert_eq!(result, TransformOutcome::Stored);
    let report = trivy_report_input(&out);
    assert_eq!(report.report_fields, bytes);
    assert_eq!((report.severity_id, report.finding_count), (4, 1));
    let raw = serde_json::to_vec(&value).unwrap();
    for wrong in [&raw[..], &bytes[..bytes.len() - 1], &[], b"\x0a\x00"] {
        let (result, out) = run_raw_trivy(wrong);
        assert_dead_letter(&result, "invalid_report_fields");
        assert!(out.state_inputs.is_empty());
    }
}

#[test]
fn malformed_endpoint_headers_never_become_a_direct_replacement() {
    let bytes = frames::endpoints(&json!({
        "cluster_id":"example", "generated_at":"2030-01-01T00:00:00Z", "endpoints":[]
    }));
    let mut msg = base_msg("inventory.k8s.public_endpoints", &bytes);
    msg.ingest_identity = "agent:agent-example";
    msg.ingest_agent_id = "agent-example";
    let mut out = TransformOutputs::default();
    assert_eq!(
        dispatch(&msg, Kind::Endpoints, &mut out),
        TransformOutcome::Stored
    );
    let Some(Payload::K8sPublicEndpointsInput(input)) = &out.state_inputs[0].payload else {
        panic!("expected endpoints")
    };
    assert_eq!(input.source, msg.ingest_identity);
    assert_eq!(input.ingest_partition, "default");
    for (identity, id, partition) in [
        ("agent:agent-example", "", "default"),
        ("agent:other", "agent-example", "default"),
        ("agent:agent-example", "agent-example", ""),
        ("", "agent-example", "default"),
        ("", "", "default"),
    ] {
        msg.ingest_identity = identity;
        msg.ingest_agent_id = id;
        msg.ingest_partition = partition;
        let mut out = TransformOutputs::default();
        let outcome = dispatch(&msg, Kind::Endpoints, &mut out);
        assert_dead_letter(&outcome, "invalid_k8s_provenance");
        assert!(out.state_inputs.is_empty());
    }
}

#[test]
fn collector_reports_reject_duplicate_empty_and_unsorted_keys_recursively() {
    let header = frames::fields(&json!({
        "cluster_id": "cluster-example",
        "event_id": "event-example",
        "name": "scan-example",
        "observed_at": "2025-06-15T15:06:40Z",
    }));
    let tail = frames::fields(&json!({"uid": "report-01"}));
    let version = kv_entry("resource_version", &str_any("8"));
    let frame = |part: &[u8]| [header.as_slice(), part, tail.as_slice()].concat();
    let valid_base = frames::fields(&json!({
        "report": {"report": {}},
        "report_kind": "VulnerabilityReport",
        "resource_version": "8",
        "summary": {"highCount": 1}
    }));
    assert_eq!(
        run_raw_trivy(&frame(&valid_base)).0,
        TransformOutcome::Stored
    );
    let mut dup_top = valid_base.clone();
    let dup_summary = kvlist_any(&frames::fields(&json!({"criticalCount": 2})));
    dup_top.extend_from_slice(&kv_entry("summary", &dup_summary));

    let mut empty_top = kv_entry("", &str_any("bad"));
    empty_top.extend_from_slice(&valid_base);

    let mut nested_dup_inner = frames::fields(&json!({"a": "first"}));
    nested_dup_inner.extend_from_slice(&kv_entry("a", &str_any("second")));
    let mut nested_dup = kv_entry("report", &kvlist_any(&nested_dup_inner));
    nested_dup.extend_from_slice(&kv_entry("report_kind", &str_any("VulnerabilityReport")));

    let mut array_item_kvl = kv_entry("", &str_any("empty"));
    array_item_kvl.extend_from_slice(&kv_entry("severity", &str_any("HIGH")));
    let mut arr = Vec::new();
    frames::bytes(&mut arr, 1, &kvlist_any(&array_item_kvl));
    let mut arr_any = Vec::new();
    frames::bytes(&mut arr_any, 5, &arr);
    let inner_report = kv_entry("vulnerabilities", &arr_any);
    let outer_report = kv_entry("report", &kvlist_any(&inner_report));
    let mut nested_empty = kv_entry("report", &kvlist_any(&outer_report));
    nested_empty.extend_from_slice(&kv_entry("report_kind", &str_any("VulnerabilityReport")));

    let mut unsorted = kv_entry("report_kind", &str_any("VulnerabilityReport"));
    unsorted.extend_from_slice(&kv_entry("report", &kvlist_any(&[])));
    for part in [&mut nested_dup, &mut nested_empty, &mut unsorted] {
        part.extend_from_slice(&version);
    }

    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    for bad in [&dup_top, &empty_top, &nested_dup, &nested_empty, &unsorted] {
        let mut arena = ScratchArena::with_defaults();
        let mut sinks = make_sinks();
        let mut out = TransformOutputs::default();
        let outcome = transform_trivy(
            &base_msg("trivy.report.vuln", &frame(bad)),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert_dead_letter(&outcome, "invalid_report_fields");
        assert_eq!(sink_for(&mut sinks, TableId::Logs).unwrap().row_count(), 0);
        assert!(out.state_inputs.is_empty());
    }
}

#[test]
fn trivy_log_projection_replaces_embedded_nul_in_nested_keys_and_values() {
    let payload = frames::fields(&synthetic_trivy(json!({
        "report_kind": "VulnerabilityReport",
        "cluster_id": "cluster-example",
        "namespace": "ns\0example",
        "report": {
            "report": {
                "vulnerabilities": [{
                    "k\0ey": "bad\0description",
                    "literal": "\\u0000",
                    "severity": "HIGH"
                }]
            }
        }
    })));
    let reg = SnapshotRegistry::new();
    for format in [SinkFormat::StarRocksNdJson, SinkFormat::CnpgBinaryCopy] {
        let ctx = TransformContext {
            snapshots: &reg,
            starrocks_enabled: format == SinkFormat::StarRocksNdJson,
            msg_idx: 0,
        };
        let mut arena = ScratchArena::with_defaults();
        let mut sinks: Vec<TableRowSink> = TableId::ALL
            .iter()
            .map(|&t| TableRowSink::new(t, format, 4096, 16))
            .collect();
        let mut out = TransformOutputs::default();
        let res = transform_trivy(
            &base_msg("trivy.report.vuln", &payload),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert_eq!(res, TransformOutcome::Stored);
        let log_bytes = sink_for(&mut sinks, TableId::Logs).unwrap().bytes();
        let has_bytes = |needle: &[u8]| log_bytes.windows(needle.len()).any(|w| w == needle);
        assert!(!has_bytes(b"bad\\u0000description"));
        assert!(!has_bytes(b"k\\u0000ey"));
        assert!(has_bytes(b"bad\xef\xbf\xbddescription"));
        assert!(has_bytes(b"k\xef\xbf\xbdey"));
        assert!(has_bytes(b"\\\\u0000"));
        if format == SinkFormat::StarRocksNdJson {
            let row: serde_json::Value = serde_json::from_slice(log_bytes).unwrap();
            let vuln = &row["attributes"]["report"]["report"]["vulnerabilities"][0];
            assert_eq!(vuln["k\u{FFFD}ey"], "bad\u{FFFD}description");
            assert_eq!(vuln["literal"], "\\u0000");
        }
    }
}

#[test]
fn deep_collector_reports_do_not_change_ordinary_otel_attribute_ids() {
    use crate::transforms::logs::wire;
    let make = |levels: usize, leaf: &str| {
        let mut x = json!(leaf);
        for level in 0..levels {
            x = if level % 2 == 0 {
                json!([x])
            } else {
                json!({"field":x})
            };
        }
        synthetic_trivy(json!({"report_kind": "TrivyReport", "report": x}))
    };
    let data = make(30, "retained");
    let raw = frames::fields(&data);
    let mut attrs = String::new();
    wire::write_collector_fields_json(&raw, &mut attrs).unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&attrs).unwrap(),
        data
    );
    assert_eq!(run_raw_trivy(&raw).0, TransformOutcome::Stored);
    let mut ordinary = String::new();
    wire::write_kv_fields_json(&raw, 1, None, None, &mut ordinary).unwrap();
    assert!(ordinary.contains("null"));
    assert!(!ordinary.contains("retained"));
    let canonical = |value| {
        let mut bytes = Vec::new();
        wire::write_sorted_kv_fields_canonical(&frames::fields(&make(16, value)), 1, &mut bytes)
            .unwrap();
        bytes
    };
    assert_eq!(canonical("first"), canonical("second"));
    for wrong in [
        make(32, "too-deep"),
        json!({"summary":{}}),
        json!({"report_kind":"TrivyReport"}),
        json!({"report_kind":"", "report":{}}),
    ] {
        let (result, out) = run_raw_trivy(&frames::fields(&synthetic_trivy(wrong)));
        assert_dead_letter(&result, "invalid_report_fields");
        assert!(out.state_inputs.is_empty());
    }
}
