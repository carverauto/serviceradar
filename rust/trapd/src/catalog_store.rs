//! Shipped and operator MIB catalog loading, SHA-256 verification, caching,
//! atomic hot-swap, and rollback (Decisions 4 & 5).

use crate::metrics::Metrics;
use anyhow::{Context, Result};
use futures::StreamExt;
use serde::{Deserialize, Serialize};
use snmp_mib::Catalog;
use snmp_trap::{LayeredCatalog, catalog_digest_hex};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use tokio::io::AsyncReadExt;
use tokio::sync::watch;

const ACTIVE_FILE: &str = "active.json";

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
struct ActiveState {
    #[serde(default)]
    shipped_digest: Option<String>,
    #[serde(default)]
    operator_digest: Option<String>,
    #[serde(default)]
    previous_operator_digest: Option<String>,
}

/// Manages shipped and operator MIB catalogs with atomic swaps via a `watch` channel.
pub struct CatalogManager {
    cache_dir: PathBuf,
    metrics: Arc<Metrics>,
    tx: watch::Sender<Arc<LayeredCatalog>>,
    state: Mutex<ActiveState>,
}

impl CatalogManager {
    /// Loads the optional shipped catalog and restores the last activated
    /// operator layer from `<state_dir>/catalogs` so restarts work offline.
    pub fn load(
        state_dir: &Path,
        shipped_path: Option<&Path>,
        metrics: Arc<Metrics>,
    ) -> Result<Self> {
        let cache_dir = state_dir.join("catalogs");
        fs::create_dir_all(&cache_dir)
            .with_context(|| format!("failed to create catalog cache {}", cache_dir.display()))?;

        let mut state = read_active_state(&cache_dir).unwrap_or_default();
        let mut shipped: Option<(Arc<Catalog>, String)> = None;

        if let Some(path) = shipped_path {
            match fs::read(path) {
                Ok(bytes) => match Catalog::from_bytes(&bytes) {
                    Ok(catalog) => {
                        let digest = catalog_digest_hex(&bytes);
                        log::info!(
                            "Loaded shipped MIB catalog ({} entries, sha256={})",
                            catalog.len(),
                            digest
                        );
                        state.shipped_digest = Some(digest.clone());
                        shipped = Some((Arc::new(catalog), digest));
                    }
                    Err(err) => {
                        metrics.catalog_errors.fetch_add(1, Ordering::Relaxed);
                        log::error!(
                            "Shipped MIB catalog at {} failed validation: {err}",
                            path.display()
                        );
                    }
                },
                Err(err) => {
                    metrics.catalog_errors.fetch_add(1, Ordering::Relaxed);
                    log::warn!(
                        "Shipped MIB catalog at {} not readable: {err}",
                        path.display()
                    );
                }
            }
        }

        let mut operator: Option<(Arc<Catalog>, String)> = None;
        if let Some(digest) = state.operator_digest.clone() {
            match load_cached_operator(&cache_dir, &digest) {
                Ok(catalog) => {
                    log::info!(
                        "Restored cached operator MIB catalog ({} entries, sha256={})",
                        catalog.len(),
                        digest
                    );
                    operator = Some((Arc::new(catalog), digest));
                }
                Err(err) => {
                    metrics.catalog_errors.fetch_add(1, Ordering::Relaxed);
                    log::error!("Cached operator catalog {digest} failed restore: {err:#}");
                    state.operator_digest = None;
                }
            }
        }

        let layered = Arc::new(LayeredCatalog::with_digests(shipped, operator));
        metrics.set_catalog_digests(
            layered.shipped_digest().map(str::to_string),
            layered.operator_digest().map(str::to_string),
        );
        let (tx, _rx) = watch::channel(layered);
        Ok(Self {
            cache_dir,
            metrics,
            tx,
            state: Mutex::new(state),
        })
    }

    /// Returns a watch receiver yielding the current immutable [`LayeredCatalog`].
    pub fn subscribe(&self) -> watch::Receiver<Arc<LayeredCatalog>> {
        self.tx.subscribe()
    }

    /// Returns the currently active catalog snapshot.
    pub fn current(&self) -> Arc<LayeredCatalog> {
        self.tx.borrow().clone()
    }

    /// Verifies digest and full catalog structure, caches to `state_dir`,
    /// atomically swaps the operator layer, and keeps the previous version.
    ///
    /// On any error the currently active catalog remains untouched.
    pub fn activate_operator_bytes(&self, expected_digest: &str, bytes: &[u8]) -> Result<()> {
        let expected = expected_digest.trim().to_ascii_lowercase();
        let actual = catalog_digest_hex(bytes);
        if actual != expected {
            self.metrics.catalog_errors.fetch_add(1, Ordering::Relaxed);
            anyhow::bail!("operator catalog digest mismatch: expected {expected}, got {actual}");
        }

        let catalog = Catalog::from_bytes(bytes).map_err(|err| {
            self.metrics.catalog_errors.fetch_add(1, Ordering::Relaxed);
            anyhow::anyhow!("operator catalog validation failed: {err}")
        })?;

        let target_path = self.cache_dir.join(format!("{actual}.bin"));
        if !target_path.exists() {
            atomic_write(&target_path, bytes).inspect_err(|_| {
                self.metrics.catalog_errors.fetch_add(1, Ordering::Relaxed);
            })?;
        }

        let new_layered = {
            let mut state = self.state.lock().unwrap();
            let prev = state.operator_digest.clone();
            let next_state = ActiveState {
                shipped_digest: state.shipped_digest.clone(),
                operator_digest: Some(actual.clone()),
                previous_operator_digest: if prev.as_deref() == Some(actual.as_str()) {
                    state.previous_operator_digest.clone()
                } else {
                    prev
                },
            };
            let state_json = serde_json::to_vec(&next_state)?;
            atomic_write(&self.cache_dir.join(ACTIVE_FILE), &state_json).inspect_err(|_| {
                self.metrics.catalog_errors.fetch_add(1, Ordering::Relaxed);
            })?;
            *state = next_state.clone();
            prune_old_operator_files(&self.cache_dir, &next_state);
            Arc::new(
                self.tx
                    .borrow()
                    .with_operator(Some((Arc::new(catalog), actual.clone()))),
            )
        };

        self.tx.send_replace(new_layered.clone());
        self.metrics.catalog_swaps.fetch_add(1, Ordering::Relaxed);
        self.metrics.set_catalog_digests(
            new_layered.shipped_digest().map(str::to_string),
            new_layered.operator_digest().map(str::to_string),
        );
        log::info!("Activated operator MIB catalog sha256={actual}");
        Ok(())
    }

    /// Rolls back to the previously activated operator layer stored in cache.
    #[cfg(test)]
    pub fn rollback_operator(&self) -> Result<()> {
        let prev_digest = {
            let state = self.state.lock().unwrap();
            state
                .previous_operator_digest
                .clone()
                .ok_or_else(|| anyhow::anyhow!("no previous operator catalog to roll back to"))?
        };
        let bytes = fs::read(self.cache_dir.join(format!("{prev_digest}.bin")))
            .with_context(|| format!("previous operator catalog {prev_digest} not in cache"))?;
        self.activate_operator_bytes(&prev_digest, &bytes)
    }
}

/// Watches the configured NATS KV pointer and fetches referenced operator
/// layer objects from the NATS Object Store.
pub async fn watch_operator_layer(
    manager: Arc<CatalogManager>,
    js: async_nats::jetstream::Context,
    kv_bucket: String,
    kv_key: String,
    obj_bucket: String,
) {
    let mut backoff = std::time::Duration::from_secs(2);
    loop {
        if let Err(err) = watch_once(&manager, &js, &kv_bucket, &kv_key, &obj_bucket).await {
            log::warn!("operator MIB watcher error (retrying in {backoff:?}): {err:#}");
            tokio::time::sleep(backoff).await;
            backoff = (backoff * 2).min(std::time::Duration::from_secs(30));
        } else {
            backoff = std::time::Duration::from_secs(2);
        }
    }
}

async fn watch_once(
    manager: &CatalogManager,
    js: &async_nats::jetstream::Context,
    kv_bucket: &str,
    kv_key: &str,
    obj_bucket: &str,
) -> Result<()> {
    let kv = js
        .get_key_value(kv_bucket)
        .await
        .with_context(|| format!("failed to open KV bucket {kv_bucket}"))?;
    let store = js
        .get_object_store(obj_bucket)
        .await
        .with_context(|| format!("failed to open object store {obj_bucket}"))?;

    let mut watcher = kv
        .watch(kv_key)
        .await
        .with_context(|| format!("failed to watch KV key {kv_bucket}/{kv_key}"))?;

    while let Some(entry) = watcher.next().await {
        let entry = entry?;
        let Some(digest) = parse_pointer_digest(&entry.value) else {
            continue;
        };
        if manager.current().operator_digest() == Some(digest.as_str()) {
            continue;
        }
        let mut obj = store
            .get(&digest)
            .await
            .with_context(|| format!("failed to fetch operator catalog object {digest}"))?;
        let mut bytes = Vec::new();
        obj.read_to_end(&mut bytes).await?;
        if let Err(err) = manager.activate_operator_bytes(&digest, &bytes) {
            log::error!("Rejected operator MIB catalog {digest}: {err:#}");
        }
    }
    Ok(())
}

/// Parses either a raw hex SHA-256 string or a JSON object `{"digest": "..."}`.
pub(crate) fn parse_pointer_digest(value: &[u8]) -> Option<String> {
    let text = std::str::from_utf8(value).ok()?.trim();
    if text.is_empty() {
        return None;
    }
    let candidate = if text.starts_with('{') {
        let parsed: serde_json::Value = serde_json::from_str(text).ok()?;
        parsed
            .get("digest")
            .or_else(|| parsed.get("sha256"))
            .and_then(serde_json::Value::as_str)?
            .trim()
            .to_string()
    } else {
        text.to_string()
    };
    let clean = candidate
        .strip_prefix("sha256:")
        .unwrap_or(&candidate)
        .to_ascii_lowercase();
    (clean.len() == 64 && clean.bytes().all(|b| b.is_ascii_hexdigit())).then_some(clean)
}

fn load_cached_operator(cache_dir: &Path, digest: &str) -> Result<Catalog> {
    let path = cache_dir.join(format!("{digest}.bin"));
    let bytes = fs::read(&path)
        .with_context(|| format!("failed to read cached operator catalog {}", path.display()))?;
    let actual = catalog_digest_hex(&bytes);
    if actual != digest {
        anyhow::bail!("cached catalog digest mismatch: expected {digest}, got {actual}");
    }
    Catalog::from_bytes(&bytes).map_err(|e| anyhow::anyhow!("cached catalog invalid: {e}"))
}

fn read_active_state(cache_dir: &Path) -> Result<ActiveState> {
    let bytes = fs::read(cache_dir.join(ACTIVE_FILE))?;
    Ok(serde_json::from_slice(&bytes)?)
}

fn atomic_write(path: &Path, bytes: &[u8]) -> Result<()> {
    let tmp = path.with_extension("tmp");
    {
        let mut f = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, path)?;
    if let Some(parent) = path.parent()
        && let Ok(dir) = File::open(parent)
    {
        let _ = dir.sync_all();
    }
    Ok(())
}

fn prune_old_operator_files(cache_dir: &Path, state: &ActiveState) {
    let keep_cur = state.operator_digest.as_deref();
    let keep_prev = state.previous_operator_digest.as_deref();
    let Ok(entries) = fs::read_dir(cache_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let Some(digest) = name.strip_suffix(".bin") else {
            continue;
        };
        if Some(digest) != keep_cur && Some(digest) != keep_prev {
            let _ = fs::remove_file(&path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use snmp_mib::{Definition, Kind, Severity, write_catalog};

    fn synth_catalog(name: &str, severity: Severity) -> (Vec<u8>, String) {
        let bytes = write_catalog(&[Definition::new(
            vec![1, 3, 6, 1, 4, 1, 99999, 0, 1],
            name,
            "SYNTH-MIB",
            "operator",
            Kind::Notification,
        )
        .with_severity(Some(severity))])
        .unwrap();
        let digest = catalog_digest_hex(&bytes);
        (bytes, digest)
    }

    #[test]
    fn activates_swaps_persists_and_rolls_back_operator_catalog() {
        let dir = tempfile::tempdir().unwrap();
        let metrics = Arc::new(Metrics::default());
        let (v1, d1) = synth_catalog("trapV1", Severity::Low);
        let (v2, d2) = synth_catalog("trapV2", Severity::High);

        let mgr = CatalogManager::load(dir.path(), None, Arc::clone(&metrics)).unwrap();
        mgr.activate_operator_bytes(&d1, &v1).unwrap();
        assert_eq!(mgr.current().operator_digest(), Some(d1.as_str()));

        // Corrupted payload with wrong digest is rejected and retains v1.
        assert!(mgr.activate_operator_bytes(&d2, b"corrupt").is_err());
        assert_eq!(mgr.current().operator_digest(), Some(d1.as_str()));
        assert_eq!(metrics.catalog_errors.load(Ordering::Relaxed), 1);

        // Valid v2 swaps cleanly and keeps v1 for rollback.
        mgr.activate_operator_bytes(&d2, &v2).unwrap();
        assert_eq!(mgr.current().operator_digest(), Some(d2.as_str()));
        assert_eq!(metrics.catalog_swaps.load(Ordering::Relaxed), 2);

        // Rollback restores v1.
        mgr.rollback_operator().unwrap();
        assert_eq!(mgr.current().operator_digest(), Some(d1.as_str()));

        // Fresh manager restores active state offline.
        let reloaded = CatalogManager::load(dir.path(), None, metrics).unwrap();
        assert_eq!(reloaded.current().operator_digest(), Some(d1.as_str()));
    }

    #[test]
    fn parses_raw_and_json_pointer_digests() {
        let hex = "a".repeat(64);
        assert_eq!(parse_pointer_digest(hex.as_bytes()), Some(hex.clone()));
        assert_eq!(
            parse_pointer_digest(format!(r#"{{"digest":"sha256:{hex}"}}"#).as_bytes()),
            Some(hex)
        );
        assert_eq!(parse_pointer_digest(b"not-a-digest"), None);
    }
}
