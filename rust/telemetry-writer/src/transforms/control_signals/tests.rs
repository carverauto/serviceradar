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
use crate::tables::TableId;
use crate::transforms::events::sink_for;
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};
use serde_json::Value;
use serviceradar_telemetry_proto::StateFamily;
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
        stream_seq: 42,
        ingest_identity: "core",
        ingest_agent_id: "",
        ingest_partition: "default",
        log_schema: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        received_at_us: 1_750_000_000_000_000,
    }
}

#[test]
fn trivy_writes_log_and_emits_digest_gate_input() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let payload = br#"{"report_kind":"VulnerabilityReport","cluster_id":"c1","namespace":"ns1","name":"app","summary":{"criticalCount":2,"highCount":1}}"#;
    let res = transform_trivy(
        &base_msg("trivy.report.vuln", payload),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(sink_for(&mut sinks, TableId::Logs).unwrap().row_count(), 1);
    assert_eq!(out.state_inputs.len(), 2); // ServiceCatalog + TrivyReport
}

#[test]
fn arancini_peers_writes_bmp_event_and_peer_state_input() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let payload = br#"{"router_ip":"192.0.2.10","peer_ip":"198.51.100.20","peer_asn":64500,"state":"up","connection_id":"c-1"}"#;
    let res = transform_analytics_signals(
        &base_msg("arancini.peers.up", payload),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let bmp_row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::BmpRoutingEvents)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(
        bmp_row.as_object().unwrap().len(),
        TableId::BmpRoutingEvents.starrocks_columns().len()
    );
    assert_eq!(
        sink_for(&mut sinks, TableId::Events).unwrap().row_count(),
        1
    );
    assert_eq!(out.state_inputs.len(), 1);
    assert_eq!(
        out.state_inputs[0].family,
        StateFamily::BmpPeerSession as i32
    );
}

#[test]
fn analytics_lifecycle_emits_state_input_only() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let pred = br#"{"series_key":"v1:cpu:node-1","state":"anomaly_open","severity":"high"}"#;
    let res = transform_analytics_signals(
        &base_msg("signals.analytics.predictions.cpu", pred),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(
        sink_for(&mut sinks, TableId::Events).unwrap().row_count(),
        0
    );
    assert_eq!(
        out.state_inputs[0].family,
        StateFamily::AnalyticsPrediction as i32
    );
}

fn trivy_report_input(out: &TransformOutputs) -> &serviceradar_telemetry_proto::TrivyReportInput {
    out.state_inputs
        .iter()
        .find_map(|s| match &s.payload {
            Some(serviceradar_telemetry_proto::state_input::Payload::TrivyReportInput(t)) => {
                Some(t)
            }
            _ => None,
        })
        .expect("TrivyReportInput emitted")
}

fn run_trivy(payload: &[u8]) -> (TransformOutcome, TransformOutputs) {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = transform_trivy(
        &base_msg("trivy.report.vuln", payload),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    (res, out)
}

#[test]
fn trivy_without_findings_is_informational() {
    let (res, out) = run_trivy(br#"{"report_kind":"ConfigAuditReport","summary":{}}"#);
    assert_eq!(res, TransformOutcome::Stored);
    let t = trivy_report_input(&out);
    assert_eq!((t.severity_id, t.finding_count), (1, 0));
}

#[test]
fn trivy_unknown_only_counts_are_unknown_severity() {
    let (_, out) = run_trivy(br#"{"summary":{"unknownCount":3}}"#);
    let t = trivy_report_input(&out);
    assert_eq!((t.severity_id, t.finding_count), (0, 3));
}

#[test]
fn trivy_empty_summary_falls_back_to_nested_report_summary() {
    let (_, out) =
        run_trivy(br#"{"summary":{},"report":{"report":{"summary":{"mediumCount":"4"}}}}"#);
    let t = trivy_report_input(&out);
    assert_eq!((t.severity_id, t.finding_count), (3, 4));
}

#[test]
fn trivy_counts_failed_checks_when_summary_is_zero() {
    let (_, out) = run_trivy(
        br#"{"report":{"report":{"checks":[
            {"success":false,"severity":"HIGH"},
            {"success":true,"severity":"CRITICAL"},
            {"success":"false","severity":"low"}
        ]}}}"#,
    );
    let t = trivy_report_input(&out);
    assert_eq!((t.severity_id, t.finding_count), (4, 2));
}

#[test]
fn trivy_huge_counts_saturate_instead_of_wrapping() {
    let (_, out) = run_trivy(br#"{"summary":{"criticalCount":4294967295,"highCount":4294967295}}"#);
    let t = trivy_report_input(&out);
    assert_eq!((t.severity_id, t.finding_count), (5, u32::MAX));
}

#[test]
fn trivy_rejects_non_object_payload() {
    let (res, _) = run_trivy(b"[1,2]");
    assert!(matches!(res, TransformOutcome::DeadLetter { .. }));
}

#[test]
fn bmp_negative_or_oversized_asn_is_stored_as_null() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let payload = br#"{"router_ip":"192.0.2.10","peer_ip":"198.51.100.20","peer_asn":-64500,"local_asn":4294967296,"state":"up"}"#;
    let res = transform_analytics_signals(
        &base_msg("arancini.peers.up", payload),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::BmpRoutingEvents)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(row["peer_asn"], Value::Null);
    assert_eq!(row["local_asn"], Value::Null);
    match &out.state_inputs[0].payload {
        Some(serviceradar_telemetry_proto::state_input::Payload::BmpPeerSessionInput(p)) => {
            assert_eq!(p.peer_as, 0);
        }
        other => panic!("unexpected state input: {other:?}"),
    }
}
