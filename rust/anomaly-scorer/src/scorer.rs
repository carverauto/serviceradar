// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Transport-neutral per-block gNMI scoring state: decodes
//! `serviceradar.metric.v1.MetricBatch`, skips excluded static/self-telemetry
//! series before allocating state, applies rate normalization and `10s` slot
//! aggregation, governs emission budgets with auditable shed rollups, and
//! emits OCSF v1.7.0 Detection Findings as OTLP `common.v1.KeyValueList` bytes.

use std::collections::{BTreeMap, HashSet};

use prost::Message as _;
use serde::Serialize;
use serde_json::{Map, Value, json};
use serviceradar_anomaly_engine::engine::{
    AnomalyTransition, CounterDropCounts, DetectorEngine, EngineConfig, SeriesProfile,
    SeverityPolicy, TransitionVerdict,
};
use serviceradar_anomaly_engine::identity::{metric_class, seasonal_series_key, series_key_for};
use serviceradar_anomaly_engine::metrics_classify::{
    counter_raw_value, counter_reset_anchor, counter_series_profile, counter_width,
    is_cumulative_counter, max_counter_rate_per_second, metric_profile_class, series_profile_for,
    should_skip_metric,
};
use serviceradar_anomaly_engine::verdict::{
    CusumDriftRecordOptions, VerdictProducer, VerdictRecordOptions, build_cusum_drift_payload,
    build_verdict_payload,
};
use serviceradar_metric_proto::pb::{Metric, MetricBatch, MetricPoint, MetricResource};

use crate::config::ResolvedRuntimeConfig;
use crate::otlp::encode_json_object;
use crate::subject::prediction_subject;
use crate::{
    COLLECTOR_NAME, OCSF_VERSION, PRODUCER_ID, PRODUCER_VERSION, VERDICT_SOURCE_DRIFT,
    VERDICT_SOURCE_SHED, VERDICT_SOURCE_SPIKE,
};

const OPEN_RESERVE_PERCENT: usize = 20;
const EMISSION_TOP_SERIES_LIMIT: usize = 5;

/// One encoded OTLP `common.v1.KeyValueList` signal ready to publish via `jetstream-push`.
#[derive(Debug, Clone)]
pub struct EmittedSignal {
    pub subject: String,
    pub event_id: String,
    pub verdict_source: &'static str,
    pub transition: AnomalyTransition,
    pub series_key: String,
    pub payload_otlp: Vec<u8>,
}

/// Summary metrics produced while scoring one `MetricBatch`.
#[derive(Debug, Default, Clone, Copy)]
pub struct BatchScoreSummary {
    pub decoded: bool,
    pub scored_points: u64,
    pub excluded_points: u64,
    pub evicted_series: u64,
    pub dropped_at_capacity: u64,
    pub emitted_signals: u64,
}

#[derive(Debug)]
struct EmissionCandidate {
    subject: String,
    event_id: String,
    verdict_source: &'static str,
    series_key: String,
    metric_class: String,
    transition: AnomalyTransition,
    severity_id: i64,
    observed_at_unix_nano: u64,
    payload: Map<String, Value>,
}

#[derive(Debug, Clone, Serialize)]
struct EmissionShedSeries {
    series_key: String,
    metric_class: String,
    count: u64,
}

#[derive(Default)]
struct EmissionAccounting {
    compacted_transitions: u64,
    cooldown_suppressed: u64,
    budget_shed: u64,
    metric_class_counts: BTreeMap<String, u64>,
    series_counts: BTreeMap<String, (String, u64)>,
}

impl EmissionAccounting {
    fn account_compacted(&mut self, c: &EmissionCandidate) {
        self.compacted_transitions = self.compacted_transitions.saturating_add(1);
        self.account_candidate(c);
    }

    fn account_cooldown(&mut self, c: &EmissionCandidate) {
        self.cooldown_suppressed = self.cooldown_suppressed.saturating_add(1);
        self.account_candidate(c);
    }

    fn account_budget(&mut self, c: &EmissionCandidate) {
        self.budget_shed = self.budget_shed.saturating_add(1);
        self.account_candidate(c);
    }

    fn account_candidate(&mut self, c: &EmissionCandidate) {
        *self
            .metric_class_counts
            .entry(c.metric_class.clone())
            .or_insert(0) += 1;
        let entry = self
            .series_counts
            .entry(c.series_key.clone())
            .or_insert_with(|| (c.metric_class.clone(), 0));
        entry.1 = entry.1.saturating_add(1);
    }

    fn accounted(&self) -> u64 {
        self.compacted_transitions + self.cooldown_suppressed + self.budget_shed
    }
}

/// Stateful per-block detector engine and runtime config wrapper.
pub struct ScorerBlockState {
    pub block_id: u16,
    pub engine: DetectorEngine,
    pub runtime: ResolvedRuntimeConfig,
    pub excluded_points_total: u64,
    pub evicted_series_total: u64,
    pub scored_points_total: u64,
    pub batches_since_checkpoint: u64,
    pub dirty: bool,
}

impl ScorerBlockState {
    pub fn new(block_id: u16, runtime: ResolvedRuntimeConfig) -> Self {
        let engine = DetectorEngine::new(runtime.engine.clone());
        Self {
            block_id,
            engine,
            runtime,
            excluded_points_total: 0,
            evicted_series_total: 0,
            scored_points_total: 0,
            batches_since_checkpoint: 0,
            dirty: false,
        }
    }

    /// Hot-reloads detector thresholds, class overrides, denylist, emission
    /// governance, and slot evaluation intervals without discarding warm windows.
    pub fn apply_runtime_config(&mut self, runtime: ResolvedRuntimeConfig) {
        self.engine.set_config(runtime.engine.clone());
        self.runtime = runtime;
    }

    pub fn counter_drop_counts(&self) -> CounterDropCounts {
        self.engine.counter_drop_counts
    }

    /// Decodes and scores one `serviceradar.metric.v1.MetricBatch` protobuf.
    pub fn score_batch_bytes(&mut self, payload: &[u8]) -> (Vec<EmittedSignal>, BatchScoreSummary) {
        let batch = match MetricBatch::decode(payload) {
            Ok(batch) => batch,
            Err(_) => {
                return (Vec::new(), BatchScoreSummary::default());
            }
        };
        let (signals, mut summary) = self.score_batch(&batch);
        summary.decoded = true;
        (signals, summary)
    }

    /// Scores a decoded [`MetricBatch`] and returns OTLP `KeyValueList` signals
    /// ready to publish onto `signals.analytics.predictions.v1.b<block:03>.edge.<safe_key>`.
    pub fn score_batch(&mut self, batch: &MetricBatch) -> (Vec<EmittedSignal>, BatchScoreSummary) {
        if !self.runtime.scorer_enabled {
            return (
                Vec::new(),
                BatchScoreSummary {
                    decoded: true,
                    ..BatchScoreSummary::default()
                },
            );
        }

        let resource = batch.resource.clone().unwrap_or_default();
        let engine_cfg = self.engine.config();
        let mut summary = BatchScoreSummary {
            decoded: true,
            ..BatchScoreSummary::default()
        };
        let mut candidates: Vec<EmissionCandidate> = Vec::new();
        let dropped_before = self.engine.dropped_at_capacity;

        for metric in &batch.metrics {
            if should_skip_metric(metric) {
                let count = metric.points.len() as u64;
                summary.excluded_points = summary.excluded_points.saturating_add(count);
                self.excluded_points_total = self.excluded_points_total.saturating_add(count);
                continue;
            }
            if self.engine.metric_denied(&metric.name) {
                let count = metric.points.len() as u64;
                summary.excluded_points = summary.excluded_points.saturating_add(count);
                self.excluded_points_total = self.excluded_points_total.saturating_add(count);
                continue;
            }

            let counter = is_cumulative_counter(metric);
            let m_class = metric_class(metric);
            let profile_class = metric_profile_class(metric, m_class);
            if !self.engine.metric_class_enabled(profile_class) {
                let count = metric.points.len() as u64;
                summary.excluded_points = summary.excluded_points.saturating_add(count);
                self.excluded_points_total = self.excluded_points_total.saturating_add(count);
                continue;
            }

            let mut profile = if counter {
                counter_series_profile(metric)
            } else {
                series_profile_for(metric)
            };
            // Default 10s slot aggregation for gNMI rate series (and any interface
            // profile without an explicit interval) to preserve baseline horizon.
            if (counter || m_class == "gnmi" || profile_class == "interface")
                && profile.evaluation_interval_ns.is_none()
            {
                let interval = self.runtime.evaluation_interval_ns_for(profile_class);
                if interval > 0 {
                    profile.evaluation_interval_ns = Some(interval);
                }
            }
            let profile = self
                .engine
                .apply_metric_class_override(profile_class, profile);
            let severity_policy = self.engine.severity_policy_for(profile_class);

            for point in &metric.points {
                let series_key = series_key_for(&resource, metric, point);
                let seasonal_key = seasonal_series_key(&resource, m_class, metric, point);

                let value = if counter {
                    match self.engine.normalize_counter_with_max_rate(
                        &series_key,
                        counter_raw_value(point),
                        point.observed_at_unix_nano,
                        &counter_reset_anchor(point),
                        counter_width(metric, point),
                        max_counter_rate_per_second(metric, point),
                    ) {
                        Some(rate) => rate,
                        None => continue,
                    }
                } else {
                    point.value
                };

                summary.scored_points = summary.scored_points.saturating_add(1);
                self.scored_points_total = self.scored_points_total.saturating_add(1);
                self.dirty = true;

                let series_before = self.engine.series_count();
                let drops_before_point = self.engine.dropped_at_capacity;
                let evaluated = self.engine.evaluate_transition_with_seasonal_key(
                    &series_key,
                    &seasonal_key,
                    value,
                    point.observed_at_unix_nano,
                    profile,
                );
                let series_after = self.engine.series_count();
                let drops_after_point = self.engine.dropped_at_capacity;
                if series_after < series_before
                    || (series_before >= engine_cfg.max_series
                        && drops_after_point == drops_before_point
                        && series_after == series_before)
                {
                    let evicted =
                        (series_before.saturating_add(1)).saturating_sub(series_after) as u64;
                    let evicted = evicted.max(1);
                    summary.evicted_series = summary.evicted_series.saturating_add(evicted);
                    self.evicted_series_total = self.evicted_series_total.saturating_add(evicted);
                }

                if let Some(verdict) = evaluated {
                    push_candidates(
                        &mut candidates,
                        self.block_id,
                        &engine_cfg,
                        &resource,
                        metric,
                        point,
                        &series_key,
                        m_class,
                        profile,
                        severity_policy,
                        verdict,
                    );
                }
            }
        }

        summary.dropped_at_capacity = self
            .engine
            .dropped_at_capacity
            .saturating_sub(dropped_before);
        if summary.scored_points > 0 {
            self.batches_since_checkpoint = self.batches_since_checkpoint.saturating_add(1);
        }

        let detected_transitions = candidates.len() as u64;
        let mut accounting = EmissionAccounting::default();
        let compacted = compact_latest_by_series(candidates, &mut accounting);
        let mut cooldown_passed = Vec::with_capacity(compacted.len());
        for candidate in compacted {
            if self.engine.anomaly_emission_allowed(
                &candidate.series_key,
                candidate.transition,
                candidate.observed_at_unix_nano,
                engine_cfg.emission_cooldown_secs,
            ) {
                cooldown_passed.push(candidate);
            } else {
                accounting.account_cooldown(&candidate);
            }
        }

        let governed_non_clear = cooldown_passed
            .iter()
            .filter(|c| c.transition != AnomalyTransition::Clear)
            .count();
        let storm = self
            .engine
            .update_emission_storm(governed_non_clear, engine_cfg.emission_budget_per_tick);
        let selected = apply_emission_budget(
            cooldown_passed,
            engine_cfg.emission_budget_per_tick,
            &mut accounting,
        );
        let emitted_transitions = selected.len() as u64;

        for candidate in &selected {
            self.engine.mark_anomaly_emitted(
                &candidate.series_key,
                candidate.transition,
                candidate.observed_at_unix_nano,
            );
        }

        let mut signals = Vec::with_capacity(selected.len() + 1);
        for candidate in selected {
            let payload_otlp = encode_json_object(&candidate.payload);
            signals.push(EmittedSignal {
                subject: candidate.subject,
                event_id: candidate.event_id,
                verdict_source: candidate.verdict_source,
                transition: candidate.transition,
                series_key: candidate.series_key,
                payload_otlp,
            });
        }

        if accounting.accounted() > 0 || storm.entered || storm.exited {
            signals.push(build_emission_shed_signal(
                self.block_id,
                &resource,
                detected_transitions,
                emitted_transitions,
                storm.active,
                storm.entered,
                storm.exited,
                accounting,
            ));
        }

        summary.emitted_signals = signals.len() as u64;
        (signals, summary)
    }
}

#[allow(clippy::too_many_arguments)]
fn push_candidates(
    candidates: &mut Vec<EmissionCandidate>,
    block_id: u16,
    engine_cfg: &EngineConfig,
    resource: &MetricResource,
    metric: &Metric,
    point: &MetricPoint,
    series_key: &str,
    metric_class: &str,
    profile: SeriesProfile,
    severity_policy: SeverityPolicy,
    evaluated: TransitionVerdict,
) {
    let subject_key = if !resource.device_id.is_empty() {
        resource.device_id.as_str()
    } else {
        series_key
    };
    let subject = prediction_subject(block_id, subject_key);

    if matches!(
        evaluated.transition,
        AnomalyTransition::Open | AnomalyTransition::Update | AnomalyTransition::Clear
    ) {
        let observed_at = evaluated
            .verdict
            .observed_at_unix_nano
            .unwrap_or(point.observed_at_unix_nano);
        let producer = VerdictProducer {
            producer_id: PRODUCER_ID,
            producer_version: PRODUCER_VERSION,
            collector: COLLECTOR_NAME,
            verdict_source: VERDICT_SOURCE_SPIKE,
        };
        let mut built = build_verdict_payload(
            producer,
            resource,
            metric,
            point,
            series_key,
            &evaluated.verdict,
            VerdictRecordOptions {
                transition: evaluated.transition,
                episode: evaluated.episode,
                critical_min_duration_secs: engine_cfg.critical_min_duration_secs,
                abs_effect_floor: profile.abs_effect_floor,
                severity_policy,
                clear_reason: evaluated.clear_reason,
                update_reason: evaluated.update_reason,
                reopen_count: evaluated.reopen_count,
            },
        );
        built.payload.insert(
            "event_identity".to_owned(),
            Value::String(built.event_id.clone()),
        );
        candidates.push(EmissionCandidate {
            subject: subject.clone(),
            event_id: built.event_id,
            verdict_source: VERDICT_SOURCE_SPIKE,
            series_key: series_key.to_owned(),
            metric_class: metric_class.to_owned(),
            transition: evaluated.transition,
            severity_id: built.severity_id,
            observed_at_unix_nano: observed_at,
            payload: built.payload,
        });
    }

    if let Some(drift) = evaluated.cusum_drift {
        let observed_at = evaluated
            .verdict
            .observed_at_unix_nano
            .unwrap_or(point.observed_at_unix_nano);
        let producer = VerdictProducer {
            producer_id: PRODUCER_ID,
            producer_version: PRODUCER_VERSION,
            collector: COLLECTOR_NAME,
            verdict_source: VERDICT_SOURCE_DRIFT,
        };
        let mut built = build_cusum_drift_payload(
            producer,
            resource,
            metric,
            point,
            series_key,
            &evaluated.verdict,
            drift,
            CusumDriftRecordOptions {
                drift_escalate_after_secs: engine_cfg.drift_escalate_after_secs,
                severity_policy,
            },
        );
        built.payload.insert(
            "event_identity".to_owned(),
            Value::String(built.event_id.clone()),
        );
        candidates.push(EmissionCandidate {
            subject,
            event_id: built.event_id,
            verdict_source: VERDICT_SOURCE_DRIFT,
            series_key: series_key.to_owned(),
            metric_class: metric_class.to_owned(),
            transition: drift.transition,
            severity_id: built.severity_id,
            observed_at_unix_nano: observed_at,
            payload: built.payload,
        });
    }
}

fn compact_latest_by_series(
    candidates: Vec<EmissionCandidate>,
    accounting: &mut EmissionAccounting,
) -> Vec<EmissionCandidate> {
    let mut groups: BTreeMap<String, Vec<EmissionCandidate>> = BTreeMap::new();
    for candidate in candidates {
        groups
            .entry(candidate.series_key.clone())
            .or_default()
            .push(candidate);
    }

    let mut compacted = Vec::new();
    for (_, mut group) in groups {
        if group.len() == 1 {
            compacted.push(group.remove(0));
            continue;
        }
        let open_then_clear = group
            .first()
            .is_some_and(|c| c.transition == AnomalyTransition::Open)
            && group
                .last()
                .is_some_and(|c| c.transition == AnomalyTransition::Clear);
        if open_then_clear {
            for c in &group {
                accounting.account_compacted(c);
            }
            continue;
        }
        let keep = group.len() - 1;
        for (i, c) in group.into_iter().enumerate() {
            if i == keep {
                compacted.push(c);
            } else {
                accounting.account_compacted(&c);
            }
        }
    }
    compacted
}

fn apply_emission_budget(
    mut candidates: Vec<EmissionCandidate>,
    budget_per_tick: usize,
    accounting: &mut EmissionAccounting,
) -> Vec<EmissionCandidate> {
    let mut selected = Vec::new();
    let mut non_clear = Vec::new();

    for c in candidates.drain(..) {
        if c.transition == AnomalyTransition::Clear {
            selected.push(c);
        } else {
            non_clear.push(c);
        }
    }

    non_clear.sort_by(|l, r| {
        candidate_priority(l)
            .cmp(&candidate_priority(r))
            .then_with(|| r.severity_id.cmp(&l.severity_id))
            .then_with(|| l.observed_at_unix_nano.cmp(&r.observed_at_unix_nano))
            .then_with(|| l.series_key.cmp(&r.series_key))
    });

    let budget = budget_per_tick.max(1);
    let open_reserve = ((budget * OPEN_RESERVE_PERCENT).div_ceil(100)).max(1);
    let mut chosen = HashSet::new();
    let mut remaining = budget;
    let mut reserved_opens = open_reserve.min(budget);

    for (idx, c) in non_clear.iter().enumerate() {
        if remaining == 0 || reserved_opens == 0 {
            break;
        }
        if c.transition == AnomalyTransition::Open {
            chosen.insert(idx);
            remaining -= 1;
            reserved_opens -= 1;
        }
    }
    for idx in 0..non_clear.len() {
        if remaining == 0 {
            break;
        }
        if chosen.insert(idx) {
            remaining -= 1;
        }
    }
    for (idx, c) in non_clear.into_iter().enumerate() {
        if chosen.contains(&idx) {
            selected.push(c);
        } else {
            accounting.account_budget(&c);
        }
    }
    selected
}

fn candidate_priority(c: &EmissionCandidate) -> u8 {
    match c.transition {
        AnomalyTransition::Clear => 0,
        AnomalyTransition::Open if c.severity_id >= 4 => 1,
        AnomalyTransition::Open => 2,
        AnomalyTransition::Update => 3,
        AnomalyTransition::None => 4,
    }
}

#[allow(clippy::too_many_arguments)]
fn build_emission_shed_signal(
    block_id: u16,
    resource: &MetricResource,
    detected_transitions: u64,
    emitted_transitions: u64,
    storm_active: bool,
    storm_entered: bool,
    storm_exited: bool,
    accounting: EmissionAccounting,
) -> EmittedSignal {
    let accounted = accounting.accounted();
    let ts_nano = crate::checkpoint::now_unix_nano();
    let series_key = format!("anomaly:emission-shed:b{block_id:03}");
    let event_id = format!(
        "anomaly:emission-shed:b{block_id:03}:{detected_transitions}:{emitted_transitions}:{accounted}"
    );
    let mut top_series: Vec<EmissionShedSeries> = accounting
        .series_counts
        .into_iter()
        .map(|(series_key, (metric_class, count))| EmissionShedSeries {
            series_key,
            metric_class,
            count,
        })
        .collect();
    top_series.sort_by(|l, r| {
        r.count
            .cmp(&l.count)
            .then_with(|| l.series_key.cmp(&r.series_key))
    });
    top_series.truncate(EMISSION_TOP_SERIES_LIMIT);

    let metric_class_counts: Vec<Value> = accounting
        .metric_class_counts
        .into_iter()
        .map(|(metric_class, count)| json!({ "metric_class": metric_class, "count": count }))
        .collect();

    // Include `source_identity.series_key` so telemetry-writer's edge_prediction.rs
    // routes the rollup without dead-lettering it as `missing_series_key`.
    let body = json!({
        "id": &event_id,
        "event_id": &event_id,
        "event_identity": &event_id,
        "time": (ts_nano / 1_000_000) as i64,
        "class_uid": 1008,
        "category_uid": 1,
        "type_uid": 100_801,
        "activity_id": 1,
        "severity_id": 3,
        "severity": "Medium",
        "status_id": 1,
        "status": "Success",
        "status_code": "anomaly_emission_shed",
        "signal_type": "event",
        "event_type": "emission_shed",
        "collector": COLLECTOR_NAME,
        "producer_id": PRODUCER_ID,
        "producer_version": PRODUCER_VERSION,
        "verdict_source": VERDICT_SOURCE_SHED,
        "message": format!(
            "Anomaly scorer governed {accounted} of {detected_transitions} detected transitions ({emitted_transitions} emitted)"
        ),
        "source_identity": {
            "series_key": &series_key,
            "metric_class": "gnmi",
            "partition": &resource.partition,
            "device_id": &resource.device_id,
            "if_index": 0,
        },
        "metadata": {
            "version": OCSF_VERSION,
            "product": {
                "name": "ServiceRadar Anomaly Scorer",
                "vendor_name": "Carver Automation Corporation"
            }
        },
        "unmapped": {
            "event_kind": "emission_shed",
            "block_id": block_id,
            "detected_transitions": detected_transitions,
            "emitted_transitions": emitted_transitions,
            "accounted_transitions": accounted,
            "compacted_transitions": accounting.compacted_transitions,
            "cooldown_suppressed": accounting.cooldown_suppressed,
            "budget_shed": accounting.budget_shed,
            "storm_active": storm_active,
            "storm_entered": storm_entered,
            "storm_exited": storm_exited,
            "metric_class_counts": metric_class_counts,
            "top_series": top_series,
        }
    });
    let Value::Object(map) = body else {
        unreachable!("emission shed rollup is a JSON object");
    };
    let payload_otlp = encode_json_object(&map);
    EmittedSignal {
        subject: prediction_subject(block_id, &series_key),
        event_id,
        verdict_source: VERDICT_SOURCE_SHED,
        transition: AnomalyTransition::None,
        series_key,
        payload_otlp,
    }
}
