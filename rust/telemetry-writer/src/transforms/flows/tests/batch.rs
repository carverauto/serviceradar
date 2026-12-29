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

mod numeric;

use super::*;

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
        b"\t{\"id\":1}".to_vec(),
        b"  ".to_vec(),
        b"\x11{\"id\":1}".to_vec(),
        b"{|".to_vec(),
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
        assert_eq!(
            sink_for(&mut sinks, TableId::OcsfNetworkActivity)
                .unwrap()
                .row_count(),
            0
        );
        assert!(out.is_empty());
    }

    // Batch frames containing skippable text or attributed envelopes dead-letter as invalid_flow_protobuf.
    let mut attributed = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut attributed);
    pb::bytes(2, &f0, &mut attributed);
    for bad_frame in [b"\t{\"id\":1}".as_slice(), attributed.as_slice()] {
        let bad_batch = encode_flow_batch(&[bad_frame]);
        let mut sinks = make_sinks();
        let mut out = TransformOutputs::default();
        let res = transform_flows(
            &flow_msg_view(
                "flows.raw.netflow",
                &bad_batch,
                Some(FLOW_BATCH_CONTENT_TYPE),
            ),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert_eq!(reason(&res), "invalid_flow_protobuf");
        assert_eq!(
            sink_for(&mut sinks, TableId::OcsfNetworkActivity)
                .unwrap()
                .row_count(),
            0
        );
        assert!(out.is_empty());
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
