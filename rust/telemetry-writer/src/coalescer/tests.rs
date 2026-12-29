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

//! Regression tests for ack tracking, DLQ gating, bisection requeue, batch
//! framing, and `SeenSet` probe-chain integrity.

use std::collections::{HashSet, VecDeque};
use std::time::Instant;

use async_nats::Subject;
use async_nats::jetstream::consumer::AckPolicy;
use async_nats::jetstream::publish::PublishAck;
use bytes::Bytes;
use jetstream_pull::{AckHandle, DlqPubAckProof};

use super::{
    BisectionPlan, BisectionRange, MessageBatchTracker, SeenSet, TableCoalescer,
    handoff_sinks_to_coalescers,
};
use crate::arena::{SinkFormat, TableRowSink};
use crate::tables::TableId;

fn handle(seq: u64) -> AckHandle {
    AckHandle::from_parts(
        Subject::from(format!("$JS.ACK.SRC01.c.{seq}")),
        "SRC01",
        "consumer01",
        seq,
        seq,
        1,
        64,
        AckPolicy::Explicit,
    )
}

fn dlq_proof() -> DlqPubAckProof {
    DlqPubAckProof::from_jetstream_ack(&PublishAck {
        stream: "DLQ01".to_owned(),
        sequence: 9,
        ..Default::default()
    })
    .unwrap()
}

#[test]
fn register_skips_ids_still_in_flight_after_wrap() {
    let mut tracker = MessageBatchTracker::new();
    tracker.next_id = u32::MAX;
    let a = tracker.register(handle(1));
    let b = tracker.register(handle(2));
    assert_eq!(a, u32::MAX);
    assert_eq!(b, 1, "id 0 is reserved; the counter wraps to 1");

    tracker.next_id = u32::MAX;
    let c = tracker.register(handle(3));
    assert_eq!(c, 2, "ids u32::MAX and 1 are both still held");
    assert_eq!(tracker.pending_count(), 3);
    assert_eq!(tracker.get(a).unwrap().handle.stream_sequence, 1);
    assert_eq!(tracker.get(b).unwrap().handle.stream_sequence, 2);
    assert_eq!(tracker.get(c).unwrap().handle.stream_sequence, 3);
}

#[test]
fn dead_lettered_handle_stays_held_until_dlq_proof() {
    let mut tracker = MessageBatchTracker::new();
    let id = tracker.register(handle(40));
    tracker.add_table_loads(id, 1);
    tracker.seal(id);

    let peeked = tracker.mark_dead_lettered(id).expect("tracked");
    assert_eq!(peeked.stream_sequence, 40);

    tracker.complete_table_load(id);
    assert!(
        tracker.pop_ack_ready().is_none(),
        "never ack a dead-lettered message"
    );
    assert_eq!(
        tracker.pending_count(),
        1,
        "handle survives a failed DLQ publish"
    );

    let held = tracker.drain_all_held();
    assert_eq!(held.len(), 1);
    assert_eq!(held[0].stream_sequence, 40);
}

#[test]
fn take_after_dlq_requires_mark_and_releases_once() {
    let mut tracker = MessageBatchTracker::new();
    let id = tracker.register(handle(41));
    let proof = dlq_proof();

    assert!(
        tracker.take_after_dlq(id, &proof).is_none(),
        "not marked yet"
    );
    assert_eq!(tracker.pending_count(), 1);

    tracker.mark_dead_lettered(id);
    let taken = tracker.take_after_dlq(id, &proof).expect("released");
    assert_eq!(taken.stream_sequence, 41);
    assert_eq!(tracker.pending_count(), 0);
    assert!(tracker.take_after_dlq(id, &proof).is_none());
}

#[test]
fn bisection_requeues_retryable_range_unsplit() {
    let mut plan = BisectionPlan::new(8);
    let first = plan.next_range().unwrap();
    assert_eq!(first, BisectionRange { start: 0, end: 8 });

    plan.record_data_rejected(first);
    let left = plan.next_range().unwrap();
    assert_eq!(left, BisectionRange { start: 0, end: 4 });
    plan.record_retryable(left);
    assert_eq!(plan.retry_count, 1);
    assert_eq!(
        plan.next_range(),
        Some(left),
        "transient failure retries the same range"
    );
    plan.record_ok(left);

    let right = plan.next_range().unwrap();
    assert_eq!(right, BisectionRange { start: 4, end: 8 });
    plan.record_ok(right);
    assert!(plan.is_complete());
    assert_eq!(plan.healthy_indices, (0..8).collect::<Vec<_>>());
    assert!(plan.poison_indices.is_empty());
}

#[test]
fn message_ids_in_deduplicates_preserving_order() {
    let mut c = TableCoalescer::new(TableId::Logs);
    let now = Instant::now();
    for id in [5u32, 3, 5, 7, 3] {
        c.push(id, 1, Bytes::from_static(b"r"), now);
    }
    let batch = c.take_batch().unwrap();
    assert_eq!(
        batch.message_ids_in(BisectionRange { start: 0, end: 5 }),
        vec![5, 3, 7]
    );
    assert_eq!(
        batch.message_ids_in(BisectionRange { start: 1, end: 3 }),
        vec![3, 5]
    );
}

#[test]
fn cnpg_batches_carry_exactly_one_pgcopy_header_and_trailer() {
    let signature: &[u8] = b"PGCOPY\n\xff\r\n\0";
    let mut header = signature.to_vec();
    header.extend_from_slice(&[0, 0, 0, 0, 0, 0, 0, 0]);
    let trailer = [0xffu8, 0xff];

    let tuple_a: &[u8] = &[0, 1, 0xff, 0xff, 0xff, 0xff];
    let tuple_b: &[u8] = &[0, 1, 0, 0, 0, 1, b'x'];
    let mut c = TableCoalescer::with_format(TableId::Logs, SinkFormat::CnpgBinaryCopy);
    let now = Instant::now();
    c.push(1, 1, Bytes::from_static(tuple_a), now);
    c.push(2, 1, Bytes::from_static(tuple_b), now);
    let batch = c.take_batch().unwrap();

    let whole = batch.materialize();
    assert_eq!(whole, [&header[..], tuple_a, tuple_b, &trailer].concat());
    assert_eq!(
        whole
            .windows(signature.len())
            .filter(|w| *w == signature)
            .count(),
        1
    );

    let half = batch.materialize_range(BisectionRange { start: 1, end: 2 });
    assert_eq!(half, [&header[..], tuple_b, &trailer].concat());

    let mut csv = TableCoalescer::new(TableId::Logs);
    csv.push(1, 1, Bytes::from_static(b"ab\x1e"), now);
    assert_eq!(csv.take_batch().unwrap().materialize(), b"ab\x1e");
}

#[test]
fn handoff_sinks_appends_directly_and_clears_sinks() {
    let mut sinks = vec![TableRowSink::new(
        TableId::Logs,
        SinkFormat::StarRocksCsv,
        1024,
        16,
    )];
    let mut coalescers: Vec<TableCoalescer> = TableId::ALL
        .iter()
        .map(|&t| TableCoalescer::new(t))
        .collect();
    sinks[0].begin_row(7);
    for col in 0..TableId::Logs.starrocks_columns().len() {
        if col == 0 {
            sinks[0].push_str("row-a");
        } else {
            sinks[0].push_null();
        }
    }
    sinks[0].end_row().unwrap();
    let expected = sinks[0].bytes().to_vec();

    let added = handoff_sinks_to_coalescers(
        crate::tables::DatasetId::Logs,
        7,
        &mut sinks,
        &mut coalescers,
        &mut Default::default(),
        Instant::now(),
    );
    assert_eq!(added, 1);
    assert!(sinks[0].is_empty());

    let batch = coalescers[TableId::Logs.index()]
        .take_batch()
        .expect("logs batch");
    assert_eq!(batch.row_count, 1);
    assert_eq!(
        batch
            .materialize_range_bytes(BisectionRange { start: 0, end: 1 })
            .as_ref(),
        expected.as_slice()
    );
}

#[test]
fn batch_summary_filters_out_poison_messages() {
    let mut c = TableCoalescer::new(TableId::DeviceAvailabilityTransitions);
    c.push(1, 1, Bytes::from_static(b"a"), Instant::now());
    c.record_text(1, "sr:dev-ok");
    c.record_text(2, "sr:dev-poison");
    c.record_text(3, "sr:dev-ok");
    let mut healthy = HashSet::new();
    healthy.insert(1);
    healthy.insert(3);
    let batch = c.take_batch().expect("availability batch");
    let rendered = batch.summary.to_json(1, Some(&healthy), None);
    assert_eq!(rendered, r#"{"device_uids":["sr:dev-ok"]}"#);

    let mut traces = TableCoalescer::new(TableId::MtrTraces);
    for (idx, command) in [(8, "skip"), (7, "cmd-2"), (9, "cmd-1")] {
        traces.push(idx, 1, Bytes::from_static(b"trace"), Instant::now());
        let broadcast = crate::transforms::misc::MtrBroadcast {
            command_id: Some(command.into()),
            target: (idx == 9).then(|| "192.0.2.10".into()),
            agent_id: (idx == 9).then(|| "agent-01".into()),
        };
        let trace = format!("trace-{idx}");
        traces.record_mtr_summary(idx, std::iter::once(trace.as_str()), &broadcast);
    }
    let mtr = traces.take_batch().unwrap().summary;
    let mut mtr_ok = HashSet::new();
    mtr_ok.insert(9);
    mtr_ok.insert(7);
    let inserted = HashSet::from(["trace-9".to_owned()]);
    let partial = mtr.to_json(1, Some(&mtr_ok), Some(&inserted));
    let commands: serde_json::Value = serde_json::from_str(&partial).unwrap();
    assert_eq!(commands["commands"].as_array().unwrap().len(), 1);
    assert_eq!(commands["commands"][0]["command_id"], "cmd-1");
    let rendered = mtr.to_json(2, Some(&mtr_ok), None);
    let summary: serde_json::Value = serde_json::from_str(&rendered).unwrap();
    assert_eq!(summary["commands"].as_array().unwrap().len(), 2);
    assert_eq!(summary["commands"][0]["command_id"], "cmd-2");
    assert!(rendered.contains("\"command_id\":\"cmd-1\""), "{rendered}");
    assert!(rendered.contains("\"target\":\"192.0.2.10\""), "{rendered}");
    assert!(rendered.contains("\"agent_id\":\"agent-01\""), "{rendered}");
}

#[test]
fn seen_set_matches_fifo_window_oracle_under_heavy_collisions() {
    const CAP: usize = 16;
    let mut seen = SeenSet::new(CAP);
    let mut window: VecDeque<u32> = VecDeque::new();
    let mut members: HashSet<u32> = HashSet::new();
    let mut state: u64 = 0x2545_f491_4f6c_dd1d;

    for step in 0..20_000 {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        let key_id = ((state >> 33) % 48) as u32;
        let key = format!("svc-{key_id:02}");

        let expected_new = !members.contains(&key_id);
        if expected_new {
            window.push_back(key_id);
            members.insert(key_id);
            if window.len() > CAP {
                let old = window.pop_front().unwrap();
                members.remove(&old);
            }
        }
        assert_eq!(
            seen.insert_if_new(key.as_bytes()),
            expected_new,
            "step {step}: key {key} disagreed with the FIFO oracle"
        );
        assert_eq!(seen.len(), members.len());
    }
}

#[test]
fn seen_set_backward_shift_keeps_ring_positions_consistent() {
    let mut seen = SeenSet::new(16);
    for round in 0..50u32 {
        for i in 0..16u32 {
            assert!(seen.insert_if_new(format!("r{round}-k{i}").as_bytes()));
        }
        for i in 0..16u32 {
            assert!(
                !seen.insert_if_new(format!("r{round}-k{i}").as_bytes()),
                "round {round}: key {i} lost after evictions"
            );
        }
        for (slot, &fp) in seen.slots.iter().enumerate() {
            if fp != 0 {
                assert_eq!(seen.ring[seen.slot_ring[slot]], slot);
            }
        }
    }
}
