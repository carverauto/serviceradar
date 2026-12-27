//! In-flight delivery tracking, idempotent settlement, heartbeat confirmation,
//! and oversize-message pull gating.

use std::time::{Duration, Instant};

use async_nats::Subject;
use async_nats::jetstream::consumer::AckPolicy;

use crate::ack::AckHandle;
use crate::capacity::{OversizeGate, settle_delivery};
use crate::consumer::{InFlightTracker, PullCapacity};

fn handle(stream_sequence: u64, consumer_sequence: u64, delivered: i64, bytes: usize) -> AckHandle {
    AckHandle::from_parts(
        Subject::from(format!(
            "$JS.ACK.S.C.{delivered}.{stream_sequence}.{consumer_sequence}.0.0"
        )),
        "S",
        "C",
        stream_sequence,
        consumer_sequence,
        delivered,
        bytes,
        AckPolicy::Explicit,
    )
}

#[test]
fn in_flight_tracker_reports_due_heartbeats_and_lowest_stream_seq() {
    let now = Instant::now();
    let mut tracker = InFlightTracker::new();
    tracker.insert(&handle(10, 1, 1, 64), now);
    tracker.insert(&handle(11, 2, 1, 64), now + Duration::from_secs(1));
    assert_eq!(tracker.lowest_stream_sequence(), Some(10));

    let interval = Duration::from_millis(200);
    let first = now + interval;
    assert_eq!(tracker.next_heartbeat(interval), Some(first));
    assert!(tracker.due_heartbeats(first - Duration::from_nanos(1), interval).is_empty());
    assert_eq!(tracker.due_heartbeats(first, interval).len(), 1);
    let due = tracker.due_heartbeats(now + Duration::from_secs(2), Duration::from_secs(2));
    assert_eq!(due.len(), 1);
    assert_eq!((due[0].1, due[0].2), (10, 1));

    assert!(tracker.remove(1).is_some());
    assert_eq!(tracker.lowest_stream_sequence(), Some(11));
    assert_eq!(tracker.next_heartbeat(interval), Some(first + Duration::from_secs(1)));
    assert_eq!(tracker.len(), 1);
}

#[test]
fn redelivery_of_same_stream_sequence_is_tracked_and_settled_separately() {
    let now = Instant::now();
    let mut tracker = InFlightTracker::new();
    let mut capacity = PullCapacity::new(8, 1_000);

    let first = handle(40, 3, 1, 100);
    let redelivered = handle(40, 7, 2, 100);
    for h in [&first, &redelivered] {
        tracker.insert(h, now);
        capacity.record_message(h.byte_len, now);
    }
    assert_eq!(tracker.len(), 2);
    assert_eq!(capacity.in_flight_messages(), 2);
    assert_eq!(capacity.in_flight_bytes(), 200);

    assert!(settle_delivery(
        &mut tracker,
        &mut capacity,
        first.consumer_sequence
    ));
    assert!(!settle_delivery(
        &mut tracker,
        &mut capacity,
        first.consumer_sequence
    ));
    assert_eq!(capacity.in_flight_messages(), 1);
    assert_eq!(capacity.in_flight_bytes(), 100);
    assert_eq!(tracker.lowest_stream_sequence(), Some(40));

    assert!(settle_delivery(
        &mut tracker,
        &mut capacity,
        redelivered.consumer_sequence
    ));
    assert_eq!(capacity.in_flight_messages(), 0);
    assert_eq!(capacity.free_messages(), 8);
    assert_eq!(capacity.free_bytes(), 1_000);

    assert!(!settle_delivery(&mut tracker, &mut capacity, 99));
    assert_eq!(capacity.free_messages(), 8);
}

#[test]
fn heartbeat_stays_due_until_progress_is_confirmed_sent() {
    let start = Instant::now();
    let interval = Duration::from_secs(2);
    let mut tracker = InFlightTracker::new();
    tracker.insert(&handle(5, 1, 1, 10), start);
    tracker.insert(&handle(6, 2, 1, 10), start);

    let at = start + interval;
    let due = tracker.due_heartbeats(at, interval);
    assert_eq!(due.len(), 2);

    let retry = tracker.due_heartbeats(at, interval);
    assert_eq!(retry.len(), 2, "an unflushed +WPI must stay due");

    tracker.mark_progress_sent([1], at);
    let after = tracker.due_heartbeats(at + Duration::from_millis(500), interval);
    assert_eq!(after.iter().map(|d| d.2).collect::<Vec<_>>(), vec![2]);

    let later = tracker.due_heartbeats(at + interval, interval);
    assert_eq!(later.len(), 2);
}

#[test]
fn oversize_refusal_gates_pulls_until_budget_grows() {
    let mut capacity = PullCapacity::new(16, 8_192);
    assert_eq!(capacity.oversize_gate(1_024, 8_192), OversizeGate::Proceed);

    capacity.record_oversize(1_024);
    capacity.record_oversize(512);
    assert_eq!(capacity.oversize_floor(), Some(1_024));
    assert_eq!(
        capacity.oversize_gate(1_024, 8_192),
        OversizeGate::WaitForCapacity
    );
    assert_eq!(capacity.oversize_gate(1_025, 8_192), OversizeGate::Proceed);
    assert_eq!(
        capacity.oversize_gate(1_024, 1_024),
        OversizeGate::Exceeded { max_bytes: 1_024 }
    );

    capacity.record_message(2_000, Instant::now());
    assert_eq!(capacity.oversize_floor(), None);
    assert_eq!(capacity.oversize_gate(1_024, 1_024), OversizeGate::Proceed);
}
