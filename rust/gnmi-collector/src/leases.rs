// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! NATS KV-backed 128-block fenced lease manager (`gnmi_block_leases`).
//!
//! Reuses the `jetstream-pull` / `telemetry-writer` fenced block lease pattern
//! scoped per gNMI collector pool:
//! - Block keys: `pool.<pool_id>.block.NNN` (`000..=127`)
//! - Presence keys: `pool.<pool_id>.presence.<replica_hex>`
//! - Deterministic `block_for_key(device_uid)` sharding
//! - Strictly increasing `fencing_token` via KV revision CAS
//! - Deterministic `balance` across active replicas with graceful handoff drain.

use std::{
    collections::HashMap,
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use async_nats::jetstream::{
    Context,
    kv::{CreateErrorKind, Operation, Store, UpdateErrorKind},
};
use futures::{StreamExt, TryStreamExt};
use serde::{Deserialize, Serialize};
use serviceradar_telemetry_proto::partition::{BLOCK_COUNT, block_for_key};
use thiserror::Error;
use tracing::{debug, info, warn};

pub const DEFAULT_LEASE_BUCKET: &str = "gnmi_block_leases";
const BIND_RETRY_INTERVAL: Duration = Duration::from_secs(2);
const ACQUIRE_RETRY_INTERVAL: Duration = Duration::from_secs(2);

#[derive(Debug, Error)]
pub enum LeaseError {
    #[error("invalid lease configuration: {0}")]
    InvalidConfig(String),
    #[error("lease for block {block_id} is contended (holder: {holder:?})")]
    Contended {
        block_id: u16,
        holder: Option<String>,
    },
    #[error(
        "lease for block {block_id} is fenced (expected token {expected_token}, observed {observed_token})"
    )]
    Fenced {
        block_id: u16,
        expected_token: u64,
        observed_token: u64,
    },
    #[error("lease bucket unavailable: {0}")]
    Bucket(String),
    #[error("lease codec error: {0}")]
    Codec(String),
    #[error("lease I/O error: {0}")]
    Io(String),
}

pub type Result<T> = std::result::Result<T, LeaseError>;

pub fn validate_pool_id(pool_id: &str) -> Result<()> {
    if pool_id.is_empty()
        || pool_id.len() > 64
        || !pool_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(LeaseError::InvalidConfig(format!(
            "invalid pool_id '{pool_id}'"
        )));
    }
    Ok(())
}

pub fn block_lease_key(pool_id: &str, block_id: u16) -> String {
    format!("pool.{pool_id}.block.{block_id:03}")
}

pub fn presence_key(pool_id: &str, replica_hex: &str) -> String {
    format!("pool.{pool_id}.presence.{replica_hex}")
}

#[inline]
pub fn block_for_device(device_uid: &str) -> u16 {
    u16::from(block_for_key(device_uid))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockLeaseRecord {
    pub block_id: u16,
    pub owner_id: String,
    pub fencing_token: u64,
    pub acquired_at_unix_ms: u64,
    pub expires_at_unix_ms: u64,
    pub handoff_requested: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlockLease {
    pub block_id: u16,
    pub owner_id: String,
    pub fencing_token: u64,
    pub revision: u64,
    pub expires_at_unix_ms: u64,
    pub expires_at_mono: Instant,
}

impl BlockLease {
    pub fn is_expired_at(&self, now_unix_ms: u64) -> bool {
        now_unix_ms >= self.expires_at_unix_ms
    }

    pub fn is_expired_now(&self, now_mono: Instant, now_unix_ms: u64) -> bool {
        now_mono >= self.expires_at_mono || now_unix_ms >= self.expires_at_unix_ms
    }
}

/// Pure helper enforcing monotonic fencing tokens per block.
#[derive(Debug, Default)]
pub struct FencingGuard {
    highest_seen: HashMap<u16, u64>,
}

impl FencingGuard {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn check_and_advance(&mut self, block_id: u16, token: u64) -> Result<()> {
        if let Some(&seen) = self.highest_seen.get(&block_id)
            && token < seen
        {
            return Err(LeaseError::Fenced {
                block_id,
                expected_token: seen,
                observed_token: token,
            });
        }
        self.highest_seen.insert(block_id, token);
        Ok(())
    }

    pub fn highest_token(&self, block_id: u16) -> Option<u64> {
        self.highest_seen.get(&block_id).copied()
    }
}

/// Lock-free per-block monotonic lease deadline table for all 128 blocks.
/// Each slot holds `0` when unheld, or `1 + millis_since_base` for the active lease deadline.
pub struct LeaseOwnershipMask {
    base: Instant,
    deadlines_ms: [AtomicU64; BLOCK_COUNT as usize],
}

impl Default for LeaseOwnershipMask {
    fn default() -> Self {
        Self::new()
    }
}

impl LeaseOwnershipMask {
    pub fn new() -> Self {
        Self {
            base: Instant::now(),
            deadlines_ms: std::array::from_fn(|_| AtomicU64::new(0)),
        }
    }

    #[inline]
    pub fn set_deadline(&self, block_id: u16, deadline: Instant) {
        if let Some(slot) = self.deadlines_ms.get(usize::from(block_id)) {
            let rel_ms = deadline
                .saturating_duration_since(self.base)
                .as_millis()
                .min(u128::from(u64::MAX - 1)) as u64;
            slot.store(rel_ms + 1, Ordering::Release);
        }
    }

    #[inline]
    pub fn set_for(&self, block_id: u16, ttl: Duration) {
        self.set_deadline(block_id, Instant::now() + ttl);
    }

    #[inline]
    pub fn clear(&self, block_id: u16) {
        if let Some(slot) = self.deadlines_ms.get(usize::from(block_id)) {
            slot.store(0, Ordering::Release);
        }
    }

    #[inline]
    pub fn deadline_at(&self, block_id: u16, now: Instant) -> Option<Instant> {
        let raw = self
            .deadlines_ms
            .get(usize::from(block_id))?
            .load(Ordering::Acquire);
        if raw == 0 {
            return None;
        }
        let dl = self.base + Duration::from_millis(raw - 1);
        (now < dl).then_some(dl)
    }

    #[inline]
    pub fn deadline(&self, block_id: u16) -> Option<Instant> {
        self.deadline_at(block_id, Instant::now())
    }

    #[inline]
    pub fn deadline_for_device(&self, device_uid: &str) -> Option<Instant> {
        self.deadline(block_for_device(device_uid))
    }

    #[inline]
    pub fn holds_at(&self, block_id: u16, now: Instant) -> bool {
        self.deadline_at(block_id, now).is_some()
    }

    #[inline]
    pub fn holds(&self, block_id: u16) -> bool {
        self.deadline(block_id).is_some()
    }

    #[inline]
    pub fn holds_device(&self, device_uid: &str) -> bool {
        self.holds(block_for_device(device_uid))
    }
}

#[derive(Debug, Clone)]
pub struct PoolLeaseConfig {
    pub bucket: String,
    pub pool_id: String,
    pub owner_id: String,
    pub ttl: Duration,
    pub renew_interval: Duration,
}

impl PoolLeaseConfig {
    pub fn validate(&self) -> Result<()> {
        if self.bucket.is_empty() {
            return Err(LeaseError::InvalidConfig(
                "lease bucket name must not be empty".into(),
            ));
        }
        validate_pool_id(&self.pool_id)?;
        if self.owner_id.is_empty() {
            return Err(LeaseError::InvalidConfig(
                "lease owner_id must not be empty".into(),
            ));
        }
        if self.ttl.is_zero() || self.renew_interval.is_zero() || self.renew_interval >= self.ttl {
            return Err(LeaseError::InvalidConfig(
                "lease renew_interval must be non-zero and < ttl".into(),
            ));
        }
        Ok(())
    }
}

#[derive(Clone)]
pub struct PoolKvLeaseClient {
    store: Store,
    config: PoolLeaseConfig,
}

impl PoolKvLeaseClient {
    pub async fn bind(js: &Context, config: PoolLeaseConfig) -> Result<Self> {
        config.validate()?;
        let store = js
            .get_key_value(&config.bucket)
            .await
            .map_err(|err| LeaseError::Bucket(err.to_string()))?;
        Ok(Self { store, config })
    }

    fn ttl_ms(&self) -> u64 {
        u64::try_from(self.config.ttl.as_millis()).unwrap_or(u64::MAX)
    }

    async fn read_entry(&self, key: &str) -> Result<Option<async_nats::jetstream::kv::Entry>> {
        self.store
            .entry(key)
            .await
            .map_err(|err| LeaseError::Io(err.to_string()))
    }

    pub async fn active_replicas(
        &self,
        replica_hex: &str,
        mask: u128,
    ) -> Result<Vec<(String, u128)>> {
        let key = presence_key(&self.config.pool_id, replica_hex);
        let expiry = unix_now_ms().saturating_add(self.ttl_ms());
        let mut value = expiry.to_be_bytes().to_vec();
        value.extend_from_slice(&mask.to_be_bytes());
        self.store
            .put(&key, value.into())
            .await
            .map_err(|err| LeaseError::Io(err.to_string()))?;

        let prefix = format!("pool.{}.presence.", self.config.pool_id);
        let filter = format!("{}{}*", self.store.prefix, prefix);
        let subjects = self
            .store
            .stream
            .info_with_subjects(filter)
            .await
            .map_err(|err| LeaseError::Io(err.to_string()))?;

        let mut active = vec![(replica_hex.to_owned(), mask)];
        let mut reads = subjects
            .map(|result| {
                let prefix = prefix.clone();
                async move {
                    let (subject, _) = result.map_err(|err| LeaseError::Io(err.to_string()))?;
                    let Some(key) = subject.strip_prefix(&self.store.prefix) else {
                        return Ok(None);
                    };
                    let Some(other) = key.strip_prefix(&prefix) else {
                        return Ok(None);
                    };
                    if other != replica_hex
                        && let Some(entry) = self.read_entry(key).await?
                        && entry.operation == Operation::Put
                        && let Some((expiry_bytes, block_bytes)) = entry.value.split_at_checked(8)
                        && let Ok(eb) = expiry_bytes.try_into()
                        && let Ok(mb) = block_bytes.try_into()
                        && u64::from_be_bytes(eb) > unix_now_ms()
                    {
                        return Ok(Some((other.to_owned(), u128::from_be_bytes(mb))));
                    }
                    Ok::<_, LeaseError>(None)
                }
            })
            .buffer_unordered(16);

        while let Some(other) = reads.try_next().await? {
            active.extend(other);
        }
        active.sort_unstable();
        active.dedup();
        Ok(active)
    }

    pub async fn acquire(&self, block_id: u16) -> Result<BlockLease> {
        let key = block_lease_key(&self.config.pool_id, block_id);
        let started_mono = Instant::now();
        let now_ms = unix_now_ms();
        let expires_at_unix_ms = now_ms.saturating_add(self.ttl_ms());
        let expires_at_mono = started_mono + self.config.ttl;

        let existing = self.read_entry(&key).await?;
        let (expected_rev, fencing_token) = match existing {
            None => {
                let mut stream = self.store.stream.clone();
                let info = stream
                    .info()
                    .await
                    .map_err(|err| LeaseError::Io(err.to_string()))?;
                (None, info.state.last_sequence.saturating_add(1))
            }
            Some(entry) => {
                if entry.operation == Operation::Put {
                    let record: BlockLeaseRecord = serde_json::from_slice(&entry.value)
                        .map_err(|err| LeaseError::Codec(err.to_string()))?;
                    let actively_held = !record.handoff_requested
                        && !record.owner_id.is_empty()
                        && record.owner_id != self.config.owner_id
                        && now_ms < record.expires_at_unix_ms;
                    if actively_held {
                        return Err(LeaseError::Contended {
                            block_id,
                            holder: Some(record.owner_id),
                        });
                    }
                    let next_token = record.fencing_token.max(entry.revision).saturating_add(1);
                    (Some(entry.revision), next_token)
                } else {
                    (Some(entry.revision), entry.revision.saturating_add(1))
                }
            }
        };

        let record = BlockLeaseRecord {
            block_id,
            owner_id: self.config.owner_id.clone(),
            fencing_token,
            acquired_at_unix_ms: now_ms,
            expires_at_unix_ms,
            handoff_requested: false,
        };
        let payload: bytes::Bytes = serde_json::to_vec(&record)
            .map_err(|err| LeaseError::Codec(err.to_string()))?
            .into();

        let revision = match expected_rev {
            None => self.store.create(&key, payload).await.map_err(|err| {
                if err.kind() == CreateErrorKind::AlreadyExists {
                    LeaseError::Contended {
                        block_id,
                        holder: None,
                    }
                } else {
                    LeaseError::Io(err.to_string())
                }
            })?,
            Some(rev) => self.store.update(&key, payload, rev).await.map_err(|err| {
                if err.kind() == UpdateErrorKind::WrongLastRevision {
                    LeaseError::Contended {
                        block_id,
                        holder: None,
                    }
                } else {
                    LeaseError::Io(err.to_string())
                }
            })?,
        };

        Ok(BlockLease {
            block_id,
            owner_id: self.config.owner_id.clone(),
            fencing_token,
            revision,
            expires_at_unix_ms,
            expires_at_mono,
        })
    }

    pub async fn renew(&self, lease: &BlockLease) -> Result<BlockLease> {
        if lease.owner_id != self.config.owner_id {
            return Err(LeaseError::Contended {
                block_id: lease.block_id,
                holder: Some(lease.owner_id.clone()),
            });
        }
        let key = block_lease_key(&self.config.pool_id, lease.block_id);
        let started_mono = Instant::now();
        let now_ms = unix_now_ms();
        let expires_at_unix_ms = now_ms.saturating_add(self.ttl_ms());
        let expires_at_mono = started_mono + self.config.ttl;

        let record = BlockLeaseRecord {
            block_id: lease.block_id,
            owner_id: self.config.owner_id.clone(),
            fencing_token: lease.fencing_token,
            acquired_at_unix_ms: now_ms,
            expires_at_unix_ms,
            handoff_requested: false,
        };
        let payload: bytes::Bytes = serde_json::to_vec(&record)
            .map_err(|err| LeaseError::Codec(err.to_string()))?
            .into();

        match self.store.update(&key, payload, lease.revision).await {
            Ok(revision) => Ok(BlockLease {
                block_id: lease.block_id,
                owner_id: self.config.owner_id.clone(),
                fencing_token: lease.fencing_token,
                revision,
                expires_at_unix_ms,
                expires_at_mono,
            }),
            Err(err) if err.kind() == UpdateErrorKind::WrongLastRevision => Err(self
                .classify_cas_conflict(lease.block_id, &key, lease.fencing_token)
                .await),
            Err(err) => Err(LeaseError::Io(err.to_string())),
        }
    }

    pub async fn release_handoff(&self, lease: &BlockLease) -> Result<()> {
        if lease.owner_id != self.config.owner_id {
            return Err(LeaseError::Contended {
                block_id: lease.block_id,
                holder: Some(lease.owner_id.clone()),
            });
        }
        let key = block_lease_key(&self.config.pool_id, lease.block_id);
        let record = BlockLeaseRecord {
            block_id: lease.block_id,
            owner_id: String::new(),
            fencing_token: lease.fencing_token,
            acquired_at_unix_ms: unix_now_ms(),
            expires_at_unix_ms: 0,
            handoff_requested: true,
        };
        let payload: bytes::Bytes = serde_json::to_vec(&record)
            .map_err(|err| LeaseError::Codec(err.to_string()))?
            .into();

        match self.store.update(&key, payload, lease.revision).await {
            Ok(_) => Ok(()),
            Err(err) if err.kind() == UpdateErrorKind::WrongLastRevision => Err(self
                .classify_cas_conflict(lease.block_id, &key, lease.fencing_token)
                .await),
            Err(err) => Err(LeaseError::Io(err.to_string())),
        }
    }

    pub async fn current(&self, block_id: u16) -> Result<Option<BlockLeaseRecord>> {
        let key = block_lease_key(&self.config.pool_id, block_id);
        let Some(entry) = self.read_entry(&key).await? else {
            return Ok(None);
        };
        if entry.operation != Operation::Put {
            return Ok(None);
        }
        serde_json::from_slice(&entry.value)
            .map(Some)
            .map_err(|err| LeaseError::Codec(err.to_string()))
    }

    async fn classify_cas_conflict(&self, block_id: u16, key: &str, held_token: u64) -> LeaseError {
        if let Ok(Some(entry)) = self.read_entry(key).await
            && entry.operation == Operation::Put
            && let Ok(record) = serde_json::from_slice::<BlockLeaseRecord>(&entry.value)
        {
            if record.fencing_token > held_token || record.owner_id != self.config.owner_id {
                return LeaseError::Fenced {
                    block_id,
                    expected_token: held_token,
                    observed_token: record.fencing_token.max(held_token.saturating_add(1)),
                };
            }
            return LeaseError::Contended {
                block_id,
                holder: (!record.owner_id.is_empty()).then_some(record.owner_id),
            };
        }
        LeaseError::Contended {
            block_id,
            holder: None,
        }
    }
}

/// Pure deterministic block-balancing function across active replicas.
/// Matches `telemetry-writer`'s `LeaseManager::balance`.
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

/// Per-worker fenced 128-block lease manager.
pub struct PoolLeaseManager {
    config: PoolLeaseConfig,
    replica_hex: String,
    mask: u128,
    assigned_blocks: Vec<u16>,
    client: Option<PoolKvLeaseClient>,
    pub held: HashMap<u16, BlockLease>,
    pub draining: Vec<u16>,
    pending_acquired: Vec<u16>,
    pending_lost: Vec<u16>,
    fencing: FencingGuard,
    last_renew: Instant,
    last_bind_attempt: Option<Instant>,
    last_acquire_attempt: Option<Instant>,
}

impl PoolLeaseManager {
    pub fn new(
        worker_id: usize,
        worker_count: usize,
        pool_id: &str,
        replica_id: &str,
        bucket: &str,
        ttl: Duration,
        renew_interval: Duration,
    ) -> Self {
        let worker_count = worker_count.max(1);
        let assigned_blocks: Vec<u16> = (0..u16::from(BLOCK_COUNT))
            .filter(|&id| (id as usize) % worker_count == worker_id)
            .collect();
        Self {
            config: PoolLeaseConfig {
                bucket: bucket.to_owned(),
                pool_id: pool_id.to_owned(),
                owner_id: format!("{replica_id}:core-{worker_id}"),
                ttl,
                renew_interval,
            },
            replica_hex: hex::encode(replica_id.as_bytes()),
            mask: u128::MAX,
            assigned_blocks,
            client: None,
            held: HashMap::new(),
            draining: Vec::new(),
            pending_acquired: Vec::new(),
            pending_lost: Vec::new(),
            fencing: FencingGuard::new(),
            last_renew: Instant::now(),
            last_bind_attempt: None,
            last_acquire_attempt: None,
        }
    }

    /// Drains blocks acquired or lost since the last call, preserving events recorded
    /// before an async `reconcile` or `renew_due` future was cancelled by a timeout.
    pub fn take_pending(&mut self, acquired: &mut Vec<u16>, lost: &mut Vec<u16>) {
        acquired.append(&mut self.pending_acquired);
        lost.append(&mut self.pending_lost);
    }

    /// Forces the next `renew_due` call to run immediately (used by tests).
    pub fn reset_renew_timer_for_test(&mut self) {
        self.last_renew = Instant::now()
            .checked_sub(self.config.renew_interval)
            .unwrap_or_else(Instant::now);
    }

    pub fn assigned_blocks(&self) -> &[u16] {
        &self.assigned_blocks
    }

    pub fn holds_block(&self, block_id: u16) -> bool {
        let now_mono = Instant::now();
        let now_ms = unix_now_ms();
        self.held
            .get(&block_id)
            .is_some_and(|lease| !lease.is_expired_now(now_mono, now_ms))
    }

    pub fn holds_device(&self, device_uid: &str) -> bool {
        self.holds_block(block_for_device(device_uid))
    }

    pub fn fencing_token(&self, block_id: u16) -> Option<u64> {
        self.held.get(&block_id).map(|l| l.fencing_token)
    }

    /// Exposed for deterministic testing of fencing/stale lease rejection.
    pub fn record_fencing_floor(&mut self, block_id: u16, token: u64) -> Result<()> {
        self.fencing.check_and_advance(block_id, token)
    }

    pub fn prune_expired(&mut self, mask: &LeaseOwnershipMask) -> Vec<u16> {
        let now_mono = Instant::now();
        let now_ms = unix_now_ms();
        let expired: Vec<u16> = self
            .held
            .iter()
            .filter_map(|(&id, lease)| lease.is_expired_now(now_mono, now_ms).then_some(id))
            .collect();
        for &id in &expired {
            self.held.remove(&id);
            mask.clear(id);
        }
        expired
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
        match PoolKvLeaseClient::bind(js, self.config.clone()).await {
            Ok(client) => {
                info!(
                    bucket = %self.config.bucket,
                    pool_id = %self.config.pool_id,
                    owner = %self.config.owner_id,
                    "bound gNMI block lease KV bucket"
                );
                self.client = Some(client);
                true
            }
            Err(err) => {
                warn!(
                    bucket = %self.config.bucket,
                    pool_id = %self.config.pool_id,
                    error = %err,
                    "gNMI block lease KV bucket unavailable"
                );
                false
            }
        }
    }

    /// Refreshes active replica membership, balances blocks, acquires desired
    /// unheld blocks, and marks rebalanced blocks in `self.draining`.
    /// Cancel-safe: every state mutation appends to internal `pending_acquired` /
    /// `pending_lost` buffers immediately, recoverable via [`Self::take_pending`]
    /// if the future is dropped by a timeout.
    pub async fn reconcile(
        &mut self,
        js: &Context,
        mask: &LeaseOwnershipMask,
    ) -> (Vec<u16>, Vec<u16>) {
        let expired = self.prune_expired(mask);
        self.pending_lost.extend(expired);
        if self.assigned_blocks.is_empty() {
            return (
                std::mem::take(&mut self.pending_acquired),
                std::mem::take(&mut self.pending_lost),
            );
        }
        if self
            .last_acquire_attempt
            .is_some_and(|t| t.elapsed() < ACQUIRE_RETRY_INTERVAL.min(self.config.renew_interval))
        {
            return (
                std::mem::take(&mut self.pending_acquired),
                std::mem::take(&mut self.pending_lost),
            );
        }
        if !self.ensure_bound(js).await {
            return (
                std::mem::take(&mut self.pending_acquired),
                std::mem::take(&mut self.pending_lost),
            );
        }
        let Some(client) = self.client.clone() else {
            return (
                std::mem::take(&mut self.pending_acquired),
                std::mem::take(&mut self.pending_lost),
            );
        };
        self.last_acquire_attempt = Some(Instant::now());

        let active = match client.active_replicas(&self.replica_hex, self.mask).await {
            Ok(active) => active,
            Err(err) => {
                warn!(owner = %self.config.owner_id, error = %err, "lease membership refresh failed");
                return (
                    std::mem::take(&mut self.pending_acquired),
                    std::mem::take(&mut self.pending_lost),
                );
            }
        };

        let desired = balance_blocks(&self.assigned_blocks, &self.replica_hex, &active);
        self.draining.clear();
        for &held_id in self.held.keys() {
            if !desired.contains(&held_id) {
                self.draining.push(held_id);
                self.pending_lost.push(held_id);
            }
        }

        let to_acquire: Vec<u16> = desired
            .into_iter()
            .filter(|id| !self.held.contains_key(id))
            .collect();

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
                        warn!(block_id, error = %err, "acquired gNMI block lease failed fencing");
                        self.held.remove(&block_id);
                        mask.clear(block_id);
                        continue;
                    }
                    info!(
                        block_id,
                        owner = %lease.owner_id,
                        token = lease.fencing_token,
                        "acquired gNMI block lease"
                    );
                    let deadline = lease.expires_at_mono;
                    self.held.insert(block_id, lease);
                    mask.set_deadline(block_id, deadline);
                    self.pending_acquired.push(block_id);
                }
                Err(LeaseError::Contended { holder, .. }) => {
                    debug!(block_id, ?holder, "gNMI block lease contended");
                    self.held.remove(&block_id);
                    mask.clear(block_id);
                }
                Err(err) => {
                    warn!(block_id, error = %err, "gNMI block lease acquire failed");
                    self.held.remove(&block_id);
                    mask.clear(block_id);
                }
            }
        }

        (
            std::mem::take(&mut self.pending_acquired),
            std::mem::take(&mut self.pending_lost),
        )
    }

    /// Renews held leases when due; returns any blocks whose ownership was lost or fenced.
    /// Cancel-safe: revoked blocks are appended to `pending_lost` immediately and
    /// recoverable via [`Self::take_pending`] if the future is dropped by a timeout.
    pub async fn renew_due(&mut self, mask: &LeaseOwnershipMask) -> Vec<u16> {
        let expired = self.prune_expired(mask);
        self.pending_lost.extend(expired);
        if self.held.is_empty() || self.last_renew.elapsed() < self.config.renew_interval {
            return std::mem::take(&mut self.pending_lost);
        }
        self.last_renew = Instant::now();
        let Some(client) = self.client.clone() else {
            return std::mem::take(&mut self.pending_lost);
        };
        let mut snapshot: Vec<BlockLease> = self.held.values().cloned().collect();
        snapshot.sort_unstable_by_key(|l| l.expires_at_unix_ms);

        let mut renewals = futures::stream::iter(snapshot)
            .map(|lease| {
                let c = client.clone();
                async move {
                    let res = c.renew(&lease).await;
                    (lease, res)
                }
            })
            .buffer_unordered(16);

        while let Some((lease, res)) = renewals.next().await {
            let block_id = lease.block_id;
            let resolved = match res {
                Err(LeaseError::Contended {
                    holder: Some(ref holder),
                    ..
                }) if holder == &self.config.owner_id => {
                    // A prior renew may have committed on the server before a client timeout
                    // cancelled the future; check if the KV entry is still self-owned with our
                    // fencing token and refresh revision instead of self-revoking.
                    let key = block_lease_key(&self.config.pool_id, block_id);
                    match client.read_entry(&key).await {
                        Ok(Some(entry)) if entry.operation == Operation::Put => {
                            match serde_json::from_slice::<BlockLeaseRecord>(&entry.value) {
                                Ok(rec)
                                    if rec.owner_id == self.config.owner_id
                                        && rec.fencing_token == lease.fencing_token
                                        && !rec.handoff_requested
                                        && entry.revision > lease.revision =>
                                {
                                    let mut refreshed = lease.clone();
                                    refreshed.revision = entry.revision;
                                    refreshed.expires_at_unix_ms = rec.expires_at_unix_ms;
                                    match client.renew(&refreshed).await {
                                        Ok(renewed) => Ok(renewed),
                                        Err(LeaseError::Io(io_err)) => {
                                            warn!(block_id, error = %io_err, "refreshed self-owned lease revision; retry renew failed with I/O");
                                            Ok(refreshed)
                                        }
                                        Err(err) => Err(err),
                                    }
                                }
                                _ => Err(LeaseError::Contended {
                                    block_id,
                                    holder: Some(holder.clone()),
                                }),
                            }
                        }
                        _ => Err(LeaseError::Contended {
                            block_id,
                            holder: Some(holder.clone()),
                        }),
                    }
                }
                other => other,
            };
            match resolved {
                Ok(renewed) => {
                    if let Err(err) = self
                        .fencing
                        .check_and_advance(block_id, renewed.fencing_token)
                    {
                        warn!(block_id, error = %err, "renewed gNMI block lease failed fencing");
                        self.held.remove(&block_id);
                        mask.clear(block_id);
                        self.pending_lost.push(block_id);
                    } else {
                        let deadline = renewed.expires_at_mono;
                        self.held.insert(block_id, renewed);
                        mask.set_deadline(block_id, deadline);
                    }
                }
                Err(err) => {
                    warn!(block_id, error = %err, "gNMI block lease renew failed; revoking");
                    self.held.remove(&block_id);
                    mask.clear(block_id);
                    self.pending_lost.push(block_id);
                }
            }
        }
        let expired_after = self.prune_expired(mask);
        self.pending_lost.extend(expired_after);
        std::mem::take(&mut self.pending_lost)
    }

    /// Releases draining blocks after sessions for those blocks have been closed.
    pub async fn release_draining(&mut self, mask: &LeaseOwnershipMask) {
        let mut to_release = Vec::with_capacity(self.draining.len());
        for block_id in self.draining.drain(..) {
            mask.clear(block_id);
            if let Some(lease) = self.held.remove(&block_id) {
                to_release.push(lease);
            }
        }
        let Some(client) = self.client.as_ref() else {
            return;
        };
        for lease in to_release {
            match client.release_handoff(&lease).await {
                Ok(()) => info!(
                    block_id = lease.block_id,
                    token = lease.fencing_token,
                    "released rebalanced gNMI block lease handoff"
                ),
                Err(err) => {
                    warn!(block_id = lease.block_id, error = %err, "gNMI block lease handoff failed");
                }
            }
        }
    }

    /// Releases all held block leases with planned handoff before `deadline`.
    pub async fn release_all_with_deadline(
        &mut self,
        deadline: Instant,
        mask: &LeaseOwnershipMask,
    ) {
        let leases: Vec<BlockLease> = self.held.drain().map(|(_, l)| l).collect();
        for lease in &leases {
            mask.clear(lease.block_id);
        }
        let Some(client) = self.client.as_ref() else {
            return;
        };
        for lease in leases {
            if Instant::now() >= deadline {
                break;
            }
            match tokio::time::timeout_at(deadline.into(), client.release_handoff(&lease)).await {
                Ok(Ok(())) => info!(
                    block_id = lease.block_id,
                    token = lease.fencing_token,
                    "released gNMI block lease handoff"
                ),
                Ok(Err(err)) => {
                    warn!(block_id = lease.block_id, error = %err, "gNMI block lease handoff failed");
                }
                Err(_) => {
                    warn!(
                        block_id = lease.block_id,
                        "gNMI block lease handoff timed out during shutdown"
                    );
                    break;
                }
            }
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

    #[test]
    fn balance_blocks_distributes_deterministically_across_replicas() {
        let all: Vec<u16> = (0..128).collect();
        let active = vec![
            (hex::encode("rep-a"), u128::MAX),
            (hex::encode("rep-b"), u128::MAX),
        ];
        let a_blocks = balance_blocks(&all, &hex::encode("rep-a"), &active);
        let b_blocks = balance_blocks(&all, &hex::encode("rep-b"), &active);
        assert_eq!(a_blocks.len(), 64);
        assert_eq!(b_blocks.len(), 64);
        for b in &a_blocks {
            assert!(!b_blocks.contains(b));
        }

        // FencingGuard enforces strictly non-decreasing tokens per block.
        let mut guard = FencingGuard::new();
        guard.check_and_advance(7, 1).unwrap();
        guard.check_and_advance(7, 2).unwrap();
        assert!(matches!(
            guard.check_and_advance(7, 1),
            Err(LeaseError::Fenced { .. })
        ));
    }
}
