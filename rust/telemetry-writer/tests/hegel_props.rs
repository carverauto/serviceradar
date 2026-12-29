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

//! Hegel property-based tests for pure `serviceradar-telemetry-writer` invariants.

use std::collections::BTreeSet;

use async_nats::Subject;
use async_nats::jetstream::consumer::AckPolicy;
use async_nats::jetstream::publish::PublishAck;
use bytes::BytesMut;
use chrono::DateTime;
use hegel::TestCase;
use hegel::generators as gs;
use jetstream_pull::{AckHandle, DlqPubAckProof};
use serviceradar_telemetry_proto::{
    BLOCK_COUNT, PARTITIONS_PER_BLOCK, VIRTUAL_PARTITION_COUNT, block_for_key, virtual_partition,
};
use serviceradar_telemetry_writer::arena::{
    CSV_COLUMN_SEP, CSV_ROW_DELIM, ScratchArena, SinkFormat, TableRowSink, write_csv_field,
    write_datetime_micros, write_json_escaped_str,
};
use serviceradar_telemetry_writer::coalescer::{BisectionPlan, MessageBatchTracker, MessageState};
use serviceradar_telemetry_writer::tables::{DatasetId, TableId};
use serviceradar_telemetry_writer::transforms::flows::FLOW_BATCH_CONTENT_TYPE;
use serviceradar_telemetry_writer::transforms::{
    MessageView, TransformContext, TransformOutcome, TransformOutputs, deterministic_uuid_v7,
    dispatch_dataset, extract_leaf_source_header,
};
use snapshot_client::SnapshotRegistry;

fn synthetic_ack_handle(seq: u64) -> AckHandle {
    AckHandle::from_parts(
        Subject::from(format!("$JS.ACK.LOGS.c.{seq}")),
        "LOGS",
        "serviceradar-event-writer-logs",
        seq,
        seq,
        1,
        128,
        AckPolicy::Explicit,
    )
}

fn assert_valid_rfc9562_uuid(uuid: &[u8; 36], expected_version: u8) {
    for (idx, &byte) in uuid.iter().enumerate() {
        if matches!(idx, 8 | 13 | 18 | 23) {
            assert_eq!(byte, b'-', "missing hyphen at index {idx}");
        } else {
            assert!(
                byte.is_ascii_digit() || matches!(byte, b'a'..=b'f'),
                "non-lowercase-hex byte {byte:#x} at index {idx}"
            );
        }
    }
    assert_eq!(uuid[14], expected_version, "unexpected UUID version nibble");
    assert!(
        matches!(uuid[19], b'8' | b'9' | b'a' | b'b'),
        "unexpected UUID variant nibble: {:#x}",
        uuid[19]
    );
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TrackerEvent {
    Table,
    Candidate,
    State,
    Seal,
}

#[hegel::test]
fn bisection_isolates_exact_poison_subset_with_zero_loss(tc: TestCase) {
    let batch_size = tc.draw(gs::integers::<usize>().min_value(1).max_value(64));
    let poison_mask = tc.draw(
        gs::vecs(gs::booleans())
            .min_size(batch_size)
            .max_size(batch_size),
    );

    let mut plan = BisectionPlan::new(batch_size);
    while let Some(range) = plan.next_range() {
        assert!(!range.is_empty(), "bisection emitted an empty range");
        assert!(range.end <= batch_size, "bisection range out of bounds");
        if poison_mask[range.start..range.end].iter().any(|&p| p) {
            plan.record_data_rejected(range);
        } else {
            plan.record_ok(range);
        }
    }
    assert!(plan.is_complete());

    let isolated: BTreeSet<usize> = plan.poison_indices.iter().copied().collect();
    let stored: BTreeSet<usize> = plan.healthy_indices.iter().copied().collect();
    assert_eq!(
        isolated.len(),
        plan.poison_indices.len(),
        "duplicate isolated indices"
    );
    assert_eq!(
        stored.len(),
        plan.healthy_indices.len(),
        "duplicate stored indices"
    );

    let expected_poison: BTreeSet<usize> = poison_mask
        .iter()
        .enumerate()
        .filter_map(|(i, &is_poison)| is_poison.then_some(i))
        .collect();
    let expected_healthy: BTreeSet<usize> = poison_mask
        .iter()
        .enumerate()
        .filter_map(|(i, &is_poison)| (!is_poison).then_some(i))
        .collect();
    let universe: BTreeSet<usize> = (0..batch_size).collect();

    assert_eq!(isolated, expected_poison);
    assert_eq!(stored, expected_healthy);
    assert!(isolated.is_disjoint(&stored));
    assert_eq!(
        isolated.union(&stored).copied().collect::<BTreeSet<_>>(),
        universe
    );
}

#[hegel::test]
fn message_batch_tracker_gates_ack_on_all_three_counters(tc: TestCase) {
    let table_loads = tc.draw(gs::integers::<u32>().max_value(4));
    let candidates = tc.draw(gs::integers::<u32>().max_value(4));
    let state_inputs = tc.draw(gs::integers::<u32>().max_value(4));
    let dead_lettered = tc.draw(gs::booleans());

    let mut events = Vec::with_capacity((table_loads + candidates + state_inputs + 1) as usize);
    events.extend(std::iter::repeat_n(
        TrackerEvent::Table,
        table_loads as usize,
    ));
    events.extend(std::iter::repeat_n(
        TrackerEvent::Candidate,
        candidates as usize,
    ));
    events.extend(std::iter::repeat_n(
        TrackerEvent::State,
        state_inputs as usize,
    ));
    events.push(TrackerEvent::Seal);
    let order = tc.draw(gs::permutations(events.as_slice()));

    let dlq_state = MessageState {
        handle: synthetic_ack_handle(99),
        pending_table_loads: 0,
        pending_candidate_acks: 0,
        pending_state_acks: 0,
        dead_lettered: true,
        sealed: true,
    };
    assert!(!dlq_state.is_ack_ready());

    let mut tracker = MessageBatchTracker::new();
    let msg_idx = tracker.register(synthetic_ack_handle(1));
    tracker.add_table_loads(msg_idx, table_loads);
    tracker.add_candidate_acks(msg_idx, candidates);
    tracker.add_state_acks(msg_idx, state_inputs);
    assert_eq!(tracker.ready_count(), 0);
    assert_eq!(tracker.pending_count(), 1);
    assert!(!tracker.get(msg_idx).unwrap().is_ack_ready());

    if dead_lettered {
        let proof = DlqPubAckProof::from_jetstream_ack(&PublishAck {
            stream: "TELEMETRY_DLQ_V1".to_owned(),
            sequence: 1,
            ..Default::default()
        })
        .unwrap();
        assert!(tracker.mark_dead_lettered(msg_idx).is_some());
        assert!(tracker.take_after_dlq(msg_idx, &proof).is_some());
        for ev in order {
            match ev {
                TrackerEvent::Table => tracker.complete_table_load(msg_idx),
                TrackerEvent::Candidate => tracker.complete_candidate_ack(msg_idx),
                TrackerEvent::State => tracker.complete_state_ack(msg_idx),
                TrackerEvent::Seal => tracker.seal(msg_idx),
            }
            assert_eq!(tracker.ready_count(), 0);
            assert_eq!(tracker.pending_count(), 0);
        }
        assert!(tracker.pop_ack_ready().is_none());
        return;
    }

    let (mut rem_tables, mut rem_cands, mut rem_states) = (table_loads, candidates, state_inputs);
    let mut sealed = false;
    for ev in order {
        match ev {
            TrackerEvent::Table => {
                rem_tables -= 1;
                tracker.complete_table_load(msg_idx);
            }
            TrackerEvent::Candidate => {
                rem_cands -= 1;
                tracker.complete_candidate_ack(msg_idx);
            }
            TrackerEvent::State => {
                rem_states -= 1;
                tracker.complete_state_ack(msg_idx);
            }
            TrackerEvent::Seal => {
                sealed = true;
                tracker.seal(msg_idx);
            }
        }
        let expected_ready = sealed && rem_tables == 0 && rem_cands == 0 && rem_states == 0;
        assert_eq!(tracker.ready_count() == 1, expected_ready);
        assert_eq!(tracker.pending_count() == 0, expected_ready);
        if !expected_ready {
            let state = tracker.get(msg_idx).expect("message still pending");
            assert!(!state.is_ack_ready());
            assert_eq!(state.pending_table_loads, rem_tables);
            assert_eq!(state.pending_candidate_acks, rem_cands);
            assert_eq!(state.pending_state_acks, rem_states);
            assert_eq!(state.sealed, sealed);
        }
    }
    assert!(tracker.pop_ack_ready().is_some());
    assert_eq!(tracker.ready_count(), 0);
}

#[hegel::test]
fn json_and_csv_escape_invariants_on_arbitrary_utf8(tc: TestCase) {
    let input = tc.draw(gs::text());
    let mut buf = BytesMut::with_capacity(input.len() * 6 + 2);

    write_json_escaped_str(&mut buf, &input);
    let json_text = std::str::from_utf8(&buf).expect("JSON output must be valid UTF-8");
    let decoded: String = serde_json::from_str(json_text).expect("valid JSON string literal");
    assert_eq!(decoded, input);

    buf.clear();
    let csv_res = write_csv_field(&mut buf, Some(&input));
    let has_delim = input.as_bytes().contains(&CSV_COLUMN_SEP)
        || input.as_bytes().contains(&CSV_ROW_DELIM)
        || input == "\\N";
    assert_eq!(csv_res.is_err(), has_delim);
    assert!(
        !buf.contains(&CSV_COLUMN_SEP),
        "raw 0x1f leaked in CSV field"
    );
    assert!(
        !buf.contains(&CSV_ROW_DELIM),
        "raw 0x1e leaked in CSV field"
    );
}

#[hegel::test]
fn datetime_micros_matches_chrono_across_dates(tc: TestCase) {
    const MIN_US: i64 = -86_400_000_000; // 1969-12-31 00:00:00.000000 UTC
    const MAX_US: i64 = 4_133_980_799_999_999; // 2100-12-31 23:59:59.999999 UTC
    const EDGE_ANCHORS: [i64; 9] = [
        -1_000_000,            // 1969-12-31 23:59:59.000000
        0,                     // 1970-01-01 00:00:00.000000
        68_169_600_000_000,    // 1972-02-29 00:00:00.000000
        946_684_800_000_000,   // 2000-01-01 00:00:00.000000
        951_782_400_000_000,   // 2000-02-29 00:00:00.000000
        1_709_164_800_000_000, // 2024-02-29 00:00:00.000000
        1_735_689_599_999_999, // 2024-12-31 23:59:59.999999
        3_981_312_000_000_000, // 2096-02-29 00:00:00.000000
        4_107_542_399_999_999, // 2100-02-28 23:59:59.999999 (non-leap century)
    ];

    let us = if tc.draw(gs::booleans()) {
        tc.draw(gs::integers::<i64>().min_value(MIN_US).max_value(MAX_US))
    } else {
        let anchor = tc.draw(gs::sampled_from(EDGE_ANCHORS.as_slice()));
        let delta = tc.draw(
            gs::integers::<i64>()
                .min_value(-1_000_005)
                .max_value(1_000_005),
        );
        anchor.saturating_add(delta).clamp(MIN_US, MAX_US)
    };

    let mut buf = BytesMut::with_capacity(32);
    write_datetime_micros(&mut buf, us);
    let expected = DateTime::from_timestamp_micros(us)
        .expect("timestamp in 1969..=2100 range")
        .format("%Y-%m-%d %H:%M:%S%.6f")
        .to_string();
    assert_eq!(std::str::from_utf8(&buf).unwrap(), expected);
}

#[hegel::test]
fn deterministic_ids_and_frozen_v1_partition_invariants(tc: TestCase) {
    const MAX_UUID_V7_TS_MS: u64 = (1u64 << 48) - 1;
    let seed1 = tc.draw(gs::binary().max_size(128));
    let seed2 = tc.draw(gs::binary().max_size(128));
    let ts1 = tc.draw(gs::integers::<u64>().max_value(MAX_UUID_V7_TS_MS - 1));
    let delta = tc.draw(
        gs::integers::<u64>()
            .min_value(1)
            .max_value(MAX_UUID_V7_TS_MS - ts1),
    );
    let ts2 = ts1 + delta;
    let key = tc.draw(gs::text());
    let header_key = tc.draw(gs::text());
    let header_val = tc.draw(gs::text());

    let mut v7_a = [0u8; 36];
    let mut v7_b = [0u8; 36];
    let mut v7_later = [0u8; 36];
    deterministic_uuid_v7(ts1, &seed1, &mut v7_a);
    deterministic_uuid_v7(ts1, &seed1, &mut v7_b);
    deterministic_uuid_v7(ts2, &seed2, &mut v7_later);
    assert_valid_rfc9562_uuid(&v7_a, b'7');
    assert_valid_rfc9562_uuid(&v7_later, b'7');
    assert_eq!(v7_a, v7_b, "deterministic_uuid_v7 must be deterministic");
    assert!(
        v7_a < v7_later,
        "deterministic_uuid_v7 must be strictly time-ordered across arbitrary seeds"
    );

    let vp = virtual_partition(&key);
    let block = block_for_key(&key);
    assert!(vp < VIRTUAL_PARTITION_COUNT);
    assert_eq!(block, (vp / PARTITIONS_PER_BLOCK) as u8);
    assert!(block < BLOCK_COUNT);

    let _ = extract_leaf_source_header([(header_key.as_str(), header_val.as_str())]);
    if let Some(info) = extract_leaf_source_header([("Nats-Stream-Source", header_val.as_str())]) {
        assert!(!info.raw.is_empty());
    }
}

#[hegel::test]
fn binary_wire_transforms_never_panic_on_arbitrary_bytes(tc: TestCase) {
    const DATASETS: &[(DatasetId, &str)] = &[
        (DatasetId::Logs, "logs.normalized.syslog"),
        (DatasetId::SnmpTraps, "traps.snmp.v1.default"),
        (DatasetId::Metrics, "metrics.telemetry.default"),
        (DatasetId::OtelMetrics, "otel.metrics.v1"),
        (DatasetId::OtelTraces, "otel.traces.v1"),
        (DatasetId::Flows, "flows.raw.netflow"),
        (DatasetId::RumBeacons, "rum.beacons.v1"),
        (DatasetId::EdgeRecord, "telemetry.edge-record.v1"),
        (
            DatasetId::AnalyticsSignals,
            "arancini.updates.router.64496.ipv4",
        ),
        (DatasetId::AnalyticsSignals, "arancini.peers.router.64496"),
        (DatasetId::BmpRouterState, "arancini.routers.router"),
    ];

    let payload = tc.draw(gs::binary().max_size(256));
    let (dataset, subject) = tc.draw(gs::sampled_from(DATASETS));

    let (outcome, total_rows, outputs) = dispatch_wire(dataset, subject, &payload, None);
    match outcome {
        TransformOutcome::Stored => {
            assert!(total_rows > 0 || !outputs.is_empty());
        }
        TransformOutcome::AckUnstored => {
            assert!(total_rows == 0 && outputs.is_empty());
        }
        TransformOutcome::DeadLetter { reason, .. }
        | TransformOutcome::EdgeDeadLetter { reason, .. } => {
            assert!(!reason.is_empty());
            if subject.starts_with("arancini.") {
                assert_eq!(total_rows, 0);
                assert!(outputs.is_empty());
            }
        }
        TransformOutcome::DeferRetry => {}
    }
}

#[hegel::test]
fn raw_flow_text_cannot_publish_rows_or_interface_state(tc: TestCase) {
    let subject = tc.draw(gs::sampled_from(&[
        "flows.raw.netflow",
        "flows.raw.sflow",
        "flows.raw.ipfix",
        "flows.raw.example",
    ]));
    let prefix = tc.draw(gs::sampled_from(&["", " ", "  ", "\r", "\r\n", "\t", "\n"]));
    let text = match tc.draw(gs::integers::<u8>().max_value(3)) {
        0 => {
            let bytes = tc.draw(gs::integers::<u32>());
            let interface = tc.draw(gs::integers::<u16>().min_value(1));
            format!(
                r#"{prefix}{{"timestamp":1750000000,"bytes":{bytes},"input_snmp":{interface},"sampler_address":"192.0.2.1"}}"#
            )
        }
        1 => {
            let id = tc.draw(gs::integers::<u8>().max_value(9));
            format!(r#"{prefix}{{"id":{id}}}"#)
        }
        2 => {
            let raw = tc.draw(
                gs::vecs(gs::integers::<u8>().min_value(0x20).max_value(0x7e))
                    .min_size(1)
                    .max_size(64),
            );
            format!("{prefix}{}", std::str::from_utf8(&raw).unwrap())
        }
        _ => format!("{prefix}{}", serde_json::to_string(&tc.draw(gs::text())).unwrap()),
    };

    let payload = text.as_bytes();
    let assert_dead_letter = |bytes: &[u8], ct: Option<&str>, allow_batch_reason: bool| {
        let (outcome, rows, outputs) = dispatch_wire(DatasetId::Flows, subject, bytes, ct);
        assert_eq!(rows, 0);
        assert!(outputs.is_empty());
        assert!(matches!(
            outcome,
            TransformOutcome::DeadLetter { ref reason, .. }
                if reason == "invalid_flow_protobuf"
                    || (allow_batch_reason && reason == "invalid_flow_batch_protobuf")
        ));
    };
    assert_dead_letter(payload, None, false);
    assert_dead_letter(payload, Some(FLOW_BATCH_CONTENT_TYPE), true);
    if payload.len() < 128 {
        let mut framed = Vec::with_capacity(2 + payload.len());
        framed.push(0x0a);
        framed.push(payload.len() as u8);
        framed.extend_from_slice(payload);
        assert_dead_letter(&framed, Some(FLOW_BATCH_CONTENT_TYPE), false);
    }
}

fn dispatch_wire(
    dataset: DatasetId,
    subject: &str,
    payload: &[u8],
    content_type: Option<&str>,
) -> (TransformOutcome, usize, TransformOutputs) {
    let snapshots = SnapshotRegistry::new();
    let mut arena = ScratchArena::with_defaults();
    let mut sinks: Vec<TableRowSink> = TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksCsv, 4096, 16))
        .collect();
    let mut outputs = TransformOutputs::with_capacity(16);

    let msg = MessageView {
        subject,
        payload,
        nats_msg_id: Some("00000000-0000-4000-8000-000000000001"),
        stream: "TEST",
        stream_seq: 1,
        ingest_identity: "agent-example-01",
        ingest_agent_id: "agent-example-01",
        ingest_partition: "default",
        log_schema: Some("otlp-normalized-v1"),
        content_type,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: 1_767_225_600_000_000,
    };
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: true,
        msg_idx: 1,
    };

    let outcome = dispatch_dataset(dataset, &msg, &ctx, &mut arena, &mut sinks, &mut outputs)
        .expect("transform must return Ok(TransformOutcome::*) on arbitrary bytes");

    let mut total_rows = 0usize;
    for sink in &sinks {
        assert_eq!(sink.bytes().len(), sink.byte_len());
        if sink.row_count() > 0 {
            assert!(sink.byte_len() > 0, "rows written with zero bytes");
            total_rows += sink.row_count();
        }
    }
    (outcome, total_rows, outputs)
}
