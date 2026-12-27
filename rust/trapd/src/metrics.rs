//! Decision 13 trapd metrics published on `metrics.trapd.<instance>`.
//!
//! Source IP addresses are never recorded as metric labels.

use serde::Serialize;
use std::fmt;
use std::sync::RwLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Clone, Debug, Default, Serialize, PartialEq, Eq)]
pub struct CatalogDigests {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shipped_digest: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub operator_digest: Option<String>,
}

/// Serializable snapshot emitted to `metrics.trapd.<instance>`.
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct MetricsSnapshot {
    pub instance: String,
    pub timestamp_ms: u64,
    pub received: u64,
    pub malformed: u64,
    pub published: u64,
    pub failed: u64,
    pub spooled: u64,
    pub replayed: u64,
    pub truncated_datagrams: u64,
    pub inform_answered: u64,
    pub inform_deduped: u64,
    pub inform_dropped_unanswered: u64,
    pub kernel_drops: u64,
    pub granted_buf_bytes: u64,
    pub spool_bytes: u64,
    pub spool_batches: u64,
    pub catalog_swaps: u64,
    pub catalog_errors: u64,
    pub catalog: CatalogDigests,
}

/// Lock-free counters updated by workers, publisher, spool, and catalog manager.
#[derive(Default)]
pub struct Metrics {
    pub received: AtomicU64,
    pub malformed: AtomicU64,
    pub published: AtomicU64,
    pub failed: AtomicU64,
    pub spooled: AtomicU64,
    pub replayed: AtomicU64,
    pub truncated_datagrams: AtomicU64,
    pub inform_answered: AtomicU64,
    pub inform_deduped: AtomicU64,
    pub inform_dropped_unanswered: AtomicU64,
    pub kernel_drops: AtomicU64,
    pub granted_buf_bytes: AtomicU64,
    pub spool_bytes: AtomicU64,
    pub spool_batches: AtomicU64,
    pub catalog_swaps: AtomicU64,
    pub catalog_errors: AtomicU64,
    catalog: RwLock<CatalogDigests>,
}

impl Metrics {
    pub fn set_catalog_digests(&self, shipped: Option<String>, operator: Option<String>) {
        if let Ok(mut guard) = self.catalog.write() {
            guard.shipped_digest = shipped;
            guard.operator_digest = operator;
        }
    }

    pub fn set_spool_level(&self, bytes: u64, batches: u64) {
        self.spool_bytes.store(bytes, Ordering::Relaxed);
        self.spool_batches.store(batches, Ordering::Relaxed);
    }

    pub fn snapshot(&self, instance: &str) -> MetricsSnapshot {
        let timestamp_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        let catalog = self.catalog.read().map(|g| g.clone()).unwrap_or_default();
        MetricsSnapshot {
            instance: instance.to_string(),
            timestamp_ms,
            received: self.received.load(Ordering::Relaxed),
            malformed: self.malformed.load(Ordering::Relaxed),
            published: self.published.load(Ordering::Relaxed),
            failed: self.failed.load(Ordering::Relaxed),
            spooled: self.spooled.load(Ordering::Relaxed),
            replayed: self.replayed.load(Ordering::Relaxed),
            truncated_datagrams: self.truncated_datagrams.load(Ordering::Relaxed),
            inform_answered: self.inform_answered.load(Ordering::Relaxed),
            inform_deduped: self.inform_deduped.load(Ordering::Relaxed),
            inform_dropped_unanswered: self.inform_dropped_unanswered.load(Ordering::Relaxed),
            kernel_drops: self.kernel_drops.load(Ordering::Relaxed),
            granted_buf_bytes: self.granted_buf_bytes.load(Ordering::Relaxed),
            spool_bytes: self.spool_bytes.load(Ordering::Relaxed),
            spool_batches: self.spool_batches.load(Ordering::Relaxed),
            catalog_swaps: self.catalog_swaps.load(Ordering::Relaxed),
            catalog_errors: self.catalog_errors.load(Ordering::Relaxed),
            catalog,
        }
    }

    pub async fn report_loop(
        &self,
        instance: String,
        interval: Duration,
        client: async_nats::Client,
        subject: String,
    ) {
        let mut ticker = tokio::time::interval(interval);
        loop {
            ticker.tick().await;
            let snap = self.snapshot(&instance);
            log::info!("SNMP traps: {self}");
            if let Ok(payload) = serde_json::to_vec(&snap)
                && let Err(err) = client.publish(subject.clone(), payload.into()).await
            {
                log::warn!("failed to publish trapd metrics to {subject}: {err}");
            }
        }
    }
}

impl fmt::Display for Metrics {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "received: {}, malformed: {}, published: {}, failed: {}, spooled: {}, replayed: {}, kernel_drops: {}, granted_buf_bytes: {}",
            self.received.load(Ordering::Relaxed),
            self.malformed.load(Ordering::Relaxed),
            self.published.load(Ordering::Relaxed),
            self.failed.load(Ordering::Relaxed),
            self.spooled.load(Ordering::Relaxed),
            self.replayed.load(Ordering::Relaxed),
            self.kernel_drops.load(Ordering::Relaxed),
            self.granted_buf_bytes.load(Ordering::Relaxed),
        )
    }
}
