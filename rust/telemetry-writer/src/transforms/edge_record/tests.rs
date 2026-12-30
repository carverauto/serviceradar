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

fn edge_registry() -> SnapshotRegistry {
    let reg = SnapshotRegistry::new();
    crate::transforms::metrics::tests::apply_test_snapshot(
        &reg,
        "edge_grants",
        br#"{"partitions":{"02020202-0202-0202-0202-020202020202":"example"}}"#,
    );
    reg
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
        ingest_identity: "",
        ingest_agent_id: "",
        ingest_partition: "",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: Some(test_provenance()),
        reply_to: None,
        ruleset_id: None,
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
    let mut producer = Vec::new();
    enc_uint(1, 1, &mut producer);
    enc_bytes(2, b"ag-1", &mut producer);
    enc_bytes(8, &producer, &mut out);
    enc_bytes(11, &[0x02; 16], &mut out); // network_scope_id
    enc_bytes(18, payload, &mut out); // payload
    out
}

#[test]
fn recovery_refusal_defers_never_dlqs() {
    let reg = edge_registry();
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
    let reg = edge_registry();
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
    enc_bytes(3, b"\x0a\x0esysmon-metrics", &mut batch);
    enc_bytes(20, &metric_buf, &mut batch);

    let frame = wrap_edge_record("serviceradar.metrics.batch", 1, &batch);
    let reg = edge_registry();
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
    let reg = edge_registry();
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
            assert_eq!(inp.decoded_payload.as_deref(), Some(frame.as_slice()));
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
    run_bulk_with_store(frame, true)
}

fn run_bulk_with_store(
    frame: &[u8],
    starrocks_enabled: bool,
) -> (TransformOutcome, TransformOutputs, Vec<TableRowSink>) {
    let reg = edge_registry();
    crate::transforms::metrics::tests::apply_test_snapshot(&reg, "device_attribution", br#"{"plugin_assignments":[{"assignment_id":"p","agent_id":"ag-1","partition":"example","sources":["example"],"plugin_name":"test"}],"identifiers":{"example":{"example:1":"sr:ok"}},"addresses":[{"partition":"example","ip":"192.0.2.10","confirmed":true,"device_uid":"sr:dev-1"}]}"#);
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled,
        msg_idx: 0,
    };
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

    enc_bytes(1, &event, &mut batch);
    let frame = wrap_edge_record("serviceradar.netprobe.flow_attribution", 1, &batch);
    let (res, out, sinks) = run_bulk_with_store(&frame, false);
    assert_eq!(res, TransformOutcome::Stored);
    assert_eq!(out.state_inputs.len(), 1);
    assert_eq!(out.unstored_records, 2);
    assert!(sinks.iter().all(TableRowSink::is_empty));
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

fn enc_kv_entry(key: &str, value: &[u8], out: &mut Vec<u8>) {
    let mut kv = Vec::new();
    enc_bytes(1, key.as_bytes(), &mut kv);
    enc_bytes(2, value, &mut kv);
    enc_bytes(1, &kv, out);
}

fn any_str(s: &str) -> Vec<u8> {
    let mut v = Vec::new();
    enc_bytes(1, s.as_bytes(), &mut v);
    v
}

fn any_int(n: i64) -> Vec<u8> {
    let mut v = Vec::new();
    enc_uint(3, n as u64, &mut v);
    v
}

fn any_kvlist(inner: &[u8]) -> Vec<u8> {
    let mut v = Vec::new();
    enc_bytes(6, inner, &mut v);
    v
}

fn telemetry_batch_frame(kind: u64, payload: &[u8], codec: Option<&str>) -> Vec<u8> {
    let mut record = Vec::new();
    enc_bytes(1, b"evt-kvlist-1", &mut record);
    enc_uint(4, kind, &mut record);
    enc_bytes(5, payload, &mut record);
    if let Some(codec) = codec {
        enc_bytes(
            6,
            &crate::transforms::logs::tests::pb::string_entry("serviceradar.payload_codec", codec),
            &mut record,
        );
    }
    let mut batch = Vec::new();
    enc_bytes(2, &record, &mut batch);
    wrap_edge_record("serviceradar.telemetry.batch", 1, &batch)
}

#[test]
fn telemetry_batch_stores_kvlist_ocsf_event_and_preserves_fields() {
    let mut product = Vec::new();
    enc_kv_entry("name", &any_str("powerdns-test"), &mut product);
    let mut metadata = Vec::new();
    enc_kv_entry("product", &any_kvlist(&product), &mut metadata);
    enc_kv_entry("version", &any_str("1.1.0"), &mut metadata);

    let mut query = Vec::new();
    enc_kv_entry("hostname", &any_str("dns.example.com"), &mut query);
    enc_kv_entry("type", &any_str("A"), &mut query);

    let mut src_endpoint = Vec::new();
    enc_kv_entry("ip", &any_str("192.0.2.10"), &mut src_endpoint);
    enc_kv_entry("port", &any_int(53_000), &mut src_endpoint);

    // Keys must be strictly sorted ascending for DisplayMode::Collector.
    let mut kvlist = Vec::new();
    enc_kv_entry("activity_id", &any_int(1), &mut kvlist);
    enc_kv_entry("activity_name", &any_str("Query"), &mut kvlist);
    enc_kv_entry("category_uid", &any_int(4), &mut kvlist);
    enc_kv_entry("class_uid", &any_int(4003), &mut kvlist);
    enc_kv_entry(
        "id",
        &any_str("01977420-dc00-7000-8000-000000000001"),
        &mut kvlist,
    );
    enc_kv_entry("log_name", &any_str("pdns.ocsf"), &mut kvlist);
    enc_kv_entry(
        "message",
        &any_str("DNS query dns.example.com"),
        &mut kvlist,
    );
    enc_kv_entry("metadata", &any_kvlist(&metadata), &mut kvlist);
    enc_kv_entry("query", &any_kvlist(&query), &mut kvlist);
    enc_kv_entry("severity_id", &any_int(1), &mut kvlist);
    enc_kv_entry("src_endpoint", &any_kvlist(&src_endpoint), &mut kvlist);
    enc_kv_entry("time", &any_int(1_750_000_000_123_456_789), &mut kvlist);
    enc_kv_entry("type_uid", &any_int(400_301), &mut kvlist);

    for codec in [Some("otlp.kvlist.v1"), None] {
        let frame = telemetry_batch_frame(1, &kvlist, codec);
        let (res, out, mut sinks) = run_bulk(&frame);
        assert_eq!(res, TransformOutcome::Stored, "codec={codec:?}");
        assert!(out.republishes.is_empty());
        let row: Value =
            serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
        assert_eq!(row["class_uid"], 4003);
        assert_eq!(row["log_name"], "pdns.ocsf");
        assert_eq!(row["message"], "DNS query dns.example.com");
        assert_eq!(row["src_endpoint_ip"], "192.0.2.10");
        assert_eq!(row["time"], "2025-06-15 15:06:40.123456");
    }
}

#[test]
fn telemetry_batch_routes_otel_logs_by_payload_codec() {
    let mut kvlist = Vec::new();
    enc_kv_entry("body", &any_str("synthetic addon log"), &mut kvlist);
    enc_kv_entry("service_name", &any_str("example-addon"), &mut kvlist);
    enc_kv_entry("severity_number", &any_int(9), &mut kvlist);
    enc_kv_entry("severity_text", &any_str("INFO"), &mut kvlist);
    enc_kv_entry(
        "timestamp",
        &any_int(1_750_000_000_500_000_000),
        &mut kvlist,
    );

    let frame = telemetry_batch_frame(2, &kvlist, Some("otlp.kvlist.v1"));
    let (res, out, mut sinks) = run_bulk(&frame);
    assert_eq!(res, TransformOutcome::Stored);
    assert!(out.republishes.is_empty());
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Logs).unwrap().bytes()).unwrap();
    assert_eq!(row["body"], "synthetic addon log");
    assert_eq!(row["service_name"], "example-addon");
    assert_eq!(row["severity_text"], "INFO");
    assert_eq!(row["severity_number"], 9);
    assert_eq!(row["timestamp"], "2025-06-15 15:06:40.500000");

    // Untagged JSON log still stores via logs.edge.
    let json_frame = telemetry_batch_frame(
        2,
        br#"{"body":"synthetic json log","severity_text":"WARN","service_name":"example-json"}"#,
        None,
    );
    let (res, _, mut sinks) = run_bulk(&json_frame);
    assert_eq!(res, TransformOutcome::Stored);
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Logs).unwrap().bytes()).unwrap();
    assert_eq!(row["body"], "synthetic json log");
    assert_eq!(row["service_name"], "example-json");

    // Untagged raw ExportLogsServiceRequest (also starts with 0x0a) still stores via logs.otel.
    let otlp_frame = telemetry_batch_frame(2, b"\x0a\x0b\x12\x09\x12\x07\x2a\x05\x0a\x03log", None);
    let (res, _, mut sinks) = run_bulk(&otlp_frame);
    assert_eq!(res, TransformOutcome::Stored);
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::Logs).unwrap().bytes()).unwrap();
    assert_eq!(row["body"], "log");
}

#[test]
fn telemetry_batch_refuses_invalid_kvlist_and_unsupported_codec() {
    for (kind, payload, codec, expected_detail) in [
        (
            1,
            b"\x0a\x05bad".as_slice(),
            Some("otlp.kvlist.v1"),
            "invalid_nested_telemetry",
        ),
        (
            2,
            b"\x0a\x05bad".as_slice(),
            Some("otlp.kvlist.v1"),
            "invalid_nested_telemetry",
        ),
        (
            2,
            b"\x0a\x0b\x12\x09\x12\x07\x2a\x05\x0a\x03log".as_slice(),
            Some("otlp.kvlist.v1"),
            "invalid_nested_telemetry",
        ),
        (
            1,
            b"{}".as_slice(),
            Some("unknown.codec"),
            "unsupported_payload_codec",
        ),
        (
            2,
            b"{}".as_slice(),
            Some("unknown.codec"),
            "unsupported_payload_codec",
        ),
    ] {
        let frame = telemetry_batch_frame(kind, payload, codec);
        let (res, _, sinks) = run_bulk(&frame);
        match res {
            TransformOutcome::EdgeDeadLetter { reason, detail } => {
                assert_eq!(reason, "invalid_telemetry_batch");
                assert_eq!(detail, expected_detail);
            }
            other => {
                panic!("expected EdgeDeadLetter for kind={kind} codec={codec:?}, got {other:?}")
            }
        }
        assert!(sinks.iter().all(|s| s.row_count() == 0));
    }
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
    assert_eq!(row["id"], "01977420-dc00-7258-a759-59125423b3f7");
    let hop_row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::MtrHops).unwrap().bytes()).unwrap();
    assert_eq!(hop_row["addr"], "2001:db8::1");
    assert_eq!(hop_row["sent"], 3);
    assert_eq!(hop_row["id"], "01977420-dc00-72f1-99e7-1c241657c6a0");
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

mod metrics;
