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

#[path = "../../test_collectors.rs"]
mod frames;
mod inventory;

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
    let payload = br#"{"report_kind":"VulnerabilityReport","cluster_id":"c1","namespace":"ns1","name":"app","report":{},"summary":{"criticalCount":2,"highCount":1}}"#;
    let payload = frames::fields(&serde_json::from_slice(payload).unwrap());
    let res = transform_trivy(
        &base_msg("trivy.report.vuln", &payload),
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
    let mut data: serde_json::Value = serde_json::from_slice(payload).unwrap();
    let fields = data.as_object_mut().unwrap();
    fields
        .entry("report_kind")
        .or_insert_with(|| "TrivyReport".into());
    fields
        .entry("report")
        .or_insert_with(|| serde_json::json!({}));
    run_raw_trivy(&frames::fields(&data))
}

fn run_raw_trivy(payload: &[u8]) -> (TransformOutcome, TransformOutputs) {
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
    let (res, _) = run_raw_trivy(b"[1,2]");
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
fn trivy_resolution_shares_report_and_block_but_has_a_new_observation() {
    let observe = |version: &str, critical: u32, name: &str| {
        let json = serde_json::json!({
            "cluster_id": "cluster-example", "namespace": "default",
            "report_kind": "VulnerabilityReport", "name": name,
            "resource_kind": "Deployment", "resource_name": "example",
            "event_id": format!("report-{version}"), "resource_version": version,
            "observed_at": format!("2026-01-01T00:00:{version}Z"),
            "summary": {"criticalCount":critical}
        });
        run_trivy(json.to_string().as_bytes()).1
    };
    let opened = observe("10", 1, "example-a");
    let resolved = observe("11", 0, "example-a");
    let first = trivy_report_input(&opened);
    let next = trivy_report_input(&resolved);
    assert!(first.severity_id >= 5 && next.severity_id < 4);
    assert_eq!(first.report_key, next.report_key);
    assert_ne!(first.observation_id, next.observation_id);
    assert_ne!(
        first.report_key,
        trivy_report_input(&observe("11", 0, "example-b")).report_key
    );
    assert_eq!(opened.state_inputs[1].block, resolved.state_inputs[1].block);
    assert_ne!(
        opened.state_inputs[1].idempotency_key,
        resolved.state_inputs[1].idempotency_key
    );
}

#[test]
fn trivy_preserves_uuid_v7_converts_v4_and_uses_received_at_fallback() {
    let v7 = "019b1000-177b-7e95-84aa-aea84f94fc1f";
    let v7_payload =
        format!(r#"{{"event_id":"{v7}","report_kind":"VulnerabilityReport","summary":{{}}}}"#);
    let (res, out) = run_trivy(v7_payload.as_bytes());
    assert_eq!(res, TransformOutcome::Stored);
    let t = trivy_report_input(&out);
    assert_eq!(t.observation_id, v7);
    assert_eq!(t.observed_at_ns, 1_750_000_000_000_000_000);

    let legacy_a = "00000000-0000-4000-8000-000000000123";
    let legacy_b = "00000000-0000-4000-8000-000000000124";
    let payload_a = format!(
        r#"{{"event_id":"{legacy_a}","report_kind":"VulnerabilityReport","summary":{{}}}}"#
    );
    let payload_b = format!(
        r#"{{"event_id":"{legacy_b}","report_kind":"VulnerabilityReport","summary":{{}}}}"#
    );
    let (_, out_a1) = run_trivy(payload_a.as_bytes());
    let (_, out_a2) = run_trivy(payload_a.as_bytes());
    let (_, out_b) = run_trivy(payload_b.as_bytes());
    let key_a1 = trivy_report_input(&out_a1).observation_id.clone();
    let key_a2 = trivy_report_input(&out_a2).observation_id.clone();
    let key_b = trivy_report_input(&out_b).observation_id.clone();
    assert_ne!(key_a1, legacy_a);
    assert_eq!(key_a1, key_a2);
    assert_ne!(key_a1, key_b);
    assert_is_uuid_v7_with_ts(&key_a1, 1_750_000_000_000);
    assert_is_uuid_v7_with_ts(&key_b, 1_750_000_000_000);
}

#[test]
fn bmp_analytics_preserves_uuid_v7_and_converts_legacy_uuid_v4() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut out = TransformOutputs::default();
    let v7 = "019b1000-177b-7e95-84aa-aea84f94fc1f";
    let p_v7 = format!(
        r#"{{"id":"{v7}","router_ip":"192.0.2.10","peer_ip":"198.51.100.20","state":"up"}}"#
    );
    let mut sinks = make_sinks();
    transform_analytics_signals(
        &base_msg("arancini.peers.up", p_v7.as_bytes()),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
    assert_eq!(row["id"].as_str().unwrap(), v7);

    let legacy = "00000000-0000-4000-8000-000000000123";
    let p_v4 = format!(
        r#"{{"id":"{legacy}","router_ip":"192.0.2.10","peer_ip":"198.51.100.20","state":"up"}}"#
    );
    let mut sinks1 = make_sinks();
    let mut sinks2 = make_sinks();
    transform_analytics_signals(
        &base_msg("arancini.peers.up", p_v4.as_bytes()),
        &ctx,
        &mut arena,
        &mut sinks1,
        &mut out,
    )
    .unwrap();
    transform_analytics_signals(
        &base_msg("arancini.peers.up", p_v4.as_bytes()),
        &ctx,
        &mut arena,
        &mut sinks2,
        &mut out,
    )
    .unwrap();
    let id1 =
        serde_json::from_slice::<Value>(sink_for(&mut sinks1, TableId::Events).unwrap().bytes())
            .unwrap()["id"]
            .as_str()
            .unwrap()
            .to_owned();
    let id2 =
        serde_json::from_slice::<Value>(sink_for(&mut sinks2, TableId::Events).unwrap().bytes())
            .unwrap()["id"]
            .as_str()
            .unwrap()
            .to_owned();
    assert_ne!(id1, legacy);
    assert_eq!(id1, id2);
    assert_is_uuid_v7_with_ts(&id1, 1_750_000_000_000);
}

#[test]
fn sidecar_correlation_overrides_report_identity() {
    let (_, out) = run_trivy(
        br#"{"report_kind":"VulnerabilityReport","name":"report","device_uid":"old",
        "correlation":{"resource_name":"app","resource_kind":"Pod","device_uid":"sr:node"},
        "summary":{"criticalCount":1}}"#,
    );
    let row = trivy_report_input(&out);
    assert_eq!(row.resource_name, "app");
    assert_eq!(row.resource_kind, "Pod");
    assert_eq!(row.device_uid, "sr:node");
}

#[test]
fn falco_and_trivy_reuse_one_catalog_entry_without_changing_routes() {
    use crate::tables::DatasetId;
    use crate::transforms::dispatch_dataset;
    use serviceradar_telemetry_proto::state_input::Payload;

    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let id = "019b1000-177b-7e95-84aa-aea84f94fc1f";
    let falco = format!(r#"{{"uuid":"{id}","rule":"Rule A","priority":"Warning","output":"hit"}}"#);
    let trivy = format!(
        r#"{{"event_id":"{id}","report_kind":"VulnerabilityReport","report":{{}},"summary":{{}}}}"#
    );
    let trivy = frames::fields(&serde_json::from_str(&trivy).unwrap());
    for _ in 0..8 {
        for (dataset, subject, body, service, key) in [
            (
                DatasetId::Falco,
                "falco.logs",
                falco.as_bytes(),
                "falco",
                format!("svc:logs:falco:{id}"),
            ),
            (
                DatasetId::Trivy,
                "trivy.report.vuln",
                trivy.as_slice(),
                "trivy-operator",
                format!("svc:logs:trivy-operator:{id}:1750000000000000"),
            ),
        ] {
            let msg = base_msg(subject, body);
            let result =
                dispatch_dataset(dataset, &msg, &ctx, &mut arena, &mut sinks, &mut out).unwrap();
            assert_eq!(result, TransformOutcome::Stored);
            let input = &out.state_inputs[0];
            assert_eq!(input.family, StateFamily::ServiceCatalog as i32);
            assert_eq!(input.block, 0);
            assert_eq!(input.source_subject, subject);
            assert_eq!(input.idempotency_key, key);
            let Some(Payload::ServiceCatalogObservation(obs)) = &input.payload else {
                panic!()
            };
            assert_eq!(obs.service_names, [service]);
            assert_eq!(obs.seen_at_ns, 1_750_000_000_000_000_000);
            out.clear();
            assert_eq!(out.catalog_pool.len(), 1);
        }
    }
}
