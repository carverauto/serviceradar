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
use crate::transforms::logs::wire::{
    WIRE_FIXED64 as WIRE_64BIT, WIRE_LEN_DELIM as WIRE_BYTES, WIRE_VARINT,
};
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};
use serde_json::Value;
use serviceradar_telemetry_proto::state_input;
use sha2::{Digest, Sha256};
use snapshot_client::SnapshotRegistry;

fn make_sinks() -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksNdJson, 4096, 16))
        .collect()
}

fn test_provenance() -> &'static str {
    use std::sync::OnceLock;
    static PROV: OnceLock<String> = OnceLock::new();
    PROV.get_or_init(|| {
        provenance::encode_edge_provenance_for_test(
            [0x02; 16],
            "ag-1",
            provenance::TEST_SPOOL_ID,
            1,
        )
    })
}

fn base_msg<'a>(subject: &'a str, payload: &'a [u8]) -> MessageView<'a> {
    MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream: "EDGE_RECORDS",
        stream_seq: 1,
        ingest_identity: "agent:ag-1",
        ingest_agent_id: "ag-1",
        ingest_partition: "default",
        log_schema: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: Some(test_provenance()),
        received_at_us: 1_750_000_000_000_000,
    }
}

fn enc_varint(mut v: u64, out: &mut Vec<u8>) {
    loop {
        let mut b = (v & 0x7f) as u8;
        v >>= 7;
        if v != 0 {
            b |= 0x80;
        }
        out.push(b);
        if v == 0 {
            break;
        }
    }
}

fn enc_bytes(field: u32, data: &[u8], out: &mut Vec<u8>) {
    enc_varint((u64::from(field) << 3) | u64::from(WIRE_BYTES), out);
    enc_varint(data.len() as u64, out);
    out.extend_from_slice(data);
}

fn wrap_edge_record(contract: &str, version: u32, payload: &[u8]) -> Vec<u8> {
    let digest = Sha256::digest(payload);
    wrap_edge_record_with(contract, version, payload, 1, digest.as_slice())
}

fn wrap_edge_record_with(
    contract: &str,
    version: u32,
    payload: &[u8],
    compression: u64,
    digest: &[u8],
) -> Vec<u8> {
    let mut contract_buf = Vec::new();
    enc_bytes(1, contract.as_bytes(), &mut contract_buf);
    enc_varint((2 << 3) | u64::from(WIRE_VARINT), &mut contract_buf);
    enc_varint(u64::from(version), &mut contract_buf);

    let mut out = Vec::new();
    enc_bytes(1, &[0x01; 16], &mut out); // event_id
    enc_varint((3 << 3) | u64::from(WIRE_VARINT), &mut out);
    enc_varint(compression, &mut out);
    enc_bytes(6, digest, &mut out); // payload_sha256
    enc_bytes(7, &contract_buf, &mut out); // output_contract
    enc_bytes(11, &[0x02; 16], &mut out); // network_scope_id
    enc_bytes(18, payload, &mut out); // payload
    out
}

#[test]
fn recovery_refusal_defers_never_dlqs() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = transform(
        &base_msg(RECOVERY_SUBJECT, b"bad"),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::DeferRetry);

    let bulk_res = transform(
        &base_msg("telemetry.edge-record.v1.bulk", b"bad"),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert!(matches!(bulk_res, TransformOutcome::EdgeDeadLetter { .. }));
}

#[test]
fn addon_record_republishes_and_emits_bulk_ledger() {
    let mut inner = Vec::new();
    enc_bytes(1, b"powerdns", &mut inner);
    enc_bytes(2, b"1.0.0", &mut inner);
    enc_bytes(3, b"inst-1", &mut inner);
    enc_varint((4 << 3) | u64::from(WIRE_VARINT), &mut inner);
    enc_varint(7, &mut inner);
    enc_bytes(5, b"opaque-bytes", &mut inner);

    let frame = wrap_edge_record("serviceradar.addon.record", 1, &inner);
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let res = transform(
        &base_msg("telemetry.edge-record.v1.bulk", &frame),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.republishes.len(), 1);
    assert_eq!(out.republishes[0].subject, "addons.records.powerdns.v1");
    assert_eq!(out.state_inputs.len(), 1);
}

#[test]
fn metrics_batch_writes_canonical_columns_and_empty_state_payload() {
    let mut res_buf = Vec::new();
    enc_bytes(1, b"ag-1", &mut res_buf);
    enc_bytes(2, b"gw-1", &mut res_buf);
    enc_bytes(3, b"default", &mut res_buf);

    let mut pt_buf = Vec::new();
    enc_varint((1 << 3) | u64::from(WIRE_64BIT), &mut pt_buf);
    pt_buf.extend_from_slice(&42.5f64.to_le_bytes());

    let mut metric_buf = Vec::new();
    enc_bytes(1, b"cpu.usage", &mut metric_buf);
    enc_bytes(2, b"gauge", &mut metric_buf);
    enc_bytes(20, &pt_buf, &mut metric_buf);

    let mut batch = Vec::new();
    enc_bytes(1, b"serviceradar.metric.v1", &mut batch);
    enc_bytes(2, &res_buf, &mut batch);
    enc_bytes(20, &metric_buf, &mut batch);

    let frame = wrap_edge_record("serviceradar.metrics.batch", 1, &batch);
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let res = transform(
        &base_msg("telemetry.edge-record.v1.bulk", &frame),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let sink = sink_for(&mut sinks, TableId::TimeseriesMetrics).unwrap();
    let row: Value = serde_json::from_slice(sink.bytes()).unwrap();
    assert_eq!(
        row.as_object().unwrap().len(),
        TableId::TimeseriesMetrics.starrocks_columns().len()
    );
    assert_eq!(out.state_inputs.len(), 1);
}

#[test]
fn state_bearing_contract_forwards_decoded_payload() {
    let frame = wrap_edge_record("serviceradar.sweep.observation", 1, b"raw-sweep-bytes");
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let res = transform(
        &base_msg("telemetry.edge-record.v1.bulk", &frame),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    match out.state_inputs[0].payload.as_ref().unwrap() {
        state_input::Payload::EdgeRecordLedgerInput(inp) => {
            assert_eq!(
                inp.decoded_payload.as_deref(),
                Some(frame.as_slice())
            );
            assert_eq!(inp.decoded_contract_type, "serviceradar.sweep.observation");
        }
        _ => panic!("expected EdgeRecordLedgerInput"),
    }
}

fn enc_uint(field: u32, v: u64, out: &mut Vec<u8>) {
    enc_varint(u64::from(field) << 3, out);
    enc_varint(v, out);
}

fn run_bulk(frame: &[u8]) -> (TransformOutcome, TransformOutputs, Vec<TableRowSink>) {
    let reg = SnapshotRegistry::new();
    crate::transforms::metrics::tests::apply_test_snapshot(&reg, "device_attribution", br#"{"addresses":[{"partition":"default","ip":"192.0.2.10","confirmed":true,"device_uid":"sr:dev-1"}]}"#);
    let ctx = TransformContext { snapshots: &reg, starrocks_enabled: true, msg_idx: 0 };
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = transform(
        &base_msg("telemetry.edge-record.v1.bulk", frame),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut out,
    )
    .unwrap();
    (res, out, sinks)
}

fn edge_refusal(res: &TransformOutcome) -> &str {
    match res {
        TransformOutcome::EdgeDeadLetter { reason, .. } => reason,
        other => panic!("expected EdgeDeadLetter, got {other:?}"),
    }
}

#[test]
fn flow_attribution_maps_transport_and_hashes_socket_identity() {
    let mut event = Vec::new();
    enc_bytes(1, b"192.0.2.10", &mut event);
    enc_uint(2, 443, &mut event);
    enc_bytes(3, b"198.51.100.20", &mut event);
    enc_uint(4, 51_000, &mut event);
    enc_bytes(5, b"TCP", &mut event);
    enc_uint(8, 3_000_000_000, &mut event);
    enc_bytes(10, b"nginx", &mut event);
    let mut batch = Vec::new();
    enc_bytes(1, &event, &mut batch);

    let frame = wrap_edge_record("serviceradar.netprobe.flow_attribution", 1, &batch);
    let (res, _, mut sinks) = run_bulk(&frame);
    assert_eq!(res, TransformOutcome::Stored);
    let row: Value = serde_json::from_slice(
        sink_for(&mut sinks, TableId::FlowProcessAttributionObservations)
            .unwrap()
            .bytes(),
    )
    .unwrap();
    assert_eq!(row["proto"], 6);
    assert_eq!(row["attribution_key"], "93587974d61b42275c1a46713eb5ae53");
    assert_eq!(row["uid"], 3_000_000_000i64);
    assert_eq!(row["comm"], "nginx");
}

#[test]
fn digest_mismatch_and_unknown_compression_are_refused() {
    let frame = wrap_edge_record_with("serviceradar.sweep.observation", 1, b"x", 1, &[0u8; 32]);
    assert_eq!(edge_refusal(&run_bulk(&frame).0), "payload_digest");

    let digest = Sha256::digest(b"x");
    let frame = wrap_edge_record_with("serviceradar.sweep.observation", 1, b"x", 0, &digest);
    assert_eq!(edge_refusal(&run_bulk(&frame).0), "compression");
}

#[test]
fn addon_id_must_be_a_subject_token() {
    let mut inner = Vec::new();
    enc_bytes(1, b"power.dns", &mut inner);
    enc_bytes(2, b"1.0.0", &mut inner);
    enc_bytes(3, b"inst-1", &mut inner);
    enc_uint(4, 1, &mut inner);
    let frame = wrap_edge_record("serviceradar.addon.record", 1, &inner);
    let (res, out, _) = run_bulk(&frame);
    assert_eq!(edge_refusal(&res), "invalid_addon_record");
    assert!(out.republishes.is_empty());
}

#[test]
fn oversized_uint32_varint_is_refused() {
    let mut contract_buf = Vec::new();
    enc_bytes(1, b"serviceradar.sweep.observation", &mut contract_buf);
    enc_uint(2, u64::from(u32::MAX) + 2, &mut contract_buf);
    let mut frame = Vec::new();
    enc_bytes(7, &contract_buf, &mut frame);
    assert_eq!(edge_refusal(&run_bulk(&frame).0), "invalid_edge_record");
}

#[test]
fn telemetry_batch_stores_events_without_republication() {
    let mut record = Vec::new();
    enc_bytes(1, b"evt-1", &mut record);
    enc_uint(4, 1, &mut record);
    enc_bytes(5, br#"{"id":"evt-1","class_uid":2004,"category_uid":2,"type_uid":200401,"activity_id":1,"severity_id":3,"message":"fixture","time":1768478400000}"#, &mut record);
    let mut batch = Vec::new();
    enc_bytes(2, &record, &mut batch);
    let frame = wrap_edge_record("serviceradar.telemetry.batch", 1, &batch);
    let (res, out, sinks) = run_bulk(&frame);
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(sinks[TableId::Events.index()].row_count(), 1);
    assert!(out.republishes.is_empty());
}

#[test]
fn scheduled_mtr_trace_keeps_protocol_and_ip_version() {
    let mut hop = Vec::new();
    enc_uint(1, 1, &mut hop);
    enc_bytes(
        2,
        &[0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
        &mut hop,
    );
    enc_uint(8, 3, &mut hop);
    enc_uint(9, 3, &mut hop);
    let mut trace = Vec::new();
    enc_bytes(1, &[0x0a; 16], &mut trace);
    enc_bytes(2, &[0x0b; 16], &mut trace);
    enc_uint(5, 1_750_000_000_000_000_000, &mut trace);
    enc_uint(6, 1, &mut trace);
    enc_bytes(9, b"host01.example.com", &mut trace);
    enc_uint(11, 2, &mut trace);
    enc_uint(12, 6, &mut trace);
    enc_uint(14, 1, &mut trace);
    enc_uint(15, 1, &mut trace);
    enc_bytes(16, &hop, &mut trace);
    let mut entry = Vec::new();
    enc_bytes(1, &trace, &mut entry);
    enc_bytes(2, b"chk-1", &mut entry);
    let mut batch = Vec::new();
    enc_bytes(1, &entry, &mut batch);

    let frame = wrap_edge_record("serviceradar.mtr.scheduled_trace", 1, &batch);
    let (res, _, mut sinks) = run_bulk(&frame);
    assert_eq!(res, TransformOutcome::Stored);
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::MtrTraces).unwrap().bytes()).unwrap();
    assert_eq!(row["protocol"], "tcp");
    assert_eq!(row["ip_version"], 6);
    assert_eq!(row["id"], "01977420-dc00-72cf-8d01-c7dfc860736f");
    let hop_row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::MtrHops).unwrap().bytes()).unwrap();
    assert_eq!(hop_row["addr"], "2001:db8::1");
    assert_eq!(hop_row["sent"], 3);
    assert_eq!(hop_row["id"], "01977420-dc00-742a-ad34-b796e94effc2");
}

#[test]
fn semantic_envelope_digest_distinguishes_envelopes_sharing_payload_and_checks_field_17() {
    let payload = b"shared-sweep-payload";
    let digest = Sha256::digest(payload);

    let mut frame_a = wrap_edge_record_with(
        "serviceradar.sweep.observation",
        1,
        payload,
        1,
        digest.as_slice(),
    );
    enc_uint(14, 1, &mut frame_a); // projected_row_count = 1
    let mut frame_b = wrap_edge_record_with(
        "serviceradar.sweep.observation",
        1,
        payload,
        1,
        digest.as_slice(),
    );
    enc_uint(14, 9, &mut frame_b); // projected_row_count = 9

    let (res_a, out_a, _) = run_bulk(&frame_a);
    let (res_b, out_b, _) = run_bulk(&frame_b);
    assert_eq!(res_a, TransformOutcome::Stored);
    assert_eq!(res_b, TransformOutcome::Stored);

    fn ledger(out: &TransformOutputs) -> &serviceradar_telemetry_proto::EdgeRecordLedgerInput {
        match out.state_inputs[0].payload.as_ref().unwrap() {
            state_input::Payload::EdgeRecordLedgerInput(inp) => inp,
            _ => panic!("expected EdgeRecordLedgerInput"),
        }
    }
    let la = ledger(&out_a);
    let lb = ledger(&out_b);
    assert_ne!(la.semantic_envelope_sha256, lb.semantic_envelope_sha256);
    assert_ne!(la.digest, la.semantic_envelope_sha256);
    assert_eq!(la.digest, hex::encode(Sha256::digest(&frame_a)));
    assert_eq!(lb.digest, hex::encode(Sha256::digest(&frame_b)));

    // Corrupt field 17 (semantic_envelope_sha256) must be refused.
    let mut bad = frame_a.clone();
    enc_bytes(17, &[0x55; 32], &mut bad);
    assert_eq!(edge_refusal(&run_bulk(&bad).0), "semantic_digest");
}

#[test]
fn direct_and_nested_snmp_text_points_emit_facts_without_numeric_rows() {
    use crate::transforms::logs::tests::pb;
    let mut point = Vec::new();
    pb::str(2, "router.example.com", &mut point);
    pb::bytes(21, &pb::string_entry("non_numeric", "true"), &mut point);
    pb::bytes(21, &pb::string_entry("oid", "1.3.6.1.2.1.1.5.0"), &mut point);
    let mut metric = Vec::new();
    pb::str(1, "sysName", &mut metric);
    pb::str(2, "snmp", &mut metric);
    pb::bytes(20, &point, &mut metric);
    pb::bytes(31, &pb::string_entry("target_device_ip", "192.0.2.10"), &mut metric);
    let mut batch = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut batch);
    pb::bytes(20, &metric, &mut batch);
    let mut record = Vec::new();
    pb::uint(4, 7, &mut record);
    pb::bytes(5, &batch, &mut record);
    let mut nested = Vec::new();
    pb::bytes(2, &record, &mut nested);
    for frame in [
        wrap_edge_record("serviceradar.metrics.batch", 1, &batch),
        wrap_edge_record("serviceradar.telemetry.batch", 1, &nested),
    ] {
        let (res, out, sinks) = run_bulk(&frame);
        assert_eq!(res, TransformOutcome::Stored);
        assert_eq!(sinks[TableId::TimeseriesMetrics.index()].row_count(), 0);
        let Some(state_input::Payload::DeviceSnmpFact(fact)) = &out.state_inputs[0].payload else {
            panic!("missing SNMP fact");
        };
        let json: Value = serde_json::from_str(&fact.facts_json).unwrap();
        assert_eq!(json["oid"], "1.3.6.1.2.1.1.5.0");
        assert_eq!(json["value"], "router.example.com");
        assert!(out.republishes.is_empty());
    }
}
