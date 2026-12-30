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

//! Pure binding state, per-block durable construction, eligibility rules, and
//! worker-wide pull budget accounting (R3, R9).

use std::time::{Duration, Instant};

use jetstream_pull::{AckHandle, BindOnlyConsumer, PullSession, PullSettlementReason};

use crate::tables::DatasetId;
use crate::worker::routing::{
    Binding, DEFAULT_CONSUMER_BASE, active_bindings, block_durable_name, durable_name,
};

const REBIND_INITIAL: Duration = Duration::from_millis(250);
const REBIND_MAX: Duration = Duration::from_secs(10);
const PULL_TERMINATED_BACKOFF_INITIAL: Duration = Duration::from_millis(250);
const PULL_TERMINATED_BACKOFF_MAX: Duration = Duration::from_secs(2);

pub(in crate::worker::core_worker) struct BindingState {
    pub(in crate::worker::core_worker) binding: Binding,
    pub(in crate::worker::core_worker) durable: String,
    pub(in crate::worker::core_worker) lease_block_id: Option<u16>,
    pub(in crate::worker::core_worker) consumer: Option<BindOnlyConsumer>,
    pub(in crate::worker::core_worker) session: Option<PullSession>,
    pub(in crate::worker::core_worker) pending_acks: Vec<AckHandle>,
    pub(super) bound_fence: Option<u64>,
    pub(super) recovered_fence: Option<u64>,
    pub(super) recovery_deadline: Option<Instant>,
    pub(super) next_bind_at: Instant,
    pub(super) bind_backoff: Duration,
    pub(super) held_usage: (usize, usize),
    pub(super) pending: (Instant, u64),
    pub(super) last_pull_delivered: bool,
    pub(in crate::worker::core_worker) next_pull_at: Option<Instant>,
    pub(super) pull_backoff: Duration,
}

impl BindingState {
    pub(in crate::worker::core_worker) fn new(
        binding: Binding,
        durable: String,
        lease_block_id: Option<u16>,
    ) -> Self {
        Self {
            binding,
            durable,
            lease_block_id,
            consumer: None,
            session: None,
            pending_acks: Vec::new(),
            bound_fence: None,
            recovered_fence: None,
            recovery_deadline: None,
            next_bind_at: Instant::now(),
            bind_backoff: REBIND_INITIAL,
            held_usage: (0, 0),
            pending: (Instant::now(), 0),
            last_pull_delivered: false,
            next_pull_at: None,
            pull_backoff: PULL_TERMINATED_BACKOFF_INITIAL,
        }
    }

    pub(super) fn is_busy(&self) -> bool {
        self.pending.1 > 0 || self.last_pull_delivered
    }

    pub(super) fn usage(&self, draining: bool) -> PullBudgetUsage {
        let mut usage = PullBudgetUsage {
            in_flight_messages: self.held_usage.0,
            in_flight_bytes: self.held_usage.1,
            ..Default::default()
        };
        if let Some(session) = &self.session {
            usage.reservation_shares = 1;
            if self.consumer.is_some() && !draining {
                if self.is_busy() {
                    usage.busy_shares = 1;
                }
                usage.reserve_for_large_pull(session.capacity(), false);
            }
            let (count, size) = session.buffered_usage();
            usage.in_flight_messages += count;
            usage.in_flight_bytes += size;
            if let Some(active) = session.capacity().active_pull() {
                usage.pending_pull_messages = active.remaining_messages;
                usage.pending_pull_bytes = active.remaining_bytes;
            }
        }
        usage
    }

    pub(super) fn observe_delivery(&mut self, pending: u64, now: Instant) {
        self.pending = (now, pending);
        self.last_pull_delivered = true;
        self.next_pull_at = None;
        self.pull_backoff = PULL_TERMINATED_BACKOFF_INITIAL;
    }

    pub(super) fn observe_idle(&mut self) {
        let Some(session) = &self.session else {
            return;
        };
        if session.capacity().has_active_pull() {
            return;
        }
        let Some(settlement) = session.last_settlement() else {
            return;
        };
        let reason = settlement.reason.clone();
        let received = settlement.received_messages;
        self.apply_settlement(&reason, received, Instant::now());
    }

    pub(super) fn apply_settlement(
        &mut self,
        reason: &PullSettlementReason,
        received_messages: usize,
        now: Instant,
    ) {
        use PullSettlementReason::{
            BatchComplete, ByteBudgetExhausted, Expired, ServerNoMessages, ServerTerminated,
            ServerTimeout,
        };
        match reason {
            BatchComplete | ByteBudgetExhausted => {
                self.next_pull_at = None;
                self.pull_backoff = PULL_TERMINATED_BACKOFF_INITIAL;
            }
            Expired | ServerNoMessages | ServerTimeout => {
                self.pending = (now, 0);
                self.last_pull_delivered = false;
                self.next_pull_at = None;
                self.pull_backoff = PULL_TERMINATED_BACKOFF_INITIAL;
            }
            ServerTerminated(desc) => {
                let delay = self.pull_backoff;
                self.next_pull_at = Some(now + delay);
                self.pull_backoff = (delay * 2).min(PULL_TERMINATED_BACKOFF_MAX);
                if received_messages == 0 {
                    self.last_pull_delivered = false;
                }
                tracing::debug!(
                    consumer = %self.durable,
                    description = %desc,
                    backoff_ms = delay.as_millis() as u64,
                    "pull terminated by broker; backing off"
                );
            }
            _ => {}
        }
    }

    pub(super) fn apply_lease_recovery(
        &mut self,
        session: &mut PullSession,
        lease: &jetstream_pull::BlockLease,
    ) {
        if self.bound_fence == Some(lease.fencing_token) {
            if self.recovered_fence == Some(lease.fencing_token) {
                session.clear_recovery();
            } else if let Some(deadline) = self.recovery_deadline {
                session.clamp_recovery_deadline(deadline);
            }
        } else {
            session.resume_handoff(&lease.returned);
            self.recovered_fence = None;
        }
        self.bound_fence = Some(lease.fencing_token);
        self.recovery_deadline = session.recovery_deadline();
        if self.recovery_deadline.is_none() {
            self.recovered_fence = Some(lease.fencing_token);
        }
    }

    pub(super) fn sync_recovery_state(&mut self) {
        let (Some(session), Some(fence)) = (&self.session, self.bound_fence) else {
            return;
        };
        if session.is_recovering() {
            self.recovered_fence = None;
            self.recovery_deadline = session.recovery_deadline();
        } else {
            self.recovered_fence = Some(fence);
            self.recovery_deadline = None;
        }
    }

    pub(super) fn drain_before_rebind(&mut self) {
        if let Some(session) = &mut self.session {
            session.settle_active_pull(PullSettlementReason::Cancelled);
        }
        self.consumer = None;
        self.last_pull_delivered = false;
        self.next_pull_at = None;
        self.pull_backoff = PULL_TERMINATED_BACKOFF_INITIAL;
        self.next_bind_at = Instant::now() + self.bind_backoff;
        self.bind_backoff = (self.bind_backoff * 2).min(REBIND_MAX);
    }

    pub(in crate::worker::core_worker) fn unbind(&mut self, now: Instant) {
        if let Some(session) = &mut self.session {
            session.settle_active_pull(PullSettlementReason::Cancelled);
            if session.buffered_usage().0 == 0 {
                self.session = None;
            }
        }
        if let Some(consumer) = self.consumer.as_mut() {
            consumer.mark_unbound();
        }
        self.last_pull_delivered = false;
        self.next_pull_at = None;
        self.pull_backoff = PULL_TERMINATED_BACKOFF_INITIAL;
        self.next_bind_at = now + self.bind_backoff;
        self.bind_backoff = (self.bind_backoff * 2).min(REBIND_MAX);
    }
}

/// Builds per-worker durable bindings for `active` datasets.
///
/// - Unordered streams produce one shared binding (`lease_block_id = None`).
/// - Sharded ordered streams (`EVENTS`, `LOGS`, `METRICS`) produce one binding
///   per assigned shard ID (`<base>-<consumer>-b<shard:03>`).
/// - Single-leased ordered streams produce one durable (`<base>-<consumer>`)
///   owned by block `0`.
///   If `assigned_blocks` is empty, no ordered bindings are created so an
///   unleased ordered durable is never bound.
pub(in crate::worker::core_worker) fn build_bindings(
    base: &str,
    active: &[DatasetId],
    assigned_blocks: &[u16],
) -> Vec<BindingState> {
    let mut out = Vec::new();
    for binding in active_bindings(active) {
        if binding.sharded_blocks {
            for &block_id in assigned_blocks {
                let durable = block_durable_name(DEFAULT_CONSUMER_BASE, binding.consumer, block_id);
                out.push(BindingState::new(binding, durable, Some(block_id)));
            }
        } else if binding.block_leased {
            if assigned_blocks.contains(&0) {
                let durable_base = if matches!(
                    binding.dataset,
                    DatasetId::EdgeRecord | DatasetId::EdgeRecordRecovery
                ) {
                    base
                } else {
                    DEFAULT_CONSUMER_BASE
                };
                let durable = durable_name(durable_base, binding.consumer);
                out.push(BindingState::new(binding, durable, Some(0)));
            }
        } else {
            let durable = durable_name(base, binding.consumer);
            out.push(BindingState::new(binding, durable, None));
            if binding.consumer == "NETFLOW_RAW" {
                for extra in crate::worker::routing::extra_flow_durables(base) {
                    out.push(BindingState::new(binding, extra, None));
                }
            }
        }
    }
    out
}

/// Worker-wide pull budget usage summed across all bindings.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(super) struct PullBudgetUsage {
    pub(super) reservation_shares: usize,
    pub(super) busy_shares: usize,
    pub(super) waiting_bindings: usize,
    pub(super) oversize: bool,
    pub(super) in_flight_messages: usize,
    pub(super) pending_pull_messages: usize,
    pub(super) in_flight_bytes: usize,
    pub(super) pending_pull_bytes: usize,
}

impl PullBudgetUsage {
    pub(super) fn reserve_for_large_pull(
        &mut self,
        capacity: &jetstream_pull::PullCapacity,
        current: bool,
    ) {
        if capacity.oversize_floor().is_some() && !capacity.has_active_pull() {
            self.waiting_bindings += 1;
            self.oversize |= current;
        }
    }

    pub(super) fn replace(&mut self, old: Self, new: Self) {
        self.reservation_shares =
            self.reservation_shares - old.reservation_shares + new.reservation_shares;
        self.busy_shares = self.busy_shares - old.busy_shares + new.busy_shares;
        self.waiting_bindings = self.waiting_bindings - old.waiting_bindings + new.waiting_bindings;
        self.in_flight_messages =
            self.in_flight_messages - old.in_flight_messages + new.in_flight_messages;
        self.in_flight_bytes = self.in_flight_bytes - old.in_flight_bytes + new.in_flight_bytes;
        self.pending_pull_messages =
            self.pending_pull_messages - old.pending_pull_messages + new.pending_pull_messages;
        self.pending_pull_bytes =
            self.pending_pull_bytes - old.pending_pull_bytes + new.pending_pull_bytes;
    }

    pub(super) fn total_messages(self) -> usize {
        self.in_flight_messages
            .saturating_add(self.pending_pull_messages)
    }

    pub(super) fn total_bytes(self) -> usize {
        self.in_flight_bytes.saturating_add(self.pending_pull_bytes)
    }
}

/// Divides the worker in-flight budget fairly across active backlogged bindings
/// (`pending > 0`) so one slow or heavily backlogged stream cannot monopolize
/// every worker permit and starve other ready streams. When only one binding is
/// busy (or an oversize pull is reserving capacity), it retains the full
/// per-binding cap.
pub(super) fn busy_pull_caps(
    worker_max_msgs: usize,
    worker_max_bytes: usize,
    usage: &mut PullBudgetUsage,
    max_msgs: usize,
    max_bytes: usize,
) -> (usize, usize) {
    let shares = if usage.oversize {
        1
    } else {
        usage.busy_shares.saturating_add(1)
    };
    usage.reservation_shares = shares;
    (
        max_msgs.min((worker_max_msgs / shares).max(1)),
        max_bytes.min((worker_max_bytes / shares).max(1)),
    )
}

/// Caps a long-poll wakeup probe on an idle binding (`pending == 0`) so hundreds
/// of idle block bindings never monopolize the worker's message or byte budget.
pub(super) fn idle_pull_caps(
    worker_max_bytes: usize,
    shares: usize,
    max_msgs: usize,
    max_bytes: usize,
) -> (usize, usize) {
    let half_share_bytes = (worker_max_bytes / (shares.max(1) * 2)).max(1);
    (
        max_msgs.min(1),
        max_bytes.min(half_share_bytes.min(64 * 1024)),
    )
}

/// Computes the `(messages, bytes)` grant a single binding may request without
/// exceeding either the worker-wide budget or its own per-binding limit.
pub(super) fn pull_grant_for_binding(
    worker_max_msgs: usize,
    worker_max_bytes: usize,
    worker_usage: PullBudgetUsage,
    binding_max_msgs: usize,
    binding_max_bytes: usize,
    binding_in_flight_msgs: usize,
    binding_in_flight_bytes: usize,
) -> (usize, usize) {
    if worker_usage.waiting_bindings > 0 && !worker_usage.oversize {
        return (0, 0);
    }
    let shares = if worker_usage.oversize {
        1
    } else {
        worker_usage.reservation_shares.max(1)
    };
    let worker_free_msgs = worker_max_msgs.saturating_sub(worker_usage.total_messages());
    let worker_free_bytes = worker_max_bytes.saturating_sub(worker_usage.total_bytes());
    let binding_free_msgs = binding_max_msgs.saturating_sub(binding_in_flight_msgs);
    let binding_free_bytes = binding_max_bytes.saturating_sub(binding_in_flight_bytes);
    (
        worker_free_msgs
            .min(binding_free_msgs)
            .min((worker_max_msgs / shares).max(1)),
        worker_free_bytes
            .min(binding_free_bytes)
            .min((worker_max_bytes / shares).max(1)),
    )
}

/// Returns `true` if `binding` is eligible to be bound/pulled given the current
/// cutover gate and held block leases.
pub(super) fn binding_is_eligible(
    binding: &BindingState,
    cutover_open: bool,
    holds_block: bool,
) -> bool {
    if binding.binding.dataset.is_alert_feeding() && !cutover_open {
        return false;
    }
    if binding.binding.block_leased {
        binding.lease_block_id.is_some() && holds_block
    } else {
        true
    }
}
