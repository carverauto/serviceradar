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

//! Strictly thread-local shared-nothing [`CoreWorker`].
//!
//! One worker pulls from every enabled durable, transforms each message into
//! its per-table coalescers, stores due batches (StarRocks or CNPG), and
//! acknowledges a message only after every load holding its rows committed.

mod acks;
mod dlq;
mod flush;
mod ingest;
mod publish;
mod pull;

use std::collections::{HashMap, VecDeque};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use anyhow::{Context as _, Result};
use serviceradar_starrocks_load::{AdaptiveAdmission, AdmissionConfig};
use serviceradar_telemetry_proto::{DatasetFlushSettings, TelemetryWriterSettings};
use snapshot_client::SnapshotRegistry;
use tokio::sync::watch;
use tracing::{info, warn};

use self::flush::{Backoff, PendingLoad};
use self::pull::BindingState;
use super::WriterConfig;
use super::health::{CutoverGate, SnapshotEpochs, WorkerMetrics};
use super::nats::connect_nats;
use super::routing::{DEFAULT_CONSUMER_BASE, active_bindings, durable_name};
use super::store::{CnpgStore, StarRocksStore, TableStore, WorkerStore};
use crate::arena::{ScratchArena, TableRowSink};
use crate::coalescer::{MessageBatchTracker, TableCoalescer};
use crate::tables::{DatasetId, TableId};
use crate::transforms::TransformOutputs;

const READINESS_PROBE_INTERVAL: Duration = Duration::from_secs(5);
const HEARTBEAT_CHECK_INTERVAL: Duration = Duration::from_millis(500);

/// Source message kept until it is acknowledged or dead-lettered, so a
/// dead letter can carry its original bytes and headers.
pub(super) struct HeldSource {
    pub(super) message: async_nats::Message,
    pub(super) dataset: DatasetId,
}

/// `(binding index, consumer sequence)` of a held delivery.
pub(super) type HeldKey = (usize, u64);

/// Connections owned by one worker.
pub(super) struct Io {
    pub(super) client: async_nats::Client,
    pub(super) js: async_nats::jetstream::Context,
    pub(super) store: WorkerStore,
}

pub(in crate::worker) struct CoreWorker {
    worker_id: usize,
    config: WriterConfig,
    starrocks: bool,
    snapshots: Arc<SnapshotRegistry>,
    snapshot_keys: Vec<&'static str>,
    epochs: Arc<SnapshotEpochs>,
    local_epoch: u64,
    cutover_gate: Arc<CutoverGate>,
    metrics: Arc<WorkerMetrics>,
    shutdown_rx: watch::Receiver<bool>,
    active: Vec<DatasetId>,
    arena: ScratchArena,
    sinks: Vec<TableRowSink>,
    coalescers: Vec<TableCoalescer>,
    flush_settings: Vec<DatasetFlushSettings>,
    admission: Vec<AdaptiveAdmission>,
    admission_max: Vec<usize>,
    backoff: Backoff,
    tracker: MessageBatchTracker,
    outputs: TransformOutputs,
    pending_loads: VecDeque<PendingLoad>,
    held: HashMap<HeldKey, HeldSource>,
    bindings: Vec<BindingState>,
    store_ready: bool,
    last_store_probe: Option<Instant>,
    last_heartbeat: Instant,
}

impl CoreWorker {
    pub(in crate::worker) fn new(
        worker_id: usize,
        config: WriterConfig,
        snapshots: Arc<SnapshotRegistry>,
        epochs: Arc<SnapshotEpochs>,
        cutover_gate: Arc<CutoverGate>,
        metrics: Arc<WorkerMetrics>,
        shutdown_rx: watch::Receiver<bool>,
    ) -> Self {
        let format = config.effective_sink_format();
        let active = config.active_datasets();
        let snapshot_keys = active.iter().map(|d| d.snapshot_key()).collect();
        let bindings = active_bindings(&active)
            .into_iter()
            .map(|b| BindingState::new(b, durable_name(DEFAULT_CONSUMER_BASE, b.consumer)))
            .collect();
        let settings = config.initial_settings.clone();
        let admission_cfg = admission_config(
            &settings,
            settings.load_concurrency_min as usize,
            settings.load_concurrency_max as usize,
        );
        let mut worker = Self {
            worker_id,
            starrocks: config.starrocks_enabled(),
            snapshots,
            snapshot_keys,
            epochs,
            local_epoch: u64::MAX,
            cutover_gate,
            metrics,
            shutdown_rx,
            active,
            arena: ScratchArena::new(config.max_decompressed_bytes),
            sinks: TableId::ALL
                .iter()
                .map(|&t| TableRowSink::new(t, format, 64 * 1024, 1024))
                .collect(),
            coalescers: TableId::ALL
                .iter()
                .map(|&t| TableCoalescer::with_format(t, format))
                .collect(),
            flush_settings: TableId::ALL
                .iter()
                .map(|&t| settings.flush_for(flush_dataset(t)))
                .collect(),
            admission: TableId::ALL
                .iter()
                .map(|_| AdaptiveAdmission::new(admission_cfg))
                .collect(),
            admission_max: vec![admission_cfg.max_concurrency; TableId::COUNT],
            backoff: Backoff::new(
                Duration::from_millis(250),
                Duration::from_millis(settings.publish_retry_backoff_max_ms.max(1_000)),
            ),
            tracker: MessageBatchTracker::new(),
            outputs: TransformOutputs::with_capacity(256),
            pending_loads: VecDeque::new(),
            held: HashMap::new(),
            bindings,
            store_ready: false,
            last_store_probe: None,
            last_heartbeat: Instant::now(),
            config,
        };
        worker.sync_settings_if_changed();
        worker
    }

    fn shutting_down(&self) -> bool {
        *self.shutdown_rx.borrow()
    }

    /// Refreshes per-table flush settings and load-concurrency bounds once per epoch.
    fn sync_settings_if_changed(&mut self) {
        let latest = self.epochs.current();
        if latest == self.local_epoch {
            return;
        }
        self.local_epoch = latest;
        self.metrics
            .last_snapshot_epoch
            .store(latest, Ordering::Release);
        let base = &self.config.initial_settings;
        let snap = self.snapshots.settings.load();
        for table in TableId::ALL {
            let key = flush_dataset(table);
            let mut flush = base.flush_for(key);
            let (mut min, mut max) = (
                base.load_concurrency_min as usize,
                base.load_concurrency_max as usize,
            );
            if let Some(entry) = &snap {
                let s = &entry.value;
                flush.max_rows = s.flush_rows_for(key, flush.max_rows as usize) as u32;
                flush.max_bytes = s.flush_bytes_for(key, flush.max_bytes as usize) as u64;
                flush.max_age_ms = s.flush_age_ms_for(key, flush.max_age_ms);
                (min, max) = s.load_concurrency_bounds_for(key, min, max);
            }
            let cfg = admission_config(base, min, max);
            self.flush_settings[table.index()] = flush;
            self.admission[table.index()].update_config(cfg);
            self.admission_max[table.index()] = cfg.max_concurrency;
        }
    }

    pub(in crate::worker) async fn run(&mut self) -> Result<()> {
        let Some(client) = self.connect().await else {
            return Ok(());
        };
        let store = self.build_store()?;
        let mut io = Io {
            js: async_nats::jetstream::new(client.clone()),
            client,
            store,
        };
        info!(
            worker_id = self.worker_id,
            bindings = self.bindings.len(),
            "worker connected"
        );

        while !self.shutting_down() {
            self.sync_settings_if_changed();
            self.refresh_readiness(&mut io).await;
            if self.metrics.ready.load(Ordering::Acquire) {
                self.poll_bindings(&mut io).await;
            } else {
                let mut rx = self.shutdown_rx.clone();
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_millis(200)) => {}
                    _ = rx.changed() => {}
                }
            }
            self.flush_due(&mut io, false).await;
            self.heartbeat_if_due().await;
        }

        self.drain(&mut io).await;
        let _ = io.client.flush().await;
        info!(worker_id = self.worker_id, "worker stopped cleanly");
        Ok(())
    }

    /// Graceful shutdown (design D11): stop pulling, store what is pending
    /// within the drain timeout, acknowledge it, and hand everything else back.
    async fn drain(&mut self, io: &mut Io) {
        self.metrics.ready.store(false, Ordering::Release);
        info!(worker_id = self.worker_id, "worker draining");
        self.stop_pulls();
        let deadline = Instant::now() + self.config.shutdown_drain_timeout;
        self.flush_due(io, true).await;
        while !self.pending_loads.is_empty() && Instant::now() < deadline {
            let next = self
                .pending_loads
                .iter()
                .map(|l| l.next_attempt_at)
                .min()
                .unwrap_or(deadline);
            if next >= deadline {
                break;
            }
            tokio::time::sleep_until(next.max(Instant::now()).into()).await;
            self.heartbeat_if_due().await;
            self.advance_loads(io).await;
        }
        self.flush_acks(io).await;
        self.hand_back_remaining(io).await;
    }

    async fn connect(&mut self) -> Option<async_nats::Client> {
        let mut backoff = Duration::from_millis(250);
        loop {
            match connect_nats(&self.config, &format!("core-{}", self.worker_id)).await {
                Ok(client) => return Some(client),
                Err(err) => warn!(
                    worker_id = self.worker_id,
                    error = %format!("{err:#}"),
                    "worker NATS connect failed; retrying"
                ),
            }
            let mut rx = self.shutdown_rx.clone();
            tokio::select! {
                _ = tokio::time::sleep(backoff) => {}
                _ = rx.changed() => {}
            }
            if self.shutting_down() {
                return None;
            }
            backoff = (backoff * 2).min(Duration::from_secs(10));
        }
    }

    fn build_store(&self) -> Result<WorkerStore> {
        if let Some(cfg) = self.config.stream_load_config() {
            let store = StarRocksStore::new(cfg, self.config.effective_sink_format())
                .context("invalid StarRocks configuration")?;
            return Ok(WorkerStore::StarRocks(store));
        }
        let cnpg = self
            .config
            .cnpg
            .clone()
            .context("neither STARROCKS_FE_URL nor CNPG_HOST is configured")?;
        Ok(WorkerStore::Cnpg(CnpgStore::new(cnpg)?))
    }

    /// Ready means: NATS connected, required snapshots valid, store reachable.
    async fn refresh_readiness(&mut self, io: &mut Io) {
        let due = self
            .last_store_probe
            .is_none_or(|t| t.elapsed() >= READINESS_PROBE_INTERVAL);
        if due {
            self.last_store_probe = Some(Instant::now());
            self.store_ready = io.store.probe().await;
        }
        let nats_ok = matches!(
            io.client.connection_state(),
            async_nats::connection::State::Connected
        );
        let snapshots_ok = self.snapshots.is_ready_for_datasets(&self.snapshot_keys);
        let ready = nats_ok && snapshots_ok && self.store_ready && !self.shutting_down();
        let was = self.metrics.ready.swap(ready, Ordering::AcqRel);
        if was != ready {
            info!(
                worker_id = self.worker_id,
                ready,
                nats_ok,
                snapshots_ok,
                store_ok = self.store_ready,
                "worker readiness changed"
            );
        }
    }

    async fn heartbeat_if_due(&mut self) {
        if self.last_heartbeat.elapsed() < HEARTBEAT_CHECK_INTERVAL {
            return;
        }
        self.last_heartbeat = Instant::now();
        for b in &mut self.bindings {
            if let Some(session) = b.session.as_mut()
                && let Err(err) = session.send_due_heartbeats().await
            {
                warn!(consumer = %b.durable, error = %err, "progress heartbeat failed");
            }
        }
    }

    /// Index of the binding a delivery came from.
    pub(super) fn binding_index(&self, stream: &str, consumer: &str) -> Option<usize> {
        self.bindings
            .iter()
            .position(|b| b.binding.stream == stream && b.durable == consumer)
    }
}

fn admission_config(base: &TelemetryWriterSettings, min: usize, max: usize) -> AdmissionConfig {
    let min = min.max(1);
    let max = max.max(min);
    AdmissionConfig {
        min_concurrency: min,
        max_concurrency: max,
        initial_concurrency: max,
        success_streak_to_increase: (base.load_concurrency_increase_after_successes as usize)
            .max(1),
    }
}

/// Settings key whose flush thresholds govern a table's coalescer.
pub(super) const fn flush_dataset(table: TableId) -> &'static str {
    match table {
        TableId::Logs => DatasetId::Logs.as_str(),
        TableId::Events
        | TableId::HorizonOutages
        | TableId::HorizonBgpEvents
        | TableId::HorizonBgpZombies
        | TableId::HorizonPathHops => DatasetId::Events.as_str(),
        TableId::TimeseriesMetrics => DatasetId::Metrics.as_str(),
        TableId::OtelMetrics | TableId::OtelMetricPoints => DatasetId::OtelMetrics.as_str(),
        TableId::OtelTraces => DatasetId::OtelTraces.as_str(),
        TableId::OcsfNetworkActivity => DatasetId::Flows.as_str(),
        TableId::FlowProcessAttributionObservations => {
            DatasetId::FlowAttributionObservations.as_str()
        }
        TableId::RumBeacons => DatasetId::RumBeacons.as_str(),
        TableId::DeviceAvailabilityTransitions => DatasetId::AvailabilityTransitions.as_str(),
        TableId::MtrTraces | TableId::MtrHops => DatasetId::Mtr.as_str(),
        TableId::BmpRoutingEvents => DatasetId::AnalyticsSignals.as_str(),
        TableId::ExposureFacts
        | TableId::ExposureTransitionsLog
        | TableId::ExposureRetiredOrdinals => DatasetId::ExposureTransitions.as_str(),
        TableId::ExposureCveDim | TableId::ExposurePackageDim => {
            DatasetId::ExposureDimensions.as_str()
        }
    }
}
