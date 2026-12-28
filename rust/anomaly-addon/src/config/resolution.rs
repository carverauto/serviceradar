// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

use super::*;

impl AddonConfig {
    pub(crate) fn resolve_seasonal_settings(&self) -> SeasonalSettings {
        let mut settings = SeasonalSettings::default();

        if let Some(min_bucket_samples) = self
            .seasonal
            .as_ref()
            .and_then(|seasonal| seasonal.min_bucket_samples)
            .filter(|value| *value > 0)
        {
            settings.min_bucket_samples = min_bucket_samples;
        }

        settings
    }

    /// Resolve the delivered wire baselines into the engine's per-series
    /// [`SeasonalProfile`] map. Buckets with an out-of-range `(dow, hod)` or a
    /// non-finite center/scale are dropped. Returns an empty map when nothing was
    /// delivered, so the engine stays on the rolling-only path (back-compat).
    pub(crate) fn resolve_seasonal_baselines(&self) -> HashMap<String, SeasonalProfile> {
        let Some(baselines) = self.seasonal_baselines.as_ref() else {
            return HashMap::new();
        };
        let max_baselines = self
            .seasonal
            .as_ref()
            .and_then(|seasonal| seasonal.max_baselines)
            .unwrap_or(usize::MAX);
        let mut entries: Vec<_> = baselines.iter().collect();
        entries.sort_by_key(|(left, _)| *left);

        entries
            .into_iter()
            .take(max_baselines)
            .map(|(series_key, baseline)| {
                let object_buckets = baseline.buckets.iter().filter_map(|bucket| {
                    if bucket.dow > 6 || bucket.hod > 23 {
                        return None;
                    }
                    if !bucket.center.is_finite() || !bucket.scale.is_finite() {
                        return None;
                    }

                    let index = bucket.dow as usize * 24 + bucket.hod as usize;
                    Some((
                        index,
                        SeasonalBucket {
                            center: bucket.center,
                            scale: bucket.scale,
                            sample_count: bucket.sample_count as usize,
                        },
                    ))
                });

                let compact_buckets =
                    (0..serviceradar_anomaly_core::HOURS_PER_WEEK).filter_map(|index| {
                        let center = baseline.centers.get(index).copied().flatten()?;
                        let scale = baseline.scales.get(index).copied().flatten()?;

                        if !center.is_finite() || !scale.is_finite() {
                            return None;
                        }

                        let sample_count = baseline
                            .sample_counts
                            .get(index)
                            .copied()
                            .flatten()
                            .unwrap_or_default()
                            as usize;

                        Some((
                            index,
                            SeasonalBucket {
                                center,
                                scale,
                                sample_count,
                            },
                        ))
                    });

                let mut profile =
                    SeasonalProfile::from_buckets(object_buckets.chain(compact_buckets));
                profile.expires_at_unix = baseline.expires_at_unix;
                (series_key.clone(), profile)
            })
            .collect()
    }

    #[cfg(test)]
    pub(crate) fn metric_class_override_count(&self) -> usize {
        self.metric_classes.as_ref().map_or_else(
            || {
                self.managed
                    .as_ref()
                    .and_then(|managed| managed.metric_classes.as_ref())
                    .map_or(0, HashMap::len)
            },
            HashMap::len,
        )
    }

    pub(crate) fn into_engine_config(self) -> Result<EngineConfig, String> {
        let base = EngineConfig::default();
        let managed = self.managed.as_ref().cloned().unwrap_or_default();
        let window_size = self
            .window_size
            .or(managed.window_size)
            .unwrap_or(base.window_size)
            .max(1);
        let min_samples = self
            .min_samples
            .or(managed.min_samples)
            .unwrap_or(base.min_samples)
            .max(1);
        let managed_emission = managed.emission.clone().unwrap_or_default();
        let emission = self.emission.unwrap_or_default();
        let metric_class_overrides = resolve_metric_class_overrides(
            self.metric_classes
                .as_ref()
                .or(managed.metric_classes.as_ref()),
        );

        if min_samples > window_size {
            return Err(format!(
                "min_samples ({min_samples}) must be less than or equal to window_size ({window_size})"
            ));
        }

        Ok(EngineConfig {
            window_size,
            min_samples,
            n_sigma: self.n_sigma.or(managed.n_sigma).unwrap_or(base.n_sigma),
            confirm_slots: self
                .confirm_slots
                .or(managed.confirm_slots)
                .unwrap_or(base.confirm_slots)
                .max(1),
            max_series: self.max_series.unwrap_or(base.max_series).max(1),
            // Only accept a finite, positive override; a 0/negative/NaN value is
            // treated as "unset" so it can never weaken a gauge's safe floor.
            min_std_floor: self.min_std_floor.filter(|v| v.is_finite() && *v > 0.0),
            min_cv: self.min_cv.filter(|v| v.is_finite() && *v > 0.0),
            // CUSUM enablement is per metric class via `drift_mode`; the legacy
            // top-level `cusum_enabled` key is intentionally not modeled in 0.2.0
            // so stale profile data cannot disable drift globally.
            cusum_k: self
                .cusum_k
                .filter(|v| v.is_finite() && *v >= 0.0)
                .unwrap_or(base.cusum_k),
            cusum_h: self
                .cusum_h
                .filter(|v| v.is_finite() && *v > 0.0)
                .unwrap_or(DEFAULT_CUSUM_H),
            h_confirm_mult: self
                .h_confirm_mult
                .filter(|v| v.is_finite() && *v >= 1.0)
                .unwrap_or(DEFAULT_H_CONFIRM_MULT),
            drift_confirm_window: self
                .drift_confirm_window
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_DRIFT_CONFIRM_WINDOW),
            drift_min_effect: self
                .drift_min_effect
                .filter(|v| v.is_finite() && *v > 0.0)
                .unwrap_or(DEFAULT_DRIFT_MIN_EFFECT),
            drift_residual_clip: self
                .drift_residual_clip
                .filter(|v| v.is_finite() && *v > 0.0)
                .unwrap_or(DEFAULT_DRIFT_RESIDUAL_CLIP),
            drift_anchor_min_samples: self
                .drift_anchor_min_samples
                .unwrap_or(window_size)
                .clamp(min_samples.min(window_size), window_size),
            drift_clear_slots: self
                .drift_clear_slots
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_DRIFT_CLEAR_SLOTS),
            drift_adopt_after_samples: self
                .drift_adopt_after_samples
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_DRIFT_ADOPT_AFTER_SAMPLES),
            spike_adopt_after_samples: self
                .spike_adopt_after_samples
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_SPIKE_ADOPT_AFTER_SAMPLES),
            episode_update_interval_secs: emission
                .episode_update_interval_secs
                .or(self.episode_update_interval_secs)
                .or(managed_emission.episode_update_interval_secs)
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_EPISODE_UPDATE_INTERVAL_SECS),
            reopen_cooldown_secs: emission
                .reopen_cooldown_secs
                .or(self.reopen_cooldown_secs)
                .or(managed_emission.reopen_cooldown_secs)
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_REOPEN_COOLDOWN_SECS),
            anchor_max_age_secs: self
                .anchor_max_age_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_ANCHOR_MAX_AGE_SECS),
            critical_min_duration_secs: self
                .critical_min_duration_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_CRITICAL_MIN_DURATION_SECS),
            drift_escalate_after_secs: self
                .drift_escalate_after_secs
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_DRIFT_ESCALATE_AFTER_SECS),
            emission_cooldown_secs: emission
                .cooldown_secs
                .or(self.emission_cooldown_secs)
                .or(managed_emission.cooldown_secs)
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_EMISSION_COOLDOWN_SECS),
            emission_budget_per_tick: emission
                .budget_per_tick
                .or(self.emission_budget_per_tick)
                .or(managed_emission.budget_per_tick)
                .filter(|v| *v > 0)
                .unwrap_or(DEFAULT_EMISSION_BUDGET_PER_TICK),
            metric_denylist: self
                .metric_denylist
                .or_else(|| managed.metric_denylist.clone())
                .map(sanitize_metric_denylist)
                .unwrap_or_else(default_metric_denylist),
            metric_class_overrides,
        })
    }
}

fn resolve_metric_class_overrides(
    configs: Option<&HashMap<String, MetricClassConfig>>,
) -> HashMap<String, MetricClassOverride> {
    let Some(configs) = configs else {
        return HashMap::new();
    };

    configs
        .iter()
        .filter_map(|(class, config)| {
            let class = normalize_metric_class_key(class)?;
            let class_override = MetricClassOverride {
                enabled: config.enabled,
                drift_mode: config.drift_mode.as_deref().and_then(parse_drift_mode),
                min_std_floor: finite_positive(config.min_std_floor),
                min_cv: finite_positive(config.min_cv),
                drift_min_cv: finite_positive(config.drift_min_cv),
                abs_effect_floor: finite_positive(config.abs_effect_floor),
                spike_adopt_after_samples: config.spike_adopt_after_samples.filter(|v| *v > 0),
                severity_policy: severity_policy_from(
                    config.severity_cap.as_deref(),
                    config.severity_bands.as_ref(),
                ),
                burst_envelope_enabled: config.burst_envelope_enabled,
                burst_envelope_quantile: config
                    .burst_envelope_quantile
                    .filter(|v| v.is_finite() && *v > 0.0 && *v <= 1.0),
                burst_envelope_multiplier: config
                    .burst_envelope_multiplier
                    .filter(|v| v.is_finite() && *v >= 1.0),
                burst_envelope_lag_samples: config.burst_envelope_lag_samples,
                burst_envelope_min_samples: config.burst_envelope_min_samples.filter(|v| *v > 0),
            };

            Some((class, class_override))
        })
        .collect()
}

fn normalize_metric_class_key(class: &str) -> Option<String> {
    let trimmed = class.trim();
    if trimmed.is_empty() {
        return None;
    }

    Some(trimmed.to_ascii_lowercase())
}

fn parse_drift_mode(value: &str) -> Option<DriftMode> {
    match value.trim().to_ascii_lowercase().as_str() {
        "off" => Some(DriftMode::Off),
        "deseasonalized_only" => Some(DriftMode::DeseasonalizedOnly),
        "always" => Some(DriftMode::Always),
        _ => None,
    }
}

fn finite_positive(value: Option<f64>) -> Option<f64> {
    value.filter(|value| value.is_finite() && *value > 0.0)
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
    let numeric_band = |key: &str| {
        severity_bands
            .and_then(serde_json::Value::as_object)
            .and_then(|bands| bands.get(key))
            .and_then(|value| match value {
                serde_json::Value::Number(value) => value.as_f64(),
                serde_json::Value::String(value) => value.trim().parse::<f64>().ok(),
                _ => None,
            })
            .filter(|value| value.is_finite() && *value > 0.0)
    };

    SeverityPolicy {
        cap,
        medium_at: numeric_band("medium"),
        high_at: numeric_band("high"),
    }
}

fn default_metric_denylist() -> Vec<String> {
    DEFAULT_METRIC_DENYLIST
        .iter()
        .map(|name| (*name).to_string())
        .collect()
}

fn sanitize_metric_denylist(values: Vec<String>) -> Vec<String> {
    let mut denylist = Vec::new();

    for value in values {
        let metric_name = value.trim();
        if metric_name.is_empty() || denylist.iter().any(|existing| existing == metric_name) {
            continue;
        }
        denylist.push(metric_name.to_string());
    }

    denylist
}
