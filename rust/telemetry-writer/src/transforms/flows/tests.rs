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

mod attribution;
mod batch;

use serde_json::Value;
use snapshot_client::SnapshotRegistry;

use super::*;
use crate::arena::SinkFormat;
use crate::tables::TableId;
use crate::transforms::events::sink_for;
use crate::transforms::logs::tests::pb;

fn netflow(fields: &[(u32, u64)]) -> Vec<u8> {
    let mut flow = Vec::new();
    pb::uint(1, 3, &mut flow); // NetFlow v9
    pb::uint(110, 1_750_000_000_000_000_000, &mut flow);
    for &(field, value) in fields {
        pb::uint(field, value, &mut flow);
    }
    flow
}

fn make_sinks() -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksNdJson, 4096, 16))
        .collect()
}

type Transform = fn(
    &MessageView<'_>,
    &TransformContext<'_>,
    &mut ScratchArena,
    &mut [TableRowSink],
    &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError>;

fn run(
    transform: Transform,
    subject: &str,
    payload: &[u8],
) -> (TransformOutcome, Vec<TableRowSink>) {
    run_with_outputs(
        transform,
        subject,
        payload,
        &mut TransformOutputs::default(),
    )
}

fn run_with_outputs(
    transform: Transform,
    subject: &str,
    payload: &[u8],
    outputs: &mut TransformOutputs,
) -> (TransformOutcome, Vec<TableRowSink>) {
    run_with_store(transform, subject, payload, outputs, true)
}

fn run_with_store(
    transform: Transform,
    subject: &str,
    payload: &[u8],
    outputs: &mut TransformOutputs,
    starrocks_enabled: bool,
) -> (TransformOutcome, Vec<TableRowSink>) {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled,
        msg_idx: 0,
    };
    let msg = MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream: "FLOWS",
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
    };
    let mut sinks = make_sinks();
    let res = transform(
        &msg,
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        outputs,
    )
    .unwrap();
    (res, sinks)
}

fn only_row(sinks: &mut [TableRowSink], table: TableId) -> Value {
    serde_json::from_slice(sink_for(sinks, table).unwrap().bytes()).unwrap()
}

fn reason(res: &TransformOutcome) -> &str {
    match res {
        TransformOutcome::DeadLetter { reason, .. } => reason,
        other => panic!("expected DeadLetter, got {other:?}"),
    }
}

#[test]
fn raw_flow_uses_partition_and_agent_from_attributed_envelope() {
    let mut flow = Vec::new();
    pb::uint(1, 3, &mut flow);
    pb::bytes(6, &[192, 0, 2, 10], &mut flow);
    pb::bytes(7, &[198, 51, 100, 20], &mut flow);
    pb::uint(110, 1_750_000_000_000_000_000, &mut flow);
    let mut envelope = Vec::new();
    pb::str(1, "attributed_flow", &mut envelope);
    pb::bytes(2, &flow, &mut envelope);
    pb::str(4, "agent.example.com", &mut envelope);
    pb::str(5, "example", &mut envelope);
    let (result, mut sinks) = run(transform_flows, "flows.raw.netflow", &envelope);
    assert_eq!(result, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert_eq!(row["partition"], "example");
    assert_eq!(row["agent_id"], "agent.example.com");
    assert_eq!(row["event_type"], "attributed_flow");
}

#[test]
fn baseline_classification_does_not_require_addresses_or_wrap_ports() {
    for (port, expected) in [(443, "https"), (65979, "unknown")] {
        let data = netflow(&[(20, 6), (22, port)]);
        let (_, mut sinks) = run(transform_flows, "flows.raw.netflow", &data);
        assert_eq!(
            only_row(&mut sinks, TableId::OcsfNetworkActivity)["app"],
            expected
        );
    }
}

#[test]
fn flow_uuidv7_is_preserved_by_attribution() {
    let mut flow = netflow(&[(9, 1000), (10, 10), (20, 6), (21, 443), (22, 51000)]);
    pb::bytes(6, &[192, 0, 2, 10], &mut flow);
    pb::bytes(7, &[198, 51, 100, 20], &mut flow);
    let (res, mut sinks) = run(transform_flows, "flows.raw.netflow", &flow);
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert_eq!(row["id"], "01977420-dc00-7ac8-b53a-0836898ff25b");
    let update = serde_json::to_vec(&serde_json::json!({
        "id": row["id"], "time": "2025-06-15T15:06:40Z", "attribution_version": 1, "pid": 42
    }))
    .unwrap();
    let (result, mut updates) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        &update,
    );
    assert_eq!(result, TransformOutcome::Stored);
    assert_eq!(
        only_row(&mut updates, TableId::FlowAttributionUpdate)["id"],
        row["id"]
    );
    assert_eq!(row["src_endpoint_port"], 443);
    assert_eq!(row["dst_endpoint_port"], 51000);
    assert_eq!(row["bytes_total"], 1000);
}

#[test]
fn ipfix_initiator_and_responder_both_count_toward_totals_and_identity() {
    let sample = |inbound, packets| {
        let mut flow = Vec::new();
        for (field, value) in [
            (1, 4),
            (9, 100),
            (10, 7),
            (110, 1_750_000_000_000_000_000),
            (113, inbound),
            (114, 100),
            (115, packets),
            (116, 7),
        ] {
            pb::uint(field, value, &mut flow);
        }
        let (result, mut sinks) = run(transform_flows, "flows.raw.ipfix", &flow);
        assert_eq!(result, TransformOutcome::Stored);
        only_row(&mut sinks, TableId::OcsfNetworkActivity)
    };
    let row = sample(60, 3);
    assert_eq!(row["bytes_total"], 160);
    assert_eq!(row["packets_total"], 10);
    assert_ne!(row["id"], sample(61, 3)["id"]);
    assert_ne!(row["id"], sample(60, 4)["id"]);
}

#[test]
fn directional_counters_supply_totals_and_identity_without_base_fields() {
    let sample = |inbound, packets| {
        let payload = netflow(&[(113, inbound), (114, 100), (115, packets), (116, 7)]);
        let (result, mut sinks) = run(transform_flows, "flows.raw.netflow", &payload);
        assert_eq!(result, TransformOutcome::Stored);
        only_row(&mut sinks, TableId::OcsfNetworkActivity)
    };
    let row = sample(60, 3);
    assert_eq!(row["bytes_total"], 160);
    assert_eq!(row["packets_total"], 10);
    assert_ne!(row["id"], sample(61, 3)["id"]);
    assert_ne!(row["id"], sample(60, 4)["id"]);
    let overflow = netflow(&[(113, i64::MAX as u64), (114, 1)]);
    let (result, _) = run(transform_flows, "flows.raw.netflow", &overflow);
    assert_eq!(reason(&result), "flow_field_out_of_range");
}

#[test]
fn flow_counter_beyond_bigint_is_dead_lettered() {
    let flow = netflow(&[(9, u64::MAX), (10, 1), (20, 17)]);
    let (res, mut sinks) = run(transform_flows, "flows.raw.netflow", &flow);
    assert_eq!(reason(&res), "flow_field_out_of_range");
    assert_eq!(
        sink_for(&mut sinks, TableId::OcsfNetworkActivity)
            .unwrap()
            .row_count(),
        0
    );
}

#[test]
fn bgp_observation_preserves_bytes_zero_packets_communities_and_leaf_domain() {
    use serviceradar_telemetry_proto::state_input::Payload;

    let mut flow = Vec::new();
    pb::uint(1, 3, &mut flow); // NETFLOW_V9
    pb::bytes(6, &[192, 0, 2, 10], &mut flow);
    pb::bytes(7, &[198, 51, 100, 20], &mut flow);
    pb::uint(9, 1500, &mut flow); // bytes = 1500
    pb::uint(10, 0, &mut flow); // packets = 0 (must NOT clamp to 1)
    pb::bytes(11, &[203, 0, 113, 1], &mut flow); // sampler
    pb::uint(101, 64500 * 65536 + 1, &mut flow); // bgp_communities
    pb::uint(101, 64500 * 65536 + 2, &mut flow);
    pb::uint(102, 64500, &mut flow); // as_path
    pb::uint(102, 64501, &mut flow);
    pb::uint(110, 1_750_000_000_000_000_000, &mut flow);

    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let leaf_a = crate::transforms::extract_leaf_source_header([(
        "Nats-Stream-Source",
        "events:DOMAIN_A 1",
    )])
    .unwrap();
    let leaf_b = crate::transforms::extract_leaf_source_header([(
        "Nats-Stream-Source",
        "events:DOMAIN_B 1",
    )])
    .unwrap();
    let mk_msg = |leaf| MessageView {
        subject: "flows.raw.netflow",
        payload: &flow,
        nats_msg_id: None,
        stream: "FLOWS",
        stream_seq: 1,
        ingest_identity: "core",
        ingest_agent_id: "",
        ingest_partition: "default",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: Some(leaf),
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: 1_750_000_000_000_000,
    };

    let mut sinks = make_sinks();
    let mut out_a = TransformOutputs::default();
    let mut out_b = TransformOutputs::default();
    assert_eq!(
        transform_flows(
            &mk_msg(leaf_a),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out_a,
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert_eq!(row["src_endpoint_ip"], "192.0.2.10");
    assert_eq!(row["dst_endpoint_ip"], "198.51.100.20");
    assert_eq!(row["sampler_address"], "203.0.113.1");
    assert_eq!(
        transform_flows(
            &mk_msg(leaf_b),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut make_sinks(),
            &mut out_b,
        )
        .unwrap(),
        TransformOutcome::Stored
    );

    fn bgp(o: &TransformOutputs) -> &serviceradar_telemetry_proto::BgpRoutingObservation {
        match o.state_inputs[0].payload.as_ref().unwrap() {
            Payload::BgpRoutingObservation(b) => b,
            other => panic!("expected BgpRoutingObservation, got {other:?}"),
        }
    }
    let ba = bgp(&out_a);
    let bb = bgp(&out_b);
    assert_eq!(ba.observation_key, "bgp:seq:DOMAIN_A:events:1");
    assert_ne!(ba.observation_key, bb.observation_key);
    assert_eq!(ba.event_count, 0);
    let meta: Value = serde_json::from_str(&ba.metadata_json).unwrap();
    assert_eq!(meta["bytes"], 1500);
    assert_eq!(meta["packets"], 0);
    assert_eq!(meta["as_path"], serde_json::json!([64500, 64501]));
    assert_eq!(
        meta["bgp_communities"],
        serde_json::json!([64500u64 * 65536 + 1, 64500u64 * 65536 + 2])
    );
}

#[test]
fn flow_reports_both_exporter_interfaces() {
    use serviceradar_telemetry_proto::state_input::Payload;
    let mut outputs = TransformOutputs::default();
    let mut flow = netflow(&[(9, 1000), (10, 10), (18, 7), (19, 8), (20, 6)]);
    pb::bytes(6, &[192, 0, 2, 10], &mut flow);
    pb::bytes(7, &[198, 51, 100, 20], &mut flow);
    pb::bytes(11, &[203, 0, 113, 5], &mut flow);
    let (result, _) = run_with_outputs(transform_flows, "flows.raw.example", &flow, &mut outputs);
    assert_eq!(result, TransformOutcome::Stored);
    assert_eq!(outputs.state_inputs.len(), 2);
    for (state, expected) in outputs.state_inputs.iter().zip([7, 8]) {
        let Some(Payload::NetflowInterfaceCacheEntry(entry)) = &state.payload else {
            panic!()
        };
        assert_eq!(entry.if_index, expected);
        assert_eq!(entry.exporter_ip, "203.0.113.5");
        assert_eq!(entry.observed_at_ns, 1_750_000_000_000_000_000);
    }
}

#[test]
fn nanosecond_flow_times_preserve_microseconds_and_uuid_milliseconds() {
    let mut flow = Vec::new();
    pb::uint(1, 4, &mut flow);
    pb::uint(110, 1_750_000_000_987_654_321, &mut flow);
    pb::uint(111, 1_750_000_000_012_345_678, &mut flow);
    pb::uint(112, 1_750_000_000_123_456_789, &mut flow);
    let (status, mut sinks) = run(transform_flows, "flows.raw.ipfix", &flow);
    assert_eq!(status, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert_eq!(row["time"], "2025-06-15 15:06:40.123456");
    assert_eq!(row["start_time"], "2025-06-15 15:06:40.012345");
    assert_eq!(row["end_time"], "2025-06-15 15:06:40.123456");
    assert!(row["id"].as_str().unwrap().starts_with("01977420-dc7b-7"));
}

#[test]
fn sflow_special_format_interfaces_normalize_to_null_without_dead_lettering() {
    let mut flow = Vec::new();
    pb::uint(1, 1, &mut flow); // SFLOW_5
    pb::bytes(6, &[192, 0, 2, 10], &mut flow);
    pb::bytes(7, &[198, 51, 100, 20], &mut flow);
    pb::uint(9, 1200, &mut flow);
    pb::uint(10, 4, &mut flow);
    pb::bytes(11, &[203, 0, 113, 1], &mut flow);
    pb::uint(18, 0x8000_0001, &mut flow); // in_if: RFC 3176 special format (bit 31 set)
    pb::uint(19, 0x8000_0003, &mut flow); // out_if: multiple destinations (2_147_483_651)
    pb::uint(110, 1_750_000_000_000_000_000, &mut flow);

    let mut outputs = TransformOutputs::default();
    let (res, mut sinks) =
        run_with_outputs(transform_flows, "flows.raw.sflow", &flow, &mut outputs);
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert!(row["input_snmp"].is_null());
    assert!(row["output_snmp"].is_null());
    assert!(outputs.state_inputs.is_empty());

    // Non-sFlow protobuf flows keep strict i32 bounds checks on in_if/out_if.
    let mut netflow = Vec::new();
    pb::uint(1, 3, &mut netflow); // NETFLOW_V9
    pb::uint(19, 0x8000_0003, &mut netflow);
    let (res, _) = run(transform_flows, "flows.raw.netflow", &netflow);
    assert_eq!(reason(&res), "flow_field_out_of_range");
}

#[test]
fn skippable_text_and_malformed_attributed_envelopes_dead_letter() {
    let valid_flow = netflow(&[(9, 100), (10, 1)]);

    let mut missing_flow = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut missing_flow);
    pb::str(4, "agent.example.com", &mut missing_flow);

    let mut empty_flow = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut empty_flow);
    pb::bytes(2, b"", &mut empty_flow);

    let mut text_nested_flow = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut text_nested_flow);
    pb::bytes(2, b"\t{\"id\":1}", &mut text_nested_flow);

    let mut bad_attr_submsg = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut bad_attr_submsg);
    pb::bytes(2, &valid_flow, &mut bad_attr_submsg);
    pb::bytes(3, &[0x12, 0x02, 0xff, 0xfe], &mut bad_attr_submsg);

    let mut wrong_event_type = Vec::new();
    pb::str(1, "host_slice_flow", &mut wrong_event_type);
    pb::bytes(2, &valid_flow, &mut wrong_event_type);

    let mut wrong_flow_wire_type = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut wrong_flow_wire_type);
    pb::uint(2, 1, &mut wrong_flow_wire_type);

    let cases: &[&[u8]] = &[
        b"\t{\"id\":1}",
        b"\r{ab}",
        b"  ",
        b"{|",
        b"Hi",
        b" \"H\"",
        b"\n\x08{\"id\":1}",
        &missing_flow,
        &empty_flow,
        &text_nested_flow,
        &bad_attr_submsg,
        &wrong_event_type,
        &wrong_flow_wire_type,
    ];
    for payload in cases {
        let mut outputs = TransformOutputs::default();
        let (res, mut sinks) =
            run_with_outputs(transform_flows, "flows.raw.netflow", payload, &mut outputs);
        assert_eq!(reason(&res), "invalid_flow_protobuf");
        assert_eq!(
            sink_for(&mut sinks, TableId::OcsfNetworkActivity)
                .unwrap()
                .row_count(),
            0
        );
        assert!(outputs.is_empty());
    }
}
