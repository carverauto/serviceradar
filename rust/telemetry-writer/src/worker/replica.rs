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

//! Replica-wide services on one thread: snapshot loading and watching, the
//! snapshot epoch, the cutover marker probe, and the metrics/health publisher
//! that sums every worker's counters.


use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use bytes::Bytes;
use prost::Message;
use serviceradar_metric_proto::pb::{Metric, MetricBatch, MetricPoint, MetricResource, StringMapEntry};
use snapshot_client::{NatsSnapshotWatcher, SnapshotName, SnapshotRegistry};
use tokio::sync::watch;
use tracing::{debug, warn};

use super::health::unix_now_ms;
use super::health::{CutoverGate, HealthProbeState, SnapshotEpochs, WarehouseMetricsPayload};
use super::nats::connect_nats;
use super::{
    METRICS_INGESTION_LANES_SUBJECT, METRICS_WAREHOUSE_SUBJECT, REPLICA_HEALTH_SUBJECT,
    WriterConfig,
};

pub(super) struct ReplicaServices {
    pub(super) config: WriterConfig,
    pub(super) snapshots: Arc<SnapshotRegistry>,
    pub(super) epochs: Arc<SnapshotEpochs>,
    pub(super) cutover_gate: Arc<CutoverGate>,
    pub(super) health: Arc<HealthProbeState>,
    pub(super) shutdown_rx: watch::Receiver<bool>,
}

impl ReplicaServices {
    pub(super) async fn run(mut self) -> Result<()> {
        let Some(client) = self.connect().await else {
            return Ok(());
        };
        let exposure = match self.config.stream_load_config() {
            Some(config) => Some(super::exposure::start(client.clone(), config).await?),
            None => None,
        };
        let js = async_nats::jetstream::new(client.clone());
        let watcher = Arc::new(
            NatsSnapshotWatcher::new(
                js.clone(),
                self.config.snapshot_manifest_bucket.clone(),
                Arc::clone(&self.snapshots),
            )
            .with_max_payload_bytes(self.config.snapshot_max_payload_bytes),
        );
        let watch_task = {
            let watcher = Arc::clone(&watcher);
            let shutdown = self.shutdown_rx.clone();
            tokio::task::spawn_local(async move {
                loop {
                    if let Err(err) = watcher.watch_loop(shutdown.clone()).await {
                        warn!(error = %err, "snapshot manifest watch failed; restarting");
                    }
                    if *shutdown.borrow() {
                        return;
                    }
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            })
        };

        let active: Vec<&'static str> = self
            .config
            .active_datasets()
            .iter()
            .map(|d| d.snapshot_key())
            .collect();
        let required: Vec<_> = SnapshotName::ALL.into_iter()
            .filter(|name| active.iter().any(|key| snapshot_client::required_snapshots_for_dataset(key).contains(name)))
            .collect();
        let mut snapshot_tick = tokio::time::interval(Duration::from_millis(500));
        let mut publish_tick = tokio::time::interval(self.config.health_publish_interval);
        publish_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut last_signature = u64::MAX;
        let mut last_refresh: Option<tokio::time::Instant> = None;

        loop {
            tokio::select! {
                changed = self.shutdown_rx.changed() => {
                    if changed.is_err() || *self.shutdown_rx.borrow() {
                        break;
                    }
                }
                _ = snapshot_tick.tick() => {
                    let due = last_refresh
                        .is_none_or(|t| t.elapsed() >= Duration::from_secs(2));
                    if due {
                        last_refresh = Some(tokio::time::Instant::now());
                        refresh_snapshots(&watcher, &required).await;
                    }
                    let signature = snapshot_signature(&self.snapshots);
                    if signature != last_signature {
                        last_signature = signature;
                        self.epochs.bump();
                    }
                    if !self.cutover_gate.is_open() {
                        self.cutover_gate
                            .probe_kv(
                                &js,
                                &self.config.cutover_marker_bucket,
                                &self.config.cutover_marker_key,
                            )
                            .await;
                    }
                }
                _ = publish_tick.tick() => {
                    self.publish_metrics(&client).await;
                }
            }
        }
        if let Some(task) = exposure {
            task.abort();
        }
        watch_task.abort();
        let flush_timeout = self
            .config
            .shutdown_drain_timeout
            .min(Duration::from_secs(2));
        let _ = tokio::time::timeout(flush_timeout, client.flush()).await;
        Ok(())
    }

    async fn connect(&mut self) -> Option<async_nats::Client> {
        let mut backoff = Duration::from_millis(250);
        loop {
            match connect_nats(&self.config, "replica").await {
                Ok(client) => return Some(client),
                Err(err) => {
                    warn!(error = %format!("{err:#}"), "replica NATS connect failed; retrying")
                }
            }
            tokio::select! {
                _ = tokio::time::sleep(backoff) => {}
                changed = self.shutdown_rx.changed() => {
                    if changed.is_err() || *self.shutdown_rx.borrow() {
                        return None;
                    }
                }
            }
            backoff = (backoff * 2).min(Duration::from_secs(10));
        }
    }

    async fn publish_metrics(&self, client: &async_nats::Client) {
        let workers = self.health.worker_snapshots();
        let totals = super::health::aggregate(&workers);
        let now = unix_now_ms();
        let mut report = self.health.report();
        use super::routing::{DEFAULT_CONSUMER_BASE, active_bindings, block_durable_name, durable_name};
        for binding in active_bindings(&self.config.active_datasets()) {
            if binding.block_leased {
                report.required_streams.extend(self.config.ordered_block_ids.iter().map(|&block| {
                    block_durable_name(DEFAULT_CONSUMER_BASE, binding.consumer, block)
                }));
            } else {
                if binding.consumer == "NETFLOW_RAW" {
                    report.required_streams.extend(super::routing::extra_flow_durables());
                }
                report.required_streams.push(durable_name(DEFAULT_CONSUMER_BASE, binding.consumer));
            }
        }
        let warehouse = WarehouseMetricsPayload {
            replica_id: self.config.replica_id.clone(),
            backend: if self.config.starrocks_enabled() {
                "starrocks"
            } else {
                "cnpg"
            },
            rows_stored: totals.rows_stored,
            batches_flushed: totals.batches_flushed,
            quarantined: totals.quarantined,
            dead_letters: totals.dead_letters,
            leaf_source_messages: totals.leaf_source_messages,
            reported_at_unix_ms: now,
            per_dataset_rows: report.per_dataset_rows.clone(),
        };
        let lanes = serde_json::json!({
            "replica_id": self.config.replica_id,
            "ready": self.health.is_ready(),
            "cutover_open": self.cutover_gate.is_open(),
            "totals": totals,
            "workers": workers,
            "reported_at_unix_ms": now,
        });

        for (subject, data) in [
            (METRICS_WAREHOUSE_SUBJECT, serde_json::json!(warehouse)),
            (METRICS_INGESTION_LANES_SUBJECT, lanes),
        ] {
            let batch = runtime_batch(subject, &self.config.replica_id, now, &data);
            if let Err(err) = client.publish(subject, batch.encode_to_vec().into()).await {
                debug!(subject, error = %err, "metrics publish failed");
            }
        }
        publish_json(client, REPLICA_HEALTH_SUBJECT, &report).await;
    }
}

async fn refresh_snapshots(watcher: &NatsSnapshotWatcher, required: &[SnapshotName]) {
    for &name in required {
        if let Err(err) = watcher.load_initial(&[name]).await {
            debug!(snapshot = name.as_str(), error = %err, "snapshot refresh failed");
        }
    }
}

fn snapshot_signature(snapshots: &SnapshotRegistry) -> u64 {
    snapshots
        .health_report()
        .iter()
        .enumerate()
        .fold(0u64, |acc, (i, h)| {
            let v = h.version.map_or(0, |v| v.wrapping_add(1));
            acc.rotate_left(7) ^ v.wrapping_mul(i as u64 * 2 + 1)
        })
}

async fn publish_json<T: serde::Serialize>(
    client: &async_nats::Client,
    subject: &'static str,
    v: &T,
) {
    match serde_json::to_vec(v) {
        Ok(payload) => {
            if let Err(err) = client.publish(subject, Bytes::from(payload)).await {
                debug!(subject, error = %err, "metrics publish failed");
            }
        }
        Err(err) => debug!(subject, error = %err, "metrics encode failed"),
    }
}

fn runtime_batch(subject: &str, replica: &str, now: u64, data: &serde_json::Value) -> MetricBatch {
    use serde_json::Value;
    fn append(batch: &mut MetricBatch, name: &str, data: &Value, tags: &[StringMapEntry]) {
        let value = match data {
            Value::Object(fields) => {
                for (key, item) in fields {
                    if !matches!(key.as_str(), "reported_at_unix_ms" | "worker_id") {
                        append(batch, &format!("{name}.{key}"), item, tags);
                    }
                }
                return;
            }
            Value::Array(items) => {
                for (i, item) in items.iter().enumerate() {
                    let mut tags = tags.to_vec();
                    tags.push(StringMapEntry {
                        key: "worker_id".into(),
                        value: item["worker_id"].as_u64().unwrap_or(i as u64).to_string(),
                    });
                    append(batch, name, item, &tags);
                }
                return;
            }
            Value::Bool(b) => f64::from(u8::from(*b)),
            Value::Number(n) => n.as_f64().unwrap(),
            _ => return,
        };
        batch.metrics.push(Metric {
            name: name.into(),
            metric_type: "gauge".into(),
            kind: 1,
            tags: tags.to_vec(),
            points: vec![MetricPoint {
                value,
                observed_at_unix_nano: batch.emitted_at_unix_nano,
                ..Default::default()
            }],
            ..Default::default()
        });
    }

    let mut batch = MetricBatch {
        schema_version: "serviceradar.metric.v1".into(),
        emitted_at_unix_nano: now * 1_000_000,
        resource: Some(MetricResource {
            agent_id: replica.into(),
            gateway_id: "telemetry-writer".into(),
            partition: "default".into(),
            service_name: "telemetry-writer".into(),
            ..Default::default()
        }),
        ..Default::default()
    };
    let mut tags = vec![StringMapEntry { key: "replica_id".into(), value: replica.into() }];
    if let Some(backend) = data["backend"].as_str() {
        tags.push(StringMapEntry { key: "backend".into(), value: backend.into() });
    }
    append(&mut batch, subject.trim_start_matches("metrics."), data, &tags);
    batch
}

#[test]
fn runtime_reports_use_metric_v1_outside_the_health_channel() {
    use crate::arena::ScratchArena;
    use crate::tables::{DatasetId, TableId};
    use crate::transforms::logs::tests::{msg, ndjson_sinks, rows};
    use crate::transforms::{TransformContext, TransformOutcome, TransformOutputs, dispatch_dataset};

    let registry = SnapshotRegistry::new();
    let context = TransformContext { snapshots: &registry, starrocks_enabled: true, msg_idx: 0 };
    assert!(!REPLICA_HEALTH_SUBJECT.starts_with("metrics."));
    for (subject, data, name) in [
        (METRICS_WAREHOUSE_SUBJECT, serde_json::json!({"rows_stored": 7}), "event_writer.warehouse.rows_stored"),
        (METRICS_INGESTION_LANES_SUBJECT, serde_json::json!({"workers":[{"worker_id":2,"rows":7}]}), "ingestion_lanes.workers.rows"),
    ] {
        let bytes = runtime_batch(subject, "example", 123, &data).encode_to_vec();
        let batch = MetricBatch::decode(bytes.as_slice()).unwrap();
        assert_eq!(batch.schema_version, "serviceradar.metric.v1");
        assert_eq!(batch.metrics.len(), 1);
        assert_eq!(batch.metrics[0].name, name);
        assert_eq!(batch.metrics[0].points[0].value, 7.0);
        assert_eq!(batch.metrics[0].points[0].observed_at_unix_nano, 123_000_000);
        let mut sinks = ndjson_sinks();
        let result = dispatch_dataset(
            DatasetId::Metrics, &msg(subject, &bytes), &context, &mut ScratchArena::with_defaults(),
            &mut sinks, &mut TransformOutputs::default(),
        ).unwrap();
        assert_eq!(result, TransformOutcome::Stored);
        assert_eq!(rows(&sinks, TableId::TimeseriesMetrics).len(), 1);
    }
}
