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

const BIND_RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// Tracks fenced ordered block leases owned by one worker thread.
pub(super) struct LeaseManager {
    owner_id: String,
    bucket: String,
    ttl: Duration,
    renew_interval: Duration,
    assigned_blocks: Vec<u16>,
    client: Option<KvBlockLeaseClient>,
    held: HashMap<u16, BlockLease>,
    fencing: FencingGuard,
    last_renew: Instant,
    last_bind_attempt: Option<Instant>,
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
        Self {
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
        }
    }

    /// Assigned ordered block IDs owned by this worker.
    pub(super) fn assigned_blocks(&self) -> &[u16] {
        &self.assigned_blocks
    }

    /// Returns `true` when explicit ordered blocks are assigned to this worker.
    pub(super) fn has_assigned_blocks(&self) -> bool {
        !self.assigned_blocks.is_empty()
    }

    /// Returns `true` when the worker holds a valid, unexpired lease for `block_id`.
    pub(super) fn holds_block(&self, block_id: u16) -> bool {
        let now_ms = unix_now_ms();
        self.held
            .get(&block_id)
            .is_some_and(|lease| !lease.is_expired_at(now_ms))
    }

    /// Returns `true` when this worker exclusively holds every assigned block lease.
    pub(super) fn holds_all_assigned(&self) -> bool {
        if self.assigned_blocks.is_empty() {
            return true;
        }
        let now_ms = unix_now_ms();
        self.assigned_blocks.iter().all(|id| {
            self.held
                .get(id)
                .is_some_and(|lease| !lease.is_expired_at(now_ms))
        })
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
                if self.has_assigned_blocks() {
                    warn!(bucket = %self.bucket, error = %err, "block lease KV bucket unavailable");
                } else {
                    debug!(bucket = %self.bucket, error = %err, "block lease KV bucket not present");
                }
                false
            }
        }
    }

    /// Ensures every assigned ordered block lease is acquired and fenced.
    ///
    /// Returns `true` when no blocks are assigned or every assigned block is held.
    pub(super) async fn ensure_assigned(&mut self, js: &Context, metrics: &WorkerMetrics) -> bool {
        if self.assigned_blocks.is_empty() {
            let _ = self.ensure_bound(js).await;
            self.publish_metric(metrics);
            return true;
        }
        if !self.ensure_bound(js).await {
            self.publish_metric(metrics);
            return false;
        }
        let now_ms = unix_now_ms();
        let blocks = self.assigned_blocks.clone();
        for block_id in blocks {
            if self
                .held
                .get(&block_id)
                .is_some_and(|l| !l.is_expired_at(now_ms))
            {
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
                        warn!(block_id, error = %err, "acquired lease failed fencing check");
                        let _ = client.release_handoff(&lease).await;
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
                    warn!(block_id, error = %err, "block lease acquire failed");
                    self.held.remove(&block_id);
                }
            }
        }
        self.publish_metric(metrics);
        self.holds_all_assigned()
    }

    /// Acquires a single block lease for an ordered binding if the KV bucket is bound.
    pub(super) async fn ensure_block(
        &mut self,
        js: &Context,
        block_id: u16,
        metrics: &WorkerMetrics,
    ) -> bool {
        if self.holds_block(block_id) {
            return true;
        }
        if !self.ensure_bound(js).await {
            return false;
        }
        let Some(client) = self.client.as_ref() else {
            return false;
        };
        let ok = match client.acquire(block_id).await {
            Ok(lease) => {
                if self
                    .fencing
                    .check_and_advance(block_id, lease.fencing_token)
                    .is_ok()
                {
                    self.held.insert(block_id, lease);
                    true
                } else {
                    let _ = client.release_handoff(&lease).await;
                    self.held.remove(&block_id);
                    false
                }
            }
            Err(err) => {
                debug!(block_id, error = %err, "binding block lease unavailable");
                self.held.remove(&block_id);
                false
            }
        };
        self.publish_metric(metrics);
        ok
    }

    /// Renews all held leases when `renew_interval` has elapsed; unbinds
    /// block-leased sessions if ownership is lost or fenced.
    pub(super) async fn renew_due(
        &mut self,
        bindings: &mut [BindingState],
        metrics: &WorkerMetrics,
    ) {
        if self.held.is_empty() || self.last_renew.elapsed() < self.renew_interval {
            return;
        }
        self.last_renew = Instant::now();
        let Some(client) = self.client.as_ref() else {
            return;
        };
        let snapshot: Vec<(u16, BlockLease)> =
            self.held.iter().map(|(&id, l)| (id, l.clone())).collect();
        let mut lost = Vec::new();
        for (block_id, lease) in snapshot {
            match client.renew(&lease).await {
                Ok(renewed) => {
                    if let Err(err) = self
                        .fencing
                        .check_and_advance(block_id, renewed.fencing_token)
                    {
                        warn!(block_id, error = %err, "renewed lease failed fencing check");
                        lost.push(block_id);
                    } else {
                        self.held.insert(block_id, renewed);
                    }
                }
                Err(err) => {
                    warn!(block_id, error = %err, "block lease renew failed; revoking ownership");
                    lost.push(block_id);
                }
            }
        }
        if !lost.is_empty() {
            let now = Instant::now();
            for block_id in &lost {
                self.held.remove(block_id);
            }
            for state in bindings.iter_mut() {
                if state.binding.block_leased
                    && state.lease_block_id.is_some_and(|id| lost.contains(&id))
                {
                    warn!(
                        consumer = %state.durable,
                        block_id = ?state.lease_block_id,
                        "unbinding ordered consumer after losing block lease"
                    );
                    state.unbind(now);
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
    ) {
        let Some(client) = self.client.as_ref() else {
            self.held.clear();
            self.publish_metric(metrics);
            return;
        };
        let leases: Vec<BlockLease> = self.held.drain().map(|(_, l)| l).collect();
        for lease in leases {
            let fut = client.release_handoff(&lease);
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
}
