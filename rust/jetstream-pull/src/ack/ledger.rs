//! Sans-I/O acknowledgement queue and cumulative `+ACK` planning.

use std::collections::BTreeSet;

use async_nats::jetstream::consumer::AckPolicy;

use super::{PlannedAck, QueuedAck};

/// Pure planner that turns queued `+ACK` and non-`+ACK` entries into the exact
/// wire writes to emit.
///
/// On [`AckPolicy::All`] the server treats every `+ACK` as cumulative over
/// stream sequences, so no `+ACK` is emitted at or past the lowest barrier:
/// `lowest_unacked_in_flight` (a stream sequence) or any member of
/// `unsettled`. `unsettled` carries stream sequences that received `-NAK` or
/// `+WPI` and have not since been acknowledged; it is updated in place so the
/// barrier survives across flushes until an `+ACK` (or an external `+TERM`)
/// for that stream sequence is observed. With `ordered_single_worker` the
/// eligible `+ACK`s collapse into the single highest one.
///
/// Returns `(to_emit, deferred_acks, acks_collapsed)`.
pub fn plan_flush(
    mut pending_acks: Vec<PlannedAck>,
    pending_other: Vec<PlannedAck>,
    policy: AckPolicy,
    ordered_single_worker: bool,
    lowest_unacked_in_flight: Option<u64>,
    unsettled: &mut BTreeSet<u64>,
) -> (Vec<PlannedAck>, Vec<PlannedAck>, usize) {
    let mut to_emit = Vec::new();
    let mut deferred_acks = Vec::new();
    let mut acks_collapsed = 0;

    match policy {
        AckPolicy::None => {
            acks_collapsed = pending_acks.len();
        }
        AckPolicy::All => {
            for item in &pending_other {
                if matches!(
                    item.kind,
                    QueuedAck::ImmediateNak | QueuedAck::DelayedNak(_) | QueuedAck::Progress
                ) {
                    unsettled.insert(item.stream_sequence);
                }
            }
            for item in &pending_acks {
                unsettled.remove(&item.stream_sequence);
            }

            let barrier = match (unsettled.first().copied(), lowest_unacked_in_flight) {
                (Some(a), Some(b)) => Some(a.min(b)),
                (a, b) => a.or(b),
            };

            pending_acks.sort_by_key(|a| a.stream_sequence);
            let mut eligible = Vec::new();
            for item in pending_acks {
                if barrier.is_some_and(|b| item.stream_sequence >= b) {
                    deferred_acks.push(item);
                } else {
                    eligible.push(item);
                }
            }

            if ordered_single_worker {
                if let Some(last) = eligible.pop() {
                    acks_collapsed = eligible.len();
                    to_emit.push(last);
                }
            } else {
                to_emit.extend(eligible);
            }
        }
        _ => {
            to_emit.extend(pending_acks);
        }
    }

    to_emit.extend(pending_other);
    (to_emit, deferred_acks, acks_collapsed)
}

/// Queued acknowledgements plus the cross-flush cumulative-ack barriers owned
/// by one [`super::AckBatcher`].
#[derive(Debug)]
pub(crate) struct AckLedger {
    policy: AckPolicy,
    ordered_single_worker: bool,
    pending_acks: Vec<PlannedAck>,
    pending_other: Vec<PlannedAck>,
    unsettled: BTreeSet<u64>,
}

impl AckLedger {
    pub(crate) fn new(policy: AckPolicy, ordered_single_worker: bool) -> Self {
        Self {
            policy,
            ordered_single_worker,
            pending_acks: Vec::new(),
            pending_other: Vec::new(),
            unsettled: BTreeSet::new(),
        }
    }

    pub(crate) fn policy(&self) -> AckPolicy {
        self.policy
    }

    pub(crate) fn ordered_single_worker(&self) -> bool {
        self.ordered_single_worker
    }

    pub(crate) fn pending_len(&self) -> usize {
        self.pending_acks.len() + self.pending_other.len()
    }

    #[cfg(test)]
    pub(crate) fn unsettled(&self) -> impl Iterator<Item = u64> + '_ {
        self.unsettled.iter().copied()
    }

    pub(crate) fn push(&mut self, item: PlannedAck) {
        if item.kind == QueuedAck::Ack {
            self.pending_acks.push(item);
        } else {
            self.pending_other.push(item);
        }
    }

    pub(crate) fn record_sent_nak(&mut self, stream_sequence: u64) {
        if self.policy == AckPolicy::All {
            self.unsettled.insert(stream_sequence);
        }
    }

    pub(crate) fn record_terminated(&mut self, stream_sequence: u64) {
        self.unsettled.remove(&stream_sequence);
    }

    /// Drains the queue into the wire writes to emit now, retaining deferred
    /// `+ACK`s for a later flush. Returns `(to_emit, acks_collapsed)`.
    pub(crate) fn take_plan(
        &mut self,
        lowest_unacked_in_flight: Option<u64>,
    ) -> (Vec<PlannedAck>, usize) {
        let pending_acks = std::mem::take(&mut self.pending_acks);
        let pending_other = std::mem::take(&mut self.pending_other);
        let (to_emit, deferred, collapsed) = plan_flush(
            pending_acks,
            pending_other,
            self.policy,
            self.ordered_single_worker,
            lowest_unacked_in_flight,
            &mut self.unsettled,
        );
        self.pending_acks = deferred;
        (to_emit, collapsed)
    }
}
