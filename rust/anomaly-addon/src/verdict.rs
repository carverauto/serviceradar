// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Edge-specific adapter wrapping [`serviceradar_anomaly_engine::verdict`]
//! OCSF Detection Finding payloads in `addon_sdk` telemetry records.

use addon_sdk::metric_pb::{Metric, MetricPoint, MetricResource};
use addon_sdk::pb::TelemetryRecord;
use addon_sdk::{SignalSchemaRef, attach_signal_schema_ref, ocsf_event_record};
use serviceradar_anomaly_core::ReasonVerdict;
#[cfg(test)]
pub(crate) use serviceradar_anomaly_engine::verdict::severity_id_from_score;
pub(crate) use serviceradar_anomaly_engine::verdict::{
    CusumDriftRecordOptions, VerdictProducer, VerdictRecordOptions, build_cusum_drift_payload,
    build_verdict_payload, first_non_empty,
};

use crate::config::{ADDON_ID, ADDON_VERSION};
use crate::engine::CusumDrift;
#[cfg(test)]
use crate::engine::{AnomalyEpisode, AnomalyTransition, SeverityPolicy};

const EDGE_SPIKE_PRODUCER: VerdictProducer<'static> = VerdictProducer {
    producer_id: ADDON_ID,
    producer_version: ADDON_VERSION,
    collector: "anomaly_addon",
    verdict_source: "edge-spike",
};

const EDGE_DRIFT_PRODUCER: VerdictProducer<'static> = VerdictProducer {
    producer_id: ADDON_ID,
    producer_version: ADDON_VERSION,
    collector: "anomaly_addon",
    verdict_source: "edge-drift",
};

#[cfg(test)]
pub(crate) fn verdict_record(
    resource: &MetricResource,
    metric: &Metric,
    point: &MetricPoint,
    series_key: &str,
    verdict: &ReasonVerdict,
    transition: AnomalyTransition,
    episode: Option<AnomalyEpisode>,
) -> TelemetryRecord {
    verdict_record_with_policy(
        resource,
        metric,
        point,
        series_key,
        verdict,
        VerdictRecordOptions {
            transition,
            episode,
            critical_min_duration_secs: crate::engine::DEFAULT_CRITICAL_MIN_DURATION_SECS,
            abs_effect_floor: 0.0,
            severity_policy: SeverityPolicy::default(),
            clear_reason: None,
            update_reason: None,
            reopen_count: 0,
        },
    )
    .0
}

pub(crate) fn verdict_record_with_policy(
    resource: &MetricResource,
    metric: &Metric,
    point: &MetricPoint,
    series_key: &str,
    verdict: &ReasonVerdict,
    options: VerdictRecordOptions,
) -> (TelemetryRecord, i64) {
    let built = build_verdict_payload(
        EDGE_SPIKE_PRODUCER,
        resource,
        metric,
        point,
        series_key,
        verdict,
        options,
    );
    let record = ocsf_event_record(
        built.event_id,
        built.event_time_unix_nano,
        built.observed_time_unix_nano,
        built.payload,
    );
    (
        attach_signal_schema_ref(record, &anomaly_signal_schema_ref()),
        built.severity_id,
    )
}

#[cfg(test)]
pub(crate) fn cusum_drift_record(
    resource: &MetricResource,
    metric: &Metric,
    point: &MetricPoint,
    series_key: &str,
    verdict: &ReasonVerdict,
    drift: CusumDrift,
) -> TelemetryRecord {
    cusum_drift_record_with_policy(
        resource,
        metric,
        point,
        series_key,
        verdict,
        drift,
        CusumDriftRecordOptions {
            drift_escalate_after_secs: crate::engine::DEFAULT_DRIFT_ESCALATE_AFTER_SECS,
            severity_policy: SeverityPolicy::default(),
        },
    )
    .0
}

pub(crate) fn cusum_drift_record_with_policy(
    resource: &MetricResource,
    metric: &Metric,
    point: &MetricPoint,
    series_key: &str,
    verdict: &ReasonVerdict,
    drift: CusumDrift,
    options: CusumDriftRecordOptions,
) -> (TelemetryRecord, i64) {
    let built = build_cusum_drift_payload(
        EDGE_DRIFT_PRODUCER,
        resource,
        metric,
        point,
        series_key,
        verdict,
        drift,
        options,
    );
    let record = ocsf_event_record(
        built.event_id,
        built.event_time_unix_nano,
        built.observed_time_unix_nano,
        built.payload,
    );
    (
        attach_signal_schema_ref(record, &anomaly_signal_schema_ref()),
        built.severity_id,
    )
}

pub(crate) fn anomaly_signal_schema_ref() -> SignalSchemaRef {
    SignalSchemaRef {
        producer_id: ADDON_ID.to_string(),
        producer_version: ADDON_VERSION.to_string(),
        schema_id: "com.carverauto.anomaly.detection_finding".to_string(),
        schema_version: "1.0.0".to_string(),
        display_contract_id: "com.carverauto.anomaly.detection_finding.display".to_string(),
        display_contract_version: "1.1.0".to_string(),
        display_contract: "display/detection_finding.display.json".to_string(),
        signal_type: "event".to_string(),
        payload_kind: "ocsf_event".to_string(),
    }
}
