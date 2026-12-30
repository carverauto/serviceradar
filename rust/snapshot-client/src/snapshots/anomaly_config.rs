// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

use crate::manifest::SnapshotError;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Nested emission governance knobs carried by `anomaly_config`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AnomalyEmissionConfig {
    #[serde(default)]
    pub cooldown_secs: Option<u64>,
    #[serde(default)]
    pub budget_per_tick: Option<usize>,
    #[serde(default)]
    pub episode_update_interval_secs: Option<u64>,
    #[serde(default)]
    pub reopen_cooldown_secs: Option<u64>,
}

/// Per-metric-class operator overrides carried by `anomaly_config`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct AnomalyMetricClassConfig {
    #[serde(default)]
    pub enabled: Option<bool>,
    #[serde(default)]
    pub drift_mode: Option<String>,
    #[serde(default)]
    pub min_std_floor: Option<f64>,
    #[serde(default)]
    pub min_cv: Option<f64>,
    #[serde(default)]
    pub drift_min_cv: Option<f64>,
    #[serde(default)]
    pub abs_effect_floor: Option<f64>,
    #[serde(default)]
    pub spike_adopt_after_samples: Option<u64>,
    #[serde(default)]
    pub evaluation_interval_ns: Option<u64>,
    #[serde(default)]
    pub evaluation_interval_secs: Option<u64>,
    #[serde(default)]
    pub burst_envelope_enabled: Option<bool>,
    #[serde(default)]
    pub burst_envelope_quantile: Option<f64>,
    #[serde(default)]
    pub burst_envelope_multiplier: Option<f64>,
    #[serde(default)]
    pub burst_envelope_lag_samples: Option<u64>,
    #[serde(default)]
    pub burst_envelope_min_samples: Option<u64>,
    #[serde(default)]
    pub severity_cap: Option<String>,
    #[serde(default)]
    pub severity_bands: Option<serde_json::Value>,
}

/// Optional `anomaly_config` snapshot published from core's singleton
/// `AnomalyDetectionConfig` for `serviceradar-anomaly-scorer`.
///
/// All fields are optional with `#[serde(default)]` so `{}` parses as defaults
/// and existing `telemetry-writer` datasets never require this snapshot.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct AnomalyConfigSnapshot {
    #[serde(default)]
    pub window_size: Option<usize>,
    #[serde(default)]
    pub min_samples: Option<usize>,
    #[serde(default)]
    pub n_sigma: Option<f64>,
    #[serde(default)]
    pub confirm_slots: Option<usize>,
    #[serde(default)]
    pub max_series: Option<usize>,
    #[serde(default)]
    pub min_std_floor: Option<f64>,
    #[serde(default)]
    pub min_cv: Option<f64>,
    #[serde(default)]
    pub cusum_k: Option<f64>,
    #[serde(default)]
    pub cusum_h: Option<f64>,
    #[serde(default)]
    pub h_confirm_mult: Option<f64>,
    #[serde(default)]
    pub drift_confirm_window: Option<u64>,
    #[serde(default)]
    pub drift_min_effect: Option<f64>,
    #[serde(default)]
    pub drift_residual_clip: Option<f64>,
    #[serde(default)]
    pub drift_anchor_min_samples: Option<usize>,
    #[serde(default)]
    pub drift_clear_slots: Option<u64>,
    #[serde(default)]
    pub drift_adopt_after_samples: Option<u64>,
    #[serde(default)]
    pub spike_adopt_after_samples: Option<u64>,
    #[serde(default)]
    pub critical_min_duration_secs: Option<u64>,
    #[serde(default)]
    pub drift_escalate_after_secs: Option<u64>,
    #[serde(default)]
    pub anchor_max_age_secs: Option<u64>,
    #[serde(default)]
    pub scorer_enabled: Option<bool>,
    #[serde(default)]
    pub gnmi_evaluation_interval_secs: Option<u64>,
    #[serde(default)]
    pub evaluation_interval_ns: Option<u64>,
    #[serde(default)]
    pub emission: Option<AnomalyEmissionConfig>,
    #[serde(default)]
    pub metric_denylist: Option<Vec<String>>,
    #[serde(default, alias = "metric_classes")]
    pub metric_class_overrides: BTreeMap<String, AnomalyMetricClassConfig>,
}

impl AnomalyConfigSnapshot {
    pub fn from_raw(raw: Self) -> Result<Self, SnapshotError> {
        let invalid = |reason: String| SnapshotError::Build {
            name: "anomaly_config".to_owned(),
            version: 0,
            reason,
        };
        if raw.window_size == Some(0) {
            return Err(invalid("window_size must be greater than zero".to_owned()));
        }
        if raw.min_samples == Some(0) {
            return Err(invalid("min_samples must be greater than zero".to_owned()));
        }
        if raw.confirm_slots == Some(0) {
            return Err(invalid(
                "confirm_slots must be greater than zero".to_owned(),
            ));
        }
        if let (Some(min_samples), Some(window_size)) = (raw.min_samples, raw.window_size)
            && min_samples > window_size
        {
            return Err(invalid(format!(
                "min_samples ({min_samples}) must be <= window_size ({window_size})"
            )));
        }
        if let Some(n_sigma) = raw.n_sigma
            && (!n_sigma.is_finite() || n_sigma <= 0.0)
        {
            return Err(invalid(format!(
                "n_sigma must be finite and positive, got {n_sigma}"
            )));
        }
        Ok(raw)
    }
}
