// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Central JetStream gNMI anomaly scoring service (`serviceradar-anomaly-scorer`).
//!
//! Consumes `serviceradar.metric.v1.MetricBatch` protobufs from stream `metrics`
//! filtered to `metrics.v1.b<block:03>.gnmi.>` under 128-block fenced leases
//! (`KV_anomaly_scorer_leases`), evaluates them via `serviceradar-anomaly-engine`,
//! and emits OCSF v1.7.0 Detection Findings encoded as OTLP
//! `common.v1.KeyValueList` protobufs onto
//! `signals.analytics.predictions.v1.b<block:03>.edge.<safe_key>`.

pub mod checkpoint;
pub mod config;
pub mod health;
pub mod leases;
pub mod otlp;
pub mod runtime;
pub mod scorer;
pub mod subject;

pub const PRODUCER_ID: &str = "anomaly-scorer";
pub const COLLECTOR_NAME: &str = "anomaly_scorer";
pub const PRODUCER_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const VERDICT_SOURCE_SPIKE: &str = "jetstream-spike";
pub const VERDICT_SOURCE_DRIFT: &str = "jetstream-drift";
pub const VERDICT_SOURCE_SHED: &str = "jetstream-shed";

pub const DEFAULT_METRICS_STREAM: &str = "metrics";
pub const DEFAULT_PREDICTIONS_STREAM: &str = "analytics_predictions";
pub const DEFAULT_CONSUMER_BASE: &str = "serviceradar-anomaly-scorer";
/// NATS KV bucket name (backing JetStream stream `KV_anomaly_scorer_leases`).
pub const DEFAULT_LEASE_BUCKET: &str = "anomaly_scorer_leases";
pub const DEFAULT_EVALUATION_INTERVAL_SECS: u64 = 10;
pub const MAX_EVALUATION_INTERVAL_SECS: u64 = 30;
pub const DEFAULT_MAX_SERIES: usize = 50_000;
/// Default checkpoint staleness bound: 6 hours.
pub const DEFAULT_CHECKPOINT_MAX_AGE_NS: u64 = 6 * 60 * 60 * 1_000_000_000;
pub const DEFAULT_CHECKPOINT_WRITE_EVERY_BATCHES: u64 = 100;
pub const OCSF_VERSION: &str = "1.7.0";
