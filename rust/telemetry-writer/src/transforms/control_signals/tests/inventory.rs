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
use super::{base_msg, frames, run_raw_trivy, trivy_report_input};
use crate::transforms::{TransformOutcome, TransformOutputs};
use serde_json::json;
use serviceradar_telemetry_proto::state_input::Payload;

fn check_frame(bytes: &[u8], kind: Kind) -> TransformOutputs {
    let subject = match kind {
        Kind::Nodes => "inventory.k8s.nodes",
        Kind::Endpoints => "inventory.k8s.public_endpoints",
    };
    let mut out = TransformOutputs::default();
    assert_eq!(
        dispatch(
            &crate::transforms::MessageView {
                ingest_identity: "",
                ingest_partition: "",
                ..base_msg(subject, bytes)
            },
            kind,
            &mut out
        ),
        TransformOutcome::Stored
    );
    assert_eq!(out.state_inputs.len(), 1);
    out
}

#[test]
fn state_handoff_preserves_the_frame_and_row_count() {
    let snapshot = json!({
      "cluster_id":"invented-test","generated_at":"2030-01-01T00:00:00.123456Z",
      "nodes":[{"name":"one.example","ready":true},{"name":"two.example"}],
      "endpoints":[{"port":443,"ip":"192.0.2.50"}]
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
    assert_eq!(input.endpoint_count, 1);
    assert_eq!(input.source, "direct");
    assert_eq!(input.snapshot_proto, endpoints);
}

#[test]
fn full_snapshots_may_be_empty_but_malformed_frames_never_replace_inventory() {
    let value = json!({"cluster_id":"synthetic","generated_at":"2030-01-01T00:00:00Z","nodes":[],"endpoints":[]});
    let nodes = frames::nodes(&value);
    let endpoints = frames::endpoints(&value);
    for (kind, bytes, other, row) in [
        (Kind::Nodes, &nodes, &endpoints, 4),
        (Kind::Endpoints, &endpoints, &nodes, 6),
    ] {
        check_frame(bytes, kind);
        let mut invalid = bytes.clone();
        frames::bytes(&mut invalid, row, &[10, 20, 65]);
        let mut bad_header = bytes.clone();
        frames::bytes(&mut bad_header, 1, b"invalid");
        for raw in [
            other.as_slice(),
            &invalid,
            &bad_header,
            &bytes[..bytes.len() - 1],
            b"{}",
            b"",
        ] {
            let mut out = TransformOutputs::default();
            assert!(matches!(
                dispatch(&base_msg("inventory.k8s.nodes", raw), kind, &mut out),
                TransformOutcome::DeadLetter { .. }
            ));
            assert!(out.state_inputs.is_empty());
        }
    }
}

#[test]
fn nested_reports_remain_binary_through_the_state_queue() {
    let value = json!({"report_kind":"ConfigAuditReport","report":{"report":{"checks":[{"success":false,"severity":"high"},{"success":true,"severity":"critical"}]}}});
    let bytes = frames::fields(&value);
    let (result, out) = run_raw_trivy(&bytes);
    assert_eq!(result, TransformOutcome::Stored);
    let report = trivy_report_input(&out);
    assert_eq!(report.report_fields, bytes);
    assert_eq!((report.severity_id, report.finding_count), (4, 1));
    let raw = serde_json::to_vec(&value).unwrap();
    for wrong in [&raw[..], &bytes[..bytes.len() - 1], &[], b"\x0a\x00"] {
        let (result, out) = run_raw_trivy(wrong);
        assert!(matches!(result, TransformOutcome::DeadLetter { .. }));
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
        assert!(matches!(
            dispatch(&msg, Kind::Endpoints, &mut out),
            TransformOutcome::DeadLetter { .. }
        ));
        assert!(out.state_inputs.is_empty());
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
        json!({"report_kind": "TrivyReport", "report": x})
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
        let (result, out) = run_raw_trivy(&frames::fields(&wrong));
        assert!(matches!(result, TransformOutcome::DeadLetter { .. }));
        assert!(out.state_inputs.is_empty());
    }
}
