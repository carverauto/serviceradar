// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Transport-neutral OCSF v1.7.0 Detection Finding payload builders and
//! lifecycle/severity helpers shared by edge and JetStream anomaly producers.

mod scoring;

pub use scoring::severity_id_from_score;
use scoring::*;
use serviceradar_anomaly_core::{ReasonVerdict, SignalVerdict};
use serviceradar_metric_proto::pb::{Metric, MetricPoint, MetricResource};
use sha2::{Digest as _, Sha256};

use crate::engine::{
    AnomalyEpisode, AnomalyTransition, CusumDrift, SeverityPolicy, SpikeClearReason,
    SpikeUpdateReason,
};
use crate::identity::{
    anomaly_device_uid, attested_tags, entry_value, metric_class, target_device_ip_for,
};
use crate::metrics_classify::{
    GaugeClass, gauge_class, is_cumulative_counter, is_utilization_percent_gauge,
};

const MAX_STORED_ANOMALY_SCORE: f64 = 50.0;
const EPISODE_UID_NAMESPACE: &str = "serviceradar:anomaly:detection_finding:episode:v1";

/// Producer metadata stamped onto every emitted OCSF Detection Finding.
#[derive(Clone, Copy, Debug)]
pub struct VerdictProducer<'a> {
    pub producer_id: &'a str,
    pub producer_version: &'a str,
    pub collector: &'a str,
    pub verdict_source: &'a str,
}

/// Transport-neutral OCSF Detection Finding payload produced by the engine.
#[derive(Clone, Debug)]
pub struct VerdictPayload {
    pub event_id: String,
    pub event_time_unix_nano: i64,
    pub observed_time_unix_nano: i64,
    pub severity_id: i64,
    pub payload: serde_json::Map<String, serde_json::Value>,
}

#[derive(Clone, Copy, Debug)]
pub struct VerdictRecordOptions {
    pub transition: AnomalyTransition,
    pub episode: Option<AnomalyEpisode>,
    pub critical_min_duration_secs: u64,
    pub abs_effect_floor: f64,
    pub severity_policy: SeverityPolicy,
    pub clear_reason: Option<SpikeClearReason>,
    pub update_reason: Option<SpikeUpdateReason>,
    pub reopen_count: u64,
}

#[derive(Clone, Copy, Debug)]
pub struct CusumDriftRecordOptions {
    pub drift_escalate_after_secs: u64,
    pub severity_policy: SeverityPolicy,
}

/// Build an OCSF Detection Finding (class_uid 2004) payload for a rolling
/// robust z-score spike verdict. Callers wrap [`VerdictPayload`] in their
/// transport envelope (e.g., `addon_sdk::TelemetryRecord` or OTLP
/// `KeyValueList`).
pub fn build_verdict_payload(
    producer: VerdictProducer<'_>,
    resource: &MetricResource,
    metric: &Metric,
    point: &MetricPoint,
    series_key: &str,
    verdict: &ReasonVerdict,
    options: VerdictRecordOptions,
) -> VerdictPayload {
    let ts_nano = verdict
        .observed_at_unix_nano
        .unwrap_or(point.observed_at_unix_nano);
    let ts_ms = (ts_nano / 1_000_000) as i64;
    // Confirmation-aware severity: a pending breadcrumb (a single breaching slot
    // that has not yet reached `confirm_slots`, i.e. `detector_state ==
    // "pending_anomaly"` / `!verdict.anomalous`) must never escalate past Low even
    // when its raw z-score is large; only a CONFIRMED anomaly reaches High/Critical.
    let confirmed = verdict.anomalous && verdict.state != "pending_anomaly";
    let score = bounded_score(verdict.score);
    let severity_id = spike_severity_id(metric, point, verdict, confirmed, &options);
    let lifecycle_state = anomaly_lifecycle_state(options.transition);
    let transition_name = anomaly_transition_name(options.transition);
    let status = anomaly_lifecycle_status(options.transition);
    let clear_reason = options.clear_reason.map(SpikeClearReason::as_str);
    let update_reason = options.update_reason.map(SpikeUpdateReason::as_str);
    let lifecycle_reason = match options.transition {
        AnomalyTransition::Clear => clear_reason.unwrap_or(&verdict.reason),
        AnomalyTransition::Update => update_reason.unwrap_or(&verdict.reason),
        AnomalyTransition::Open | AnomalyTransition::None => &verdict.reason,
    };
    let message = anomaly_lifecycle_message(options.transition, lifecycle_reason);

    let metric_class = metric_class(metric);
    let device_uid = anomaly_device_uid(resource, metric_class, metric, point);
    let target_device_ip = target_device_ip_for(resource, metric_class, metric, point);
    let signals = anomaly_signals(verdict);
    let interface_name = interface_name_for(point);

    let finding_uid =
        format!("anomaly:finding:2004:anomaly_detection:{device_uid}:{series_key}:{metric_class}");
    let episode_started_at_unix_nano = options
        .episode
        .map(|episode| episode.started_at_unix_nano)
        .unwrap_or(ts_nano);
    let episode_uid = episode_uid_for(&finding_uid, episode_started_at_unix_nano);
    let event_id = transition_event_id(&episode_uid, transition_name, severity_id);

    let mut body = serde_json::json!({
        "event_id": &event_id,
        "id": &event_id,
        "signal_type": "prediction",
        "detector_method": "rolling_robust_zscore",
        "event_type": "anomaly",
        "class_uid": 2004,
        "category_uid": 2,
        "type_uid": 200_401,
        "activity_id": 1,
        "finding_type": "detection",
        "provider": "anomaly_detection",
        "source": "serviceradar",
        "collector": producer.collector,
        "producer_id": producer.producer_id,
        "producer_version": producer.producer_version,
        "verdict_source": producer.verdict_source,
        "finding_uid": &finding_uid,
        "episode_uid": &episode_uid,
        "transition": transition_name,
        "status": status,
        "time": ts_ms,
        "severity_id": severity_id,
        "device_uid": device_uid,
        "device_id": device_uid,
        "target_device_ip": target_device_ip,
        "message": message,
        "finding_info": {
            "uid": finding_uid,
            "title": format!("{metric_class} anomaly on {device_uid}"),
            "type": "anomaly",
            "type_id": 99,
        },
        "source_identity": {
            "series_key": series_key,
            "metric_class": metric_class,
            "agent_id": &resource.agent_id,
            "host_id": &resource.host_id,
            "device_id": &resource.device_id,
            "host_ip": &resource.host_ip,
            "target_device_ip": target_device_ip,
            "partition": &resource.partition,
            "metric_name": &metric.name,
            "if_index": point.if_index,
            "interface_uid": &point.interface_uid,
            // Attested distinguishing tags (metric.tags ∪ point.attributes) so
            // central can reconstruct the exact per-core/per-mount/per-tag series
            // dimension; central applies its own identity/volatile-key exclusions.
            "tags": attested_tags(metric, point),
        },
        "anomaly": {
            "series_key": series_key,
            "metric_class": metric_class,
            "state": lifecycle_state,
            "target_device_ip": target_device_ip,
            "detector_state": &verdict.state,
            "reason": &verdict.reason,
            "clear_reason": clear_reason,
            "update_reason": update_reason,
            "score": score,
            "producer_id": producer.producer_id,
            "producer_version": producer.producer_version,
            "finding_uid": &finding_uid,
            "episode_uid": &episode_uid,
            "transition": transition_name,
            "reopen_count": options.reopen_count,
            "baseline_count": verdict.baseline_count,
            "consecutive_anomalous": verdict.next_consecutive_anomalous,
            "value": verdict.sample_value,
            "sample_value": verdict.sample_value,
            "observed_at_unix_nano": ts_nano,
            "episode_started_at_unix_nano": episode_started_at_unix_nano,
            "episode_ended_at_unix_nano": options.episode.map(|episode| episode.ended_at_unix_nano),
            "episode_peak_value": options.episode.map(|episode| episode.peak_value),
            "episode_peak_at_unix_nano": options.episode.map(|episode| episode.peak_at_unix_nano),
            "signals": signals,
        },
    });
    attach_interface_name(&mut body, interface_name);

    let serde_json::Value::Object(payload) = body else {
        unreachable!("locally constructed OCSF record is an object")
    };
    VerdictPayload {
        event_id,
        event_time_unix_nano: ts_nano as i64,
        observed_time_unix_nano: ts_nano as i64,
        severity_id,
        payload,
    }
}

/// Build an OCSF Detection Finding (class_uid 2004) payload for a CUSUM
/// sustained-drift alarm. Distinct from [`build_verdict_payload`] via
/// `detector_method: "cusum_drift"` and the caller-supplied `verdict_source`.
#[allow(clippy::too_many_arguments)]
pub fn build_cusum_drift_payload(
    producer: VerdictProducer<'_>,
    resource: &MetricResource,
    metric: &Metric,
    point: &MetricPoint,
    series_key: &str,
    verdict: &ReasonVerdict,
    drift: CusumDrift,
    options: CusumDriftRecordOptions,
) -> VerdictPayload {
    let ts_nano = verdict
        .observed_at_unix_nano
        .unwrap_or(point.observed_at_unix_nano);
    let ts_ms = (ts_nano / 1_000_000) as i64;
    let magnitude = bounded_score(drift.magnitude());
    let severity_id = options.severity_policy.capped(drift_severity_id(
        drift,
        magnitude,
        ts_nano,
        options.drift_escalate_after_secs,
    ));
    let direction = drift.direction.as_str();
    let reason = format!("sustained {direction} drift");
    let transition_name = anomaly_transition_name(drift.transition);
    let status = anomaly_lifecycle_status(drift.transition);
    let drift_state = drift_lifecycle_state(drift.transition);
    let clear_reason = drift.clear_reason.map(|reason| reason.as_str());
    let update_reason = drift.update_reason.map(|reason| reason.as_str());
    let message = match drift.transition {
        AnomalyTransition::Open => reason.clone(),
        AnomalyTransition::Update => update_reason.map_or_else(
            || format!("sustained {direction} drift still open"),
            |reason| format!("sustained {direction} drift update: {reason}"),
        ),
        AnomalyTransition::Clear => clear_reason.map_or_else(
            || format!("sustained {direction} drift cleared"),
            |reason| format!("sustained {direction} drift cleared: {reason}"),
        ),
        AnomalyTransition::None => reason.clone(),
    };

    let metric_class = metric_class(metric);
    let device_uid = anomaly_device_uid(resource, metric_class, metric, point);
    let target_device_ip = target_device_ip_for(resource, metric_class, metric, point);
    let signals = anomaly_signals(verdict);
    let interface_name = interface_name_for(point);

    let finding_uid = format!(
        "anomaly:finding:2004:anomaly_detection:drift:{device_uid}:{series_key}:{metric_class}"
    );
    let episode_started_at_unix_nano = drift
        .episode
        .map(|episode| episode.started_at_unix_nano)
        .unwrap_or(ts_nano);
    let episode_uid = episode_uid_for(&finding_uid, episode_started_at_unix_nano);
    let event_id = transition_event_id(&episode_uid, transition_name, severity_id);

    let mut body = serde_json::json!({
        "event_id": &event_id,
        "id": &event_id,
        "signal_type": "prediction",
        "detector_method": "cusum_drift",
        "event_type": "anomaly",
        "class_uid": 2004,
        "category_uid": 2,
        "type_uid": 200_401,
        "activity_id": 1,
        "finding_type": "detection",
        "provider": "anomaly_detection",
        "source": "serviceradar",
        "collector": producer.collector,
        "producer_id": producer.producer_id,
        "producer_version": producer.producer_version,
        "verdict_source": producer.verdict_source,
        "finding_uid": &finding_uid,
        "episode_uid": &episode_uid,
        "transition": transition_name,
        "status": status,
        "time": ts_ms,
        "severity_id": severity_id,
        "device_uid": device_uid,
        "device_id": device_uid,
        "target_device_ip": target_device_ip,
        "message": &message,
        "finding_info": {
            "uid": finding_uid,
            "title": format!("{metric_class} sustained drift on {device_uid}"),
            "type": "anomaly",
            "type_id": 99,
        },
        "source_identity": {
            "series_key": series_key,
            "metric_class": metric_class,
            "agent_id": &resource.agent_id,
            "host_id": &resource.host_id,
            "device_id": &resource.device_id,
            "host_ip": &resource.host_ip,
            "target_device_ip": target_device_ip,
            "partition": &resource.partition,
            "metric_name": &metric.name,
            "if_index": point.if_index,
            "interface_uid": &point.interface_uid,
            "tags": attested_tags(metric, point),
        },
        "anomaly": {
            "series_key": series_key,
            "metric_class": metric_class,
            "state": drift_state,
            "lifecycle_state": anomaly_lifecycle_state(drift.transition),
            "target_device_ip": target_device_ip,
            "detector_method": "cusum_drift",
            "detector_state": &verdict.state,
            "reason": &reason,
            "drift_direction": direction,
            "drift_target": drift.target,
            "drift_scale": drift.scale,
            "drift_level": drift.level,
            "drift_shift_sigma": drift.shift_estimate,
            "clear_reason": clear_reason,
            "update_reason": update_reason,
            "score": magnitude,
            "producer_id": producer.producer_id,
            "producer_version": producer.producer_version,
            "finding_uid": &finding_uid,
            "episode_uid": &episode_uid,
            "transition": transition_name,
            "reopen_count": drift.reopen_count,
            "cusum_pos": drift.pos,
            "cusum_neg": drift.neg,
            "baseline_count": verdict.baseline_count,
            "value": verdict.sample_value,
            "sample_value": verdict.sample_value,
            "observed_at_unix_nano": ts_nano,
            "episode_started_at_unix_nano": episode_started_at_unix_nano,
            "episode_ended_at_unix_nano": drift.episode.map(|episode| episode.ended_at_unix_nano),
            "episode_peak_value": drift.episode.map(|episode| episode.peak_value),
            "episode_peak_at_unix_nano": drift.episode.map(|episode| episode.peak_at_unix_nano),
            "signals": signals,
        },
    });
    attach_interface_name(&mut body, interface_name);

    let serde_json::Value::Object(payload) = body else {
        unreachable!("locally constructed OCSF record is an object")
    };
    VerdictPayload {
        event_id,
        event_time_unix_nano: ts_nano as i64,
        observed_time_unix_nano: ts_nano as i64,
        severity_id,
        payload,
    }
}

fn interface_name_for(point: &MetricPoint) -> Option<&str> {
    if point.if_index == 0 {
        entry_value(&point.attributes, &["interface"]).filter(|name| !name.is_empty())
    } else {
        None
    }
}

fn attach_interface_name(body: &mut serde_json::Value, interface_name: Option<&str>) {
    let Some(name) = interface_name else {
        return;
    };
    if let Some(source_identity) = body
        .get_mut("source_identity")
        .and_then(serde_json::Value::as_object_mut)
    {
        source_identity.insert(
            "interface_name".to_string(),
            serde_json::Value::String(name.to_string()),
        );
    }
    if let Some(anomaly) = body
        .get_mut("anomaly")
        .and_then(serde_json::Value::as_object_mut)
    {
        anomaly.insert(
            "interface_name".to_string(),
            serde_json::Value::String(name.to_string()),
        );
    }
}

fn drift_lifecycle_state(transition: AnomalyTransition) -> &'static str {
    match transition {
        AnomalyTransition::Open => "anomaly_drift_open",
        AnomalyTransition::Update => "anomaly_drift_update",
        AnomalyTransition::Clear => "anomaly_drift_clear",
        AnomalyTransition::None => "anomaly_drift",
    }
}

pub fn anomaly_lifecycle_state(transition: AnomalyTransition) -> &'static str {
    match transition {
        AnomalyTransition::Open => "anomaly_open",
        AnomalyTransition::Update => "anomaly_update",
        AnomalyTransition::Clear => "anomaly_clear",
        AnomalyTransition::None => "none",
    }
}

pub fn anomaly_transition_name(transition: AnomalyTransition) -> &'static str {
    match transition {
        AnomalyTransition::Open => "open",
        AnomalyTransition::Update => "update",
        AnomalyTransition::Clear => "clear",
        AnomalyTransition::None => "none",
    }
}

pub fn anomaly_lifecycle_status(transition: AnomalyTransition) -> &'static str {
    match transition {
        AnomalyTransition::Open => "open",
        AnomalyTransition::Update => "open",
        AnomalyTransition::Clear => "inactive",
        AnomalyTransition::None => "suppressed",
    }
}

pub fn anomaly_lifecycle_message(transition: AnomalyTransition, reason: &str) -> String {
    match transition {
        AnomalyTransition::Open => reason.to_string(),
        AnomalyTransition::Update => format!("anomaly updated: {reason}"),
        AnomalyTransition::Clear => format!("anomaly cleared: {reason}"),
        AnomalyTransition::None => reason.to_string(),
    }
}

pub fn first_non_empty<'a>(candidates: &[&'a str]) -> &'a str {
    candidates
        .iter()
        .copied()
        .find(|s| !s.is_empty())
        .unwrap_or("unknown")
}
