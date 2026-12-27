//! NATS KV-backed fenced block leases (`telemetry_block_leases`, design D4).
//!
//! Each ordered alert-feeding source block is leased to one worker with a
//! strictly increasing fencing token stored in NATS JetStream KV. Mutations
//! use compare-and-set on the KV entry revision so concurrent takers or stale
//! holders cannot clobber a newer lease owner.

use std::collections::HashMap;
use std::future::Future;
use std::time::{SystemTime, UNIX_EPOCH};

use async_nats::jetstream::Context;
use async_nats::jetstream::kv::{CreateErrorKind, Operation, Store, UpdateErrorKind};
use serde::{Deserialize, Serialize};

use crate::config::{DEFAULT_LEASE_BUCKET, LeaseConfig};
use crate::{PullError, Result};

/// Canonical NATS KV bucket name for fenced telemetry block leases.
pub const BLOCK_LEASE_BUCKET: &str = DEFAULT_LEASE_BUCKET;

/// Formats the KV key for a block id (valid NATS KV key format).
pub fn block_lease_key(block_id: u16) -> String {
    format!("block.{block_id:03}")
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReturnedDeliveries(HashMap<String, (u64, u64)>);

impl ReturnedDeliveries {
    pub fn record(&mut self, handle: &crate::AckHandle) {
        let entry = match self.0.get_mut(handle.consumer.as_ref()) {
            Some(entry) => entry,
            None => self.0.entry(handle.consumer.to_string()).or_default(),
        };
        if entry.1 != 0 && entry.0.checked_add(1) != Some(handle.consumer_sequence) {
            entry.1 = u64::MAX;
        }
        entry.0 = handle.consumer_sequence;
        entry.1 = entry.1.saturating_add(1);
    }

    pub(crate) fn covers(&self, info: &async_nats::jetstream::consumer::Info) -> bool {
        let last = info.delivered.consumer_sequence;
        let count = info.num_ack_pending as u64;
        info.ack_floor.consumer_sequence.checked_add(count) == Some(last)
            && self.0.get(&info.name) == Some(&(last, count))
    }
}

/// JSON value persisted per block in `telemetry_block_leases`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockLeaseRecord {
    pub block_id: u16,
    pub owner_id: String,
    pub fencing_token: u64,
    pub acquired_at_unix_ms: u64,
    pub expires_at_unix_ms: u64,
    pub handoff_requested: bool,
    #[serde(default)]
    pub returned: ReturnedDeliveries,
}

/// Active lease handle returned on successful acquire or renewal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BlockLease {
    pub block_id: u16,
    pub owner_id: String,
    pub fencing_token: u64,
    pub revision: u64,
    pub returned: ReturnedDeliveries,
    pub expires_at_unix_ms: u64,
}

impl BlockLease {
    /// Returns `true` if `observed_token` supersedes this lease's token.
    pub fn is_fenced_by(&self, observed_token: u64) -> bool {
        observed_token > self.fencing_token
    }

    /// Ensures `observed_token` matches this lease's fencing token.
    pub fn verify_fence(&self, observed_token: u64) -> Result<()> {
        if observed_token != self.fencing_token {
            return Err(PullError::LeaseFenced {
                block_id: self.block_id,
                expected_token: self.fencing_token,
                observed_token,
            });
        }
        Ok(())
    }

    /// Returns `true` if the lease has expired as of `now_unix_ms`.
    pub fn is_expired_at(&self, now_unix_ms: u64) -> bool {
        now_unix_ms >= self.expires_at_unix_ms
    }
}

/// Pure helper enforcing monotonic fencing tokens per block before committing
/// ordered block work.
#[derive(Debug, Default)]
pub struct FencingGuard {
    highest_seen: HashMap<u16, u64>,
}

impl FencingGuard {
    /// Creates an empty guard.
    pub fn new() -> Self {
        Self::default()
    }

    /// Accepts `token` if it is greater than or equal to the highest token seen
    /// for `block_id`, rejecting stale tokens with [`PullError::LeaseFenced`].
    pub fn check_and_advance(&mut self, block_id: u16, token: u64) -> Result<()> {
        if let Some(&seen) = self.highest_seen.get(&block_id)
            && token < seen
        {
            return Err(PullError::LeaseFenced {
                block_id,
                expected_token: seen,
                observed_token: token,
            });
        }
        self.highest_seen.insert(block_id, token);
        Ok(())
    }

    /// Returns the highest accepted token for `block_id`, if any.
    pub fn highest_token(&self, block_id: u16) -> Option<u64> {
        self.highest_seen.get(&block_id).copied()
    }
}

/// Trait implemented by block lease backends.
pub trait BlockLeaseClient {
    /// Attempts to acquire the fenced lease for `block_id`.
    fn acquire(&self, block_id: u16) -> impl Future<Output = Result<BlockLease>> + Send;

    /// Renews an already-held lease using compare-and-set on its revision.
    fn renew(&self, lease: &BlockLease) -> impl Future<Output = Result<BlockLease>> + Send;

    /// Releases a lease as a planned handoff (SIGTERM / rebalance, D11) so the
    /// next holder may acquire immediately with a strictly higher fencing token.
    fn release_handoff(&self, lease: &BlockLease, returned: ReturnedDeliveries) -> impl Future<Output = Result<()>> + Send;

    /// Reads the current persisted lease record for `block_id`, if present.
    fn current(
        &self,
        block_id: u16,
    ) -> impl Future<Output = Result<Option<BlockLeaseRecord>>> + Send;
}

/// Bind-only NATS KV implementation of [`BlockLeaseClient`].
#[derive(Clone)]
pub struct KvBlockLeaseClient {
    store: Store,
    config: LeaseConfig,
}

impl KvBlockLeaseClient {
    /// Binds to an existing KV bucket (`get_key_value`). Never creates,
    /// updates, or deletes the bucket.
    pub async fn bind(js: &Context, config: LeaseConfig) -> Result<Self> {
        config.validate()?;
        let store = js
            .get_key_value(&config.bucket)
            .await
            .map_err(|err| PullError::LeaseBucket(err.to_string()))?;
        Ok(Self { store, config })
    }

    /// Lease configuration.
    pub fn config(&self) -> &LeaseConfig {
        &self.config
    }

    pub async fn active_replicas(&self, replica: &str, mask: u128) -> Result<Vec<(String, u128)>> {
        use futures::{StreamExt, TryStreamExt};
        let key = format!("presence.{replica}");
        let expiry = unix_now_ms().saturating_add(self.ttl_ms());
        let mut value = expiry.to_be_bytes().to_vec();
        value.extend_from_slice(&mask.to_be_bytes());
        self.store.put(&key, value.into()).await
            .map_err(|err| PullError::LeaseIo(err.to_string()))?;
        let filter = format!("{}presence.*", self.store.prefix);
        let subjects = self.store.stream.info_with_subjects(filter).await
            .map_err(|err| PullError::LeaseIo(err.to_string()))?;
        let mut active = vec![(replica.to_owned(), mask)];
        let mut reads = subjects.map(|result| async move {
            let (subject, _) = result.map_err(|err| PullError::LeaseIo(err.to_string()))?;
            let Some(key) = subject.strip_prefix(&self.store.prefix) else { return Ok(None) };
            let Some(other) = key.strip_prefix("presence.") else { return Ok(None) };
            if other != replica
                && let Some(entry) = self.read_entry(key).await?
                && entry.operation == Operation::Put
                && let Some((expiry, blocks)) = entry.value.split_at_checked(8)
                && let Ok(bytes) = expiry.try_into()
                && let Ok(mask) = blocks.try_into()
                && u64::from_be_bytes(bytes) > unix_now_ms()
            {
                return Ok(Some((other.to_owned(), u128::from_be_bytes(mask))));
            }
            Ok::<_, PullError>(None)
        }).buffer_unordered(16);
        while let Some(other) = reads.try_next().await? {
            active.extend(other);
        }
        active.sort_unstable();
        active.dedup();
        Ok(active)
    }

    fn ttl_ms(&self) -> u64 {
        u64::try_from(self.config.ttl.as_millis()).unwrap_or(u64::MAX)
    }

    fn encode_record(record: &BlockLeaseRecord) -> Result<bytes::Bytes> {
        serde_json::to_vec(record)
            .map(bytes::Bytes::from)
            .map_err(|err| PullError::LeaseCodec(err.to_string()))
    }

    fn decode_record(raw: &[u8]) -> Result<BlockLeaseRecord> {
        serde_json::from_slice(raw).map_err(|err| PullError::LeaseCodec(err.to_string()))
    }

    async fn read_entry(&self, key: &str) -> Result<Option<async_nats::jetstream::kv::Entry>> {
        self.store
            .entry(key)
            .await
            .map_err(|err| PullError::LeaseIo(err.to_string()))
    }

    async fn classify_cas_conflict(&self, block_id: u16, key: &str, held_token: u64) -> PullError {
        if let Ok(Some(entry)) = self.read_entry(key).await
            && entry.operation == Operation::Put
            && let Ok(record) = Self::decode_record(&entry.value)
        {
            if record.fencing_token > held_token || record.owner_id != self.config.owner_id {
                return PullError::LeaseFenced {
                    block_id,
                    expected_token: held_token,
                    observed_token: record.fencing_token.max(held_token.saturating_add(1)),
                };
            }
            return PullError::LeaseContended {
                block_id,
                holder: (!record.owner_id.is_empty()).then_some(record.owner_id),
            };
        }
        PullError::LeaseContended {
            block_id,
            holder: None,
        }
    }
}

impl BlockLeaseClient for KvBlockLeaseClient {
    async fn acquire(&self, block_id: u16) -> Result<BlockLease> {
        let key = block_lease_key(block_id);
        let now_ms = unix_now_ms();
        let expires_at_unix_ms = now_ms.saturating_add(self.ttl_ms());

        let existing = self.read_entry(&key).await?;
        let mut returned = ReturnedDeliveries::default();
        let (expected_rev, fencing_token) = match existing {
            None => {
                let mut stream = self.store.stream.clone();
                let info = stream.info().await.map_err(|err| PullError::LeaseIo(err.to_string()))?;
                (None, info.state.last_sequence.saturating_add(1))
            }
            Some(entry) => {
                if entry.operation == Operation::Put {
                    let record = Self::decode_record(&entry.value)?;
                    if record.handoff_requested { returned = record.returned; }
                    let actively_held = !record.handoff_requested
                        && !record.owner_id.is_empty()
                        && record.owner_id != self.config.owner_id
                        && now_ms < record.expires_at_unix_ms;
                    if actively_held {
                        return Err(PullError::LeaseContended {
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
            returned: ReturnedDeliveries::default(),
        };
        let payload = Self::encode_record(&record)?;

        let revision = match expected_rev {
            None => self.store.create(&key, payload).await.map_err(|err| {
                if err.kind() == CreateErrorKind::AlreadyExists {
                    PullError::LeaseContended {
                        block_id,
                        holder: None,
                    }
                } else {
                    PullError::LeaseIo(err.to_string())
                }
            })?,
            Some(rev) => self.store.update(&key, payload, rev).await.map_err(|err| {
                if err.kind() == UpdateErrorKind::WrongLastRevision {
                    PullError::LeaseContended {
                        block_id,
                        holder: None,
                    }
                } else {
                    PullError::LeaseIo(err.to_string())
                }
            })?,
        };

        Ok(BlockLease {
            block_id,
            owner_id: self.config.owner_id.clone(),
            fencing_token,
            revision,
            returned,
            expires_at_unix_ms,
        })
    }

    async fn renew(&self, lease: &BlockLease) -> Result<BlockLease> {
        if lease.owner_id != self.config.owner_id {
            return Err(PullError::LeaseContended {
                block_id: lease.block_id,
                holder: Some(lease.owner_id.clone()),
            });
        }
        let key = block_lease_key(lease.block_id);
        let now_ms = unix_now_ms();
        let expires_at_unix_ms = now_ms.saturating_add(self.ttl_ms());

        let record = BlockLeaseRecord {
            block_id: lease.block_id,
            owner_id: self.config.owner_id.clone(),
            fencing_token: lease.fencing_token,
            acquired_at_unix_ms: now_ms,
            expires_at_unix_ms,
            handoff_requested: false,
            returned: ReturnedDeliveries::default(),
        };
        let payload = Self::encode_record(&record)?;

        match self.store.update(&key, payload, lease.revision).await {
            Ok(revision) => Ok(BlockLease {
                block_id: lease.block_id,
                owner_id: self.config.owner_id.clone(),
                fencing_token: lease.fencing_token,
                revision,
                returned: lease.returned.clone(),
                expires_at_unix_ms,
            }),
            Err(err) if err.kind() == UpdateErrorKind::WrongLastRevision => Err(self
                .classify_cas_conflict(lease.block_id, &key, lease.fencing_token)
                .await),
            Err(err) => Err(PullError::LeaseIo(err.to_string())),
        }
    }

    async fn release_handoff(&self, lease: &BlockLease, returned: ReturnedDeliveries) -> Result<()> {
        if lease.owner_id != self.config.owner_id {
            return Err(PullError::LeaseContended {
                block_id: lease.block_id,
                holder: Some(lease.owner_id.clone()),
            });
        }
        let key = block_lease_key(lease.block_id);
        let record = BlockLeaseRecord {
            block_id: lease.block_id,
            owner_id: String::new(),
            fencing_token: lease.fencing_token,
            acquired_at_unix_ms: unix_now_ms(),
            expires_at_unix_ms: 0,
            handoff_requested: true,
            returned,
        };
        let payload = Self::encode_record(&record)?;

        match self.store.update(&key, payload, lease.revision).await {
            Ok(_) => Ok(()),
            Err(err) if err.kind() == UpdateErrorKind::WrongLastRevision => Err(self
                .classify_cas_conflict(lease.block_id, &key, lease.fencing_token)
                .await),
            Err(err) => Err(PullError::LeaseIo(err.to_string())),
        }
    }

    async fn current(&self, block_id: u16) -> Result<Option<BlockLeaseRecord>> {
        let key = block_lease_key(block_id);
        let Some(entry) = self.read_entry(&key).await? else {
            return Ok(None);
        };
        if entry.operation != Operation::Put {
            return Ok(None);
        }
        Self::decode_record(&entry.value).map(Some)
    }
}

fn unix_now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}
