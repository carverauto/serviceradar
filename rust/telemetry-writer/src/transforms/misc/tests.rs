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
use crate::transforms::logs::wire::{WIRE_LEN_DELIM as WIRE_BYTES, WIRE_VARINT};
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};
use serde_json::Value;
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
        stream: "MISC",
        stream_seq: 1,
        ingest_identity: "agent:a1",
        ingest_agent_id: "a1",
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

fn encode_varint(mut v: u64, out: &mut Vec<u8>) {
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

fn encode_str_field(field: u32, s: &str, out: &mut Vec<u8>) {
    encode_varint((u64::from(field) << 3) | u64::from(WIRE_BYTES), out);
    encode_varint(s.len() as u64, out);
    out.extend_from_slice(s.as_bytes());
}

#[test]
fn rum_beacon_decodes_protobuf_zero_copy() {
    let mut buf = Vec::new();
    encode_str_field(1, "bcn-1", &mut buf);
    encode_varint((2 << 3) | u64::from(WIRE_VARINT), &mut buf);
    encode_varint(1_750_000_000_000, &mut buf);
    encode_str_field(3, "prop-1", &mut buf);
    encode_str_field(6, "https://example.com/", &mut buf);

    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let res = transform_rum_beacons(
        &base_msg("rum.beacons.web", &buf),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let sink = sink_for(&mut sinks, TableId::RumBeacons).unwrap();
    assert_eq!(sink.row_count(), 1);
    let row: Value = serde_json::from_slice(sink.bytes()).unwrap();
    assert_eq!(
        row.as_object().unwrap().len(),
        TableId::RumBeacons.starrocks_columns().len()
    );
}

#[test]
fn availability_validates_states() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let bad = br#"{"device_uid":"d1","from_state":"bogus","to_state":"available","changed_at":"2026-01-01T00:00:00Z"}"#;
    let res = transform_availability_transitions(
        &base_msg("availability.transitions.device", bad),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert!(matches!(res, TransformOutcome::DeadLetter { .. }));

    let ok = br#"{"device_uid":"d1","from_state":"available","to_state":"unavailable","changed_at":"2026-01-01T00:00:00Z"}"#;
    let res = transform_availability_transitions(
        &base_msg("availability.transitions.device", ok),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let sink = sink_for(&mut sinks, TableId::DeviceAvailabilityTransitions).unwrap();
    let row: Value = serde_json::from_slice(sink.bytes()).unwrap();
    assert_eq!(
        row.as_object().unwrap().len(),
        TableId::DeviceAvailabilityTransitions
            .starrocks_columns()
            .len()
    );
}

#[test]
fn mtr_keeps_hop_time_equal_to_trace_time() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();

    let payload = br#"{
        "payload":{
            "target":"198.51.100.1",
            "trace":{
                "target_ip":"198.51.100.1",
                "timestamp":"2025-05-01T12:00:00Z",
                "target_reached":true,
                "hops":[{"hop_number":1,"addr":"192.0.2.1","sent":5,"received":5,"time":"2026-01-01T00:00:00Z"}]
            }
        },
        "broadcast":{"command_id":"example-command","target":"example.com","agent_id":"example-agent"},
        "status":{"agent_id":"ag-1","partition":"default"}
    }"#;
    let res = transform_mtr(
        &base_msg("mtr.results.icmp", payload),
        &ctx,
        &mut arena,
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let broadcast = out.mtr.as_ref().unwrap();
    assert_eq!(broadcast.command_id.as_deref(), Some("example-command"));
    assert_eq!(broadcast.target.as_deref(), Some("example.com"));
    assert_eq!(broadcast.agent_id.as_deref(), Some("example-agent"));
    let trace_row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::MtrTraces).unwrap().bytes()).unwrap();
    let hop_row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::MtrHops).unwrap().bytes()).unwrap();
    assert_eq!(trace_row["time"], hop_row["time"]);
    assert_eq!(
        trace_row.as_object().unwrap().len(),
        TableId::MtrTraces.starrocks_columns().len()
    );
    assert_eq!(
        hop_row.as_object().unwrap().len(),
        TableId::MtrHops.starrocks_columns().len()
    );
    assert_eq!(out.state_inputs.len(), 1);
}

type TransformFn = fn(
    &MessageView<'_>,
    &TransformContext<'_>,
    &mut ScratchArena,
    &mut [TableRowSink],
    &mut TransformOutputs,
) -> Result<TransformOutcome, crate::transforms::TransformError>;

fn run_misc(
    transform: TransformFn,
    subject: &str,
    payload: &[u8],
) -> (TransformOutcome, TransformOutputs, Vec<TableRowSink>) {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = transform(
        &base_msg(subject, payload),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut out,
    )
    .unwrap();
    (res, out, sinks)
}

fn rum_proto_minimal(id: &str) -> Vec<u8> {
    let mut buf = Vec::new();
    encode_str_field(1, id, &mut buf);
    encode_varint((2 << 3) | u64::from(WIRE_VARINT), &mut buf);
    encode_varint(1_750_000_000_000, &mut buf);
    encode_str_field(3, "prop-2", &mut buf);
    buf
}

#[test]
fn rum_proto_brace_after_whitespace_bytes_is_stored() {
    let data = rum_proto_minimal("{123456789");
    assert_eq!(&data[..3], &[10, 10, 123]);
    let (res, _, mut sinks) = run_misc(transform_rum_beacons, "rum.beacons.web", &data);
    assert_eq!(res, TransformOutcome::Stored);
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::RumBeacons).unwrap().bytes()).unwrap();
    assert_eq!(row["beacon_id"], "{123456789");
}

#[test]
fn rum_proto_client_ip_anonymized_defaults_to_false() {
    let (res, _, mut sinks) = run_misc(
        transform_rum_beacons,
        "rum.beacons.web",
        &rum_proto_minimal("bcn-2"),
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row: Value =
        serde_json::from_slice(sink_for(&mut sinks, TableId::RumBeacons).unwrap().bytes()).unwrap();
    assert_eq!(row["client_ip_anonymized"], false);
}

#[test]
fn rum_proto_with_truncated_trailing_field_is_dead_lettered() {
    let mut buf = rum_proto_minimal("bcn-2");
    encode_varint((6 << 3) | u64::from(WIRE_BYTES), &mut buf);
    encode_varint(40, &mut buf);
    buf.extend_from_slice(b"https://");
    let (res, _, mut sinks) = run_misc(transform_rum_beacons, "rum.beacons.web", &buf);
    assert!(
        matches!(res, TransformOutcome::DeadLetter { ref reason, .. } if reason == "invalid_rum_beacon")
    );
    assert_eq!(
        sink_for(&mut sinks, TableId::RumBeacons)
            .unwrap()
            .row_count(),
        0
    );
}

fn ndjson_rows(sink: &TableRowSink) -> Vec<Value> {
    sink.bytes()
        .split(|&b| b == b'\n')
        .filter(|l| !l.is_empty())
        .map(|l| serde_json::from_slice(l).unwrap())
        .collect()
}

#[test]
fn mtr_batch_results_get_distinct_trace_ids_and_defaults() {
    let payload = br#"{
        "payload":{"results":[
            {"target":"198.51.100.1","trace":{"timestamp":1750000000000000000,"hops":[{"hop_number":1,"addr":"192.0.2.1"}]}},
            {"target":"198.51.100.2","trace":{"timestamp":1750000000000000000,"hops":[]}}
        ]},
        "status":{"agent_id":"ag-1"}
    }"#;
    let (res, out, mut sinks) = run_misc(transform_mtr, "mtr.results.icmp", payload);
    assert_eq!(res, TransformOutcome::Stored);
    let traces = ndjson_rows(sink_for(&mut sinks, TableId::MtrTraces).unwrap());
    assert_eq!(traces.len(), 2);
    assert_ne!(traces[0]["id"], traces[1]["id"]);
    assert_eq!(traces[0]["protocol"], "icmp");
    assert_eq!(traces[0]["ip_version"], 4);
    let hops = ndjson_rows(sink_for(&mut sinks, TableId::MtrHops).unwrap());
    assert_eq!(hops.len(), 1);
    assert_eq!(hops[0]["sent"], 0);
    assert_eq!(hops[0]["received"], 0);
    assert_eq!(hops[0]["loss_pct"], 0.0);
    assert_eq!(hops[0]["trace_id"], traces[0]["id"]);
    assert_eq!(out.state_inputs.len(), 2);
}

#[test]
fn adhoc_scan_with_overflowing_timestamp_is_dead_lettered() {
    let payload = br#"{"scan_run_id":"run-1","agent_id":"ag-1","target":"example.com","target_ip":"198.51.100.3","mode":"mtr","timestamp_ms":9300000000000000,"trace":{"hops":[]}}"#;
    let (res, _, _) = run_misc(transform_adhoc_scan, "scans.results.adhoc", payload);
    assert!(
        matches!(res, TransformOutcome::DeadLetter { ref reason, .. } if reason == "invalid_timestamp")
    );
}

#[test]
fn mtr_preserves_uuid_v7_and_converts_legacy_trace_uuid_v4() {
    let v7 = "019b1000-177b-7e95-84aa-aea84f94fc1f";
    let p_v7 = format!(
        r#"{{"payload":{{"trace_uuid":"{v7}","target":"198.51.100.1","trace":{{"timestamp":1750000000000000000,"hops":[]}}}},"status":{{"agent_id":"ag-1"}}}}"#
    );
    let (_, _, mut sinks_v7) = run_misc(transform_mtr, "mtr.results.icmp", p_v7.as_bytes());
    let traces_v7 = ndjson_rows(sink_for(&mut sinks_v7, TableId::MtrTraces).unwrap());
    assert_eq!(traces_v7[0]["id"].as_str().unwrap(), v7);

    let legacy = "00000000-0000-4000-8000-000000000123";
    let p_v4 = format!(
        r#"{{"payload":{{"trace_uuid":"{legacy}","target":"198.51.100.1","trace":{{"timestamp":1750000000000000000,"hops":[]}}}},"status":{{"agent_id":"ag-1"}}}}"#
    );
    let (_, _, mut sinks_a) = run_misc(transform_mtr, "mtr.results.icmp", p_v4.as_bytes());
    let (_, _, mut sinks_b) = run_misc(transform_mtr, "mtr.results.icmp", p_v4.as_bytes());
    let id_a = ndjson_rows(sink_for(&mut sinks_a, TableId::MtrTraces).unwrap())[0]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let id_b = ndjson_rows(sink_for(&mut sinks_b, TableId::MtrTraces).unwrap())[0]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_ne!(id_a, legacy);
    assert_eq!(id_a, id_b);
    assert_eq!(&id_a[14..15], "7");
    assert!(matches!(id_a.as_bytes()[19], b'8' | b'9' | b'a' | b'b'));
    assert_eq!(
        format!("{}{}", &id_a[0..8], &id_a[9..13]),
        format!("{:012x}", 1_750_000_000_000u64)
    );
}

#[test]
fn adhoc_scan_prefers_the_resolved_address_over_the_agent_target() {
    use serviceradar_telemetry_proto::state_input::Payload;
    for mode in ["icmp", "tcp", "mtr"] {
        let payload = serde_json::json!({
            "scan_run_id": "run-1", "agent_id": "ag-1", "mode": mode,
            "target": "example.com", "target_ip": "198.51.100.3"
        });
        let bytes = serde_json::to_vec(&payload).unwrap();
        let (result, out, _) = run_misc(transform_adhoc_scan, "scans.results.adhoc", &bytes);
        assert_eq!(result, TransformOutcome::Stored);
        let Some(Payload::AdhocScanResult(row)) = &out.state_inputs[0].payload else {
            panic!("missing scan result");
        };
        assert_eq!(row.target_ip, "198.51.100.3");
    }
}
