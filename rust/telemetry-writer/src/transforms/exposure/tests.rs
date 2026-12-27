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
use crate::tables::DatasetId;
use crate::tables::TableId;
use crate::transforms::dispatch_dataset;
use crate::transforms::{TransformContext, TransformOutcome};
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
        stream: "EXPOSURE_TRANSITIONS",
        stream_seq: 1,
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
fn acks_unstored_when_starrocks_disabled() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: false,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = dispatch_dataset(
        DatasetId::ExposureTransitions,
        &base_msg("vulnerability.assessment.transitions.1", b"{}"),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::AckUnstored);
}

#[test]
fn dispatch_routes_live_payloads_to_the_delivery_journal() {
    use crate::tables::DatasetId::*;
    let reg = SnapshotRegistry::new();
    let fact = br#"{
        "schema_version":1,"device_ord":19,"device_lifecycle_seq":0,"cve_ord":10,"pkg_ord":20,"pkgver_ord":30,
        "transition_seq":5,"transition_xid":99,"state":"active","source_scope":"endpoint",
        "severity":"high","cvss_score":7.5,"kev":true,"exploit_available":false,"fix_available":true,
        "first_exposed_at":"2026-01-01T00:00:00","resolved_at":null,"changed_at":"2026-01-01T00:00:01"
    }"#;
    let retired = br#"{
        "schema_version":1,"event_type":"device_retired","device_ord":19,"device_lifecycle_seq":6,
        "transition_seq":6,"transition_xid":100,"retired_seq":6,"retired_xid":100,
        "state":"retired","changed_at":"2026-01-02T00:00:00","retired_at":"2026-01-02T00:00:00"
    }"#;
    let cve = br#"{"schema_version":1,"dimension":"cve","cve_ord":1,"cve_id":"CVE-2026-0001","epss_score":0.42,"transition_seq":1,"updated_at":"2026-01-01T00:00:00"}"#;
    let pkg = br#"{"schema_version":1,"dimension":"package","pkgver_ord":2,"pkg_ord":1,"package_identity_key":"deb:openssl","package_name":"openssl","installed_version":"3.0.1","transition_seq":2,"updated_at":"2026-01-01T00:00:00"}"#;
    for (dataset, subject, bytes, lane) in [
        (
            ExposureTransitions,
            "vulnerability.assessment.transitions.3",
            fact.as_slice(),
            3,
        ),
        (
            ExposureTransitions,
            "vulnerability.assessment.transitions.3",
            retired.as_slice(),
            3,
        ),
        (
            ExposureDimensions,
            "exposure.dimensions.cve",
            cve.as_slice(),
            16,
        ),
        (
            ExposureDimensions,
            "exposure.dimensions.package",
            pkg.as_slice(),
            17,
        ),
    ] {
        let mut out = TransformOutputs::default();
        let mut sinks = make_sinks();
        let result = dispatch_dataset(
            dataset,
            &base_msg(subject, bytes),
            &live_ctx(&reg),
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert_eq!(result, TransformOutcome::Stored);
        assert!(sinks.iter().all(|s| s.bytes().is_empty()));
        assert_eq!(out.state_inputs.len(), 1);
        let Some(state_input::Payload::ExposureDeliveryInput(input)) = &out.state_inputs[0].payload
        else {
            panic!()
        };
        assert_eq!(input.bucket_id, lane);
        assert_eq!(input.generation, 0);
        assert_eq!(input.payload_json, bytes);
    }
}

fn live_ctx(reg: &SnapshotRegistry) -> TransformContext<'_> {
    TransformContext {
        snapshots: reg,
        starrocks_enabled: true,
        msg_idx: 0,
    }
}

const FACT_RECORD: &str = r#"{"schema_version":1,"device_uid":"sr:dev-01","device_ord":7,"device_lifecycle_seq":0,"cve_ord":3,"pkg_ord":4,"pkgver_ord":5,"transition_seq":9,"transition_xid":11,"state":"active","changed_at":"2026-02-01T00:00:00Z"}"#;

#[test]
fn transition_array_payload_is_dead_lettered() {
    let reg = SnapshotRegistry::new();
    let mut sinks = make_sinks();
    let res = dispatch_dataset(
        DatasetId::ExposureTransitions,
        &base_msg("vulnerability.assessment.transitions.7", b"[1,7,3]"),
        &live_ctx(&reg),
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    assert!(matches!(res, TransformOutcome::DeadLetter { .. }));
}

fn run_snapshot(payload: &str) -> (TransformOutcome, TransformOutputs, Vec<TableRowSink>) {
    let reg = SnapshotRegistry::new();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = dispatch_dataset(
        DatasetId::ExposureSnapshots,
        &base_msg("exposure.snapshots.5.x.1", payload.as_bytes()),
        &live_ctx(&reg),
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut out,
    )
    .unwrap();
    (res, out, sinks)
}

#[test]
fn snapshot_lanes_map_to_delivery_buckets() {
    let cve = r#"{"schema_version":1,"dimension":"cve","cve_ord":2,"cve_id":"CVE-2026-0002","transition_seq":3,"updated_at":"2026-02-01T00:00:00Z"}"#;
    let page = format!(
        r#"{{"generation":5,"lane":"cve","page":1,"phase":"dimensions","records":[{cve}]}}"#
    );
    let (res, out, sinks) = run_snapshot(&page);
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.state_inputs[0].block, 16);
    assert!(sinks.iter().all(|s| s.bytes().is_empty()));

    let page = format!(
        r#"{{"generation":5,"lane":"device-12","page":1,"phase":"facts","records":[{FACT_RECORD}]}}"#
    );
    let (res, out, sinks) = run_snapshot(&page);
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.state_inputs[0].block, 12);
    assert!(sinks.iter().all(|s| s.bytes().is_empty()));

    assert_eq!(super::snapshots::lane_bucket("device-0"), Some(0));
    assert_eq!(super::snapshots::lane_bucket("package"), Some(17));
    assert_eq!(super::snapshots::lane_bucket("device-16"), None);
    assert_eq!(super::snapshots::lane_bucket("device-03"), None);
    assert_eq!(super::snapshots::lane_bucket("3"), None);
}

#[test]
fn snapshot_page_with_malformed_record_stores_nothing() {
    let bad = r#"{"schema_version":1,"device_uid":"sr:dev-02","device_ord":8,"cve_ord":3,"pkg_ord":4,"pkgver_ord":5,"transition_seq":9,"transition_xid":11,"state":"bogus","changed_at":"2026-02-01T00:00:00Z"}"#;
    let page = format!(
        r#"{{"generation":5,"lane":"device-1","page":1,"phase":"facts","records":[{FACT_RECORD},{bad}]}}"#
    );
    let (res, out, sinks) = run_snapshot(&page);
    assert!(
        matches!(res, TransformOutcome::DeadLetter { ref reason, .. } if reason == "invalid_fact_state")
    );
    assert!(out.state_inputs.is_empty());
    assert!(sinks.iter().all(|s| s.bytes().is_empty()));
}
