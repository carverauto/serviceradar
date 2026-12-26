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

//! Flushing coalesced batches to the store.
//!
//! A batch is acknowledged only after it is stored. Overload and transient
//! failures keep the batch and retry it with a growing pause, without limit;
//! overload also halves the table's load concurrency, and the pause grows by
//! the same factor. A data rejection splits the batch by source message
//! until the failing messages are isolated; those are dead-lettered and the
//! rest is stored.

use std::collections::HashSet;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use bytes::Bytes;
use serviceradar_starrocks_load::{AdaptiveAdmission, LoadErrorClass};
use serviceradar_telemetry_proto::FlushNotification;
use tracing::warn;

use super::dlq::DlqTarget;
use super::{CoreWorker, Io};
use crate::coalescer::{BisectionPlan, MessageBatchTracker, TableBuffer};
use crate::worker::health::unix_now_ns;
use crate::worker::nats::prost_encode_bytes;
use crate::worker::store::{StoreFailure, TableStore};

/// Capped exponential pause between retries of the same body.
#[derive(Debug, Clone, Copy)]
pub(super) struct Backoff {
    initial: Duration,
    max: Duration,
}

impl Backoff {
    pub(super) fn new(initial: Duration, max: Duration) -> Self {
        Self {
            initial,
            max: max.max(initial),
        }
    }

    pub(super) fn delay(&self, attempt: u32) -> Duration {
        let factor = 1u32.checked_shl(attempt.min(16)).unwrap_or(u32::MAX);
        self.initial.saturating_mul(factor).min(self.max)
    }
}

/// Result of a fully classified batch.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct BatchOutcome {
    pub(super) stored_rows: u64,
    /// Contribution indices whose rows are stored.
    pub(super) healthy: Vec<usize>,
    /// Contribution indices the store rejected, with the store's reason.
    pub(super) poison: Vec<(usize, String)>,
}

/// A batch taken from its coalescer and not yet fully stored.
pub(super) struct PendingLoad {
    pub(super) batch: TableBuffer,
    plan: BisectionPlan,
    outcome: BatchOutcome,
    attempt: u32,
    pub(super) next_attempt_at: Instant,
}

impl PendingLoad {
    pub(super) fn new(batch: TableBuffer, now: Instant) -> Self {
        let plan = BisectionPlan::new(batch.contributions.len());
        Self {
            batch,
            plan,
            outcome: BatchOutcome::default(),
            attempt: 0,
            next_attempt_at: now,
        }
    }
}

pub(super) enum Step {
    Done(BatchOutcome),
    RetryAt(Instant),
}

/// Loads sub-ranges until the batch is classified or a retryable failure
/// sets the next attempt time. Never acknowledges anything itself.
pub(super) async fn advance<S: TableStore>(
    store: &mut S,
    load: &mut PendingLoad,
    admission: &mut AdaptiveAdmission,
    admission_max: usize,
    backoff: Backoff,
) -> Step {
    while let Some(range) = load.plan.next_range() {
        let batch = &load.batch;
        let body = Bytes::from(batch.materialize_range(range));
        let rows: usize = batch.contributions[range.start..range.end]
            .iter()
            .map(|c| c.row_count)
            .sum();
        admission.try_acquire();
        match store.store(batch.table, body, rows).await {
            Ok(written) => {
                admission.release_success(true);
                load.plan.record_ok(range);
                load.outcome.stored_rows += written;
                load.attempt = 0;
            }
            Err(StoreFailure::Data(reason)) => {
                admission.release_error(LoadErrorClass::DataError);
                if range.len() == 1 {
                    load.outcome.poison.push((range.start, reason));
                }
                load.plan.record_data_rejected(range);
            }
            Err(failure) => {
                admission.release_error(failure.class());
                load.plan.record_retryable(range);
                let mut delay = backoff.delay(load.attempt);
                if failure.class() == LoadErrorClass::Overload {
                    let shrink = (admission_max / admission.current_limit().max(1)).max(1);
                    delay = delay.saturating_mul(shrink as u32).min(backoff.max * 4);
                }
                load.attempt = load.attempt.saturating_add(1);
                if load.attempt.is_power_of_two() {
                    warn!(
                        table = batch.table.starrocks_table_name(),
                        attempt = load.attempt,
                        retry_in = ?delay,
                        error = failure.message(),
                        "store failed; keeping the batch and retrying"
                    );
                }
                load.next_attempt_at = Instant::now() + delay;
                return Step::RetryAt(load.next_attempt_at);
            }
        }
    }
    load.outcome.healthy = std::mem::take(&mut load.plan.healthy_indices);
    Step::Done(std::mem::take(&mut load.outcome))
}

/// Completes the table load of every stored contribution and returns the
/// distinct poison messages to dead-letter.
pub(super) fn apply_outcome(
    tracker: &mut MessageBatchTracker,
    batch: &TableBuffer,
    outcome: &BatchOutcome,
) -> Vec<(u32, String)> {
    for &i in &outcome.healthy {
        tracker.complete_table_load(batch.contributions[i].msg_idx);
    }
    let mut seen = HashSet::new();
    outcome
        .poison
        .iter()
        .map(|(i, reason)| (batch.contributions[*i].msg_idx, reason.clone()))
        .filter(|(msg_idx, _)| seen.insert(*msg_idx))
        .collect()
}

impl CoreWorker {
    /// Takes every due batch (all non-empty ones when `force`), advances due
    /// loads, and acknowledges what became ack-ready.
    pub(super) async fn flush_due(&mut self, io: &mut Io, force: bool) {
        let now = Instant::now();
        for (idx, coalescer) in self.coalescers.iter_mut().enumerate() {
            if coalescer.is_empty() {
                continue;
            }
            if (force || coalescer.should_flush(now, &self.flush_settings[idx]))
                && let Some(batch) = coalescer.take_batch()
            {
                self.pending_loads.push_back(PendingLoad::new(batch, now));
            }
        }
        self.advance_loads(io).await;
        self.flush_acks(io).await;
    }

    pub(super) async fn advance_loads(&mut self, io: &mut Io) {
        let mut remaining = self.pending_loads.len();
        while remaining > 0 {
            remaining -= 1;
            let Some(mut load) = self.pending_loads.pop_front() else {
                break;
            };
            if load.next_attempt_at > Instant::now() {
                self.pending_loads.push_back(load);
                continue;
            }
            let t = load.batch.table.index();
            let step = advance(
                &mut io.store,
                &mut load,
                &mut self.admission[t],
                self.admission_max[t],
                self.backoff,
            )
            .await;
            match step {
                Step::RetryAt(at) => {
                    load.next_attempt_at = at;
                    self.pending_loads.push_back(load);
                }
                Step::Done(outcome) => self.finish_load(io, &load.batch, outcome).await,
            }
        }
    }

    async fn finish_load(&mut self, io: &mut Io, batch: &TableBuffer, outcome: BatchOutcome) {
        let poison = apply_outcome(&mut self.tracker, batch, &outcome);
        if outcome.stored_rows > 0 {
            self.metrics
                .rows_stored
                .fetch_add(outcome.stored_rows, Ordering::Relaxed);
            let table = batch.table.starrocks_table_name();
            let notification = FlushNotification {
                dataset: table.to_owned(),
                row_count: outcome.stored_rows,
                flushed_at_ns: unix_now_ns(),
                replica_id: self.config.replica_id.clone(),
                summary_json: String::new(),
            };
            let subject = serviceradar_telemetry_proto::notify_subject(table);
            let _ = io
                .client
                .publish(subject, prost_encode_bytes(&notification))
                .await;
        }
        self.metrics.batches_flushed.fetch_add(1, Ordering::Relaxed);
        for (msg_idx, reason) in poison {
            self.dead_letter(io, msg_idx, DlqTarget::Telemetry, "store_rejected", &reason)
                .await;
        }
    }
}

#[cfg(test)]
mod tests;
