// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! 128-block fenced lease coordination built directly on `jetstream-pull`'s
//! bind-only [`KvBlockLeaseClient`] (`KV_anomaly_scorer_leases`).

use std::collections::HashMap;
use std::time::{Duration, Instant};

use async_nats::jetstream::Context;
use futures::StreamExt;
use jetstream_pull::lease::ReturnedDeliveries;
use jetstream_pull::{
    BlockLease, BlockLeaseClient, FencingGuard, KvBlockLeaseClient, LeaseConfig, PullError,
};
use serviceradar_telemetry_proto::partition::BLOCK_COUNT;
use tracing::{info, warn};

const BIND_RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// Deterministically assigns owned blocks across active replicas.
///
/// Mirrors `gnmi-collector` and `telemetry-writer` so every device block
/// (`000..=127`) maps to exactly one replica at equilibrium.
pub fn balance_blocks(
    assigned_blocks: &[u16],
    replica_hex: &str,
    active: &[(String, u128)],
) -> Vec<u16> {
    let mut desired = Vec::new();
    for &id in assigned_blocks {
        let bit = 1u128 << id;
        let mut eligible = active.iter().filter(|(_, mask)| mask & bit != 0);
        let group = active.iter().fold(u128::MAX, |bits, (_, mask)| {
            bits & if mask & bit != 0 { *mask } else { !mask }
        });
        if group == 0 {
            continue;
        }
        let eligible_count = eligible.clone().count();
        if eligible_count == 0 {
            continue;
        }
        let ordinal = (group & (bit - 1)).count_ones() as usize;
        let index = ordinal * eligible_count / group.count_ones() as usize;
        if eligible
            .nth(index)
            .is_some_and(|(owner, _)| owner == replica_hex)
        {
            desired.push(id);
        }
    }
    desired
}

/// Per-worker fenced 128-block lease coordinator backed by `jetstream-pull`.
pub struct ScorerLeaseManager {
    config: LeaseConfig,
    replica_hex: String,
    assigned_blocks: Vec<u16>,
    client: Option<KvBlockLeaseClient>,
    pub held: HashMap<u16, BlockLease>,
    pub draining: Vec<u16>,
    fencing: FencingGuard,
    last_renew: Instant,
    last_bind_attempt: Option<Instant>,
}

impl ScorerLeaseManager {
    pub fn new(
        worker_id: usize,
        worker_count: usize,
        replica_id: &str,
        bucket: &str,
        ttl: Duration,
        renew_interval: Duration,
    ) -> Self {
        let worker_count = worker_count.max(1);
        let assigned_blocks: Vec<u16> = (0..u16::from(BLOCK_COUNT))
            .filter(|&id| (id as usize) % worker_count == worker_id)
            .collect();
        let config = LeaseConfig {
            bucket: bucket.to_owned(),
            owner_id: format!("{replica_id}:worker-{worker_id}"),
            ttl,
            renew_interval,
        };
        Self {
            config,
            replica_hex: hex::encode(replica_id.as_bytes()),
            assigned_blocks,
            client: None,
            held: HashMap::new(),
            draining: Vec::new(),
            fencing: FencingGuard::new(),
            last_renew: Instant::now(),
            last_bind_attempt: None,
        }
    }

    pub fn assigned_blocks(&self) -> &[u16] {
        &self.assigned_blocks
    }

    pub fn holds_block(&self, block_id: u16) -> bool {
        self.held.contains_key(&block_id)
    }

    pub fn fencing_token(&self, block_id: u16) -> Option<u64> {
        self.held.get(&block_id).map(|lease| lease.fencing_token)
    }

    pub fn client(&self) -> Option<&KvBlockLeaseClient> {
        self.client.as_ref()
    }

    async fn ensure_bound(&mut self, js: &Context) -> bool {
        if self.client.is_some() {
            return true;
        }
        if self
            .last_bind_attempt
            .is_some_and(|t| t.elapsed() < BIND_RETRY_INTERVAL)
        {
            return false;
        }
        self.last_bind_attempt = Some(Instant::now());
        match KvBlockLeaseClient::bind(js, self.config.clone()).await {
            Ok(client) => {
                info!(
                    bucket = %self.config.bucket,
                    owner = %self.config.owner_id,
                    "bound anomaly-scorer block lease KV bucket"
                );
                self.client = Some(client);
                true
            }
            Err(err) => {
                warn!(
                    bucket = %self.config.bucket,
                    error = %err,
                    "anomaly-scorer lease KV bucket unavailable"
                );
                false
            }
        }
    }

    /// Refreshes active replica presence, computes desired blocks, marks
    /// rebalanced blocks in `draining`, and acquires newly desired blocks.
    ///
    /// Returns `(acquired_blocks, draining_blocks)`.
    pub async fn reconcile(&mut self, js: &Context) -> (Vec<u16>, Vec<u16>) {
        if self.assigned_blocks.is_empty() || !self.ensure_bound(js).await {
            return (Vec::new(), Vec::new());
        }
        let Some(client) = self.client.clone() else {
            return (Vec::new(), Vec::new());
        };
        let active = match client.active_replicas(&self.replica_hex, u128::MAX).await {
            Ok(active) => active,
            Err(err) => {
                warn!(owner = %self.config.owner_id, error = %err, "lease presence refresh failed");
                return (Vec::new(), Vec::new());
            }
        };
        let desired = balance_blocks(&self.assigned_blocks, &self.replica_hex, &active);

        self.draining.clear();
        for &held_id in self.held.keys() {
            if !desired.contains(&held_id) {
                self.draining.push(held_id);
            }
        }

        let to_acquire: Vec<u16> = desired
            .into_iter()
            .filter(|id| !self.held.contains_key(id))
            .collect();

        let mut acquired = Vec::new();
        let mut requests = futures::stream::iter(to_acquire)
            .map(|id| {
                let c = client.clone();
                async move { (id, c.acquire(id).await) }
            })
            .buffer_unordered(16);

        while let Some((block_id, res)) = requests.next().await {
            match res {
                Ok(lease) => {
                    if let Err(err) = self
                        .fencing
                        .check_and_advance(block_id, lease.fencing_token)
                    {
                        warn!(block_id, error = %err, "rejected stale fencing token on acquire");
                        continue;
                    }
                    info!(
                        block_id,
                        owner = %lease.owner_id,
                        token = lease.fencing_token,
                        "acquired anomaly-scorer block lease"
                    );
                    self.held.insert(block_id, lease);
                    acquired.push(block_id);
                }
                Err(PullError::LeaseContended { .. }) => {}
                Err(err) => {
                    warn!(block_id, error = %err, "failed to acquire anomaly-scorer block lease");
                }
            }
        }

        (acquired, self.draining.clone())
    }

    /// Renews all currently held block leases when `renew_interval` has elapsed.
    /// Returns blocks that were lost/fenced during renewal.
    pub async fn renew_due(&mut self) -> Vec<u16> {
        if self.held.is_empty() || self.last_renew.elapsed() < self.config.renew_interval {
            return Vec::new();
        }
        let Some(client) = self.client.clone() else {
            return Vec::new();
        };
        self.last_renew = Instant::now();

        let snapshot: Vec<BlockLease> = self.held.values().cloned().collect();
        let mut lost = Vec::new();
        let mut requests = futures::stream::iter(snapshot)
            .map(|lease| {
                let c = client.clone();
                async move { (lease.block_id, c.renew(&lease).await) }
            })
            .buffer_unordered(16);

        while let Some((block_id, res)) = requests.next().await {
            match res {
                Ok(renewed) => {
                    if let Err(err) = self
                        .fencing
                        .check_and_advance(block_id, renewed.fencing_token)
                    {
                        warn!(block_id, error = %err, "lost block lease due to fencing regression");
                        self.held.remove(&block_id);
                        lost.push(block_id);
                    } else {
                        self.held.insert(block_id, renewed);
                    }
                }
                Err(err) => {
                    warn!(block_id, error = %err, "block lease renewal failed; dropping ownership");
                    self.held.remove(&block_id);
                    lost.push(block_id);
                }
            }
        }

        lost
    }

    /// Releases a single held block lease as a planned handoff so another replica
    /// can acquire immediately with a strictly higher fencing token.
    pub async fn release_block_handoff(&mut self, block_id: u16, returned: ReturnedDeliveries) {
        let Some(lease) = self.held.remove(&block_id) else {
            return;
        };
        self.draining.retain(|&id| id != block_id);
        let Some(client) = self.client.clone() else {
            return;
        };
        if let Err(err) = client.release_handoff(&lease, returned).await {
            warn!(block_id, error = %err, "handoff release failed; lease will expire by TTL");
        }
    }

    /// Releases all held block leases on graceful shutdown.
    pub async fn release_all_handoff(&mut self, mut returned: HashMap<u16, ReturnedDeliveries>) {
        let held_ids: Vec<u16> = self.held.keys().copied().collect();
        for block_id in held_ids {
            let ret = returned.remove(&block_id).unwrap_or_default();
            self.release_block_handoff(block_id, ret).await;
        }
    }
}
