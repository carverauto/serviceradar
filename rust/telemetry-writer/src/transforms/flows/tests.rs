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

fn encode_flow_batch(frames: &[&[u8]]) -> Vec<u8> {
    use crate::transforms::logs::tests::pb;
    let mut out = Vec::new();
    for frame in frames {
        pb::bytes(1, frame, &mut out);
    }
    out
}

fn make_csv_sinks() -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksCsv, 16 * 1024, 32))
        .collect()
}

fn flow_msg_view<'a>(
    subject: &'a str,
    payload: &'a [u8],
    content_type: Option<&'a str>,
) -> MessageView<'a> {
    MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream: "FLOWS",
        stream_seq: 7,
        ingest_identity: "core",
        ingest_agent_id: "",
        ingest_partition: "default",
        log_schema: None,
        content_type,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: 1_750_000_000_000_000,
    }
}

fn enriched_snapshot_registry(src_provider: &str, src_tags: &[&str]) -> SnapshotRegistry {
    use snapshot_client::{
        NetworkTriesSnapshot, OuiTableSnapshot, PrefixTagEntry, ProviderPrefixEntry,
        RawNetworkTriesSnapshot, RawOuiTableSnapshot, SnapshotManifest, SnapshotName,
        SnapshotStorage, sha256_hex,
    };
    let reg = SnapshotRegistry::new();
    let manifest = |name: SnapshotName, bytes: &[u8]| SnapshotManifest {
        name: name.as_str().to_owned(),
        version: 1,
        sha256: sha256_hex(bytes),
        published_at_ns: 1_750_000_000_000_000_000,
        storage: SnapshotStorage::Kv {
            bucket: "TEST".to_owned(),
            key: name.as_str().to_owned(),
        },
    };
    let tries_raw = serde_json::to_vec(&RawNetworkTriesSnapshot {
        prefix_tag_enrichment_enabled: true,
        geo_tag_derivation_enabled: false,
        providers: vec![
            ProviderPrefixEntry {
                cidr: "192.0.2.0/24".to_owned(),
                provider: src_provider.to_owned(),
            },
            ProviderPrefixEntry {
                cidr: "198.51.100.0/24".to_owned(),
                provider: "example-dst-cloud".to_owned(),
            },
        ],
        prefix_tags: vec![
            PrefixTagEntry {
                cidr: "192.0.2.0/24".to_owned(),
                tags: src_tags.iter().map(|s| (*s).to_owned()).collect(),
            },
            PrefixTagEntry {
                cidr: "198.51.100.0/24".to_owned(),
                tags: vec!["dst:tag".to_owned()],
            },
        ],
        geo: vec![],
    })
    .unwrap();
    reg.network_tries
        .apply_json(
            &manifest(SnapshotName::NetworkTries, &tries_raw),
            &tries_raw,
            NetworkTriesSnapshot::from_raw,
        )
        .unwrap();
    let mut oui = std::collections::BTreeMap::new();
    oui.insert("00:00:5E".to_owned(), "IANA-Example".to_owned());
    let oui_raw = serde_json::to_vec(&RawOuiTableSnapshot { entries: oui }).unwrap();
    reg.oui_table
        .apply_json(
            &manifest(SnapshotName::OuiTable, &oui_raw),
            &oui_raw,
            OuiTableSnapshot::from_raw,
        )
        .unwrap();
    reg
}

#[test]
fn flow_batch_decodes_frames_preserves_identity_and_handles_edge_cases() {
    use crate::transforms::logs::tests::pb;
    use serviceradar_telemetry_proto::state_input::Payload;

    let build_flow = |src_port: u64, in_if: u64, out_if: u64, with_as_path: bool| {
        let mut flow = Vec::new();
        pb::uint(1, 3, &mut flow); // NETFLOW_V9
        pb::bytes(6, &[192, 0, 2, 10], &mut flow);
        pb::bytes(7, &[198, 51, 100, 20], &mut flow);
        pb::uint(9, 1000, &mut flow);
        pb::uint(10, 8, &mut flow);
        pb::bytes(11, &[203, 0, 113, 1], &mut flow);
        pb::uint(18, in_if, &mut flow);
        pb::uint(19, out_if, &mut flow);
        pb::uint(20, 6, &mut flow);
        pb::uint(21, src_port, &mut flow);
        pb::uint(22, 443, &mut flow);
        if with_as_path {
            pb::uint(102, 64496, &mut flow);
        }
        pb::uint(110, 1_750_000_000_000_000_000, &mut flow);
        flow
    };

    let f0 = build_flow(50000, 1, 2, true);
    let f1 = build_flow(50001, 1, 2, true); // duplicate interfaces, second BGP observation
    let reg = enriched_snapshot_registry("example-src-cloud", &["lab"]);
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };

    // Decode solo f0 and f1 first.
    let mut solo_ids = Vec::new();
    for frame in [&f0, &f1] {
        let mut sinks = make_sinks();
        let mut out = TransformOutputs::default();
        let res = transform_flows(
            &flow_msg_view("flows.raw.netflow", frame, None),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert_eq!(res, TransformOutcome::Stored);
        let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
        solo_ids.push(row["id"].as_str().unwrap().to_owned());
    }

    // Decode both in a FlowBatch envelope.
    let batch = encode_flow_batch(&[&f0, &f1]);
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = transform_flows(
        &flow_msg_view("flows.raw.netflow", &batch, Some(FLOW_BATCH_CONTENT_TYPE)),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let raw = sink_for(&mut sinks, TableId::OcsfNetworkActivity)
        .unwrap()
        .bytes();
    let rows: Vec<Value> = std::str::from_utf8(raw)
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["id"].as_str().unwrap(), solo_ids[0]);
    assert_eq!(rows[1]["id"].as_str().unwrap(), solo_ids[1]);

    // Interfaces deduplicated across batch; BGP observations get unique keys per frame.
    let iface_count = out
        .state_inputs
        .iter()
        .filter(|s| matches!(s.payload, Some(Payload::NetflowInterfaceCacheEntry(_))))
        .count();
    assert_eq!(iface_count, 2);
    let bgp_keys: Vec<&str> = out
        .state_inputs
        .iter()
        .filter_map(|s| match &s.payload {
            Some(Payload::BgpRoutingObservation(b)) => Some(b.observation_key.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(bgp_keys, ["bgp:seq:FLOWS:7:0", "bgp:seq:FLOWS:7:1"]);

    // Empty batches return AckUnstored cleanly.
    for empty in [Vec::new(), vec![0x0a, 0x00]] {
        let mut sinks = make_sinks();
        let mut out = TransformOutputs::default();
        let res = transform_flows(
            &flow_msg_view("flows.raw.netflow", &empty, Some(FLOW_BATCH_CONTENT_TYPE)),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert_eq!(res, TransformOutcome::AckUnstored);
        assert_eq!(
            sink_for(&mut sinks, TableId::OcsfNetworkActivity)
                .unwrap()
                .row_count(),
            0
        );
    }

    // Malformed envelopes dead-letter as invalid_flow_batch_protobuf.
    for bad in [
        vec![0x08, 0x01],       // field 1 wrong wire type (varint)
        vec![0x0a, 0x10, 0x01], // truncated frame length
    ] {
        let mut sinks = make_sinks();
        let mut out = TransformOutputs::default();
        let res = transform_flows(
            &flow_msg_view("flows.raw.netflow", &bad, Some(FLOW_BATCH_CONTENT_TYPE)),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert_eq!(reason(&res), "invalid_flow_batch_protobuf");
    }

    // StarRocks disabled counts frames inside the batch without storing rows.
    let disabled_ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: false,
        msg_idx: 0,
    };
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let res = transform_flows(
        &flow_msg_view("flows.raw.netflow", &batch, Some(FLOW_BATCH_CONTENT_TYPE)),
        &disabled_ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::AckUnstored);
    assert_eq!(out.unstored_records, 2);
}

#[test]
fn csv_fast_path_matches_fallback_for_enriched_flows() {
    use crate::transforms::logs::tests::pb;

    let mut flow = Vec::new();
    pb::uint(1, 3, &mut flow); // NETFLOW_V9
    pb::uint(3, 100, &mut flow); // sampling_rate
    pb::bytes(6, &[192, 0, 2, 10], &mut flow);
    pb::bytes(7, &[198, 51, 100, 20], &mut flow);
    pb::uint(9, 1500, &mut flow);
    pb::uint(10, 12, &mut flow);
    pb::bytes(11, &[203, 0, 113, 30], &mut flow);
    pb::uint(14, 64496, &mut flow);
    pb::uint(15, 64497, &mut flow);
    pb::uint(18, 5, &mut flow);
    pb::uint(19, 6, &mut flow);
    pb::uint(20, 6, &mut flow);
    pb::uint(21, 51234, &mut flow);
    pb::uint(22, 443, &mut flow);
    pb::uint(26, 24, &mut flow); // tcp_flags
    pb::uint(27, 0x00_00_5e_00_53_01, &mut flow);
    pb::uint(28, 0x00_00_5e_00_53_02, &mut flow);
    pb::uint(110, 1_750_000_000_123_456_000, &mut flow);
    pb::uint(111, 1_750_000_000_012_345_000, &mut flow); // start_us
    pb::uint(112, 1_750_000_000_234_567_000, &mut flow); // end_us
    pb::uint(113, 900, &mut flow); // bytes_in
    pb::uint(114, 600, &mut flow); // bytes_out
    pb::uint(115, 7, &mut flow); // packets_in
    pb::uint(116, 5, &mut flow); // packets_out

    let special_tags = [
        "plain",
        "quote\"here",
        "back\\slash",
        "nl\ntab\tsep\x1fend\x1e",
    ];
    let reg = enriched_snapshot_registry("example-src-cloud", &special_tags);
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let msg = flow_msg_view("flows.raw.netflow", &flow, None);

    // Fast path: StarRocksCsv -> try_write_csv_row
    let mut csv_sinks = make_csv_sinks();
    let res = transform_flows(
        &msg,
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut csv_sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let csv_bytes = sink_for(&mut csv_sinks, TableId::OcsfNetworkActivity)
        .unwrap()
        .bytes();
    assert_eq!(csv_bytes.last(), Some(&crate::arena::CSV_ROW_DELIM));
    let csv_cols: Vec<&str> = std::str::from_utf8(&csv_bytes[..csv_bytes.len() - 1])
        .unwrap()
        .split('\x1f')
        .collect();
    let schema = TableId::OcsfNetworkActivity.starrocks_columns();
    assert_eq!(csv_cols.len(), schema.len());

    // Fallback RowEncoder path: StarRocksNdJson (try_write_csv_row returns None)
    let mut json_sinks = make_sinks();
    let res = transform_flows(
        &msg,
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut json_sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    assert_eq!(res, TransformOutcome::Stored);
    let json_row = only_row(&mut json_sinks, TableId::OcsfNetworkActivity);

    // Every single column (0..50) must match between CSV fast path and RowEncoder fallback.
    for (idx, &col) in schema.iter().enumerate() {
        let cell = csv_cols[idx];
        match json_row.get(col) {
            None | Some(Value::Null) => assert_eq!(cell, "\\N", "col {idx} ({col})"),
            Some(Value::String(s)) => assert_eq!(cell, s, "col {idx} ({col})"),
            Some(Value::Number(n)) => assert_eq!(cell, n.to_string(), "col {idx} ({col})"),
            Some(other) => {
                let parsed: Value = serde_json::from_str(cell)
                    .unwrap_or_else(|e| panic!("col {idx} ({col}) bad json {cell:?}: {e}"));
                assert_eq!(&parsed, other, "col {idx} ({col})");
            }
        }
    }
    assert_eq!(csv_cols[20], "2025-06-15 15:06:40.012345");
    assert_eq!(csv_cols[21], "2025-06-15 15:06:40.234567");
    assert_eq!(csv_cols[32], "example-src-cloud");
    assert_eq!(csv_cols[33], "example-dst-cloud");
    let parsed_tags: Vec<String> = serde_json::from_str(csv_cols[37]).unwrap();
    assert_eq!(parsed_tags, special_tags);
    assert_eq!(csv_cols[38], r#"["dst:tag"]"#);
    assert_eq!(csv_cols[39], "900");
    assert_eq!(csv_cols[40], "600");
    assert_eq!(csv_cols[41], "7");
    assert_eq!(csv_cols[42], "5");

    // Provider containing CSV separator must be rejected cleanly on the fast path.
    let bad_reg = enriched_snapshot_registry("bad\x1fprovider", &[]);
    let bad_ctx = TransformContext {
        snapshots: &bad_reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut bad_sinks = make_csv_sinks();
    let res = transform_flows(
        &msg,
        &bad_ctx,
        &mut ScratchArena::with_defaults(),
        &mut bad_sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    assert_eq!(reason(&res), "row_rejected");
}
