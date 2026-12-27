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

//! Epoch-gated runtime settings sync for [`CoreWorker`].

use std::sync::atomic::Ordering;
use std::time::Duration;

use serviceradar_starrocks_load::AdmissionConfig;
use serviceradar_telemetry_proto::TelemetryWriterSettings;

use super::CoreWorker;
use super::flush::Backoff;
use crate::tables::{DatasetId, TableId};

impl CoreWorker {
    pub(super) fn include_source(&mut self, idx: usize, dataset: DatasetId) {
        if !self.buffered_sources[idx].contains(&dataset) {
            self.buffered_sources[idx].push(dataset);
            self.update_bounds(idx);
        }
    }

    fn refresh_buffered_bounds(&mut self) {
        for idx in 0..self.buffered_sources.len() {
            self.update_bounds(idx);
        }
    }

    fn update_bounds(&mut self, idx: usize) {
        let snapshot = self.snapshots.settings.load();
        for (n, source) in self.buffered_sources[idx].iter().enumerate() {
            let key = source.as_str();
            let mut limits = self.config.initial_settings.flush_for(key);
            if let Some(s) = &snapshot {
                limits.max_rows = s.value.flush_rows_for(key, limits.max_rows as usize) as u32;
                limits.max_bytes = s.value.flush_bytes_for(key, limits.max_bytes as usize) as u64;
                limits.max_age_ms = s.value.flush_age_ms_for(key, limits.max_age_ms);
            }
            let current = &mut self.flush_settings[idx];
            if n == 0 {
                *current = limits;
            } else {
                current.max_rows = current.max_rows.min(limits.max_rows);
                current.max_bytes = current.max_bytes.min(limits.max_bytes);
                current.max_age_ms = current.max_age_ms.min(limits.max_age_ms);
            }
        }
    }

    /// Refreshes per-table flush thresholds, load-concurrency bounds, pull
    /// in-flight caps, and publish retry backoff once per snapshot epoch.
    pub(super) fn sync_settings_if_changed(&mut self) {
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
            let mut cfg = admission_config(base, min, max);
            if let Some(n) = snap
                .as_ref()
                .and_then(|s| s.value.load_concurrency_increase_after_successes)
            {
                cfg.success_streak_to_increase = n.max(1);
            }
            self.flush_settings[table.index()] = flush;
            self.admission[table.index()].update_config(cfg);
            self.admission_max[table.index()] = cfg.max_concurrency;
        }
        let default_msgs = default_max_in_flight_messages(base);
        let default_bytes = default_max_in_flight_bytes(base);
        let default_worker_msgs = default_worker_in_flight_messages(base, default_msgs);
        let default_worker_bytes = default_worker_in_flight_bytes(base, default_bytes);
        self.worker_max_in_flight_messages = match &snap {
            Some(entry) => entry
                .value
                .max_in_flight_messages
                .or(entry.value.max_ack_pending)
                .unwrap_or(default_worker_msgs)
                .max(1),
            None => default_worker_msgs.max(1),
        };
        self.worker_max_in_flight_bytes = match &snap {
            Some(entry) => entry
                .value
                .max_in_flight_bytes
                .unwrap_or(default_worker_bytes)
                .max(1),
            None => default_worker_bytes.max(1),
        };
        for (bi, state) in self.bindings.iter().enumerate() {
            let ds = state.binding.dataset.as_str();
            let (msgs, bytes) = match &snap {
                Some(entry) => (
                    entry.value.max_in_flight_messages_for(ds, default_msgs),
                    entry.value.max_in_flight_bytes_for(ds, default_bytes),
                ),
                None => (default_msgs, default_bytes),
            };
            self.max_in_flight_messages[bi] = msgs.min(self.worker_max_in_flight_messages);
            self.max_in_flight_bytes[bi] = bytes.min(self.worker_max_in_flight_bytes);
        }
        for bi in 0..self.bindings.len() {
            let cfg = self.pull_config(bi, self.bindings[bi].binding.immediate_retry);
            let state = &mut self.bindings[bi];
            if let Some(session) = &mut state.session {
                session.update_pull_config(cfg.clone());
            }
            if let Some(consumer) = &mut state.consumer {
                consumer.update_pull_config(cfg);
            }
        }
        let pub_max_ms = match &snap {
            Some(entry) => entry
                .value
                .publish_retry_backoff_max_ms_or(base.publish_retry_backoff_max_ms),
            None => base.publish_retry_backoff_max_ms.max(1_000),
        };
        self.publish_backoff_max = Duration::from_millis(pub_max_ms);
        self.pending_pubs.set_max_backoff(self.publish_backoff_max);
        self.backoff = Backoff::new(Duration::from_millis(250), self.publish_backoff_max);
        self.refresh_buffered_bounds();
    }
}

pub(super) fn default_worker_in_flight_messages(
    base: &TelemetryWriterSettings,
    fallback: usize,
) -> usize {
    if base.in_flight_budget_messages > 0 {
        base.in_flight_budget_messages as usize
    } else {
        fallback
    }
}

pub(super) fn default_worker_in_flight_bytes(
    base: &TelemetryWriterSettings,
    fallback: usize,
) -> usize {
    if base.in_flight_budget_bytes > 0 {
        base.in_flight_budget_bytes as usize
    } else {
        fallback
    }
}

pub(super) fn default_max_in_flight_messages(base: &TelemetryWriterSettings) -> usize {
    if base.pull_batch_size > 0 {
        base.pull_batch_size as usize
    } else {
        jetstream_pull::PullConfig::default().max_messages
    }
}

pub(super) fn default_max_in_flight_bytes(base: &TelemetryWriterSettings) -> usize {
    if base.pull_max_bytes > 0 {
        base.pull_max_bytes as usize
    } else {
        jetstream_pull::PullConfig::default().max_bytes
    }
}

pub(super) fn admission_config(
    base: &TelemetryWriterSettings,
    min: usize,
    max: usize,
) -> AdmissionConfig {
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
        TableId::FlowAttributionUpdate => DatasetId::FlowAttributionUpdates.as_str(),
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

#[test]
fn discarded_sources_do_not_constrain_the_next_events_batch() {
    use crate::worker::{WorkerPool, WriterConfig};
    let mut cfg = WriterConfig::default_with_nats("nats://127.0.0.1:4222");
    cfg.worker_count = 1;
    cfg.initial_settings.default_flush_max_rows = 256;
    let mut tight = cfg.initial_settings.flush_for(DatasetId::PowerDns.as_str());
    tight.max_rows = 1;
    cfg.initial_settings.dataset_flush = vec![tight];
    let pool = WorkerPool::new(cfg.clone());
    let mut worker = CoreWorker::new(
        0, cfg, pool.snapshots(), pool.epochs(), pool.cutover_gate(),
        pool.health_state(), pool.shutdown_signal(),
    );
    let idx = TableId::Events.index();
    worker.include_source(idx, DatasetId::PowerDns);
    assert_eq!(worker.flush_settings[idx].max_rows, 1);
    worker.discard_batches();
    worker.include_source(idx, DatasetId::Events);
    assert_eq!(worker.flush_settings[idx].max_rows, 256);
}
