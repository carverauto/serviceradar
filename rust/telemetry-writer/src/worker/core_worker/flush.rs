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

//! Bounded concurrent flushing of coalesced batches to the store.
//!
//! A batch is acknowledged only after it is stored. Loads run concurrently on
//! the worker's `LocalSet` gated by `AdaptiveAdmission::try_acquire()` so a
//! slow load on one table never blocks other tables or `+WPI` progress
//! heartbeats. Overload and transient failures keep the batch and retry with
//! a growing pause; a data rejection splits the batch by source message until
//! the failing messages are isolated and dead-lettered.

use std::collections::HashSet;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use serviceradar_starrocks_load::{AdaptiveAdmission, LoadErrorClass};
use serviceradar_telemetry_proto::FlushNotification;
use tokio::task::JoinHandle;
use tracing::warn;

use super::dlq::DlqTarget;
use super::{CoreWorker, Io};
use crate::coalescer::{BisectionPlan, BisectionRange, MessageBatchTracker, TableBuffer};
use crate::tables::DatasetId;
use crate::worker::health::unix_now_ns;
use crate::worker::store::StoreFailure;
#[cfg(test)]
use crate::worker::store::TableStore;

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
    by_source: [Option<(DatasetId, u64)>; DatasetId::Default as usize + 1],
    /// Contribution indices whose rows are stored.
    pub(super) healthy: Vec<usize>,
    /// Contribution indices the store rejected, with the store's reason.
    pub(super) poison: Vec<(usize, String)>,
}

/// A batch taken from its coalescer and not yet fully stored.
pub(super) struct PendingLoad {
    pub(super) batch: TableBuffer,
    pub(super) plan: BisectionPlan,
    pub(super) outcome: BatchOutcome,
    pub(super) attempt: u32,
    pub(super) next_attempt_at: Instant,
}

impl PendingLoad {
    fn next_range(&mut self) -> Option<BisectionRange> {
        let mut range = self.plan.next_range()?;
        if self.batch.format == crate::arena::SinkFormat::CnpgBinaryCopy {
            let rows = &self.batch.contributions[range.start..range.end];
            if let Some(offset) = rows.iter().position(|c| c.dataset != rows[0].dataset) {
                let start = range.start + offset;
                self.plan.prepend(BisectionRange { start, end: range.end });
                range.end = start;
            }
        }
        Some(range)
    }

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

/// One in-flight store load spawned onto the worker's `LocalSet`.
pub(super) struct InFlightLoad {
    pending: PendingLoad,
    range: BisectionRange,
    handle: JoinHandle<Result<u64, StoreFailure>>,
}

#[cfg(test)]
pub(super) enum Step {
    Done(BatchOutcome),
    #[allow(dead_code)]
    RetryAt(Instant),
}

/// Loads sub-ranges until the batch is classified or a retryable failure
/// sets the next attempt time. Never acknowledges anything itself.
#[cfg(test)]
pub(super) async fn advance<S: TableStore>(
    store: &mut S,
    load: &mut PendingLoad,
    admission: &mut AdaptiveAdmission,
    admission_max: usize,
    backoff: Backoff,
) -> Step {
    while !load.plan.is_complete() {
        if !admission.try_acquire() {
            load.next_attempt_at = Instant::now() + Duration::from_millis(5);
            return Step::RetryAt(load.next_attempt_at);
        }
        let Some(range) = load.next_range() else {
            admission.release_success(false);
            break;
        };
        let body = load.batch.materialize_range_bytes(range);
        let rows: usize = load.batch.contributions[range.start..range.end]
            .iter()
            .map(|c| c.row_count)
            .sum();
        let res = store.store(load.batch.table, body, rows).await;
        if let Some(retry_at) =
            apply_attempt_result(load, range, res, admission, admission_max, backoff)
        {
            return Step::RetryAt(retry_at);
        }
    }
    load.outcome.healthy = std::mem::take(&mut load.plan.healthy_indices);
    Step::Done(std::mem::take(&mut load.outcome))
}

fn apply_attempt_result(
    load: &mut PendingLoad,
    range: BisectionRange,
    result: Result<u64, StoreFailure>,
    admission: &mut AdaptiveAdmission,
    admission_max: usize,
    backoff: Backoff,
) -> Option<Instant> {
    match result {
        Ok(written) => {
            admission.release_success(true);
            load.plan.record_ok(range);
            load.outcome.stored_rows += written;
            let mut remaining = written;
            for c in &load.batch.contributions[range.start..range.end] {
                if remaining == 0 {
                    break;
                }
                let count = remaining.min(c.row_count as u64);
                load.outcome.by_source[c.dataset as usize].get_or_insert((c.dataset, 0)).1 += count;
                remaining -= count;
            }
            load.attempt = 0;
            None
        }
        Err(StoreFailure::Data(reason)) => {
            admission.release_error(LoadErrorClass::DataError);
            if range.len() == 1 {
                load.outcome.poison.push((range.start, reason));
            }
            load.plan.record_data_rejected(range);
            None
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
                    table = load.batch.table.starrocks_table_name(),
                    attempt = load.attempt,
                    retry_in = ?delay,
                    error = failure.message(),
                    "store failed; keeping the batch and retrying"
                );
            }
            load.next_attempt_at = Instant::now() + delay;
            Some(load.next_attempt_at)
        }
    }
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
    /// Takes every due batch (all non-empty ones when `force`), reaps finished
    /// loads, spawns newly due loads up to `admission.try_acquire()`, and flushes acks.
    pub(super) async fn flush_due(&mut self, io: &mut Io, force: bool) {
        self.flush_due_with_deadline(io, force, None).await;
    }

    pub(super) async fn flush_due_with_deadline(
        &mut self,
        io: &mut Io,
        force: bool,
        deadline: Option<Instant>,
    ) {
        let now = Instant::now();
        for (idx, coalescer) in self.coalescers.iter_mut().enumerate() {
            if coalescer.is_empty() {
                continue;
            }
            if (force || coalescer.should_flush(now, &self.flush_settings[idx]))
                && let Some(batch) = coalescer.take_batch()
            {
                self.buffered_sources[idx].clear();
                self.pending_loads.push_back(PendingLoad::new(batch, now));
            }
        }
        self.advance_loads_with_deadline(io, deadline).await;
        self.flush_acks_with_deadline(io, deadline).await;
    }

    /// Non-blocking load advancement: reaps completed spawned loads and starts
    /// due pending loads without awaiting slow HTTP/DB calls on the worker loop.
    pub(super) async fn advance_loads_with_deadline(
        &mut self,
        io: &mut Io,
        deadline: Option<Instant>,
    ) {
        let deadline = self.lease_deadline(deadline);
        self.reap_finished_loads(io, deadline).await;

        let now = Instant::now();
        if deadline.is_some_and(|d| now >= d) {
            return;
        }
        let mut remaining = self.pending_loads.len();
        while remaining > 0 {
            remaining -= 1;
            let Some(mut load) = self.pending_loads.pop_front() else {
                break;
            };
            if load.plan.is_complete() {
                load.outcome.healthy = std::mem::take(&mut load.plan.healthy_indices);
                let outcome = std::mem::take(&mut load.outcome);
                self.finish_load(io, &load.batch, outcome, deadline);
                continue;
            }
            if load.next_attempt_at > now {
                self.pending_loads.push_back(load);
                continue;
            }
            let t = load.batch.table.index();
            if !self.admission[t].try_acquire() {
                self.pending_loads.push_back(load);
                continue;
            }
            let Some(range) = load.next_range() else {
                self.admission[t].release_success(false);
                load.outcome.healthy = std::mem::take(&mut load.plan.healthy_indices);
                let outcome = std::mem::take(&mut load.outcome);
                self.finish_load(io, &load.batch, outcome, deadline);
                continue;
            };
            let table = load.batch.table;
            let body = load.batch.materialize_range_bytes(range);
            let rows: usize = load.batch.contributions[range.start..range.end]
                .iter()
                .map(|c| c.row_count)
                .sum();
            let store = io.store.clone();
            let handle = tokio::task::spawn_local(async move {
                let fut = store.store(table, body, rows);
                match deadline {
                    Some(d) => match tokio::time::timeout_at(d.into(), fut).await {
                        Ok(res) => res,
                        Err(_) => Err(StoreFailure::Transient(
                            "store load timed out at shutdown deadline".to_owned(),
                        )),
                    },
                    None => fut.await,
                }
            });
            self.in_flight_loads.push(InFlightLoad {
                pending: load,
                range,
                handle,
            });
        }
    }

    async fn reap_finished_loads(&mut self, io: &mut Io, deadline: Option<Instant>) {
        let mut idx = 0;
        while idx < self.in_flight_loads.len() {
            if !self.in_flight_loads[idx].handle.is_finished() {
                idx += 1;
                continue;
            }
            let mut active = self.in_flight_loads.swap_remove(idx);
            let res = match active.handle.await {
                Ok(res) => res,
                Err(err) => Err(StoreFailure::Transient(format!(
                    "spawned store load failed: {err}"
                ))),
            };
            let t = active.pending.batch.table.index();
            let _ = apply_attempt_result(
                &mut active.pending,
                active.range,
                res,
                &mut self.admission[t],
                self.admission_max[t],
                self.backoff,
            );
            if active.pending.plan.is_complete() {
                active.pending.outcome.healthy =
                    std::mem::take(&mut active.pending.plan.healthy_indices);
                let outcome = std::mem::take(&mut active.pending.outcome);
                self.finish_load(io, &active.pending.batch, outcome, deadline);
            } else {
                self.pending_loads.push_back(active.pending);
            }
        }
    }

    /// Cancels all still-running spawned loads once the shutdown store deadline expires.
    pub(super) fn abort_in_flight_loads(&mut self) {
        for active in self.in_flight_loads.drain(..) {
            active.handle.abort();
            let t = active.pending.batch.table.index();
            self.admission[t].release_success(false);
        }
    }

    fn finish_load(
        &mut self,
        io: &mut Io,
        batch: &TableBuffer,
        outcome: BatchOutcome,
        deadline: Option<Instant>,
    ) {
        let poison = apply_outcome(&mut self.tracker, batch, &outcome);
        let now = Instant::now();
        let mut seen_healthy = HashSet::new();
        for &i in &outcome.healthy {
            let msg_idx = batch.contributions[i].msg_idx;
            if !seen_healthy.insert(msg_idx) {
                continue;
            }
            let all_loads_committed = self
                .tracker
                .get(msg_idx)
                .is_some_and(|s| s.sealed && !s.dead_lettered && s.pending_table_loads == 0);
            if all_loads_committed {
                self.pending_pubs.release_deferred_publications(msg_idx, now);
            }
        }
        if !poison.is_empty() {
            for (msg_idx, _) in &poison {
                self.pending_pubs.cancel_message(*msg_idx);
            }
        }
        if let Some(summary_json) = notification_summary(batch, &outcome) {
            {
                let mut counts = self.metrics.per_dataset_rows.lock().unwrap();
                for (dataset, rows) in outcome.by_source.into_iter().flatten() {
                    *counts.entry(dataset.as_str().to_owned()).or_default() += rows;
                }
            }
            self.metrics
                .rows_stored
                .fetch_add(outcome.stored_rows, Ordering::Relaxed);
            let table = batch.table.starrocks_table_name();
            let notification = FlushNotification {
                dataset: table.to_owned(),
                row_count: outcome.stored_rows,
                flushed_at_ns: unix_now_ns(),
                replica_id: self.config.replica_id.clone(),
                summary_json,
            };
            self.notify(io, &notification);
        }
        self.metrics.batches_flushed.fetch_add(1, Ordering::Relaxed);
        for (msg_idx, reason) in poison {
            if deadline.is_some_and(|d| Instant::now() >= d) {
                return;
            }
            self.dead_letter(msg_idx, DlqTarget::Telemetry, "store_rejected", &reason);
        }
    }
}

#[cfg(test)]
mod tests;

fn notification_summary(batch: &TableBuffer, outcome: &BatchOutcome) -> Option<String> {
    if outcome.stored_rows == 0 {
        return None;
    }
    let healthy_rows: u64 = outcome.healthy.iter()
        .map(|&i| batch.contributions[i].row_count as u64)
        .sum();
    if outcome.stored_rows != healthy_rows {
        return Some(String::new());
    }
    let ids = (!outcome.poison.is_empty()).then(|| {
        outcome.healthy.iter().map(|&i| batch.contributions[i].msg_idx).collect()
    });
    Some(batch.summary.to_json(outcome.stored_rows, ids.as_ref()))
}
