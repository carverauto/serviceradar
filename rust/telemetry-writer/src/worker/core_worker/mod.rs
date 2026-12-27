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
//! its per-table coalescers, stores due batches concurrently (StarRocks or
//! CNPG), and acknowledges a message only after every load holding its rows
//! committed.

mod acks;
mod dlq;
mod flush;
mod ingest;
mod seasonal;
mod leases;
mod publish;
mod pull;
pub(super) use pull::required_durables;
mod settings;

use std::collections::{HashMap, VecDeque};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context as _, Result};
use serviceradar_starrocks_load::AdaptiveAdmission;
use serviceradar_telemetry_proto::DatasetFlushSettings;
use snapshot_client::SnapshotRegistry;
use tokio::sync::watch;
use tracing::{info, warn};

use self::dlq::PendingDlq;
use self::flush::{Backoff, InFlightLoad, PendingLoad};
use self::leases::LeaseManager;
use self::publish::PendingPublishQueue;
use self::pull::{BindingState, build_bindings};
use self::settings::{
    admission_config, default_max_in_flight_bytes, default_max_in_flight_messages,
    default_worker_in_flight_bytes, default_worker_in_flight_messages, flush_dataset,
};
use super::WriterConfig;
use super::health::{CutoverGate, SnapshotEpochs, WorkerMetrics};
use super::nats::connect_nats;
use super::store::{CnpgStore, StarRocksStore, StoreHandle};
use crate::arena::{ScratchArena, TableRowSink};
use crate::coalescer::{MessageBatchTracker, TableCoalescer};
use crate::tables::{DatasetId, TableId};
use crate::transforms::TransformOutputs;

const READINESS_PROBE_INTERVAL: Duration = Duration::from_secs(5);
const HEARTBEAT_CHECK_INTERVAL: Duration = Duration::from_millis(500);
const WORKER_COALESCER_BYTES: usize = 256 * 1024;
const WORKER_COALESCER_CONTRIBUTIONS: usize = 1024;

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
    pub(super) store: StoreHandle,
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
    health: Arc<super::health::HealthProbeState>,
    shutdown_rx: watch::Receiver<bool>,
    active: Vec<DatasetId>,
    arena: ScratchArena,
    sinks: Vec<TableRowSink>,
    coalescers: Vec<TableCoalescer>,
    flush_settings: Vec<DatasetFlushSettings>,
    buffered_sources: Vec<Vec<DatasetId>>,
    admission: Vec<AdaptiveAdmission>,
    admission_max: Vec<usize>,
    worker_max_in_flight_messages: usize,
    worker_max_in_flight_bytes: usize,
    max_in_flight_messages: Vec<usize>,
    max_in_flight_bytes: Vec<usize>,
    publish_backoff_max: Duration,
    backoff: Backoff,
    tracker: MessageBatchTracker,
    outputs: TransformOutputs,
    pending_pubs: PendingPublishQueue,
    pending_dlqs: VecDeque<PendingDlq>,
    dlq_tasks: tokio::task::JoinSet<(PendingDlq, Option<jetstream_pull::DlqPubAckProof>)>,
    notifications: tokio::task::JoinSet<()>,
    pending_loads: VecDeque<PendingLoad>,
    in_flight_loads: Vec<InFlightLoad>,
    held: HashMap<HeldKey, HeldSource>,
    handback: Vec<jetstream_pull::AckHandle>,
    bindings: Vec<BindingState>,
    next_poll_binding: usize,
    leases: LeaseManager,
    store_ready: bool,
    last_store_probe: Option<Instant>,
    last_heartbeat: Instant,
    drain_deadline: Option<Instant>,
}

impl CoreWorker {
    pub(in crate::worker) fn new(
        worker_id: usize,
        config: WriterConfig,
        snapshots: Arc<SnapshotRegistry>,
        epochs: Arc<SnapshotEpochs>,
        cutover_gate: Arc<CutoverGate>,
        health: Arc<super::health::HealthProbeState>,
        shutdown_rx: watch::Receiver<bool>,
    ) -> Self {
        let format = config.effective_sink_format();
        let active = config.active_datasets();
        let snapshot_keys = active.iter().map(|d| d.snapshot_key()).collect();
        let leases = LeaseManager::new(worker_id, &config);
        let bindings = build_bindings(&config.consumer_base, &active, leases.assigned_blocks());
        let binding_count = bindings.len();
        let settings = config.initial_settings.clone();
        let default_msgs = default_max_in_flight_messages(&settings);
        let default_bytes = default_max_in_flight_bytes(&settings);
        let worker_max_msgs = default_worker_in_flight_messages(&settings, default_msgs).max(1);
        let worker_max_bytes = default_worker_in_flight_bytes(&settings, default_bytes).max(1);
        let publish_backoff_max =
            Duration::from_millis(settings.publish_retry_backoff_max_ms.max(1_000));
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
            metrics: Arc::clone(&health.workers[worker_id]),
            health,
            shutdown_rx,
            active,
            arena: ScratchArena::new(config.max_decompressed_bytes),
            sinks: TableId::ALL
                .iter()
                .map(|&t| TableRowSink::new(t, format, 64 * 1024, 1024))
                .collect(),
            coalescers: TableId::ALL
                .iter()
                .map(|&t| {
                    TableCoalescer::with_capacity(
                        t,
                        format,
                        WORKER_COALESCER_BYTES,
                        WORKER_COALESCER_CONTRIBUTIONS,
                    )
                })
                .collect(),
            buffered_sources: vec![Vec::new(); TableId::COUNT],
            flush_settings: TableId::ALL
                .iter()
                .map(|&t| settings.flush_for(flush_dataset(t)))
                .collect(),
            admission: TableId::ALL
                .iter()
                .map(|_| AdaptiveAdmission::new(admission_cfg))
                .collect(),
            admission_max: vec![admission_cfg.max_concurrency; TableId::COUNT],
            worker_max_in_flight_messages: worker_max_msgs,
            worker_max_in_flight_bytes: worker_max_bytes,
            max_in_flight_messages: vec![default_msgs.min(worker_max_msgs); binding_count],
            max_in_flight_bytes: vec![default_bytes.min(worker_max_bytes); binding_count],
            publish_backoff_max,
            backoff: Backoff::new(Duration::from_millis(250), publish_backoff_max),
            tracker: MessageBatchTracker::new(),
            outputs: TransformOutputs::with_capacity(256),
            pending_pubs: PendingPublishQueue::new(publish_backoff_max),
            pending_dlqs: VecDeque::new(),
            dlq_tasks: tokio::task::JoinSet::new(),
            notifications: tokio::task::JoinSet::new(),
            pending_loads: VecDeque::new(),
            in_flight_loads: Vec::new(),
            held: HashMap::new(),
            handback: Vec::new(),
            bindings,
            next_poll_binding: 0,
            leases,
            store_ready: false,
            last_store_probe: None,
            last_heartbeat: Instant::now(),
            drain_deadline: None,
            config,
        };
        worker.sync_settings_if_changed();
        worker
    }

    fn lease_deadline(&self, deadline: Option<Instant>) -> Option<Instant> {
        match self.leases.remaining() {
            Some(remaining) => {
                let expiry = Instant::now() + remaining;
                Some(deadline.map_or(expiry, |d| d.min(expiry)))
            }
            None => deadline,
        }
    }

    fn shutting_down(&self) -> bool {
        *self.shutdown_rx.borrow()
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
            let held = self.leases.generation_size();
            let mut stop = self.shutdown_rx.clone();
            let renewed = leases::maintain(&mut stop,
                self.leases.renew_due(&mut self.bindings, &self.metrics)).await;
            if self.leases.generation_size() < held || !self.handback.is_empty() {
                self.reset_pending(&mut io).await;
                continue;
            }
            if !renewed || !leases::maintain(&mut stop, async {
                self.handoff_drained().await;
                self.refresh_readiness(&mut io).await;
            }).await {
                break;
            }
            if self.leases.remaining() == Some(Duration::ZERO) {
                continue;
            }
            let pulled_any = if self.health.is_ready() {
                self.poll_bindings(&mut io).await
            } else {
                let mut rx = self.shutdown_rx.clone();
                tokio::select! {
                    _ = tokio::time::sleep(self.leases.maintenance_wait().min(Duration::from_millis(100))) => {}
                    _ = rx.changed() => {}
                }
                false
            };
            if self.leases.remaining() == Some(Duration::ZERO) {
                continue;
            }
            self.flush_due(&mut io, self.leases.has_draining_blocks()).await;
            self.advance_publications(&mut io, None).await;
            self.advance_dlqs(&io, None);
            let deadline = Instant::now() + self.config.shutdown_drain_timeout;
            if !leases::maintain(&mut stop, self.heartbeat_if_due(deadline)).await { break; }
            let has_background = !self.in_flight_loads.is_empty()
                || !self.pending_pubs.is_empty()
                || !self.dlq_tasks.is_empty()
                || !self.notifications.is_empty()
                || !self.pending_dlqs.is_empty();
            if !pulled_any && self.health.is_ready() {
                let wait = self.idle_wait(has_background);
                self.wait_for_delivery(&mut io, wait).await;
            }
        }

        let exit_deadline = self.drain(&mut io).await;
        if Instant::now() < exit_deadline {
            let _ = tokio::time::timeout_at(exit_deadline.into(), io.client.flush()).await;
        }
        info!(worker_id = self.worker_id, "worker stopped cleanly");
        Ok(())
    }

    /// Graceful shutdown (design D11): stop pulling, store what is pending
    /// within the drain budget, finish due publishes/DLQs, acknowledge what
    /// committed, immediately `-NAK` everything else in a reserved tail slice,
    /// and hand off held block leases.
    async fn drain(&mut self, io: &mut Io) -> Instant {
        self.metrics.clear_bindings();
        info!(worker_id = self.worker_id, "worker draining");
        self.stop_pulls();
        let now = Instant::now();
        let total = self.config.shutdown_drain_timeout;
        let exit_deadline = now + total;
        let reserve = (total / 5)
            .clamp(Duration::from_millis(250), Duration::from_secs(3))
            .min(total / 2);
        let store_deadline = exit_deadline.checked_sub(reserve).unwrap_or(now);
        self.drain_deadline = Some(store_deadline);

        if Instant::now() < store_deadline && self.leases.remaining() != Some(Duration::ZERO) {
            self.flush_due_with_deadline(io, true, Some(store_deadline))
                .await;
            self.advance_publications(io, Some(store_deadline)).await;
            self.advance_dlqs(io, Some(store_deadline));
        }
        while (!self.pending_loads.is_empty()
            || !self.in_flight_loads.is_empty()
            || !self.pending_pubs.is_empty()
            || !self.dlq_tasks.is_empty()
            || !self.notifications.is_empty()
            || !self.pending_dlqs.is_empty())
            && Instant::now() < store_deadline
            && self.leases.remaining() != Some(Duration::ZERO)
        {
            let now = Instant::now();
            let mut wake = store_deadline.min(now + HEARTBEAT_CHECK_INTERVAL);
            if !self.in_flight_loads.is_empty()
                || !self.pending_pubs.is_empty()
                || !self.dlq_tasks.is_empty()
                || !self.notifications.is_empty()
            {
                wake = wake.min(now + Duration::from_millis(25));
            }
            if let Some(next_pending) = self.pending_loads.iter().map(|l| l.next_attempt_at).min() {
                wake = wake.min(next_pending.max(now));
            }
            if let Some(next_pub) = self.pending_pubs.next_wake_at() {
                wake = wake.min(next_pub.max(now));
            }
            if let Some(next_dlq) = self.next_dlq_wake_at() {
                wake = wake.min(next_dlq.max(now));
            }
            tokio::time::sleep_until(wake.into()).await;
            if Instant::now() >= store_deadline || self.leases.remaining() == Some(Duration::ZERO) {
                break;
            }
            self.heartbeat_if_due(store_deadline).await;
            self.advance_loads_with_deadline(io, Some(store_deadline))
                .await;
            self.advance_publications(io, Some(store_deadline)).await;
            self.advance_dlqs(io, Some(store_deadline));
            self.flush_acks_with_deadline(io, Some(store_deadline))
                .await;
        }
        self.dlq_tasks.abort_all();
        self.notifications.abort_all();
        self.abort_in_flight_loads();
        self.pending_pubs.abort_in_flight();
        let remaining = exit_deadline.saturating_duration_since(Instant::now());
        let ack_deadline = Instant::now() + remaining / 2;
        if self.leases.remaining() != Some(Duration::ZERO) {
            self.flush_acks_with_deadline(io, Some(ack_deadline)).await;
        }
        if let Some(returned) = self.hand_back_remaining_with_deadline(io, exit_deadline).await {
            self.leases.release_all_with_deadline(exit_deadline, &self.metrics, returned).await;
        }
        exit_deadline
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

    fn build_store(&self) -> Result<StoreHandle> {
        if let Some(cfg) = self.config.stream_load_config() {
            let mut store = StarRocksStore::new(cfg)
                .context("invalid StarRocks configuration")?;
            if self.active.contains(&DatasetId::OtelTraces) || self.active.contains(&DatasetId::EdgeRecord) {
                let gate = self.config.cnpg.clone().context("StarRocks trace loads require CNPG_HOST")?;
                store.trace_gate = Some(tokio::sync::Mutex::new(Box::new(CnpgStore::new(gate)?)));
            }
            return Ok(StoreHandle::StarRocks(std::rc::Rc::new(store)));
        }
        let cnpg = self
            .config
            .cnpg
            .clone()
            .context("neither STARROCKS_FE_URL nor CNPG_HOST is configured")?;
        Ok(StoreHandle::Cnpg {
            idle: std::rc::Rc::new(std::cell::RefCell::new(vec![CnpgStore::new(cnpg.clone())?])),
            config: cnpg,
        })
    }

    /// Ready means: NATS connected, required snapshots valid, store reachable,
    /// required block leases acquired, and every eligible durable bound.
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
        let bindings_ok = if nats_ok && !self.shutting_down() {
            let leases_ok = !self.has_eligible_ordered_binding()
                || self.leases.ensure_assigned(&io.js, &self.metrics).await;
            leases_ok && !self.leases.maintenance_wait().is_zero() && self.bind_eligible(io).await
        } else {
            false
        };
        let ready =
            nats_ok && snapshots_ok && self.store_ready && bindings_ok && !self.shutting_down();
        let was = self.metrics.set_readiness(nats_ok, snapshots_ok, self.store_ready, bindings_ok && !self.shutting_down());
        if was != ready {
            info!(
                worker_id = self.worker_id,
                ready,
                nats_ok,
                snapshots_ok,
                store_ok = self.store_ready,
                leases = self.leases.active_count(),
                bindings_ok,
                "worker readiness changed"
            );
        }
    }

    fn idle_wait(&self, background: bool) -> Duration {
        let now = Instant::now();
        let mut wait = self.leases.maintenance_wait()
            .min(HEARTBEAT_CHECK_INTERVAL.saturating_sub(self.last_heartbeat.elapsed()));
        if background || !self.pending_loads.is_empty() || self.bindings.iter().any(|b| !b.pending_acks.is_empty()) {
            wait = wait.min(Duration::from_millis(5));
        }
        let flushes = self.coalescers.iter().zip(&self.flush_settings)
            .filter_map(|(batch, settings)| batch.flush_at(settings));
        let saturated = self.pending_pubs.is_saturated();
        let pulls = self.bindings.iter().filter_map(|b| {
            if saturated { return None; }
            b.session.as_ref()?.next_wake(now)
        });
        flushes.chain(pulls).fold(wait, |wait, at| wait.min(at.saturating_duration_since(now)))
    }

    /// Index of the binding a delivery came from.
    pub(super) fn binding_index(&self, stream: &str, consumer: &str) -> Option<usize> {
        self.bindings
            .iter()
            .position(|b| b.binding.stream == stream && b.durable == consumer)
    }
}
