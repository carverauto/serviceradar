use crate::manifest::{SnapshotError, SnapshotManifest, SnapshotName, SnapshotStorage};
use crate::manifest_entry::{
    DEFAULT_MAX_PAYLOAD_BYTES, check_payload_len, decode_manifest, manifest_key_snapshot,
    read_bounded,
};
use crate::registry::SnapshotRegistry;
use async_nats::jetstream::{self, kv};
use bytes::Bytes;
use chrono::{DateTime, Utc};
use futures::StreamExt;
use parking_lot::RwLock;
use serde::Serialize;
use serde::de::DeserializeOwned;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT_SLOT_ID: AtomicU64 = AtomicU64::new(1);
use std::time::Duration;
use tokio::sync::watch;
use tracing::{debug, warn};

/// Immutable, versioned snapshot entry held inside a [`SnapshotSlot`].
#[derive(Debug, Clone)]
pub struct SnapshotEntry<T> {
    pub version: u64,
    pub sha256: String,
    pub published_at: DateTime<Utc>,
    pub loaded_at: DateTime<Utc>,
    pub value: T,
}

impl<T> SnapshotEntry<T> {
    /// Elapsed time since `published_at` relative to the current wall clock.
    pub fn age(&self) -> Duration {
        self.age_at(Utc::now())
    }

    /// Elapsed time since `published_at` relative to `now`.
    pub fn age_at(&self, now: DateTime<Utc>) -> Duration {
        now.signed_duration_since(self.published_at)
            .to_std()
            .unwrap_or(Duration::ZERO)
    }
}

/// Health view for a single snapshot slot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SnapshotHealth {
    pub name: String,
    pub ready: bool,
    pub version: Option<u64>,
    pub sha256: Option<String>,
    pub published_at: Option<DateTime<Utc>>,
    pub loaded_at: Option<DateTime<Utc>>,
    pub age_ms: Option<u64>,
    pub rejected_version: Option<u64>,
    pub rejected_reason: Option<String>,
}

struct SlotState<T> {
    current: Option<Arc<SnapshotEntry<T>>>,
    rejected_version: Option<u64>,
    rejected_reason: Option<String>,
}

impl<T> Default for SlotState<T> {
    fn default() -> Self {
        Self {
            current: None,
            rejected_version: None,
            rejected_reason: None,
        }
    }
}

/// Lock-light holder for a single immutable snapshot.
///
/// Readers clone the current `Arc<SnapshotEntry<T>>` under a brief uncontended
/// read lock (typically ~10 ns), while digest verification, deserialization, and
/// index construction happen completely outside the lock before the pointer swap.
pub struct SnapshotSlot<T> {
    id: u64,
    name: String,
    active_version: AtomicU64,
    state: RwLock<SlotState<T>>,
}

impl<T> SnapshotSlot<T> {
    pub fn new(name: impl Into<String>) -> Self {
        Self {
            id: NEXT_SLOT_ID.fetch_add(1, Ordering::Relaxed),
            name: name.into(),
            active_version: AtomicU64::new(0),
            state: RwLock::new(SlotState::default()),
        }
    }

    #[inline]
    pub fn slot_id(&self) -> u64 {
        self.id
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    /// Lock-free active version (`0` before the first valid load).
    #[inline]
    pub fn active_version(&self) -> u64 {
        self.active_version.load(Ordering::Acquire)
    }

    /// Returns the currently active snapshot entry, or `None` before the first valid load.
    #[inline]
    pub fn load(&self) -> Option<Arc<SnapshotEntry<T>>> {
        if self.active_version.load(Ordering::Acquire) == 0 {
            return None;
        }
        self.state.read().current.clone()
    }

    #[inline]
    pub fn is_ready(&self) -> bool {
        self.active_version.load(Ordering::Acquire) != 0
    }

    pub fn version(&self) -> Option<u64> {
        self.state
            .read()
            .current
            .as_ref()
            .map(|entry| entry.version)
    }

    pub fn health(&self) -> SnapshotHealth {
        self.health_at(Utc::now())
    }

    pub fn health_at(&self, now: DateTime<Utc>) -> SnapshotHealth {
        let guard = self.state.read();
        match &guard.current {
            Some(entry) => SnapshotHealth {
                name: self.name.clone(),
                ready: true,
                version: Some(entry.version),
                sha256: Some(entry.sha256.clone()),
                published_at: Some(entry.published_at),
                loaded_at: Some(entry.loaded_at),
                age_ms: Some(entry.age_at(now).as_millis() as u64),
                rejected_version: guard.rejected_version,
                rejected_reason: guard.rejected_reason.clone(),
            },
            None => SnapshotHealth {
                name: self.name.clone(),
                ready: false,
                version: None,
                sha256: None,
                published_at: None,
                loaded_at: None,
                age_ms: None,
                rejected_version: guard.rejected_version,
                rejected_reason: guard.rejected_reason.clone(),
            },
        }
    }

    /// Records a rejected update without disturbing the last valid snapshot.
    pub fn record_rejection(&self, version: u64, reason: impl Into<String>) {
        let mut guard = self.state.write();
        guard.rejected_version = Some(version);
        guard.rejected_reason = Some(reason.into());
    }

    /// Validates digest, parses/builds `T` off-lock, and atomically swaps in the new entry.
    ///
    /// On any error (digest mismatch, decode/build failure, stale or conflicting version),
    /// the previously active valid snapshot is preserved and the rejection is recorded in
    /// [`SnapshotHealth`].
    pub fn apply_bytes<F>(
        &self,
        manifest: &SnapshotManifest,
        payload: &[u8],
        build: F,
    ) -> Result<Arc<SnapshotEntry<T>>, SnapshotError>
    where
        F: FnOnce(&[u8]) -> Result<T, SnapshotError>,
    {
        if manifest.name != self.name {
            let err = SnapshotError::NameMismatch {
                expected: self.name.clone(),
                name: manifest.name.clone(),
                version: manifest.version,
            };
            self.record_rejection(manifest.version, err.to_string());
            return Err(err);
        }

        let verified_sha256 = match manifest.verify_digest(payload) {
            Ok(digest) => digest,
            Err(err) => {
                self.record_rejection(manifest.version, err.to_string());
                return Err(err);
            }
        };

        let published_at = match manifest.published_at() {
            Ok(ts) => ts,
            Err(err) => {
                self.record_rejection(manifest.version, err.to_string());
                return Err(err);
            }
        };

        if let Some(current) = self.load() {
            if manifest.version < current.version {
                let err = SnapshotError::StaleVersion {
                    name: self.name.clone(),
                    current: current.version,
                    received: manifest.version,
                };
                self.record_rejection(manifest.version, err.to_string());
                return Err(err);
            }
            if manifest.version == current.version {
                if current.sha256 == verified_sha256 {
                    return Ok(current);
                }
                let err = SnapshotError::ConflictingVersion {
                    name: self.name.clone(),
                    version: manifest.version,
                };
                self.record_rejection(manifest.version, err.to_string());
                return Err(err);
            }
        }

        let value = match build(payload) {
            Ok(value) => value,
            Err(err) => {
                self.record_rejection(manifest.version, err.to_string());
                return Err(err);
            }
        };

        let entry = Arc::new(SnapshotEntry {
            version: manifest.version,
            sha256: verified_sha256,
            published_at,
            loaded_at: Utc::now(),
            value,
        });

        let mut guard = self.state.write();
        if let Some(current) = &guard.current {
            if manifest.version < current.version {
                let err = SnapshotError::StaleVersion {
                    name: self.name.clone(),
                    current: current.version,
                    received: manifest.version,
                };
                guard.rejected_version = Some(manifest.version);
                guard.rejected_reason = Some(err.to_string());
                return Err(err);
            }
            if manifest.version == current.version {
                if current.sha256 == entry.sha256 {
                    return Ok(Arc::clone(current));
                }
                let err = SnapshotError::ConflictingVersion {
                    name: self.name.clone(),
                    version: manifest.version,
                };
                guard.rejected_version = Some(manifest.version);
                guard.rejected_reason = Some(err.to_string());
                return Err(err);
            }
        }

        let ver = entry.version.max(1);
        guard.current = Some(Arc::clone(&entry));
        guard.rejected_version = None;
        guard.rejected_reason = None;
        self.active_version.store(ver, Ordering::Release);
        Ok(entry)
    }

    /// Convenience helper for JSON-encoded payloads whose build step converts `R` into `T`.
    pub fn apply_json<R, F>(
        &self,
        manifest: &SnapshotManifest,
        payload: &[u8],
        build: F,
    ) -> Result<Arc<SnapshotEntry<T>>, SnapshotError>
    where
        R: DeserializeOwned,
        F: FnOnce(R) -> Result<T, SnapshotError>,
    {
        self.apply_bytes(manifest, payload, |bytes| {
            let raw: R = serde_json::from_slice(bytes).map_err(|err| SnapshotError::Decode {
                name: manifest.name.clone(),
                version: manifest.version,
                reason: err.to_string(),
            })?;
            build(raw)
        })
    }
}

/// Default upper bound on a single NATS KV or Object Store fetch.
pub const DEFAULT_FETCH_TIMEOUT: Duration = Duration::from_secs(15);

async fn with_timeout<T, F>(timeout: Duration, action: &str, fut: F) -> Result<T, SnapshotError>
where
    F: std::future::Future<Output = Result<T, SnapshotError>>,
{
    tokio::time::timeout(timeout, fut).await.map_err(|_| {
        SnapshotError::Store(format!("timed out after {timeout:?} fetching {action}"))
    })?
}

/// Watches the NATS KV manifest bucket and fetches snapshot payloads from KV or Object Store.
pub struct NatsSnapshotWatcher {
    jetstream: jetstream::Context,
    manifest_bucket: String,
    registry: Arc<SnapshotRegistry>,
    max_payload_bytes: u64,
    fetch_timeout: Duration,
}

impl NatsSnapshotWatcher {
    pub fn new(
        jetstream: jetstream::Context,
        manifest_bucket: impl Into<String>,
        registry: Arc<SnapshotRegistry>,
    ) -> Self {
        Self {
            jetstream,
            manifest_bucket: manifest_bucket.into(),
            registry,
            max_payload_bytes: DEFAULT_MAX_PAYLOAD_BYTES,
            fetch_timeout: DEFAULT_FETCH_TIMEOUT,
        }
    }

    /// Overrides the largest payload a single snapshot may carry.
    pub fn with_max_payload_bytes(mut self, max_payload_bytes: u64) -> Self {
        self.max_payload_bytes = max_payload_bytes;
        self
    }

    /// Overrides the timeout applied to individual NATS KV or Object Store fetches.
    pub fn with_fetch_timeout(mut self, timeout: Duration) -> Self {
        self.fetch_timeout = timeout.max(Duration::from_millis(1));
        self
    }

    pub fn registry(&self) -> &Arc<SnapshotRegistry> {
        &self.registry
    }

    /// Fetches raw payload bytes from the backing NATS KV bucket or Object Store.
    pub async fn fetch_payload(
        &self,
        snapshot_name: &str,
        storage: &SnapshotStorage,
    ) -> Result<Bytes, SnapshotError> {
        match storage {
            SnapshotStorage::Kv { bucket, key } => {
                let location = format!("kv '{bucket}/{key}'");
                with_timeout(self.fetch_timeout, &location, async {
                    let store = self.jetstream.get_key_value(bucket).await.map_err(|err| {
                        SnapshotError::Store(format!("kv bucket '{bucket}': {err}"))
                    })?;
                    let value = store
                        .get(key)
                        .await
                        .map_err(|err| {
                            SnapshotError::Store(format!("kv get '{bucket}/{key}': {err}"))
                        })?
                        .ok_or_else(|| SnapshotError::NotFound {
                            name: snapshot_name.to_string(),
                        })?;
                    check_payload_len(
                        value.len(),
                        self.max_payload_bytes,
                        &format!("{bucket}/{key}"),
                    )?;
                    Ok(value)
                })
                .await
            }
            SnapshotStorage::ObjectStore { bucket, object } => {
                let location = format!("object '{bucket}/{object}'");
                with_timeout(self.fetch_timeout, &location, async {
                    let store = self
                        .jetstream
                        .get_object_store(bucket)
                        .await
                        .map_err(|err| {
                            SnapshotError::Store(format!("object store '{bucket}': {err}"))
                        })?;
                    let reader = store.get(object).await.map_err(|err| {
                        SnapshotError::Store(format!("object get '{bucket}/{object}': {err}"))
                    })?;
                    let buf = read_bounded(
                        reader,
                        self.max_payload_bytes,
                        &format!("{bucket}/{object}"),
                    )
                    .await?;
                    Ok(Bytes::from(buf))
                })
                .await
            }
        }
    }

    /// Fetches, verifies, builds, and installs the snapshot referenced by `manifest`.
    pub async fn load_manifest(&self, manifest: &SnapshotManifest) -> Result<(), SnapshotError> {
        let name = manifest.snapshot_name()?;
        let digest = manifest.normalized_sha256()?;
        if self.registry.health_report().iter().any(|slot| {
            slot.name == manifest.name
                && slot.version == Some(manifest.version)
                && slot.sha256.as_deref() == Some(digest.as_str())
        }) {
            return Ok(());
        }
        let payload = match self.fetch_payload(&manifest.name, &manifest.storage).await {
            Ok(bytes) => bytes,
            Err(err) => {
                self.registry
                    .record_rejection(name, manifest.version, err.to_string());
                return Err(err);
            }
        };
        self.registry.apply_snapshot_bytes(manifest, &payload)
    }

    /// Performs an initial load for each requested snapshot from the manifest KV bucket.
    pub async fn load_initial(&self, snapshots: &[SnapshotName]) -> Result<(), SnapshotError> {
        let bucket_label = format!("manifest bucket '{}'", self.manifest_bucket);
        let store = with_timeout(self.fetch_timeout, &bucket_label, async {
            self.jetstream
                .get_key_value(&self.manifest_bucket)
                .await
                .map_err(|err| {
                    SnapshotError::Store(format!(
                        "manifest bucket '{}': {err}",
                        self.manifest_bucket
                    ))
                })
        })
        .await?;

        for snapshot in snapshots {
            let key = snapshot.manifest_key();
            let key_label = format!("manifest '{key}'");
            let raw = with_timeout(self.fetch_timeout, &key_label, async {
                store
                    .get(key)
                    .await
                    .map_err(|err| SnapshotError::Store(format!("manifest get '{key}': {err}")))?
                    .ok_or_else(|| SnapshotError::NotFound {
                        name: snapshot.as_str().to_string(),
                    })
            })
            .await?;
            let manifest = decode_manifest(key, &raw)?;
            // `load_manifest` delegates all async I/O to `fetch_payload`, which applies
            // `self.fetch_timeout` and records any timeout rejection on the snapshot slot.
            self.load_manifest(&manifest).await?;
        }
        Ok(())
    }

    /// Watches the manifest KV bucket until the stream ends or `shutdown` flips to `true`.
    pub async fn watch_loop(
        &self,
        mut shutdown: watch::Receiver<bool>,
    ) -> Result<(), SnapshotError> {
        let bucket_label = format!("manifest bucket '{}'", self.manifest_bucket);
        let store = with_timeout(self.fetch_timeout, &bucket_label, async {
            self.jetstream
                .get_key_value(&self.manifest_bucket)
                .await
                .map_err(|err| {
                    SnapshotError::Store(format!(
                        "manifest bucket '{}': {err}",
                        self.manifest_bucket
                    ))
                })
        })
        .await?;

        let watch_label = format!("manifest watch '{}'", self.manifest_bucket);
        let mut watch = with_timeout(self.fetch_timeout, &watch_label, async {
            store.watch_all().await.map_err(|err| {
                SnapshotError::Store(format!("manifest watch '{}': {err}", self.manifest_bucket))
            })
        })
        .await?;

        loop {
            tokio::select! {
                changed = shutdown.changed() => {
                    if changed.is_err() || *shutdown.borrow() {
                        return Ok(());
                    }
                }
                next = watch.next() => {
                    match next {
                        None => return Ok(()),
                        Some(Err(err)) => {
                            return Err(SnapshotError::Store(format!("manifest watch stream: {err}")));
                        }
                        Some(Ok(entry)) => {
                            if entry.operation != kv::Operation::Put {
                                debug!(key = %entry.key, op = ?entry.operation, "ignoring non-put snapshot manifest event");
                                continue;
                            }
                            let Some(name) = manifest_key_snapshot(&entry.key) else {
                                debug!(key = %entry.key, "ignoring non-manifest key in snapshot manifest bucket");
                                continue;
                            };
                            let manifest = match decode_manifest(&entry.key, &entry.value) {
                                Ok(manifest) => manifest,
                                Err(err) => {
                                    self.registry.record_rejection(name, 0, err.to_string());
                                    warn!(key = %entry.key, error = %err, "rejected invalid snapshot manifest");
                                    continue;
                                }
                            };
                            if let Err(err) = self.load_manifest(&manifest).await {
                                warn!(
                                    snapshot = %manifest.name,
                                    version = manifest.version,
                                    error = %err,
                                    "rejected snapshot update; preserving previous valid version"
                                );
                            }
                        }
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::pin::Pin;
    use std::task::{Context, Poll};
    use tokio::io::{AsyncRead, ReadBuf};

    struct PendingReader;

    impl AsyncRead for PendingReader {
        fn poll_read(
            self: Pin<&mut Self>,
            _cx: &mut Context<'_>,
            _buf: &mut ReadBuf<'_>,
        ) -> Poll<std::io::Result<()>> {
            Poll::Pending
        }
    }

    #[tokio::test]
    async fn stalled_object_read_returns_timeout_error() {
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            with_timeout(Duration::from_millis(20), "object 'b/o'", async {
                let buf = read_bounded(PendingReader, 16, "b/o").await?;
                Ok(Bytes::from(buf))
            }),
        )
        .await
        .expect("bounded fetch must not hang");

        let err = result.expect_err("stalled read must return timeout error");
        assert!(
            matches!(
                err,
                SnapshotError::Store(ref msg)
                    if msg.contains("timed out") && msg.contains("object 'b/o'")
            ),
            "unexpected error: {err:?}"
        );
    }
}
