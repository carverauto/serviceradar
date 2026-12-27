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

//! Per-worker fenced block lease lifecycle (`telemetry_block_leases`, design D4).
//!
//! Wraps [`KvBlockLeaseClient`] and [`FencingGuard`] to acquire, periodically
//! renew, fence, and hand off ordered block leases on shutdown.

use std::collections::HashMap;

mod balance;

use std::sync::atomic::Ordering;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use async_nats::jetstream::Context;
use jetstream_pull::{
    BlockLease, BlockLeaseClient, FencingGuard, KvBlockLeaseClient, LeaseConfig, PullError,
};
use tracing::{debug, info, warn};

use super::pull::BindingState;
use crate::worker::WriterConfig;
use crate::worker::health::WorkerMetrics;

pub(super) async fn maintain(
    stop: &mut tokio::sync::watch::Receiver<bool>,
    work: impl std::future::Future<Output = ()>,
) -> bool {
    tokio::select! {
        biased;
        _ = stop.wait_for(|requested| *requested) => false,
        _ = work => true,
    }
}

impl super::CoreWorker {
    pub(super) fn discard_batches(&mut self) {
        for (batch, sources) in self.coalescers.iter_mut().zip(&mut self.buffered_sources) {
            batch.clear_reuse();
            sources.clear();
        }
    }

    pub(super) async fn reset_pending(&mut self, io: &mut super::Io) {
        self.metrics.clear_bindings();
        self.stop_pulls();
        self.abort_in_flight_loads();
        self.pending_loads.clear();
        self.pending_pubs.abort_in_flight();
        self.outputs.clear();
        self.pending_pubs = super::PendingPublishQueue::new(self.publish_backoff_max);
        self.dlq_tasks = tokio::task::JoinSet::new();
        self.notifications = tokio::task::JoinSet::new();
        self.pending_dlqs.clear();
        self.discard_batches();
        let deadline = Instant::now() + self.config.shutdown_drain_timeout;
        let mut stop = self.shutdown_rx.clone();
        if !maintain(&mut stop, async { let _ = self.hand_back_remaining_with_deadline(io, deadline).await; }).await {
            return;
        }
        for state in &mut self.bindings {
            state.unbind(Instant::now());
        }
    }
}

const BIND_RETRY_INTERVAL: Duration = Duration::from_secs(2);
const ACQUIRE_RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// Tracks fenced ordered block leases owned by one worker thread.
pub(super) struct LeaseManager {
    owner_id: String,
    replica: String,
    mask: u128,
    draining: Vec<u16>,
    bucket: String,
    ttl: Duration,
    renew_interval: Duration,
    assigned_blocks: Vec<u16>,
    client: Option<KvBlockLeaseClient>,
    pub(super) held: HashMap<u16, BlockLease>,
    fencing: FencingGuard,
    last_renew: Instant,
    last_bind_attempt: Option<Instant>,
    last_acquire_attempt: Option<Instant>,
    acquisition_ok: bool,
}

impl LeaseManager {
    pub(super) fn new(worker_id: usize, config: &WriterConfig) -> Self {
        let worker_count = config.worker_count.max(1);
        let mut assigned_blocks: Vec<u16> = config
            .ordered_block_ids
            .iter()
            .copied()
            .filter(|&id| (id as usize) % worker_count == worker_id)
            .collect();
        assigned_blocks.sort_unstable();
        assigned_blocks.dedup();
        let mask = config.ordered_block_ids.iter().fold(0u128, |bits, &id| bits | (1u128 << id));
        Self {
            replica: hex::encode(config.replica_id.as_bytes()),
            mask,
            draining: Vec::new(),
            owner_id: format!("{}:core-{worker_id}", config.replica_id),
            bucket: config.lease_bucket.clone(),
            ttl: config.lease_ttl,
            renew_interval: config.lease_renew_interval,
            assigned_blocks,
            client: None,
            held: HashMap::new(),
            fencing: FencingGuard::new(),
            last_renew: Instant::now(),
            last_bind_attempt: None,
            last_acquire_attempt: None,
            acquisition_ok: false,
        }
    }

    /// Assigned ordered block IDs owned by this worker.
    pub(super) fn assigned_blocks(&self) -> &[u16] {
        &self.assigned_blocks
    }

    /// Returns `true` when the worker holds a valid, unexpired lease for `block_id`.
    pub(super) fn holds_block(&self, block_id: u16) -> bool {
        let now_ms = unix_now_ms();
        self.held
            .get(&block_id)
            .is_some_and(|lease| !lease.is_expired_at(now_ms))
    }

    /// Drops any expired leases and unbinds their ordered consumers immediately.
    pub(super) fn prune_expired(&mut self, bindings: &mut [BindingState], metrics: &WorkerMetrics) {
        let now_ms = unix_now_ms();
        let expired: Vec<u16> = self
            .held
            .iter()
            .filter_map(|(&id, lease)| lease.is_expired_at(now_ms).then_some(id))
            .collect();
        if expired.is_empty() {
            return;
        }
        let now = Instant::now();
        revoke_blocks(&mut self.held, &expired, bindings, now);
        self.publish_metric(metrics);
    }

    pub(super) fn has_draining_blocks(&self) -> bool {
        !self.draining.is_empty()
    }

    pub(super) fn generation_size(&self) -> usize {
        self.held.len()
    }

    pub(super) fn maintenance_wait(&self) -> Duration {
        if self.held.is_empty() { return ACQUIRE_RETRY_INTERVAL.min(self.renew_interval); }
        self.renew_interval.saturating_sub(self.last_renew.elapsed())
            .min(self.remaining().unwrap_or(self.renew_interval))
    }

    pub(super) fn remaining(&self) -> Option<Duration> {
        let now = unix_now_ms();
        self.held.values().map(|lease| {
            Duration::from_millis(lease.expires_at_unix_ms.saturating_sub(now))
        }).min()
    }

    /// Number of currently held unexpired leases.
    pub(super) fn active_count(&self) -> u64 {
        let now_ms = unix_now_ms();
        self.held
            .values()
            .filter(|lease| !lease.is_expired_at(now_ms))
            .count() as u64
    }

    /// Verifies that `observed_token` does not regress behind any seen fence
    /// token for `block_id` and matches our held lease (when held).
    #[cfg(test)]
    pub(super) fn verify_fence(&mut self, block_id: u16, observed_token: u64) -> bool {
        if let Some(lease) = self.held.get(&block_id)
            && lease.verify_fence(observed_token).is_err()
        {
            return false;
        }
        self.fencing
            .check_and_advance(block_id, observed_token)
            .is_ok()
    }

    fn publish_metric(&self, metrics: &WorkerMetrics) {
        metrics
            .active_leases
            .store(self.active_count(), Ordering::Release);
    }

    async fn ensure_bound(&mut self, js: &Context) -> bool {
        if self.client.is_some() {
            return true;
        }
        let due = self
            .last_bind_attempt
            .is_none_or(|t| t.elapsed() >= BIND_RETRY_INTERVAL);
        if !due {
            return false;
        }
        self.last_bind_attempt = Some(Instant::now());
        let cfg = LeaseConfig {
            bucket: self.bucket.clone(),
            owner_id: self.owner_id.clone(),
            ttl: self.ttl,
            renew_interval: self.renew_interval,
        };
        match KvBlockLeaseClient::bind(js, cfg).await {
            Ok(client) => {
                info!(bucket = %self.bucket, owner = %self.owner_id, "bound block lease KV bucket");
                self.client = Some(client);
                true
            }
            Err(err) => {
                if !self.assigned_blocks.is_empty() {
                    warn!(bucket = %self.bucket, error = %err, "block lease KV bucket unavailable");
                } else {
                    debug!(bucket = %self.bucket, error = %err, "block lease KV bucket not present");
                }
                false
            }
        }
    }

    /// Rate-limited attempt to acquire any unheld assigned ordered block leases.
    ///
    /// Never stalls the worker when another replica owns a block: contention
    /// simply leaves that block unheld so only the lease owner binds its durable.
    pub(super) async fn ensure_assigned(&mut self, js: &Context, metrics: &WorkerMetrics) -> bool {
        if self.assigned_blocks.is_empty() {
            self.publish_metric(metrics);
            return true;
        }
        let due = self
            .last_acquire_attempt
            .is_none_or(|t| t.elapsed() >= ACQUIRE_RETRY_INTERVAL.min(self.renew_interval));
        if !due {
            self.publish_metric(metrics);
            return self.acquisition_ok;
        }
        if !self.ensure_bound(js).await {
            self.publish_metric(metrics);
            return false;
        }
        self.acquisition_ok = true;
        self.last_acquire_attempt = Some(Instant::now());
        let Some(client) = &self.client else { return false };
        let active = match client.active_replicas(&self.replica, self.mask).await {
            Ok(active) => active,
            Err(err) => {
                warn!(error = %err, "lease membership refresh failed");
                self.acquisition_ok = false;
                return false;
            }
        };
        let blocks = self.balance(&active);
        for block_id in blocks {
            if self.held.contains_key(&block_id) {
                continue;
            }
            let Some(client) = self.client.as_ref() else {
                break;
            };
            match client.acquire(block_id).await {
                Ok(lease) => {
                    if let Err(err) = self
                        .fencing
                        .check_and_advance(block_id, lease.fencing_token)
                    {
                        self.acquisition_ok = false;
                        warn!(block_id, error = %err, "acquired lease failed fencing check");
                        self.held.remove(&block_id);
                        continue;
                    }
                    info!(
                        block_id,
                        owner = %lease.owner_id,
                        token = lease.fencing_token,
                        "acquired block lease"
                    );
                    self.held.insert(block_id, lease);
                }
                Err(PullError::LeaseContended { holder, .. }) => {
                    debug!(block_id, ?holder, "block lease contended; retrying");
                    self.held.remove(&block_id);
                }
                Err(err) => {
                    self.acquisition_ok = false;
                    warn!(block_id, error = %err, "block lease acquire failed");
                    self.held.remove(&block_id);
                }
            }
        }
        self.publish_metric(metrics);
        self.acquisition_ok
    }

    /// Renews all held leases when `renew_interval` has elapsed; unbinds
    /// block-leased sessions immediately if ownership is lost, expired, or fenced.
    pub(super) async fn renew_due(
        &mut self,
        bindings: &mut [BindingState],
        metrics: &WorkerMetrics,
    ) {
        self.prune_expired(bindings, metrics);
        if self.held.is_empty() || self.last_renew.elapsed() < self.renew_interval {
            return;
        }
        self.last_renew = Instant::now();
        let Some(client) = self.client.as_ref() else {
            return;
        };
        let snapshot: Vec<(u16, BlockLease)> =
            self.held.iter().map(|(&id, l)| (id, l.clone())).collect();
        for (block_id, lease) in snapshot {
            match client.renew(&lease).await {
                Ok(renewed) => {
                    if let Err(err) = self
                        .fencing
                        .check_and_advance(block_id, renewed.fencing_token)
                    {
                        warn!(block_id, error = %err, "renewed lease failed fencing check");
                        revoke_blocks(&mut self.held, &[block_id], bindings, Instant::now());
                    } else {
                        self.held.insert(block_id, renewed);
                    }
                }
                Err(err) => {
                    warn!(block_id, error = %err, "block lease renew failed; revoking ownership");
                    revoke_blocks(&mut self.held, &[block_id], bindings, Instant::now());
                }
            }
        }
        self.publish_metric(metrics);
    }

    /// Releases every held lease via planned handoff before `deadline`.
    pub(super) async fn release_all_with_deadline(
        &mut self,
        deadline: Instant,
        metrics: &WorkerMetrics,
        mut returned: HashMap<u16, jetstream_pull::lease::ReturnedDeliveries>,
    ) {
        let Some(client) = self.client.as_ref() else {
            self.held.clear();
            self.publish_metric(metrics);
            return;
        };
        let leases: Vec<BlockLease> = self.held.drain().map(|(_, l)| l).collect();
        for lease in leases {
            if Instant::now() >= deadline { break; }
            let fut = client.release_handoff(&lease, returned.remove(&lease.block_id).unwrap_or_default());
            match tokio::time::timeout_at(deadline.into(), fut).await {
                Ok(Ok(())) => {
                    info!(
                        block_id = lease.block_id,
                        token = lease.fencing_token,
                        "released block lease handoff"
                    );
                }
                Ok(Err(err)) => {
                    warn!(block_id = lease.block_id, error = %err, "block lease handoff failed");
                }
                Err(_) => {
                    warn!(
                        block_id = lease.block_id,
                        "block lease handoff timed out during shutdown"
                    );
                    break;
                }
            }
        }
        self.publish_metric(metrics);
    }
}

/// Removes `lost` block IDs from `held` and immediately unbinds every matching
/// ordered consumer binding.
pub(super) fn revoke_blocks(
    held: &mut HashMap<u16, BlockLease>,
    lost: &[u16],
    bindings: &mut [BindingState],
    now: Instant,
) {
    for block_id in lost {
        held.remove(block_id);
    }
    for state in bindings.iter_mut() {
        if state.binding.block_leased && state.lease_block_id.is_some_and(|id| lost.contains(&id)) {
            warn!(
                consumer = %state.durable,
                block_id = ?state.lease_block_id,
                "unbinding ordered consumer after losing block lease"
            );
            state.unbind(now);
        }
    }
}

#[inline]
fn unix_now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_millis() as u64
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tables::DatasetId;
    use crate::worker::routing::BINDINGS;

    #[test]
    fn lease_manager_partitions_blocks_and_enforces_monotonic_fences() {
        let mut cfg = WriterConfig::default_with_nats("nats://127.0.0.1:4222");
        cfg.worker_count = 2;
        cfg.ordered_block_ids = vec![0, 1, 2, 3];
        let mut w0 = LeaseManager::new(0, &cfg);
        let w1 = LeaseManager::new(1, &cfg);
        assert_eq!(w0.assigned_blocks(), &[0, 2]);
        assert_eq!(w1.assigned_blocks(), &[1, 3]);
        assert!(w0.verify_fence(0, 10));
        assert!(!w0.verify_fence(0, 9));
        assert!(w0.verify_fence(0, 11));
    }

    #[test]
    fn revoke_blocks_removes_lease_and_clears_only_matching_ordered_bindings() {
        let logs = *BINDINGS
            .iter()
            .find(|b| b.dataset == DatasetId::Logs)
            .expect("LOGS binding");
        let b0 = BindingState::new(
            logs,
            "serviceradar-event-writer-logs-b000".to_owned(),
            Some(0),
        );
        let b2 = BindingState::new(
            logs,
            "serviceradar-event-writer-logs-b002".to_owned(),
            Some(2),
        );
        let mut bindings = vec![b0, b2];
        let mut held = HashMap::new();
        held.insert(
            0,
            BlockLease {
                block_id: 0,
                owner_id: "tw-0:core-0".to_owned(),
                fencing_token: 3,
                revision: 3,
                returned: Default::default(),
                expires_at_unix_ms: u64::MAX,
            },
        );
        held.insert(
            2,
            BlockLease {
                block_id: 2,
                owner_id: "tw-0:core-0".to_owned(),
                fencing_token: 4,
                revision: 4,
                returned: Default::default(),
                expires_at_unix_ms: u64::MAX,
            },
        );
        revoke_blocks(&mut held, &[0], &mut bindings, Instant::now());
        assert!(!held.contains_key(&0));
        assert!(held.contains_key(&2));
        assert!(bindings[0].session.is_none());
    }
}
