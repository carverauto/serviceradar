// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Runtime configuration and `AnomalyConfigSnapshot` resolution into
//! `serviceradar-anomaly-engine`'s `EngineConfig`.

use std::collections::HashMap;
use std::path::PathBuf;
use std::time::Duration;

use clap::Parser;
use serviceradar_anomaly_engine::engine::{
    DEFAULT_ANCHOR_MAX_AGE_SECS, DEFAULT_CRITICAL_MIN_DURATION_SECS, DEFAULT_CUSUM_H,
    DEFAULT_DRIFT_ADOPT_AFTER_SAMPLES, DEFAULT_DRIFT_CLEAR_SLOTS, DEFAULT_DRIFT_CONFIRM_WINDOW,
    DEFAULT_DRIFT_ESCALATE_AFTER_SECS, DEFAULT_DRIFT_MIN_EFFECT, DEFAULT_DRIFT_RESIDUAL_CLIP,
    DEFAULT_EMISSION_BUDGET_PER_TICK, DEFAULT_EMISSION_COOLDOWN_SECS,
    DEFAULT_EPISODE_UPDATE_INTERVAL_SECS, DEFAULT_H_CONFIRM_MULT, DEFAULT_METRIC_DENYLIST,
    DEFAULT_REOPEN_COOLDOWN_SECS, DEFAULT_SPIKE_ADOPT_AFTER_SAMPLES, DriftMode, EngineConfig,
    MetricClassOverride, SeverityPolicy,
};
use snapshot_client::{AnomalyConfigSnapshot, AnomalyMetricClassConfig, DEFAULT_MANIFEST_BUCKET};

use crate::{
    DEFAULT_CHECKPOINT_MAX_AGE_NS, DEFAULT_CHECKPOINT_WRITE_EVERY_BATCHES, DEFAULT_CONSUMER_BASE,
    DEFAULT_EVALUATION_INTERVAL_SECS, DEFAULT_LEASE_BUCKET, DEFAULT_MAX_SERIES,
    DEFAULT_METRICS_STREAM, DEFAULT_PREDICTIONS_STREAM, MAX_EVALUATION_INTERVAL_SECS,
};

/// Operator-facing runtime configuration parsed from CLI flags / environment variables.
#[derive(Debug, Clone, Parser)]
#[command(name = "serviceradar-anomaly-scorer")]
pub struct ScorerConfig {
    /// Global kill switch. When `false`, the service stays disabled and does not
    /// claim block leases or consume JetStream metrics.
    #[arg(long, env = "ANOMALY_SCORER_ENABLED", default_value_t = true, action = clap::ArgAction::Set)]
    pub enabled: bool,

    /// NATS server URL.
    #[arg(long, env = "NATS_URL", default_value = "nats://127.0.0.1:4222")]
    pub nats_url: String,

    /// Optional NATS credentials file path.
    #[arg(long, env = "NATS_CREDS_FILE")]
    pub nats_creds_file: Option<PathBuf>,

    /// Optional NATS CA certificate path.
    #[arg(long, env = "NATS_CA_FILE")]
    pub nats_ca_file: Option<PathBuf>,

    /// Optional NATS client TLS certificate path.
    #[arg(long, env = "NATS_CERT_FILE")]
    pub nats_cert_file: Option<PathBuf>,

    /// Optional NATS client TLS key path.
    #[arg(long, env = "NATS_KEY_FILE")]
    pub nats_key_file: Option<PathBuf>,

    /// Optional JetStream domain for `jetstream-push` publishes.
    #[arg(long, env = "NATS_DOMAIN")]
    pub nats_domain: Option<String>,

    /// Unique replica identifier used in fenced block lease ownership.
    #[arg(
        long,
        env = "ANOMALY_SCORER_REPLICA_ID",
        default_value = "anomaly-scorer-0"
    )]
    pub replica_id: String,

    /// Number of worker shards inside this replica.
    #[arg(long, env = "ANOMALY_SCORER_WORKER_COUNT", default_value_t = 1)]
    pub worker_count: usize,

    /// Input JetStream stream carrying gNMI `MetricBatch` protobufs.
    #[arg(long, env = "ANOMALY_SCORER_METRICS_STREAM", default_value = DEFAULT_METRICS_STREAM)]
    pub metrics_stream: String,

    /// Output JetStream stream carrying `analytics_predictions` signals.
    #[arg(long, env = "ANOMALY_SCORER_PREDICTIONS_STREAM", default_value = DEFAULT_PREDICTIONS_STREAM)]
    pub predictions_stream: String,

    /// Base name for per-block durable pull consumers.
    #[arg(long, env = "ANOMALY_SCORER_CONSUMER_BASE", default_value = DEFAULT_CONSUMER_BASE)]
    pub consumer_base: String,

    /// NATS KV bucket holding 128-block fenced leases (stream `KV_anomaly_scorer_leases`).
    #[arg(long, env = "ANOMALY_SCORER_LEASE_BUCKET", default_value = DEFAULT_LEASE_BUCKET)]
    pub lease_bucket: String,

    /// NATS KV bucket holding snapshot manifests.
    #[arg(long, env = "ANOMALY_SCORER_SNAPSHOT_BUCKET", default_value = DEFAULT_MANIFEST_BUCKET)]
    pub snapshot_bucket: String,

    /// Fail closed on startup if `anomaly_config` snapshot is absent.
    #[arg(long, env = "ANOMALY_SCORER_REQUIRE_CONFIG", default_value_t = false, action = clap::ArgAction::Set)]
    pub require_config: bool,

    /// Default evaluation slot interval in seconds for gNMI rate series (1..=30).
    #[arg(long, env = "ANOMALY_SCORER_EVAL_INTERVAL_SECS", default_value_t = DEFAULT_EVALUATION_INTERVAL_SECS)]
    pub evaluation_interval_secs: u64,

    /// Hard per-worker cap on tracked detector series.
    #[arg(long, env = "ANOMALY_SCORER_MAX_SERIES", default_value_t = DEFAULT_MAX_SERIES)]
    pub max_series: usize,

    /// Lease TTL in seconds.
    #[arg(long, env = "ANOMALY_SCORER_LEASE_TTL_SECS", default_value_t = 15)]
    pub lease_ttl_secs: u64,

    /// Lease renewal interval in seconds (must be strictly less than TTL).
    #[arg(long, env = "ANOMALY_SCORER_LEASE_RENEW_SECS", default_value_t = 5)]
    pub lease_renew_secs: u64,

    /// Optional directory for atomic per-block checkpoint files.
    #[arg(long, env = "ANOMALY_SCORER_CHECKPOINT_DIR")]
    pub checkpoint_dir: Option<PathBuf>,

    /// Checkpoint staleness bound in seconds (default 6h).
    #[arg(long, env = "ANOMALY_SCORER_CHECKPOINT_MAX_AGE_SECS", default_value_t = DEFAULT_CHECKPOINT_MAX_AGE_NS / 1_000_000_000)]
    pub checkpoint_max_age_secs: u64,

    /// Persist dirty block checkpoints every N processed batches.
    #[arg(long, env = "ANOMALY_SCORER_CHECKPOINT_EVERY_BATCHES", default_value_t = DEFAULT_CHECKPOINT_WRITE_EVERY_BATCHES)]
    pub checkpoint_every_batches: u64,

    /// HTTP listen address for `/healthz` and `/readyz`.
    #[arg(
        long,
        env = "ANOMALY_SCORER_HEALTH_ADDR",
        default_value = "0.0.0.0:8080"
    )]
    pub health_addr: String,
}

impl Default for ScorerConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            nats_url: "nats://127.0.0.1:4222".to_owned(),
            nats_creds_file: None,
            nats_ca_file: None,
            nats_cert_file: None,
            nats_key_file: None,
            nats_domain: None,
            replica_id: "anomaly-scorer-0".to_owned(),
            worker_count: 1,
            metrics_stream: DEFAULT_METRICS_STREAM.to_owned(),
            predictions_stream: DEFAULT_PREDICTIONS_STREAM.to_owned(),
            consumer_base: DEFAULT_CONSUMER_BASE.to_owned(),
            lease_bucket: DEFAULT_LEASE_BUCKET.to_owned(),
            snapshot_bucket: DEFAULT_MANIFEST_BUCKET.to_owned(),
            require_config: false,
            evaluation_interval_secs: DEFAULT_EVALUATION_INTERVAL_SECS,
            max_series: DEFAULT_MAX_SERIES,
            lease_ttl_secs: 15,
            lease_renew_secs: 5,
            checkpoint_dir: None,
            checkpoint_max_age_secs: DEFAULT_CHECKPOINT_MAX_AGE_NS / 1_000_000_000,
            checkpoint_every_batches: DEFAULT_CHECKPOINT_WRITE_EVERY_BATCHES,
            health_addr: "0.0.0.0:8080".to_owned(),
        }
    }
}

impl ScorerConfig {
    pub fn default_evaluation_interval_ns(&self) -> u64 {
        clamp_eval_interval_secs(self.evaluation_interval_secs).saturating_mul(1_000_000_000)
    }

    pub fn checkpoint_max_age_ns(&self) -> u64 {
        self.checkpoint_max_age_secs.saturating_mul(1_000_000_000)
    }

    pub fn lease_ttl(&self) -> Duration {
        Duration::from_secs(self.lease_ttl_secs.max(2))
    }

    pub fn lease_renew_interval(&self) -> Duration {
        let ttl = self.lease_ttl_secs.max(2);
        Duration::from_secs(self.lease_renew_secs.max(1).min(ttl - 1))
    }
}

/// Hot-reloadable runtime scoring configuration derived from [`ScorerConfig`]
/// and an optional [`AnomalyConfigSnapshot`].
#[derive(Debug, Clone)]
pub struct ResolvedRuntimeConfig {
    pub engine: EngineConfig,
    pub scorer_enabled: bool,
    pub gnmi_evaluation_interval_ns: u64,
    pub class_evaluation_intervals_ns: HashMap<String, u64>,
}

impl ResolvedRuntimeConfig {
    pub fn from_defaults(scorer: &ScorerConfig) -> Self {
        let engine = EngineConfig {
            max_series: scorer.max_series.max(1),
            ..EngineConfig::default()
        };
        Self {
            engine,
            scorer_enabled: scorer.enabled,
            gnmi_evaluation_interval_ns: scorer.default_evaluation_interval_ns(),
            class_evaluation_intervals_ns: HashMap::new(),
        }
    }

    /// Resolves a hot-reloaded [`AnomalyConfigSnapshot`] on top of safe defaults
    /// without disturbing in-flight detector windows.
    pub fn from_snapshot(scorer: &ScorerConfig, snapshot: &AnomalyConfigSnapshot) -> Self {
        let base = EngineConfig::default();
        let window_size = snapshot.window_size.unwrap_or(base.window_size).max(1);
        let min_samples = snapshot
            .min_samples
            .unwrap_or(base.min_samples)
            .clamp(1, window_size);
        let emission = snapshot.emission.clone().unwrap_or_default();

        let mut class_evaluation_intervals_ns = HashMap::new();
        let metric_class_overrides = snapshot
            .metric_class_overrides
            .iter()
            .filter_map(|(raw_class, cfg)| {
                let class = raw_class.trim().to_ascii_lowercase();
                if class.is_empty() {
                    return None;
                }
                if let Some(ns) = cfg.evaluation_interval_ns.filter(|v| *v > 0) {
                    class_evaluation_intervals_ns.insert(class.clone(), ns);
                } else if let Some(secs) = cfg.evaluation_interval_secs.filter(|v| *v > 0) {
                    class_evaluation_intervals_ns.insert(
                        class.clone(),
                        clamp_eval_interval_secs(secs).saturating_mul(1_000_000_000),
                    );
                }
                Some((class, convert_class_override(cfg)))
            })
            .collect();

        let gnmi_evaluation_interval_ns = snapshot
            .evaluation_interval_ns
            .filter(|v| *v > 0)
            .or_else(|| {
                snapshot
                    .gnmi_evaluation_interval_secs
                    .filter(|v| *v > 0)
                    .map(|secs| clamp_eval_interval_secs(secs).saturating_mul(1_000_000_000))
            })
            .unwrap_or_else(|| scorer.default_evaluation_interval_ns());

        let max_series = snapshot.max_series.unwrap_or(scorer.max_series).max(1);

        let engine = EngineConfig {
            window_size,
            min_samples,
            n_sigma: snapshot
                .n_sigma
                .filter(|v| v.is_finite() && *v > 0.0)
                .unwrap_or(base.n_sigma),
            confirm_slots: snapshot.confirm_slots.unwrap_or(base.confirm_slots).max(1),
            max_series,
            min_std_floor: finite_positive(snapshot.min_std_floor),
            min_cv: finite_positive(snapshot.min_cv),
            cusum_k: snapshot
                .cusum_k
                .filter(|v| v.is_finite() && *v >= 0.0)
                .unwrap_or(base.cusum_k),
            cusum_h: finite_positive(snapshot.cusum_h).unwrap_or(DEFAULT_CUSUM_H),
            h_confirm_mult: snapshot
                .h_confirm_mult
                .filter(|v| v.is_finite() && *v >= 1.0)
                .unwrap_or(DEFAULT_H_CONFIRM_MULT),
            drift_confirm_window: snapshot
                .drift_confirm_window
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_DRIFT_CONFIRM_WINDOW),
            drift_min_effect: finite_positive(snapshot.drift_min_effect)
                .unwrap_or(DEFAULT_DRIFT_MIN_EFFECT),
            drift_residual_clip: finite_positive(snapshot.drift_residual_clip)
                .unwrap_or(DEFAULT_DRIFT_RESIDUAL_CLIP),
            drift_anchor_min_samples: snapshot
                .drift_anchor_min_samples
                .unwrap_or(window_size)
                .clamp(min_samples, window_size),
            drift_clear_slots: snapshot
                .drift_clear_slots
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_DRIFT_CLEAR_SLOTS),
            drift_adopt_after_samples: snapshot
                .drift_adopt_after_samples
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_DRIFT_ADOPT_AFTER_SAMPLES),
            spike_adopt_after_samples: snapshot
                .spike_adopt_after_samples
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_SPIKE_ADOPT_AFTER_SAMPLES),
            episode_update_interval_secs: emission
                .episode_update_interval_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_EPISODE_UPDATE_INTERVAL_SECS),
            reopen_cooldown_secs: emission
                .reopen_cooldown_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_REOPEN_COOLDOWN_SECS),
            anchor_max_age_secs: snapshot
                .anchor_max_age_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_ANCHOR_MAX_AGE_SECS),
            critical_min_duration_secs: snapshot
                .critical_min_duration_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_CRITICAL_MIN_DURATION_SECS),
            drift_escalate_after_secs: snapshot
                .drift_escalate_after_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_DRIFT_ESCALATE_AFTER_SECS),
            emission_cooldown_secs: emission
                .cooldown_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_EMISSION_COOLDOWN_SECS),
            emission_budget_per_tick: emission
                .budget_per_tick
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_EMISSION_BUDGET_PER_TICK),
            metric_denylist: snapshot
                .metric_denylist
                .clone()
                .map(sanitize_denylist)
                .unwrap_or_else(|| {
                    DEFAULT_METRIC_DENYLIST
                        .iter()
                        .map(|name| (*name).to_owned())
                        .collect()
                }),
            metric_class_overrides,
        };

        Self {
            engine,
            scorer_enabled: scorer.enabled && snapshot.scorer_enabled.unwrap_or(true),
            gnmi_evaluation_interval_ns,
            class_evaluation_intervals_ns,
        }
    }

    pub fn evaluation_interval_ns_for(&self, profile_class: &str) -> u64 {
        self.class_evaluation_intervals_ns
            .get(profile_class)
            .copied()
            .unwrap_or(self.gnmi_evaluation_interval_ns)
    }
}

fn clamp_eval_interval_secs(secs: u64) -> u64 {
    secs.clamp(1, MAX_EVALUATION_INTERVAL_SECS)
}

fn convert_class_override(cfg: &AnomalyMetricClassConfig) -> MetricClassOverride {
    MetricClassOverride {
        enabled: cfg.enabled,
        drift_mode: cfg.drift_mode.as_deref().and_then(parse_drift_mode),
        min_std_floor: finite_positive(cfg.min_std_floor),
        min_cv: finite_positive(cfg.min_cv),
        drift_min_cv: finite_positive(cfg.drift_min_cv),
        abs_effect_floor: finite_positive(cfg.abs_effect_floor),
        spike_adopt_after_samples: cfg.spike_adopt_after_samples.filter(|v| *v > 0),
        severity_policy: severity_policy_from(
            cfg.severity_cap.as_deref(),
            cfg.severity_bands.as_ref(),
        ),
        burst_envelope_enabled: cfg.burst_envelope_enabled,
        burst_envelope_quantile: cfg
            .burst_envelope_quantile
            .filter(|v| v.is_finite() && *v > 0.0 && *v <= 1.0),
        burst_envelope_multiplier: cfg
            .burst_envelope_multiplier
            .filter(|v| v.is_finite() && *v >= 1.0),
        burst_envelope_lag_samples: cfg.burst_envelope_lag_samples,
        burst_envelope_min_samples: cfg.burst_envelope_min_samples.filter(|v| *v > 0),
    }
}

fn parse_drift_mode(raw: &str) -> Option<DriftMode> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "off" => Some(DriftMode::Off),
        "deseasonalized_only" => Some(DriftMode::DeseasonalizedOnly),
        "always" => Some(DriftMode::Always),
        _ => None,
    }
}

fn severity_policy_from(
    severity_cap: Option<&str>,
    severity_bands: Option<&serde_json::Value>,
) -> SeverityPolicy {
    let cap = severity_cap.and_then(|value| match value.trim().to_ascii_lowercase().as_str() {
        "low" => Some(2),
        "medium" => Some(3),
        "high" => Some(4),
        "critical" => Some(5),
        _ => None,
    });
    let band = |key: &str| {
        severity_bands
            .and_then(serde_json::Value::as_object)
            .and_then(|bands| bands.get(key))
            .and_then(|value| match value {
                serde_json::Value::Number(n) => n.as_f64(),
                serde_json::Value::String(s) => s.trim().parse::<f64>().ok(),
                _ => None,
            })
            .filter(|v| v.is_finite() && *v > 0.0)
    };
    SeverityPolicy {
        cap,
        medium_at: band("medium"),
        high_at: band("high"),
    }
}

fn finite_positive(v: Option<f64>) -> Option<f64> {
    v.filter(|x| x.is_finite() && *x > 0.0)
}

fn sanitize_denylist(values: Vec<String>) -> Vec<String> {
    let mut out = Vec::new();
    for raw in values {
        let name = raw.trim();
        if !name.is_empty() && !out.iter().any(|existing| existing == name) {
            out.push(name.to_owned());
        }
    }
    out
}
