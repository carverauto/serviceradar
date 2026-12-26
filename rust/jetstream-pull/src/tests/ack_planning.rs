//! Cumulative `+ACK` planning, cross-flush barriers, and DLQ proof gating.

use std::collections::BTreeSet;
use std::time::Duration;

use async_nats::Subject;
use async_nats::jetstream::consumer::AckPolicy;
use async_nats::jetstream::publish::PublishAck;

use crate::PullError;
use crate::ack::{
    AckDisposition, AckHandle, AckLedger, DlqPubAckProof, PlannedAck, QueuedAck, plan_flush,
};

fn planned(stream_sequence: u64, consumer_sequence: u64, kind: QueuedAck) -> PlannedAck {
    PlannedAck {
        reply: Subject::from(format!(
            "$JS.ACK.S.C.1.{stream_sequence}.{consumer_sequence}.0.0"
        )),
        stream_sequence,
        consumer_sequence,
        kind,
    }
}

fn ack(seq: u64) -> PlannedAck {
    planned(seq, seq, QueuedAck::Ack)
}

fn nak(seq: u64, delay: Option<Duration>) -> PlannedAck {
    let kind = match delay {
        None => QueuedAck::ImmediateNak,
        Some(d) => QueuedAck::DelayedNak(d),
    };
    planned(seq, seq, kind)
}

fn wire(emitted: &[PlannedAck]) -> Vec<(QueuedAck, u64)> {
    emitted
        .iter()
        .map(|p| (p.kind.clone(), p.stream_sequence))
        .collect()
}

fn plan(
    acks: Vec<PlannedAck>,
    other: Vec<PlannedAck>,
    policy: AckPolicy,
    ordered: bool,
    in_flight: Option<u64>,
) -> (Vec<PlannedAck>, Vec<PlannedAck>, usize) {
    plan_flush(
        acks,
        other,
        policy,
        ordered,
        in_flight,
        &mut BTreeSet::new(),
    )
}

#[test]
fn plan_flush_collapses_cumulative_ack_safely_on_ack_all() {
    let (emit, deferred, collapsed) = plan(
        vec![ack(1), ack(2), ack(3)],
        vec![],
        AckPolicy::Explicit,
        true,
        None,
    );
    assert_eq!(emit.len(), 3);
    assert!(deferred.is_empty());
    assert_eq!(collapsed, 0);

    let (emit, deferred, collapsed) = plan(
        vec![ack(3), ack(1), ack(2)],
        vec![],
        AckPolicy::All,
        true,
        None,
    );
    assert_eq!(wire(&emit), vec![(QueuedAck::Ack, 3)]);
    assert!(deferred.is_empty());
    assert_eq!(collapsed, 2);

    let (emit, deferred, collapsed) = plan(
        vec![ack(1), ack(3)],
        vec![nak(2, Some(Duration::from_secs(1)))],
        AckPolicy::All,
        true,
        None,
    );
    assert_eq!(
        wire(&emit),
        vec![
            (QueuedAck::Ack, 1),
            (QueuedAck::DelayedNak(Duration::from_secs(1)), 2)
        ]
    );
    assert_eq!(wire(&deferred), vec![(QueuedAck::Ack, 3)]);
    assert_eq!(collapsed, 0);

    let (emit, deferred, collapsed) =
        plan(vec![ack(1), ack(3)], vec![], AckPolicy::All, true, Some(2));
    assert_eq!(wire(&emit), vec![(QueuedAck::Ack, 1)]);
    assert_eq!(wire(&deferred), vec![(QueuedAck::Ack, 3)]);
    assert_eq!(collapsed, 0);

    let (emit, deferred, collapsed) =
        plan(vec![ack(1), ack(2)], vec![], AckPolicy::All, false, None);
    assert_eq!(emit.len(), 2);
    assert!(deferred.is_empty());
    assert_eq!(collapsed, 0);

    let (emit, deferred, collapsed) = plan(
        vec![ack(1)],
        vec![nak(2, None)],
        AckPolicy::None,
        true,
        None,
    );
    assert_eq!(wire(&emit), vec![(QueuedAck::ImmediateNak, 2)]);
    assert!(deferred.is_empty());
    assert_eq!(collapsed, 1);
}

#[test]
fn ack_all_never_cumulatively_acks_past_a_nak_across_flushes() {
    let mut ledger = AckLedger::new(AckPolicy::All, true);
    ledger.push(ack(1));
    ledger.push(nak(2, None));
    ledger.push(ack(3));

    let (first, _) = ledger.take_plan(None);
    assert_eq!(
        wire(&first),
        vec![(QueuedAck::Ack, 1), (QueuedAck::ImmediateNak, 2)]
    );

    let (second, collapsed) = ledger.take_plan(None);
    assert!(
        second.is_empty(),
        "+ACK(3) is cumulative and would drop NAKed stream seq 2: {second:?}"
    );
    assert_eq!(collapsed, 0);
    assert_eq!(ledger.pending_len(), 1);
    assert_eq!(ledger.unsettled().collect::<Vec<_>>(), vec![2]);

    ledger.push(planned(2, 4, QueuedAck::Ack));
    let (third, collapsed) = ledger.take_plan(None);
    assert_eq!(wire(&third), vec![(QueuedAck::Ack, 3)]);
    assert_eq!(collapsed, 1);
    assert_eq!(ledger.pending_len(), 0);
    assert_eq!(ledger.unsettled().count(), 0);
}

#[test]
fn ack_all_barrier_uses_stream_sequence_not_redelivery_consumer_sequence() {
    let mut ledger = AckLedger::new(AckPolicy::All, true);
    ledger.push(planned(5, 9, QueuedAck::ImmediateNak));
    ledger.push(planned(6, 7, QueuedAck::Ack));

    let (emit, _) = ledger.take_plan(None);
    assert_eq!(wire(&emit), vec![(QueuedAck::ImmediateNak, 5)]);
    assert_eq!(ledger.pending_len(), 1);

    let (emit, _) = ledger.take_plan(Some(8));
    assert!(
        emit.is_empty(),
        "in-flight stream seq 8 is above 6, NAK 5 still blocks"
    );

    let mut held = AckLedger::new(AckPolicy::All, true);
    held.push(planned(20, 3, QueuedAck::Ack));
    let (emit, _) = held.take_plan(Some(20));
    assert!(emit.is_empty(), "held stream seq 20 blocks +ACK of 20");
}

#[test]
fn ack_all_progress_is_a_barrier_until_acked() {
    let mut ledger = AckLedger::new(AckPolicy::All, true);
    ledger.push(ack(1));
    ledger.push(planned(2, 2, QueuedAck::Progress));
    ledger.push(ack(3));

    let (emit, _) = ledger.take_plan(None);
    assert_eq!(
        wire(&emit),
        vec![(QueuedAck::Ack, 1), (QueuedAck::Progress, 2)]
    );

    ledger.push(ack(2));
    let (emit, collapsed) = ledger.take_plan(None);
    assert_eq!(wire(&emit), vec![(QueuedAck::Ack, 3)]);
    assert_eq!(collapsed, 1);
}

#[test]
fn ack_all_terminated_nak_releases_barrier() {
    let mut ledger = AckLedger::new(AckPolicy::All, false);
    ledger.push(nak(2, Some(Duration::from_millis(100))));
    ledger.push(ack(3));
    ledger.push(ack(4));
    let (emit, _) = ledger.take_plan(None);
    assert_eq!(emit.len(), 1);

    ledger.record_terminated(2);
    let (emit, collapsed) = ledger.take_plan(None);
    assert_eq!(wire(&emit), vec![(QueuedAck::Ack, 3), (QueuedAck::Ack, 4)]);
    assert_eq!(collapsed, 0);
}

#[test]
fn ack_all_directly_sent_nak_is_retained_only_on_ack_all() {
    let mut all = AckLedger::new(AckPolicy::All, true);
    all.record_sent_nak(7);
    all.push(ack(8));
    let (emit, _) = all.take_plan(None);
    assert!(emit.is_empty());

    let mut explicit = AckLedger::new(AckPolicy::Explicit, true);
    explicit.record_sent_nak(7);
    explicit.push(ack(8));
    let (emit, _) = explicit.take_plan(None);
    assert_eq!(wire(&emit), vec![(QueuedAck::Ack, 8)]);
    assert_eq!(explicit.unsettled().count(), 0);
}

fn dlq_ack(stream: &str, sequence: u64) -> PublishAck {
    PublishAck {
        stream: stream.to_string(),
        sequence,
        ..Default::default()
    }
}

fn source_handle(stream: &str) -> AckHandle {
    AckHandle::from_parts(
        Subject::from("$JS.ACK.SRC.C.1.5.5.0.0"),
        stream,
        "C",
        5,
        5,
        1,
        16,
        AckPolicy::Explicit,
    )
}

#[test]
fn dlq_proof_requires_valid_ack_from_a_different_stream() {
    assert!(matches!(
        DlqPubAckProof::from_jetstream_ack(&dlq_ack("", 1)),
        Err(PullError::InvalidDlqProof(_))
    ));
    assert!(matches!(
        DlqPubAckProof::from_jetstream_ack(&dlq_ack("DLQ_A", 0)),
        Err(PullError::InvalidDlqProof(_))
    ));

    let proof = DlqPubAckProof::from_jetstream_ack(&dlq_ack("DLQ_A", 42)).unwrap();
    assert_eq!(proof.stream(), "DLQ_A");
    assert_eq!(proof.sequence(), 42);
    assert!(proof.verify_for(&source_handle("SRC_A")).is_ok());

    let same_stream = DlqPubAckProof::from_jetstream_ack(&dlq_ack("SRC_A", 9)).unwrap();
    assert!(matches!(
        same_stream.verify_for(&source_handle("SRC_A")),
        Err(PullError::InvalidDlqProof(_))
    ));
}

#[test]
fn wire_encodings_have_no_term_on_normal_paths() {
    assert_eq!(QueuedAck::Ack.into_wire_bytes().as_ref(), b"+ACK");
    assert_eq!(QueuedAck::ImmediateNak.into_wire_bytes().as_ref(), b"-NAK");
    assert_eq!(
        QueuedAck::DelayedNak(Duration::ZERO)
            .into_wire_bytes()
            .as_ref(),
        b"-NAK"
    );
    assert_eq!(
        QueuedAck::DelayedNak(Duration::from_millis(250))
            .into_wire_bytes()
            .as_ref(),
        b"-NAK {\"delay\":250000000}"
    );
    assert_eq!(QueuedAck::Progress.into_wire_bytes().as_ref(), b"+WPI");

    let ack_bytes: bytes::Bytes = AckDisposition::ImmediateNak.into_ack_kind().into();
    assert_eq!(ack_bytes.as_ref(), b"-NAK");
}
