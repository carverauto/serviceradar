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

use serde_json::Value;
use snapshot_client::SnapshotRegistry;

use super::*;
use crate::arena::SinkFormat;
use crate::tables::TableId;
use crate::transforms::events::sink_for;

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

#[test]
fn disabled_observations_count_rows_without_writes() {
    let mut out = TransformOutputs::default();
    let (result, sinks) = run_with_store(
        transform_attribution_observations,
        "flows.attribution.observations",
        br#"{"rows":[{}, {}, {}]}"#,
        &mut out,
        false,
    );
    assert_eq!(result, TransformOutcome::AckUnstored);
    assert_eq!(out.unstored_records, 3);
    assert!(sinks.iter().all(TableRowSink::is_empty));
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
    use crate::transforms::logs::tests::pb;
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
        let data = serde_json::to_vec(&serde_json::json!({
            "timestamp":1750000000,"protocol":6,"dst_port":port
        }))
        .unwrap();
        let (_, mut sinks) = run(transform_flows, "flows.raw.netflow", &data);
        assert_eq!(
            only_row(&mut sinks, TableId::OcsfNetworkActivity)["app"],
            expected
        );
    }
}

#[test]
fn json_flow_uuidv7_is_preserved_by_attribution() {
    let payload = br#"{"timestamp":1750000000,"src_addr":"192.0.2.10","src_port":443,"dst_addr":"198.51.100.20","dst_port":51000,"protocol":6,"bytes":1000,"packets":10}"#;
    let (res, mut sinks) = run(transform_flows, "flows.raw.netflow", payload);
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert_eq!(row["id"], "01977420-dc00-79eb-a188-63679c999570");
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
    use crate::transforms::logs::tests::pb;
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
fn json_directional_counters_supply_totals_and_identity_without_base_fields() {
    let sample = |inbound, packets| {
        let payload = serde_json::to_vec(&serde_json::json!({
            "timestamp": 1750000000, "bytes_in": inbound, "bytesOut": 100,
            "packetsIn": packets, "packets_out": 7
        }))
        .unwrap();
        let (result, mut sinks) = run(transform_flows, "flows.raw.netflow", &payload);
        assert_eq!(result, TransformOutcome::Stored);
        only_row(&mut sinks, TableId::OcsfNetworkActivity)
    };
    let row = sample(60, 3);
    assert_eq!(row["bytes_total"], 160);
    assert_eq!(row["packets_total"], 10);
    assert_ne!(row["id"], sample(61, 3)["id"]);
    assert_ne!(row["id"], sample(60, 4)["id"]);
    let overflow = br#"{"bytesIn":9223372036854775807,"bytesOut":1}"#;
    let (result, _) = run(transform_flows, "flows.raw.netflow", overflow);
    assert_eq!(reason(&result), "flow_field_out_of_range");
}

#[test]
fn json_flow_counter_beyond_bigint_is_dead_lettered() {
    let payload = br#"{"timestamp":1750000000,"src_addr":"192.0.2.10","dst_addr":"198.51.100.20","protocol":17,"bytes":18446744073709551615,"packets":1}"#;
    let (res, mut sinks) = run(transform_flows, "flows.raw.netflow", payload);
    assert_eq!(reason(&res), "flow_field_out_of_range");
    assert_eq!(
        sink_for(&mut sinks, TableId::OcsfNetworkActivity)
            .unwrap()
            .row_count(),
        0
    );
}

#[test]
fn attribution_update_without_device_uid_preserves_traffic() {
    let payload =
        br#"{"id":"019c1650-2400-7000-8000-000000000001","time":"2026-02-01T00:00:00Z","attribution_version":3,"pid":42}"#;
    let (res, mut sinks) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        payload,
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::FlowAttributionUpdate);
    assert_eq!(row["pid"], 42);
    assert!(row.get("device_uid").is_none());
}

#[test]
fn attribution_update_with_full_row_keeps_version_and_wide_uid() {
    let payload = br#"{"id":"019c1650-2400-7000-8000-000000000002","time":"2026-02-01T00:00:00Z","device_uid":"sr:dev-01","attribution_version":5000000000,"uid":3000000000,"partition":"default","workload_identity":{"kind":"pod"}}"#;
    let (res, mut sinks) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        payload,
    );
    assert_eq!(res, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::FlowAttributionUpdate);
    assert_eq!(row["attribution_version"], 5_000_000_000i64);
    assert_eq!(row["uid"], 3_000_000_000i64);
    assert_eq!(row["event_type"], ATTRIBUTED_EVENT_TYPE);
    assert!(row.get("device_uid").is_none());
}

#[test]
fn attribution_update_with_scalar_document_is_dead_lettered() {
    let payload = br#"{"id":"019c1650-2400-7000-8000-000000000003","time":"2026-02-01T00:00:00Z","device_uid":"sr:dev-01","attribution_version":1,"workload_identity":7}"#;
    let (res, _) = run(
        transform_attribution_updates,
        "events.flow.attribution",
        payload,
    );
    assert_eq!(reason(&res), "invalid_flow_attribution_update");
}

#[test]
fn attribution_observations_reject_scalar_documents_and_missing_rows() {
    let payload = br#"{"rows":[{"observed_at":"2026-02-01T00:00:00Z","partition":"default","proto":6,"local_ip":"192.0.2.10","local_port":443,"remote_ip":"198.51.100.20","remote_port":51000,"attribution_key":"k","workload_identity":"pod"}]}"#;
    let (res, mut sinks) = run(
        transform_attribution_observations,
        "flows.attribution.observations",
        payload,
    );
    assert_eq!(reason(&res), "invalid_flow_attribution_observation");
    assert_eq!(
        sink_for(&mut sinks, TableId::FlowProcessAttributionObservations)
            .unwrap()
            .row_count(),
        0
    );
    let (res, _) = run(
        transform_attribution_observations,
        "flows.attribution.observations",
        b"[]",
    );
    assert_eq!(reason(&res), "invalid_flow_attribution_observations");
}

#[test]
fn bgp_observation_preserves_bytes_zero_packets_communities_and_leaf_domain() {
    use crate::transforms::logs::tests::pb;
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
fn json_flow_reports_both_exporter_interfaces() {
    use serviceradar_telemetry_proto::state_input::Payload;
    let mut outputs = TransformOutputs::default();
    let payload = br#"{"timestamp":1750000000,"src_addr":"192.0.2.10","dst_addr":"198.51.100.20","protocol":6,"bytes":1000,"packets":10,"sampler_address":"203.0.113.5","input_snmp":7,"outputSnmp":8}"#;
    let (result, _) = run_with_outputs(transform_flows, "flows.raw.example", payload, &mut outputs);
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
    use crate::transforms::logs::tests::pb;
    let mut flow = Vec::new();
    pb::uint(1, 4, &mut flow);
    pb::uint(110, 1_750_000_000_987_654_321, &mut flow);
    pb::uint(111, 1_750_000_000_012_345_678, &mut flow);
    pb::uint(112, 1_750_000_000_123_456_789, &mut flow);
    let json = br#"{"timestamp":1750000000123456789,"start_time":1750000000012345678,"endTime":1750000000123456789}"#;
    for payload in [flow.as_slice(), json.as_slice()] {
        let (status, mut sinks) = run(transform_flows, "flows.raw.ipfix", payload);
        assert_eq!(status, TransformOutcome::Stored);
        let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
        assert_eq!(row["time"], "2025-06-15 15:06:40.123456");
        assert_eq!(row["start_time"], "2025-06-15 15:06:40.012345");
        assert_eq!(row["end_time"], "2025-06-15 15:06:40.123456");
        assert!(row["id"].as_str().unwrap().starts_with("01977420-dc7b-7"));
    }
}

#[test]
fn sflow_special_format_interfaces_normalize_to_null_without_dead_lettering() {
    use crate::transforms::logs::tests::pb;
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
