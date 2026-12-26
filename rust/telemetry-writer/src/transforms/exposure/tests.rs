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
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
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
    let res = transform_transitions(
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
fn transition_fact_and_lifecycle_column_counts() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let fact = br#"{
        "schema_version":1,"device_ord":19,"device_lifecycle_seq":0,"cve_ord":10,"pkg_ord":20,"pkgver_ord":30,
        "transition_seq":5,"transition_xid":99,"state":"active","source_scope":"endpoint",
        "severity":"high","cvss_score":7.5,"kev":true,"exploit_available":false,"fix_available":true,
        "first_exposed_at":"2026-01-01T00:00:00","resolved_at":null,"changed_at":"2026-01-01T00:00:01"
    }"#;
    let res = transform_transitions(
        &base_msg("vulnerability.assessment.transitions.3", fact),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.state_inputs.len(), 1);
    assert_eq!(out.state_inputs[0].block, 19 % 16);

    let fact_row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::ExposureFacts)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    let hist_row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::ExposureTransitionsLog)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(
        fact_row.as_object().unwrap().len(),
        TableId::ExposureFacts.starrocks_columns().len()
    );
    assert_eq!(
        hist_row.as_object().unwrap().len(),
        TableId::ExposureTransitionsLog.starrocks_columns().len()
    );

    let retired = br#"{
        "schema_version":1,"event_type":"device_retired","device_ord":19,"device_lifecycle_seq":6,
        "transition_seq":6,"transition_xid":100,"retired_seq":6,"retired_xid":100,
        "state":"retired","changed_at":"2026-01-02T00:00:00","retired_at":"2026-01-02T00:00:00"
    }"#;
    let res = transform_transitions(
        &base_msg("vulnerability.assessment.transitions.3", retired),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let ret_row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::ExposureRetiredOrdinals)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(
        ret_row.as_object().unwrap().len(),
        TableId::ExposureRetiredOrdinals.starrocks_columns().len()
    );
}

#[test]
fn dimensions_write_cve_and_package_lanes() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let cve = br#"{"schema_version":1,"dimension":"cve","cve_ord":1,"cve_id":"CVE-2026-0001","epss_score":0.42,"transition_seq":1,"updated_at":"2026-01-01T00:00:00"}"#;
    let res = transform_dimensions(
        &base_msg("exposure.dimensions.cve", cve),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.state_inputs.last().unwrap().block, CVE_LANE);
    let cve_row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::ExposureCveDim)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(
        cve_row.as_object().unwrap().len(),
        TableId::ExposureCveDim.starrocks_columns().len()
    );

    let pkg = br#"{"schema_version":1,"dimension":"package","pkgver_ord":2,"pkg_ord":1,"package_identity_key":"deb:openssl","package_name":"openssl","installed_version":"3.0.1","transition_seq":2,"updated_at":"2026-01-01T00:00:00"}"#;
    let res = transform_dimensions(
        &base_msg("exposure.dimensions.package", pkg),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.state_inputs.last().unwrap().block, PACKAGE_LANE);
    let pkg_row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::ExposurePackageDim)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(
        pkg_row.as_object().unwrap().len(),
        TableId::ExposurePackageDim.starrocks_columns().len()
    );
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
fn live_fact_without_generation_stores_zero_and_uncompacted_payload() {
    let reg = SnapshotRegistry::new();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = transform_transitions(
        &base_msg(
            "vulnerability.assessment.transitions.7",
            FACT_RECORD.as_bytes(),
        ),
        &live_ctx(&reg),
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::ExposureFacts)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(row["snapshot_generation"], 0);
    assert_eq!(row["payload_compacted"], false);
}

#[test]
fn transition_array_payload_is_dead_lettered() {
    let reg = SnapshotRegistry::new();
    let mut sinks = make_sinks();
    let res = transform_transitions(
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
    let res = transform_snapshots(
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
    let (res, out, mut sinks) = run_snapshot(&page);
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.state_inputs[0].block, 16);
    let row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::ExposureCveDim)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(row["transition_seq"], 3);

    let page = format!(
        r#"{{"generation":5,"lane":"device-12","page":1,"phase":"facts","records":[{FACT_RECORD}]}}"#
    );
    let (res, out, mut sinks) = run_snapshot(&page);
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.state_inputs[0].block, 12);
    let row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::ExposureFacts)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(row["snapshot_generation"], 5);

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
    let (res, out, mut sinks) = run_snapshot(&page);
    assert!(
        matches!(res, TransformOutcome::DeadLetter { ref reason, .. } if reason == "invalid_fact_state")
    );
    assert!(out.state_inputs.is_empty());
    assert_eq!(
        sink_for(&mut sinks, TableId::ExposureFacts)
            .unwrap()
            .row_count(),
        0
    );
}
