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

//! Producer-schema regression tests for `signals.analytics.inventory.*` and
//! `signals.analytics.predictions.*`.

use serviceradar_telemetry_proto::state_input::Payload;
use snapshot_client::SnapshotRegistry;

use super::transform_analytics_signals;
use crate::arena::{ScratchArena, SinkFormat, TableRowSink};
use crate::tables::TableId;
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};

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

fn inv(o: &TransformOutputs) -> &serviceradar_telemetry_proto::AnalyticsInventoryInput {
    match o.state_inputs[0].payload.as_ref().unwrap() {
        Payload::AnalyticsInventoryInput(i) => i,
        other => panic!("expected AnalyticsInventoryInput, got {other:?}"),
    }
}

#[test]
fn inventory_vulnerability_assessments_derive_unique_uuid_and_monotonic_version_fence() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();

    let open_dev_a = br#"{
        "event_id":"endpoint-vulnerability-assessment:019b1000-0000-7000-8000-0000000000a1",
        "assessment_ref":"019b1000-0000-7000-8000-0000000000a1",
        "device_uid":"sr:dev-a",
        "finding_id":"CVE-2026-0001",
        "status":"open",
        "finding_version":"2026-01-02T03:04:05.100000Z",
        "timestamp":"2026-01-02T03:04:05.100000Z"
    }"#;
    let resolved_dev_a = br#"{
        "event_id":"endpoint-vulnerability-assessment:019b1000-0000-7000-8000-0000000000a1",
        "assessment_ref":"019b1000-0000-7000-8000-0000000000a1",
        "device_uid":"sr:dev-a",
        "finding_id":"CVE-2026-0001",
        "status":"resolved",
        "finding_version":"2026-01-02T03:05:05.200000Z",
        "timestamp":"2026-01-02T03:04:05.100000Z"
    }"#;
    let open_dev_b = br#"{
        "event_id":"endpoint-vulnerability-assessment:019b1000-0000-7000-8000-0000000000b2",
        "assessment_ref":"019b1000-0000-7000-8000-0000000000b2",
        "device_uid":"sr:dev-b",
        "finding_id":"CVE-2026-0001",
        "status":"open",
        "finding_version":"2026-01-02T03:04:05.100000Z",
        "timestamp":"2026-01-02T03:04:05.100000Z"
    }"#;

    let subj = "signals.analytics.inventory.vulnerability_assessment";
    let mut out1 = TransformOutputs::default();
    let mut out2 = TransformOutputs::default();
    let mut out3 = TransformOutputs::default();
    assert_eq!(
        transform_analytics_signals(
            &base_msg(subj, open_dev_a),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out1
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    assert_eq!(
        transform_analytics_signals(
            &base_msg(subj, resolved_dev_a),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out2
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    assert_eq!(
        transform_analytics_signals(
            &base_msg(subj, open_dev_b),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out3
        )
        .unwrap(),
        TransformOutcome::Stored
    );

    let a1 = inv(&out1);
    let a2 = inv(&out2);
    let b1 = inv(&out3);
    assert!(uuid::Uuid::parse_str(&a1.finding_id).is_ok());
    assert_eq!(a1.fence_key, a2.fence_key);
    assert_ne!(a1.finding_id, a2.finding_id);
    assert_ne!(a1.finding_id, b1.finding_id);
    assert!(a2.version_fence > a1.version_fence);
    assert_ne!(
        out1.state_inputs[0].idempotency_key,
        out2.state_inputs[0].idempotency_key
    );
    assert_ne!(
        out1.state_inputs[0].idempotency_key,
        out3.state_inputs[0].idempotency_key
    );
}

#[test]
fn inventory_package_change_accepts_event_id_and_prediction_envelope_parses() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();

    let pkg_change = br#"{
        "schema_version":"serviceradar.endpoint_inventory.package_change.v1",
        "event_id":"inventory:ag-1:scan-1:added:abc123",
        "signal_type":"inventory",
        "event_type":"added",
        "timestamp":"2026-01-02T03:04:05Z",
        "device_uid":"sr:dev-pkg",
        "message":"endpoint package added: openssl"
    }"#;
    let mut out_pkg = TransformOutputs::default();
    assert_eq!(
        transform_analytics_signals(
            &base_msg("signals.analytics.inventory.added", pkg_change),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out_pkg,
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let p = inv(&out_pkg);
    assert_eq!(p.entity_key, "sr:dev-pkg");
    let id = uuid::Uuid::parse_str(&p.finding_id).unwrap();
    assert_eq!(id.get_version_num(), 7);
    assert_eq!((id.as_u128() >> 80) as i64, p.observed_at_ns / 1_000_000);

    let pred = br#"{
        "schema_version":"1.0",
        "signal_type":"prediction",
        "event_type":"root_cause",
        "severity_id":5,
        "source_identity":{"entity_uid":"sr:device:abc"},
        "event_identity":"pred:sr:device:abc:root_cause",
        "event_time":"2026-01-02T03:04:05Z"
    }"#;
    let mut out_pred = TransformOutputs::default();
    assert_eq!(
        transform_analytics_signals(
            &base_msg("signals.analytics.predictions.sr:device:abc", pred),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut out_pred,
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    assert!(
        out_pred.state_inputs[0]
            .idempotency_key
            .contains("pred:sr:device:abc:root_cause")
    );
    match out_pred.state_inputs[0].payload.as_ref().unwrap() {
        Payload::AnalyticsPredictionInput(p) => {
            assert_eq!(p.series_key, "sr:device:abc");
            assert_eq!(p.transition_kind, "root_cause");
            assert_eq!(p.severity, "Critical");
            assert!(p.payload_json.contains("pred:sr:device:abc:root_cause"));
        }
        other => panic!("expected AnalyticsPredictionInput, got {other:?}"),
    }
}

#[test]
fn collector_route_and_peer_events_preserve_cidr_direction_and_source_time() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    for (subject, fields, expected) in [
        (
            "arancini.updates.router.64496.ipv4",
            r#""announced":true"#,
            "route_update",
        ),
        (
            "arancini.updates.router.64496.ipv4",
            r#""announced":false"#,
            "route_withdraw",
        ),
        ("arancini.peers.router.64496", r#""state":"up""#, "peer_up"),
        (
            "arancini.peers.router.64496",
            r#""state":"down""#,
            "peer_down",
        ),
    ] {
        let payload = format!(
            r#"{{{fields},"prefix_addr":"192.0.2.0","prefix_len":24,"time_bmp_header_ns":"2026-01-02T03:04:05.123456Z","time_received_ns":"2026-01-02T03:04:06Z"}}"#
        );
        let mut sinks = make_sinks();
        let outcome = transform_analytics_signals(
            &base_msg(subject, payload.as_bytes()),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut TransformOutputs::default(),
        )
        .unwrap();
        assert_eq!(outcome, TransformOutcome::Stored);
        let row: serde_json::Value =
            serde_json::from_slice(sinks[TableId::BmpRoutingEvents.index()].bytes()).unwrap();
        assert_eq!(row["time"], "2026-01-02 03:04:05.123456");
        assert_eq!(row["event_type"], expected);
        assert_eq!(row["prefix"], "192.0.2.0/24");
    }
}

#[test]
fn binary_arancini_withdrawal_preserves_prefix_and_header_time() {
    let mut message = capnp::message::Builder::new_default();
    let mut update = message.init_root::<crate::update_capnp::update::Builder>();
    update.set_router_addr(&[192, 0, 2, 1]);
    update.set_peer_addr(&[192, 0, 2, 2]);
    update.set_peer_asn(64496);
    update.set_prefix_addr(&[198, 51, 100, 0]);
    update.set_prefix_len(24);
    update.set_time_bmp_header_ns(1_735_689_600_000_000_000);
    update.set_announced(false);
    let payload = capnp::serialize::write_message_to_words(&message);
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut sinks = make_sinks();
    let result = transform_analytics_signals(
        &base_msg("arancini.updates.router.64496.ipv4", &payload),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    assert_eq!(result, TransformOutcome::Stored);
    let row: serde_json::Value =
        serde_json::from_slice(sinks[TableId::BmpRoutingEvents.index()].bytes()).unwrap();
    assert_eq!(row["prefix"], "198.51.100.0/24");
    assert_eq!(row["event_type"], "route_withdraw");
    assert_eq!(row["time"], "2025-01-01 00:00:00.000000");
}

#[test]
fn nested_prediction_clear_reaches_the_episode_owner_as_a_clear() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut out = TransformOutputs::default();
    let json =
        br#"{"event_type":"anomaly","anomaly":{"state":"anomaly_clear","series_key":"cpu-a"}}"#;
    let msg = base_msg("signals.analytics.predictions.example", json);
    let result = transform_analytics_signals(
        &msg,
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut make_sinks(),
        &mut out,
    )
    .unwrap();
    assert_eq!(result, TransformOutcome::Stored);
    let input = &out.state_inputs[0];
    assert_eq!(
        input.source_subject,
        "signals.analytics.predictions.example"
    );
    let Some(Payload::AnalyticsPredictionInput(pred)) = &input.payload else {
        panic!()
    };
    assert_eq!(pred.series_key, "cpu-a");
    assert_eq!(pred.transition_kind, "anomaly_clear");
}

#[test]
fn inventory_uuid_fence_survives_reopen_and_replay() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let key = "019b1000-0000-7000-8000-0000000000a1";
    for (version, expected) in [
        (1, "019b1000-177b-7817-8d1e-b0b6f4fbc340"),
        (2, "019b1000-177b-7e36-812d-b8348f9982a4"),
        (3, "019b1000-177b-7744-b0f6-88222340ff3b"),
        (1, "019b1000-177b-7817-8d1e-b0b6f4fbc340"),
    ] {
        let payload = serde_json::json!({
            "entity_key": "sr:dev-1", "finding_id": key, "finding_version": version,
            "timestamp": 1765500000123_i64, "status": if version == 2 { "resolved" } else { "open" }
        })
        .to_string();
        let msg = base_msg(
            "signals.analytics.inventory.vulnerability_assessment",
            payload.as_bytes(),
        );
        let mut out = TransformOutputs::default();
        transform_analytics_signals(&msg, &ctx, &mut arena, &mut sinks, &mut out).unwrap();
        assert_eq!(inv(&out).fence_key, key);
        assert_eq!(inv(&out).finding_id, expected);
    }
}

fn json_col(row: &serde_json::Value, key: &str) -> serde_json::Value {
    match &row[key] {
        serde_json::Value::String(s) => serde_json::from_str(s).unwrap(),
        other => other.clone(),
    }
}

#[test]
fn bmp_and_siem_events_enrich_src_endpoint_and_device_from_attribution() {
    let reg = SnapshotRegistry::new();
    let snap = br#"{"addresses":[{"partition":"default","ip":"192.0.2.1","confirmed":true,"device_uid":"sr:router-01"}]}"#;
    let manifest = snapshot_client::SnapshotManifest {
        name: "device_attribution".to_owned(),
        version: 1,
        sha256: snapshot_client::sha256_hex(snap),
        published_at_ns: 1_750_000_000_000_000_000,
        storage: snapshot_client::SnapshotStorage::Kv {
            bucket: "TEST".to_owned(),
            key: "device_attribution".to_owned(),
        },
    };
    reg.apply_snapshot_bytes(&manifest, snap).unwrap();

    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();

    // BMP event: src_endpoint from peer_addr + peer_asn, device from attribution snapshot.
    let bmp = br#"{"router_addr":"192.0.2.1","peer_addr":"198.51.100.2","peer_asn":64496,"prefix":"203.0.113.0/24","announced":true}"#;
    let mut sinks = make_sinks();
    assert_eq!(
        transform_analytics_signals(
            &base_msg("arancini.updates.router.64496.ipv4", bmp),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut TransformOutputs::default(),
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let row: serde_json::Value =
        serde_json::from_slice(sinks[TableId::Events.index()].bytes()).unwrap();
    assert_eq!(row["src_endpoint_ip"], "198.51.100.2");
    assert_eq!(
        json_col(&row, "src_endpoint"),
        serde_json::json!({"ip": "198.51.100.2", "asn": 64496})
    );
    assert_eq!(
        json_col(&row, "device"),
        serde_json::json!({"uid": "sr:router-01"})
    );

    // SIEM event: source_ip + peerAsn string, no device attribution match.
    let siem = br#"{"source_ip":"203.0.113.5","peerAsn":"64512","message":"alert"}"#;
    let mut sinks = make_sinks();
    assert_eq!(
        transform_analytics_signals(
            &base_msg("siem.events.ids", siem),
            &ctx,
            &mut arena,
            &mut sinks,
            &mut TransformOutputs::default(),
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let row: serde_json::Value =
        serde_json::from_slice(sinks[TableId::Events.index()].bytes()).unwrap();
    assert_eq!(row["src_endpoint_ip"], "203.0.113.5");
    assert_eq!(
        json_col(&row, "src_endpoint"),
        serde_json::json!({"ip": "203.0.113.5", "asn": 64512})
    );
    assert_eq!(json_col(&row, "device"), serde_json::json!({}));

    // Explicit device_id overrides snapshot lookup; absent fields yield "{}".
    let explicit = br#"{"device_id":"sr:explicit","router_addr":"192.0.2.1"}"#;
    let mut sinks = make_sinks();
    transform_analytics_signals(
        &base_msg("bmp.events.test", explicit),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    let row: serde_json::Value =
        serde_json::from_slice(sinks[TableId::Events.index()].bytes()).unwrap();
    assert_eq!(
        json_col(&row, "device"),
        serde_json::json!({"uid": "sr:explicit"})
    );

    let empty = br#"{"message":"bare siem event"}"#;
    let mut sinks = make_sinks();
    transform_analytics_signals(
        &base_msg("siem.events.bare", empty),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    let row: serde_json::Value =
        serde_json::from_slice(sinks[TableId::Events.index()].bytes()).unwrap();
    assert_eq!(json_col(&row, "src_endpoint"), serde_json::json!({}));
    assert_eq!(json_col(&row, "device"), serde_json::json!({}));
}
