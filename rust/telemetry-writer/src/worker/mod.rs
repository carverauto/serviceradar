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

//! Thread-per-core shared-nothing worker pool and runtime orchestrator.
//!
//! Design reference: `openspec/changes/add-rust-telemetry-writer/design.md`
//! (D3, D4, D5, D8, D11, D13, D14).
//!
//! Each worker runs on its own OS thread (`tw-core-{i}`), optionally pinned to
//! one CPU of the process's allowed set on Linux, hosting a single-threaded
//! Tokio runtime (`new_current_thread`) and `LocalSet`. Workers share only
//! immutable snapshots (checked via an atomic epoch) and atomic counters; one
//! `tw-replica` thread loads snapshots and publishes the summed metrics.

mod config;
mod core_worker;
mod health;
mod nats;
mod pool;
mod exposure;
mod replica;
pub mod routing;
pub mod store;

pub use core_worker::PendingPublishQueue;
pub use config::{CnpgConfig, WriterConfig, default_enabled_datasets};
pub use health::{
    AggregateCounters, CutoverGate, HealthProbeState, ReplicaHealthReport, SnapshotEpochs,
    WarehouseMetricsPayload, WorkerHealthSnapshot, WorkerMetrics, aggregate,
};
pub use pool::{WorkerPool, allowed_cpus, pin_current_thread_to_core};

/// Default port of the `/livez`, `/healthz` and `/readyz` listener (matches the Helm chart).
pub const DEFAULT_HEALTH_PORT: u16 = 9095;
/// NATS metric subject preserving compatibility with the Elixir EventWriter.
pub const METRICS_WAREHOUSE_SUBJECT: &str = "metrics.event_writer.warehouse";
/// NATS ingestion-lane metric subject preserving compatibility with dashboards.
pub const METRICS_INGESTION_LANES_SUBJECT: &str = "metrics.ingestion_lanes";
/// Replica health heartbeat subject.
pub const REPLICA_HEALTH_SUBJECT: &str = "serviceradar.telemetry_writer.health";
/// Cutover marker KV bucket and key (design D14).
pub const CUTOVER_MARKER_BUCKET: &str = "serviceradar_cutover";
pub const CUTOVER_MARKER_KEY: &str = "scale-alert-evaluation-pipeline";
