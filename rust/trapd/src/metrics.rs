//! Decision 13 trapd metrics published on `metrics.trapd.<instance>`.
//!
//! Source IP addresses are never recorded as metric labels.

use prost::encoding::{WireType, encode_key, encode_varint};
use serde::Serialize;
use std::fmt;
use std::sync::RwLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const METRIC_SCHEMA_VERSION: &str = "serviceradar.metric.v1";
const METRIC_KIND_GAUGE: u64 = 1;
const METRIC_KIND_SUM: u64 = 2;
const METRIC_TEMPORALITY_CUMULATIVE: u64 = 2;
const METRIC_VALUE_TYPE_UINT64: u64 = 3;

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

impl MetricsSnapshot {
    /// Encodes this snapshot as a canonical `serviceradar.metric.v1.MetricBatch` protobuf payload.
    pub fn encode_metric_batch_proto(&self) -> Vec<u8> {
        let emitted_at_ns = self.timestamp_ms.saturating_mul(1_000_000);
        let mut resource = Vec::new();
        pb_str(&mut resource, 4, "serviceradar-trapd");
        pb_entry(&mut resource, 20, "instance", &self.instance);
        if let Some(shipped) = &self.catalog.shipped_digest {
            pb_entry(&mut resource, 20, "catalog_shipped_digest", shipped);
        }
        if let Some(operator) = &self.catalog.operator_digest {
            pb_entry(&mut resource, 20, "catalog_operator_digest", operator);
        }

        let mut identity = Vec::new();
        pb_str(&mut identity, 1, "trapd-metrics");
        pb_str(&mut identity, 2, METRIC_SCHEMA_VERSION);
        pb_str(&mut identity, 3, &self.instance);
        pb_str(&mut identity, 4, "trapd");

        let mut batch = Vec::with_capacity(2048);
        pb_str(&mut batch, 1, METRIC_SCHEMA_VERSION);
        pb_bytes(&mut batch, 2, &resource);
        pb_bytes(&mut batch, 3, &identity);
        pb_u64(&mut batch, 6, emitted_at_ns);

        let metrics: [(&str, bool, &str, u64); 16] = [
            ("trapd.received", true, "1", self.received),
            ("trapd.malformed", true, "1", self.malformed),
            ("trapd.published", true, "1", self.published),
            ("trapd.failed", true, "1", self.failed),
            ("trapd.spooled", true, "1", self.spooled),
            ("trapd.replayed", true, "1", self.replayed),
            (
                "trapd.truncated_datagrams",
                true,
                "1",
                self.truncated_datagrams,
            ),
            ("trapd.inform_answered", true, "1", self.inform_answered),
            ("trapd.inform_deduped", true, "1", self.inform_deduped),
            (
                "trapd.inform_dropped_unanswered",
                true,
                "1",
                self.inform_dropped_unanswered,
            ),
            ("trapd.kernel_drops", true, "1", self.kernel_drops),
            (
                "trapd.granted_buf_bytes",
                false,
                "bytes",
                self.granted_buf_bytes,
            ),
            ("trapd.spool_bytes", false, "bytes", self.spool_bytes),
            ("trapd.spool_batches", false, "1", self.spool_batches),
            ("trapd.catalog_swaps", true, "1", self.catalog_swaps),
            ("trapd.catalog_errors", true, "1", self.catalog_errors),
        ];

        for (name, is_counter, unit, value) in metrics {
            let mut point = Vec::with_capacity(48);
            pb_f64(&mut point, 1, value as f64);
            let raw = value.to_string();
            pb_str(&mut point, 2, &raw);
            pb_u64(&mut point, 3, METRIC_VALUE_TYPE_UINT64);
            pb_u64(&mut point, 4, emitted_at_ns);

            let mut metric = Vec::with_capacity(96);
            pb_str(&mut metric, 1, name);
            if is_counter {
                pb_str(&mut metric, 2, "sum");
                pb_u64(&mut metric, 3, METRIC_KIND_SUM);
                pb_u64(&mut metric, 4, METRIC_TEMPORALITY_CUMULATIVE);
                pb_u64(&mut metric, 5, 1);
            } else {
                pb_str(&mut metric, 2, "gauge");
                pb_u64(&mut metric, 3, METRIC_KIND_GAUGE);
            }
            pb_str(&mut metric, 6, unit);
            pb_bytes(&mut metric, 20, &point);
            pb_entry(&mut metric, 30, "instance", &self.instance);
            pb_bytes(&mut batch, 20, &metric);
        }

        batch
    }
}

fn pb_bytes(buf: &mut Vec<u8>, tag: u32, val: &[u8]) {
    if !val.is_empty() {
        encode_key(tag, WireType::LengthDelimited, buf);
        encode_varint(val.len() as u64, buf);
        buf.extend_from_slice(val);
    }
}

fn pb_str(buf: &mut Vec<u8>, tag: u32, val: &str) {
    pb_bytes(buf, tag, val.as_bytes());
}

fn pb_u64(buf: &mut Vec<u8>, tag: u32, val: u64) {
    if val != 0 {
        encode_key(tag, WireType::Varint, buf);
        encode_varint(val, buf);
    }
}

fn pb_f64(buf: &mut Vec<u8>, tag: u32, val: f64) {
    if val != 0.0 {
        encode_key(tag, WireType::SixtyFourBit, buf);
        buf.extend_from_slice(&val.to_le_bytes());
    }
}

fn pb_entry(buf: &mut Vec<u8>, tag: u32, key: &str, val: &str) {
    let mut entry = Vec::with_capacity(key.len() + val.len() + 4);
    pb_str(&mut entry, 1, key);
    pb_str(&mut entry, 2, val);
    pb_bytes(buf, tag, &entry);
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
            let payload = snap.encode_metric_batch_proto();
            if let Err(err) = client.publish(subject.clone(), payload.into()).await {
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

#[cfg(test)]
mod tests {
    use super::*;
    use prost::Message;

    #[derive(Clone, PartialEq, Message)]
    struct TestStringMapEntry {
        #[prost(string, tag = "1")]
        key: String,
        #[prost(string, tag = "2")]
        value: String,
    }

    #[derive(Clone, PartialEq, Message)]
    struct TestMetricResource {
        #[prost(string, tag = "4")]
        service_name: String,
        #[prost(message, repeated, tag = "20")]
        attributes: Vec<TestStringMapEntry>,
    }

    #[derive(Clone, PartialEq, Message)]
    struct TestIngestIdentity {
        #[prost(string, tag = "1")]
        source: String,
        #[prost(string, tag = "2")]
        payload_kind: String,
        #[prost(string, tag = "3")]
        producer_id: String,
        #[prost(string, tag = "4")]
        producer_kind: String,
    }

    #[derive(Clone, PartialEq, Message)]
    struct TestMetricPoint {
        #[prost(double, tag = "1")]
        value: f64,
        #[prost(string, tag = "2")]
        raw_value: String,
        #[prost(uint64, tag = "3")]
        raw_value_type: u64,
        #[prost(uint64, tag = "4")]
        observed_at_unix_nano: u64,
    }

    #[derive(Clone, PartialEq, Message)]
    struct TestMetric {
        #[prost(string, tag = "1")]
        name: String,
        #[prost(string, tag = "2")]
        metric_type: String,
        #[prost(uint64, tag = "3")]
        kind: u64,
        #[prost(uint64, tag = "4")]
        temporality: u64,
        #[prost(bool, tag = "5")]
        is_monotonic: bool,
        #[prost(string, tag = "6")]
        unit: String,
        #[prost(message, repeated, tag = "20")]
        points: Vec<TestMetricPoint>,
        #[prost(message, repeated, tag = "30")]
        tags: Vec<TestStringMapEntry>,
    }

    #[derive(Clone, PartialEq, Message)]
    struct TestMetricBatch {
        #[prost(string, tag = "1")]
        schema_version: String,
        #[prost(message, optional, tag = "2")]
        resource: Option<TestMetricResource>,
        #[prost(message, optional, tag = "3")]
        ingest_identity: Option<TestIngestIdentity>,
        #[prost(uint64, tag = "6")]
        emitted_at_unix_nano: u64,
        #[prost(message, repeated, tag = "20")]
        metrics: Vec<TestMetric>,
    }

    #[test]
    fn encodes_canonical_metric_batch_proto_with_all_16_metrics() {
        let snap = MetricsSnapshot {
            instance: "trapd-a".to_string(),
            timestamp_ms: 1_750_000_000_123,
            received: 100,
            malformed: 2,
            published: 98,
            failed: 1,
            spooled: 3,
            replayed: 4,
            truncated_datagrams: 5,
            inform_answered: 6,
            inform_deduped: 7,
            inform_dropped_unanswered: 8,
            kernel_drops: 9,
            granted_buf_bytes: 4_194_304,
            spool_bytes: 16_384,
            spool_batches: 2,
            catalog_swaps: 1,
            catalog_errors: 0,
            catalog: CatalogDigests {
                shipped_digest: Some("sha256:shipped".to_string()),
                operator_digest: None,
            },
        };

        let bytes = snap.encode_metric_batch_proto();
        let batch = TestMetricBatch::decode(bytes.as_slice()).expect("valid MetricBatch protobuf");

        assert_eq!(batch.schema_version, "serviceradar.metric.v1");
        assert_eq!(batch.emitted_at_unix_nano, 1_750_000_000_123_000_000);

        let res = batch.resource.expect("resource");
        assert_eq!(res.service_name, "serviceradar-trapd");
        assert_eq!(
            res.attributes,
            vec![
                TestStringMapEntry {
                    key: "instance".to_string(),
                    value: "trapd-a".to_string(),
                },
                TestStringMapEntry {
                    key: "catalog_shipped_digest".to_string(),
                    value: "sha256:shipped".to_string(),
                },
            ]
        );

        let id = batch.ingest_identity.expect("ingest_identity");
        assert_eq!(id.source, "trapd-metrics");
        assert_eq!(id.payload_kind, "serviceradar.metric.v1");
        assert_eq!(id.producer_id, "trapd-a");
        assert_eq!(id.producer_kind, "trapd");

        assert_eq!(batch.metrics.len(), 16);
        let expected = [
            ("trapd.received", "sum", 2, 2, true, "1", 100),
            ("trapd.malformed", "sum", 2, 2, true, "1", 2),
            ("trapd.published", "sum", 2, 2, true, "1", 98),
            ("trapd.failed", "sum", 2, 2, true, "1", 1),
            ("trapd.spooled", "sum", 2, 2, true, "1", 3),
            ("trapd.replayed", "sum", 2, 2, true, "1", 4),
            ("trapd.truncated_datagrams", "sum", 2, 2, true, "1", 5),
            ("trapd.inform_answered", "sum", 2, 2, true, "1", 6),
            ("trapd.inform_deduped", "sum", 2, 2, true, "1", 7),
            ("trapd.inform_dropped_unanswered", "sum", 2, 2, true, "1", 8),
            ("trapd.kernel_drops", "sum", 2, 2, true, "1", 9),
            (
                "trapd.granted_buf_bytes",
                "gauge",
                1,
                0,
                false,
                "bytes",
                4_194_304,
            ),
            ("trapd.spool_bytes", "gauge", 1, 0, false, "bytes", 16_384),
            ("trapd.spool_batches", "gauge", 1, 0, false, "1", 2),
            ("trapd.catalog_swaps", "sum", 2, 2, true, "1", 1),
            ("trapd.catalog_errors", "sum", 2, 2, true, "1", 0),
        ];

        for (m, (name, mtype, kind, temp, mono, unit, val)) in batch.metrics.iter().zip(expected) {
            assert_eq!(m.name, name);
            assert_eq!(m.metric_type, mtype);
            assert_eq!(m.kind, kind);
            assert_eq!(m.temporality, temp);
            assert_eq!(m.is_monotonic, mono);
            assert_eq!(m.unit, unit);
            assert_eq!(
                m.tags,
                vec![TestStringMapEntry {
                    key: "instance".to_string(),
                    value: "trapd-a".to_string(),
                }]
            );
            assert_eq!(m.points.len(), 1);
            let p = &m.points[0];
            assert_eq!(p.value, val as f64);
            assert_eq!(p.raw_value, val.to_string());
            assert_eq!(p.raw_value_type, 3);
            assert_eq!(p.observed_at_unix_nano, 1_750_000_000_123_000_000);
        }
    }
}
