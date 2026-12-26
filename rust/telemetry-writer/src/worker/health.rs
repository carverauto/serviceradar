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

//! Lock-free snapshot epoch, cutover gate, per-worker counters, and replica
//! health/metrics payloads.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use snapshot_client::{SnapshotHealth, SnapshotRegistry};
use tracing::{debug, info};


/// Atomic version epoch bumped whenever any snapshot slot updates.
///
/// Workers read `current_epoch()` once per pulled batch (`Acquire`) instead of
/// taking locks on the per-record hot path.
#[derive(Debug, Default)]
pub struct SnapshotEpochs {
    global_epoch: AtomicU64,
}

impl SnapshotEpochs {
    pub const fn new() -> Self {
        Self {
            global_epoch: AtomicU64::new(0),
        }
    }

    #[inline]
    pub fn current(&self) -> u64 {
        self.global_epoch.load(Ordering::Acquire)
    }

    #[inline]
    pub fn bump(&self) -> u64 {
        self.global_epoch.fetch_add(1, Ordering::AcqRel) + 1
    }
}

/// Cutover marker gate preventing alert-feeding / ordered streams from being
/// pulled until `scale-alert-evaluation-pipeline` writes its marker (design D14).
#[derive(Debug)]
pub struct CutoverGate {
    required: bool,
    open: AtomicBool,
}

impl CutoverGate {
    pub fn new(required: bool) -> Self {
        Self {
            required,
            open: AtomicBool::new(!required),
        }
    }

    #[inline]
    pub fn is_open(&self) -> bool {
        !self.required || self.open.load(Ordering::Acquire)
    }

    #[inline]
    pub fn mark_open(&self) {
        self.open.store(true, Ordering::Release);
    }

    /// Checks JetStream KV for the cutover marker key once.
    pub async fn probe_kv(
        &self,
        js: &async_nats::jetstream::Context,
        bucket: &str,
        key: &str,
    ) -> bool {
        if self.is_open() {
            return true;
        }
        match js.get_key_value(bucket).await {
            Ok(kv) => match kv.get(key).await {
                Ok(Some(bytes)) if !bytes.is_empty() => {
                    info!(
                        bucket,
                        key, "cutover marker detected; opening alert-feeding streams"
                    );
                    self.mark_open();
                    true
                }
                Ok(_) => false,
                Err(err) => {
                    debug!(bucket, key, error = %err, "cutover marker lookup pending");
                    false
                }
            },
            Err(err) => {
                debug!(bucket, error = %err, "cutover marker KV bucket not yet available");
                false
            }
        }
    }
}

/// Atomic per-worker counters read lock-free by the health/metrics publisher.
#[derive(Debug, Default)]
pub struct WorkerMetrics {
    pub ready: AtomicBool,
    pub consumer_lag: std::sync::Mutex<BTreeMap<String, (std::time::Instant, u64)>>,
    pub per_dataset_rows: std::sync::Mutex<BTreeMap<String, u64>>,
    pub unstored: std::sync::Mutex<BTreeMap<String, u64>>,
    pub rows_stored: AtomicU64,
    pub batches_flushed: AtomicU64,
    pub messages_acked: AtomicU64,
    pub messages_naked: AtomicU64,
    pub quarantined: AtomicU64,
    pub dead_letters: AtomicU64,
    pub state_inputs_deduped: AtomicU64,
    pub state_inputs_published: AtomicU64,
    pub candidates_published: AtomicU64,
    pub leaf_source_messages: AtomicU64,
    pub active_leases: AtomicU64,
    pub last_snapshot_epoch: AtomicU64,
}

impl WorkerMetrics {
    pub fn snapshot(&self, worker_id: usize) -> WorkerHealthSnapshot {
        WorkerHealthSnapshot {
            worker_id,
            ready: self.ready.load(Ordering::Acquire),
            rows_stored: self.rows_stored.load(Ordering::Relaxed),
            batches_flushed: self.batches_flushed.load(Ordering::Relaxed),
            messages_acked: self.messages_acked.load(Ordering::Relaxed),
            messages_naked: self.messages_naked.load(Ordering::Relaxed),
            quarantined: self.quarantined.load(Ordering::Relaxed),
            dead_letters: self.dead_letters.load(Ordering::Relaxed),
            state_inputs_deduped: self.state_inputs_deduped.load(Ordering::Relaxed),
            state_inputs_published: self.state_inputs_published.load(Ordering::Relaxed),
            candidates_published: self.candidates_published.load(Ordering::Relaxed),
            leaf_source_messages: self.leaf_source_messages.load(Ordering::Relaxed),
            active_leases: self.active_leases.load(Ordering::Relaxed),
            last_snapshot_epoch: self.last_snapshot_epoch.load(Ordering::Relaxed),
        }
    }
}

/// Serializable per-worker health record.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkerHealthSnapshot {
    pub worker_id: usize,
    pub ready: bool,
    pub rows_stored: u64,
    pub batches_flushed: u64,
    pub messages_acked: u64,
    pub messages_naked: u64,
    pub quarantined: u64,
    pub dead_letters: u64,
    pub state_inputs_deduped: u64,
    pub state_inputs_published: u64,
    pub candidates_published: u64,
    pub leaf_source_messages: u64,
    pub active_leases: u64,
    pub last_snapshot_epoch: u64,
}

/// Counters summed across every worker of the replica.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct AggregateCounters {
    pub workers: usize,
    pub ready_workers: usize,
    pub rows_stored: u64,
    pub batches_flushed: u64,
    pub messages_acked: u64,
    pub messages_naked: u64,
    pub quarantined: u64,
    pub dead_letters: u64,
    pub state_inputs_deduped: u64,
    pub state_inputs_published: u64,
    pub candidates_published: u64,
    pub leaf_source_messages: u64,
    pub active_leases: u64,
}

/// Sums per-worker snapshots into replica totals.
pub fn aggregate(snapshots: &[WorkerHealthSnapshot]) -> AggregateCounters {
    snapshots
        .iter()
        .fold(AggregateCounters::default(), |mut acc, w| {
            acc.workers += 1;
            acc.ready_workers += usize::from(w.ready);
            acc.rows_stored += w.rows_stored;
            acc.batches_flushed += w.batches_flushed;
            acc.messages_acked += w.messages_acked;
            acc.messages_naked += w.messages_naked;
            acc.quarantined += w.quarantined;
            acc.dead_letters += w.dead_letters;
            acc.state_inputs_deduped += w.state_inputs_deduped;
            acc.state_inputs_published += w.state_inputs_published;
            acc.candidates_published += w.candidates_published;
            acc.leaf_source_messages += w.leaf_source_messages;
            acc.active_leases += w.active_leases;
            acc
        })
}

/// Replica-wide liveness/readiness state shared with the HTTP probe listener.
pub struct HealthProbeState {
    pub replica_id: String,
    pub workers: Vec<Arc<WorkerMetrics>>,
    pub snapshots: Arc<SnapshotRegistry>,
    pub cutover_gate: Arc<CutoverGate>,
    pub shutting_down: AtomicBool,
}

impl HealthProbeState {
    /// Returns `true` when not shutting down and every worker reports ready.
    pub fn is_ready(&self) -> bool {
        if self.shutting_down.load(Ordering::Acquire) {
            return false;
        }
        !self.workers.is_empty() && self.workers.iter().all(|w| w.ready.load(Ordering::Acquire))
    }

    /// Per-worker counter snapshots.
    pub fn worker_snapshots(&self) -> Vec<WorkerHealthSnapshot> {
        self.workers
            .iter()
            .enumerate()
            .map(|(i, m)| m.snapshot(i))
            .collect()
    }

    /// Counters summed across all workers.
    pub fn totals(&self) -> AggregateCounters {
        aggregate(&self.worker_snapshots())
    }

    /// Builds a JSON-serializable replica health report including snapshot versions/ages.
    pub fn report(&self) -> ReplicaHealthReport {
        let now_ms = unix_now_ms();
        let workers = self.worker_snapshots();
        let snapshot_health: Vec<SnapshotHealth> = self.snapshots.health_report();
        let leaf_source_messages: u64 = workers.iter().map(|w| w.leaf_source_messages).sum();
        let mut consumer_lag = BTreeMap::new();
        let mut per_dataset_rows = BTreeMap::new();
        let mut unstored = BTreeMap::new();
        for worker in &self.workers {
            for (key, lag) in worker.consumer_lag.lock().unwrap().iter() {
                consumer_lag.entry(key.clone()).and_modify(|v: &mut (std::time::Instant, u64)| {
                    if lag.0 > v.0 { *v = *lag; }
                }).or_insert(*lag);
            }
            for (source, totals) in [
                (&worker.per_dataset_rows, &mut per_dataset_rows),
                (&worker.unstored, &mut unstored),
            ] {
                for (key, value) in source.lock().unwrap().iter() {
                    *totals.entry(key.clone()).or_insert(0u64) += *value;
                }
            }
        }
        ReplicaHealthReport {
            required_streams: Vec::new(),
            consumer_lag: consumer_lag.into_iter().map(|(key, (_, n))| (key, n)).collect(),
            per_dataset_rows,
            unstored,
            replica_id: self.replica_id.clone(),
            ready: self.is_ready(),
            cutover_open: self.cutover_gate.is_open(),
            shutting_down: self.shutting_down.load(Ordering::Acquire),
            reported_at_unix_ms: now_ms,
            leaf_source_messages,
            workers,
            snapshots: snapshot_health,
        }
    }
}

/// JSON payload published on replica health heartbeats and served on `/readyz`.
#[derive(Debug, Clone, Serialize)]
pub struct ReplicaHealthReport {
    pub required_streams: Vec<String>,
    pub consumer_lag: BTreeMap<String, u64>,
    pub per_dataset_rows: BTreeMap<String, u64>,
    pub unstored: BTreeMap<String, u64>,
    pub replica_id: String,
    pub ready: bool,
    pub cutover_open: bool,
    pub shutting_down: bool,
    pub reported_at_unix_ms: u64,
    pub leaf_source_messages: u64,
    pub workers: Vec<WorkerHealthSnapshot>,
    pub snapshots: Vec<SnapshotHealth>,
}

/// Warehouse load health payload published on `metrics.event_writer.warehouse`.
#[derive(Debug, Clone, Serialize)]
pub struct WarehouseMetricsPayload {
    pub replica_id: String,
    pub backend: &'static str,
    pub rows_stored: u64,
    pub batches_flushed: u64,
    pub quarantined: u64,
    pub dead_letters: u64,
    pub leaf_source_messages: u64,
    pub reported_at_unix_ms: u64,
    pub per_dataset_rows: BTreeMap<String, u64>,
}

#[inline]
pub(super) fn unix_now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_millis() as u64
}

#[inline]
pub(super) fn unix_now_ns() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_nanos()
        .min(i64::MAX as u128) as i64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aggregate_sums_every_worker_not_just_the_first() {
        let workers: Vec<Arc<WorkerMetrics>> =
            (0..3).map(|_| Arc::new(WorkerMetrics::default())).collect();
        for (i, w) in workers.iter().enumerate() {
            let n = i as u64 + 1;
            w.rows_stored.store(10 * n, Ordering::Relaxed);
            w.messages_acked.store(n, Ordering::Relaxed);
            w.quarantined.store(n, Ordering::Relaxed);
            w.dead_letters.store(n, Ordering::Relaxed);
        }
        workers[2].ready.store(true, Ordering::Release);
        let snaps: Vec<_> = workers
            .iter()
            .enumerate()
            .map(|(i, m)| m.snapshot(i))
            .collect();
        let totals = aggregate(&snaps);
        assert_eq!(totals.workers, 3);
        assert_eq!(totals.ready_workers, 1);
        assert_eq!(totals.rows_stored, 60);
        assert_eq!(totals.messages_acked, 6);
        assert_eq!(totals.quarantined, 6);
        assert_eq!(totals.dead_letters, 6);
    }

    #[test]
    fn replica_requires_all_workers_and_reports_freshest_shared_lag() {
        let metrics = Arc::new(WorkerMetrics::default());
        metrics.ready.store(true, Ordering::Release);
        let mut state = HealthProbeState {
            replica_id: "tw-test-0".to_owned(),
            workers: vec![metrics],
            snapshots: Arc::new(SnapshotRegistry::new()),
            cutover_gate: Arc::new(CutoverGate::new(false)),
            shutting_down: AtomicBool::new(false),
        };
        assert!(state.is_ready());
        let sibling = Arc::new(WorkerMetrics::default());
        state.workers.push(sibling.clone());
        assert!(!state.is_ready());
        sibling.ready.store(true, Ordering::Release);
        let now = std::time::Instant::now();
        state.workers[0].consumer_lag.lock().unwrap().insert("shared".into(), (now, 100));
        sibling.consumer_lag.lock().unwrap().insert("shared".into(), (now + std::time::Duration::from_secs(1), 0));
        assert_eq!(state.report().consumer_lag["shared"], 0);
        assert!(state.is_ready());
        state.shutting_down.store(true, Ordering::Release);
        assert!(!state.is_ready());
        assert!(!state.report().ready);
    }
}
