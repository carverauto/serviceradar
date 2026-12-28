// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

use addon_sdk::metric_pb::{Metric, MetricPoint, MetricResource};
use serviceradar_anomaly_core::{ReasonVerdict, SignalVerdict};

use super::support::entry;
use crate::config::ADDON_VERSION;
use crate::engine::{AnomalyEpisode, AnomalyTransition, CusumDirection, CusumDrift};
use crate::identity::{safe_component, series_key_for};
use crate::verdict::{anomaly_signal_schema_ref, cusum_drift_record, verdict_record};

fn manifest_root_value<'a>(manifest: &'a str, key: &str) -> &'a str {
    let prefix = format!("{key}:");

    manifest
        .lines()
        .find_map(|line| {
            line.strip_prefix(&prefix)
                .map(|value| value.trim().trim_matches('"'))
        })
        .unwrap_or_else(|| panic!("manifest is missing root key {key}"))
}

fn manifest_signal_value<'a>(manifest: &'a str, schema_id: &str, key: &str) -> &'a str {
    let schema_prefix = format!("  - id: {schema_id}");
    let value_prefix = format!("{key}:");
    let mut selected = false;

    for line in manifest.lines() {
        if line.starts_with("  - id:") {
            selected = line == schema_prefix;
            continue;
        }

        if selected {
            if !line.starts_with("    ") {
                break;
            }

            if let Some(value) = line.trim().strip_prefix(&value_prefix) {
                return value.trim().trim_matches('"');
            }
        }
    }

    panic!("manifest schema {schema_id} is missing key {key}")
}

#[test]
fn emitted_detection_ref_matches_the_shipped_manifest_and_contract() {
    let manifest = include_str!("../../../../addons/anomaly-addon/addon.yaml");
    let contract: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../addons/anomaly-addon/display/detection_finding.display.json"
    ))
    .expect("detection display contract json");
    let signal_ref = anomaly_signal_schema_ref();

    assert_eq!(signal_ref.producer_id, manifest_root_value(manifest, "id"));
    assert_eq!(
        signal_ref.producer_version,
        manifest_root_value(manifest, "version")
    );
    assert_eq!(
        signal_ref.schema_version,
        manifest_signal_value(manifest, &signal_ref.schema_id, "version")
    );
    assert_eq!(
        signal_ref.display_contract,
        manifest_signal_value(manifest, &signal_ref.schema_id, "display_contract")
    );
    assert_eq!(
        signal_ref.display_contract_id,
        manifest_signal_value(manifest, &signal_ref.schema_id, "display_contract_id")
    );
    assert_eq!(
        signal_ref.display_contract_version,
        manifest_signal_value(manifest, &signal_ref.schema_id, "display_contract_version")
    );
    assert_eq!(
        contract["schema_id"].as_str(),
        Some(signal_ref.schema_id.as_str())
    );
    assert_eq!(
        contract["schema_version"].as_str(),
        Some(signal_ref.schema_version.as_str())
    );
    assert_eq!(
        contract["id"].as_str(),
        Some(signal_ref.display_contract_id.as_str())
    );
    assert_eq!(
        contract["version"].as_str(),
        Some(signal_ref.display_contract_version.as_str())
    );
}

#[test]
fn snmp_remote_target_drives_edge_verdict_identity() {
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
        host_ip: "10.0.0.10".to_string(),
        target_device_ip: "10.0.0.20".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "ifHCInOctets".to_string(),
        metric_type: "snmp".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 1234.0,
        observed_at_unix_nano: 1_812_456_000_000_000_000,
        if_index: 7,
        interface_uid: "ifindex:7".to_string(),
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 1,
        score: 4.2,
        reason: "test breach".to_string(),
        baseline_count: 30,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 1234.0,
        observed_at_unix_nano: Some(1_812_456_000_000_000_000),
        signals: Vec::new(),
    };

    let record = verdict_record(
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        AnomalyTransition::Open,
        None,
    );
    let event: serde_json::Value = addon_sdk::ocsf::decode(&record.payload).unwrap();

    assert_eq!(
        series_key,
        [
            "v2".to_string(),
            safe_component("partition", "demo"),
            safe_component("identity", "10.0.0.20"),
            safe_component("metric", "ifHCInOctets"),
            safe_component("interface_uid", "ifindex:7"),
            safe_component("if_index", "7"),
        ]
        .join("|")
    );
    assert_eq!(event["device_uid"], "10.0.0.20");
    assert_eq!(event["device_id"], "10.0.0.20");
    assert_eq!(event["target_device_ip"], "10.0.0.20");
    assert_eq!(event["anomaly"]["target_device_ip"], "10.0.0.20");
    assert_eq!(event["source_identity"]["target_device_ip"], "10.0.0.20");
    assert_eq!(event["source_identity"]["agent_id"], "agent-ns03");
}

#[test]
fn snmp_tagged_target_drives_edge_verdict_identity_without_resource_target() {
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
        host_ip: "10.0.0.10".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "ifHCInOctets".to_string(),
        metric_type: "snmp".to_string(),
        tags: vec![entry("target", "router-a"), entry("host", "10.0.0.20")],
        ..Default::default()
    };
    let point = MetricPoint {
        value: 1234.0,
        observed_at_unix_nano: 1_812_456_000_000_000_000,
        if_index: 7,
        interface_uid: "ifindex:7".to_string(),
        attributes: vec![entry("target", "router-a"), entry("host", "10.0.0.20")],
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 1,
        score: 4.2,
        reason: "test breach".to_string(),
        baseline_count: 30,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 1234.0,
        observed_at_unix_nano: Some(1_812_456_000_000_000_000),
        signals: Vec::new(),
    };

    let record = verdict_record(
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        AnomalyTransition::Open,
        None,
    );
    let event: serde_json::Value = addon_sdk::ocsf::decode(&record.payload).unwrap();

    assert_eq!(
        series_key,
        [
            "v2".to_string(),
            safe_component("partition", "demo"),
            safe_component("identity", "10.0.0.20"),
            safe_component("metric", "ifHCInOctets"),
            safe_component("interface_uid", "ifindex:7"),
            safe_component("if_index", "7"),
        ]
        .join("|")
    );
    assert_eq!(event["device_uid"], "10.0.0.20");
    assert_eq!(event["device_id"], "10.0.0.20");
    assert_eq!(event["target_device_ip"], "10.0.0.20");
    assert_eq!(event["anomaly"]["target_device_ip"], "10.0.0.20");
    assert_eq!(event["source_identity"]["target_device_ip"], "10.0.0.20");
    assert_eq!(event["source_identity"]["agent_id"], "agent-ns03");
}

#[test]
fn edge_verdict_identity_uses_producer_sample_time() {
    let sample_time = 1_812_456_123_456_789_000_u64;
    let point_time = sample_time - 42_000_000;
    let resource = MetricResource {
        agent_id: "agent-a".to_string(),
        host_id: "host-a".to_string(),
        device_id: "device-a".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "cpu.usage_percent".to_string(),
        metric_type: "sysmon.cpu".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 99.0,
        observed_at_unix_nano: point_time,
        series_identity_hint: "device-a|cpu0".to_string(),
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 5,
        score: 6.0,
        reason: "sample-time breach".to_string(),
        baseline_count: 30,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 99.0,
        observed_at_unix_nano: Some(sample_time),
        signals: Vec::new(),
    };

    let first = verdict_record(
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        AnomalyTransition::Open,
        None,
    );
    let second = verdict_record(
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        AnomalyTransition::Open,
        None,
    );
    let event: serde_json::Value = addon_sdk::ocsf::decode(&first.payload).unwrap();
    let episode_uid = event["episode_uid"].as_str().unwrap();
    let expected_event_id = format!("anomaly:{episode_uid}:open:severity-3");

    assert_eq!(first.event_id, expected_event_id);
    assert_eq!(second.event_id, expected_event_id);
    assert_eq!(first.event_time_unix_nano, sample_time as i64);
    assert_eq!(first.observed_time_unix_nano, sample_time as i64);
    assert_eq!(event["event_id"], expected_event_id);
    assert_eq!(event["id"], expected_event_id);
    assert_eq!(event["time"], (sample_time / 1_000_000) as i64);
    assert_eq!(event["producer_version"], ADDON_VERSION);
    assert_eq!(event["transition"], "open");
    assert_eq!(event["anomaly"]["producer_version"], ADDON_VERSION);
    assert_eq!(event["anomaly"]["episode_uid"], episode_uid);
    assert_eq!(event["anomaly"]["transition"], "open");
    assert_eq!(
        event["anomaly"]["episode_started_at_unix_nano"],
        sample_time
    );
    assert_eq!(event["anomaly"]["observed_at_unix_nano"], sample_time);
}

#[test]
fn edge_verdict_identity_falls_back_to_point_time_without_sample_time() {
    let point_time = 1_812_456_123_456_789_000_u64;
    let resource = MetricResource {
        agent_id: "agent-a".to_string(),
        host_id: "host-a".to_string(),
        device_id: "device-a".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "cpu.usage_percent".to_string(),
        metric_type: "sysmon.cpu".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 99.0,
        observed_at_unix_nano: point_time,
        series_identity_hint: "device-a|cpu0".to_string(),
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 5,
        score: 6.0,
        reason: "point-time breach".to_string(),
        baseline_count: 30,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 99.0,
        observed_at_unix_nano: None,
        signals: Vec::new(),
    };

    let record = verdict_record(
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        AnomalyTransition::Open,
        None,
    );
    let event: serde_json::Value = addon_sdk::ocsf::decode(&record.payload).unwrap();
    let episode_uid = event["episode_uid"].as_str().unwrap();
    let expected_event_id = format!("anomaly:{episode_uid}:open:severity-3");

    assert_eq!(record.event_id, expected_event_id);
    assert_eq!(record.event_time_unix_nano, point_time as i64);
    assert_eq!(record.observed_time_unix_nano, point_time as i64);
    assert_eq!(event["event_id"], expected_event_id);
    assert_eq!(event["id"], expected_event_id);
    assert_eq!(event["time"], (point_time / 1_000_000) as i64);
    assert_eq!(event["transition"], "open");
    assert_eq!(event["anomaly"]["episode_uid"], episode_uid);
    assert_eq!(event["anomaly"]["transition"], "open");
    assert_eq!(event["anomaly"]["episode_started_at_unix_nano"], point_time);
    assert_eq!(event["anomaly"]["observed_at_unix_nano"], point_time);
}

#[test]
fn edge_verdict_includes_episode_window_and_peak_when_present() {
    let resource = MetricResource {
        agent_id: "agent-a".to_string(),
        host_id: "host-a".to_string(),
        device_id: "device-a".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "cpu.usage_percent".to_string(),
        metric_type: "sysmon.cpu".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 88.0,
        observed_at_unix_nano: 1_812_456_040_000_000_000,
        series_identity_hint: "device-a|cpu0".to_string(),
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 5,
        score: 6.0,
        reason: "confirmed".to_string(),
        baseline_count: 30,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 88.0,
        observed_at_unix_nano: Some(point.observed_at_unix_nano),
        signals: Vec::new(),
    };
    let episode = AnomalyEpisode {
        started_at_unix_nano: 1_812_456_010_000_000_000,
        ended_at_unix_nano: 1_812_456_040_000_000_000,
        peak_value: 97.7,
        peak_at_unix_nano: 1_812_456_022_000_000_000,
    };

    let record = verdict_record(
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        AnomalyTransition::Open,
        Some(episode),
    );
    let event: serde_json::Value = addon_sdk::ocsf::decode(&record.payload).unwrap();
    let episode_uid = event["episode_uid"].as_str().unwrap();

    assert_eq!(
        record.event_id,
        format!("anomaly:{episode_uid}:open:severity-3")
    );
    assert_eq!(event["producer_version"], ADDON_VERSION);
    assert_eq!(event["transition"], "open");
    assert_eq!(event["anomaly"]["producer_version"], ADDON_VERSION);
    assert_eq!(event["anomaly"]["episode_uid"], episode_uid);
    assert_eq!(event["anomaly"]["transition"], "open");
    assert_eq!(
        event["anomaly"]["episode_started_at_unix_nano"],
        episode.started_at_unix_nano
    );
    assert_eq!(
        event["anomaly"]["episode_ended_at_unix_nano"],
        episode.ended_at_unix_nano
    );
    assert_eq!(event["anomaly"]["episode_peak_value"], episode.peak_value);
    assert_eq!(
        event["anomaly"]["episode_peak_at_unix_nano"],
        episode.peak_at_unix_nano
    );
}

mod evidence_fields;
mod severity;
