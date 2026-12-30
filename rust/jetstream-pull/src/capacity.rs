//! Pure sans-I/O pull capacity accounting, partial-pull settlement (#7812),
//! and in-flight `+WPI` lease tracking (D4).

use std::collections::HashMap;
use std::time::{Duration, Instant};

use async_nats::Subject;

use crate::ack::AckHandle;
use crate::{PullError, Result};

/// Reason an active pull request was settled and its remaining capacity freed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PullSettlementReason {
    /// All requested messages were delivered.
    BatchComplete,
    /// The requested byte budget was filled before message count completed.
    ByteBudgetExhausted,
    /// Server sent `408 Timeout` ending the pull request.
    ServerTimeout,
    /// Server sent `404 No Messages` ending the pull request.
    ServerNoMessages,
    /// Server sent `409` ending the pull request (e.g., max waiting or paused).
    ServerTerminated(String),
    /// Server sent `409 Message Size Exceeds MaxBytes`: the next message is
    /// larger than the pull's byte budget, so repeating the same pull cannot
    /// make progress.
    MessageSizeExceedsMaxBytes,
    /// Local deadline elapsed before server status arrived.
    Expired,
    /// Server stopped sending idle heartbeats for the active pull.
    MissedHeartbeat,
    /// Caller cancelled or shut down the pull explicitly.
    Cancelled,
}

/// Outcome recorded when an active pull settles.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PullSettlement {
    pub reason: PullSettlementReason,
    pub requested_messages: usize,
    pub received_messages: usize,
    pub released_messages: usize,
    pub requested_bytes: usize,
    pub received_bytes: usize,
    pub released_bytes: usize,
}

/// Metadata for the single pull request currently open on a [`crate::PullSession`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActivePull {
    pub requested_messages: usize,
    pub requested_bytes: usize,
    pub remaining_messages: usize,
    pub remaining_bytes: usize,
    pub received_messages: usize,
    pub received_bytes: usize,
    pub deadline: Instant,
    pub last_activity: Instant,
    pub heartbeat_timeout: Duration,
}

/// Client-side grace buffer added to the server pull `expires` duration so a
/// pull is not unsubscribed a round-trip before NATS delivers a final message
/// or `408 Request Timeout`.
pub(crate) const EXPIRY_GRACE: Duration = Duration::from_millis(500);

/// Pure sans-I/O tracker for in-flight message/byte budgets and active pull
/// settlement. Guarantees no capacity is ever stranded after a partial pull (#7812).
#[derive(Debug, Clone)]
pub struct PullCapacity {
    max_messages: usize,
    max_bytes: usize,
    in_flight_messages: usize,
    in_flight_bytes: usize,
    active_pull: Option<ActivePull>,
    oversize_floor: Option<usize>,
}

/// Decision for a prospective pull after a `409 Message Size Exceeds MaxBytes`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OversizeGate {
    /// No oversize message is pending, or the pull now asks for more bytes.
    Proceed,
    /// The pull would ask for no more bytes than the one already refused; wait
    /// for in-flight capacity to be released.
    WaitForCapacity,
    /// Even the largest pull this session may issue is too small.
    Exceeded { max_bytes: usize },
}

impl PullCapacity {
    /// Creates a new capacity tracker bounded by `max_messages` and `max_bytes`.
    pub fn new(max_messages: usize, max_bytes: usize) -> Self {
        Self {
            max_messages,
            max_bytes,
            in_flight_messages: 0,
            in_flight_bytes: 0,
            active_pull: None,
            oversize_floor: None,
        }
    }

    pub(crate) fn set_limits(&mut self, messages: usize, bytes: usize) {
        self.max_messages = messages;
        self.max_bytes = bytes;
    }

    /// Maximum configured message budget.
    pub fn max_messages(&self) -> usize {
        self.max_messages
    }

    /// Maximum configured byte budget.
    pub fn max_bytes(&self) -> usize {
        self.max_bytes
    }

    /// Messages currently held by the caller waiting to be settled.
    pub fn in_flight_messages(&self) -> usize {
        self.in_flight_messages
    }

    /// Bytes currently held by the caller waiting to be settled.
    pub fn in_flight_bytes(&self) -> usize {
        self.in_flight_bytes
    }

    /// Free message slots not held in flight or reserved by an active pull.
    pub fn free_messages(&self) -> usize {
        let reserved = self
            .active_pull
            .as_ref()
            .map_or(0, |p| p.remaining_messages);
        self.max_messages
            .saturating_sub(self.in_flight_messages)
            .saturating_sub(reserved)
    }

    /// Free byte slots not held in flight or reserved by an active pull.
    pub fn free_bytes(&self) -> usize {
        let reserved = self.active_pull.as_ref().map_or(0, |p| p.remaining_bytes);
        self.max_bytes
            .saturating_sub(self.in_flight_bytes)
            .saturating_sub(reserved)
    }

    /// Returns `true` while a pull request is currently open.
    pub fn has_active_pull(&self) -> bool {
        self.active_pull.is_some()
    }

    /// Returns a snapshot of the active pull, if any.
    pub fn active_pull(&self) -> Option<&ActivePull> {
        self.active_pull.as_ref()
    }

    /// Reserves capacity for a newly issued pull request.
    pub fn begin_pull(
        &mut self,
        requested_messages: usize,
        requested_bytes: usize,
        expires: Duration,
        idle_heartbeat: Duration,
        now: Instant,
    ) -> Result<()> {
        if self.active_pull.is_some() {
            return Err(PullError::PullProtocol(
                "cannot issue a new pull while an active pull is unsettled".to_string(),
            ));
        }
        let heartbeat_timeout = if idle_heartbeat.is_zero() {
            Duration::ZERO
        } else {
            idle_heartbeat
                .saturating_mul(2)
                .saturating_add(Duration::from_millis(250))
        };
        self.active_pull = Some(ActivePull {
            requested_messages,
            requested_bytes,
            remaining_messages: requested_messages,
            remaining_bytes: requested_bytes,
            received_messages: 0,
            received_bytes: 0,
            deadline: now + expires.saturating_add(EXPIRY_GRACE),
            last_activity: now,
            heartbeat_timeout,
        });
        Ok(())
    }

    /// Accounts for one delivered message, moving it from pull reservation to
    /// in-flight budget. Automatically settles the pull if its message count
    /// or byte budget is now exhausted.
    pub fn record_message(&mut self, msg_bytes: usize, now: Instant) -> Option<PullSettlement> {
        self.oversize_floor = None;
        self.in_flight_messages = self.in_flight_messages.saturating_add(1);
        self.in_flight_bytes = self.in_flight_bytes.saturating_add(msg_bytes);

        let reason = if let Some(active) = self.active_pull.as_mut() {
            active.remaining_messages = active.remaining_messages.saturating_sub(1);
            active.remaining_bytes = active.remaining_bytes.saturating_sub(msg_bytes);
            active.received_messages = active.received_messages.saturating_add(1);
            active.received_bytes = active.received_bytes.saturating_add(msg_bytes);
            active.last_activity = now;

            if active.remaining_messages == 0 {
                Some(PullSettlementReason::BatchComplete)
            } else if active.remaining_bytes == 0 {
                Some(PullSettlementReason::ByteBudgetExhausted)
            } else {
                None
            }
        } else {
            None
        };

        reason.and_then(|r| self.settle_active_pull(r))
    }

    /// Records that the server refused a pull of `requested_bytes` because its
    /// next message is larger. Later pulls must ask for strictly more bytes.
    pub fn record_oversize(&mut self, requested_bytes: usize) {
        self.oversize_floor = Some(
            self.oversize_floor
                .map_or(requested_bytes, |floor| floor.max(requested_bytes)),
        );
    }

    /// Largest pull byte budget the server has refused since the last
    /// delivered message, if any.
    pub fn oversize_floor(&self) -> Option<usize> {
        self.oversize_floor
    }

    pub(crate) fn oversize_gate(&self, pull_bytes: usize, achievable_bytes: usize) -> OversizeGate {
        let Some(floor) = self.oversize_floor else {
            return OversizeGate::Proceed;
        };
        if achievable_bytes <= floor {
            OversizeGate::Exceeded {
                max_bytes: achievable_bytes,
            }
        } else if pull_bytes <= floor {
            OversizeGate::WaitForCapacity
        } else {
            OversizeGate::Proceed
        }
    }

    /// Refreshes the idle-heartbeat activity timestamp on the active pull.
    pub fn record_heartbeat(&mut self, now: Instant) {
        if let Some(active) = self.active_pull.as_mut() {
            active.last_activity = now;
        }
    }

    /// Releases capacity previously accounted as in-flight once a message has
    /// been acknowledged, negatively acknowledged, or terminated.
    pub fn release_in_flight(&mut self, msg_bytes: usize) {
        self.in_flight_messages = self.in_flight_messages.saturating_sub(1);
        self.in_flight_bytes = self.in_flight_bytes.saturating_sub(msg_bytes);
    }

    /// Returns the next expiry or heartbeat timeout instant for the active pull.
    pub fn next_timeout(&self) -> Option<(Instant, PullSettlementReason)> {
        let active = self.active_pull.as_ref()?;
        if active.heartbeat_timeout.is_zero() {
            return Some((active.deadline, PullSettlementReason::Expired));
        }
        let hb_deadline = active.last_activity + active.heartbeat_timeout;
        if hb_deadline < active.deadline {
            Some((hb_deadline, PullSettlementReason::MissedHeartbeat))
        } else {
            Some((active.deadline, PullSettlementReason::Expired))
        }
    }

    /// Checks whether the active pull has exceeded its deadline or missed its
    /// idle heartbeat.
    pub fn check_timeout(&mut self, now: Instant) -> Option<PullSettlement> {
        let (timeout_at, reason) = self.next_timeout()?;
        if now >= timeout_at {
            self.settle_active_pull(reason)
        } else {
            None
        }
    }

    /// Settles the active pull immediately, releasing all unconsumed message
    /// and byte reservations back to [`Self::free_messages`] / [`Self::free_bytes`].
    pub fn settle_active_pull(&mut self, reason: PullSettlementReason) -> Option<PullSettlement> {
        let active = self.active_pull.take()?;
        if active.received_messages == 0
            && self.oversize_floor.is_some_and(|floor| active.requested_bytes >= floor)
            && matches!(
                reason,
                PullSettlementReason::Expired
                    | PullSettlementReason::ServerTimeout
                    | PullSettlementReason::ServerNoMessages
            )
        {
            self.oversize_floor = None;
        }
        Some(PullSettlement {
            reason,
            requested_messages: active.requested_messages,
            received_messages: active.received_messages,
            released_messages: active.remaining_messages,
            requested_bytes: active.requested_bytes,
            received_bytes: active.received_bytes,
            released_bytes: active.remaining_bytes,
        })
    }
}

/// Removes one delivery from `in_flight` and releases its in-flight capacity.
/// Returns `false`, releasing nothing, when the delivery is not tracked.
pub(crate) fn settle_delivery(
    in_flight: &mut InFlightTracker,
    capacity: &mut PullCapacity,
    consumer_sequence: u64,
) -> bool {
    match in_flight.remove(consumer_sequence) {
        Some(entry) => {
            capacity.release_in_flight(entry.byte_len);
            true
        }
        None => false,
    }
}

/// One leased message tracked for periodic `+WPI` progress heartbeats.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InFlightEntry {
    pub reply: Subject,
    pub stream_sequence: u64,
    pub consumer_sequence: u64,
    pub delivered: i64,
    pub byte_len: usize,
    pub received_at: Instant,
    pub last_progress_at: Instant,
}

/// Tracks leased messages awaiting settlement so short `ack_wait` does not
/// cause premature redelivery while a flush or store outage is ongoing (D4).
///
/// Entries are keyed by `consumer_sequence`, which is unique per delivery, so
/// a redelivery of the same stream sequence is tracked separately and
/// settling either delivery twice is a no-op.
#[derive(Debug, Default)]
pub struct InFlightTracker {
    entries: HashMap<u64, InFlightEntry>,
}

impl InFlightTracker {
    /// Creates an empty tracker.
    pub fn new() -> Self {
        Self::default()
    }

    /// Records a newly received message handle as in flight.
    pub fn insert(&mut self, handle: &AckHandle, now: Instant) {
        self.entries.insert(
            handle.consumer_sequence,
            InFlightEntry {
                reply: handle.reply.clone(),
                stream_sequence: handle.stream_sequence,
                consumer_sequence: handle.consumer_sequence,
                delivered: handle.delivered,
                byte_len: handle.byte_len,
                received_at: now,
                last_progress_at: now,
            },
        );
    }

    /// Removes a settled delivery by its consumer sequence. Returns `None`
    /// when the delivery is not (or no longer) tracked.
    pub fn remove(&mut self, consumer_sequence: u64) -> Option<InFlightEntry> {
        self.entries.remove(&consumer_sequence)
    }

    /// Number of currently tracked in-flight messages.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Returns `true` when no messages are tracked as in flight.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Lowest `stream_sequence` among all currently held messages.
    ///
    /// Passed to [`crate::AckBatcher::flush_with_in_flight`] so cumulative
    /// `+ACK` (which the server applies by stream sequence) never advances
    /// past a held message.
    pub fn lowest_stream_sequence(&self) -> Option<u64> {
        self.entries.values().map(|e| e.stream_sequence).min()
    }

    pub fn next_heartbeat(&self, interval: Duration) -> Option<Instant> {
        self.entries.values().map(|entry| entry.last_progress_at + interval).min()
    }

    /// Returns `(reply, stream_sequence, consumer_sequence)` for every entry
    /// whose last confirmed progress heartbeat is at least `interval` old.
    ///
    /// Does not modify the tracker; call [`Self::mark_progress_sent`] once the
    /// `+WPI` frames have actually been flushed.
    pub fn due_heartbeats(&self, now: Instant, interval: Duration) -> Vec<(Subject, u64, u64)> {
        self.entries
            .values()
            .filter(|entry| now.saturating_duration_since(entry.last_progress_at) >= interval)
            .map(|entry| {
                (
                    entry.reply.clone(),
                    entry.stream_sequence,
                    entry.consumer_sequence,
                )
            })
            .collect()
    }

    /// Records a successfully flushed `+WPI` at `now` for the given deliveries.
    pub fn mark_progress_sent(
        &mut self,
        consumer_sequences: impl IntoIterator<Item = u64>,
        now: Instant,
    ) {
        for consumer_sequence in consumer_sequences {
            if let Some(entry) = self.entries.get_mut(&consumer_sequence) {
                entry.last_progress_at = now;
            }
        }
    }

}
