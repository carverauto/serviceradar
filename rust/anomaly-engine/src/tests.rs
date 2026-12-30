// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

use serviceradar_anomaly_core::{ReasonVerdict, WelfordAcc};
use serviceradar_metric_proto::pb::{
    Metric, MetricKind, MetricPoint, MetricResource, MetricTemporality, StringMapEntry,
};

use crate::engine::{
    AnomalyTransition, COUNTER_MAX_GAP_NS, COUNTER32_MODULUS, CusumDirection, CusumDrift,
    DetectorEngine, DriftMode, EngineConfig, SeriesProfile, SeverityPolicy,
};
use crate::identity::{metric_class, safe_component, seasonal_series_key, series_key_for};
use crate::metrics_classify::{
    counter_raw_value, counter_series_profile, metric_profile_class, should_skip_metric,
};
use crate::verdict::{
    CusumDriftRecordOptions, VerdictProducer, VerdictRecordOptions, build_cusum_drift_payload,
    build_verdict_payload,
};

const SEC_NS: u64 = 1_000_000_000;
const BASE_TS_NS: u64 = 1_800_000_000 * SEC_NS;

fn entry(key: &str, value: &str) -> StringMapEntry {
    StringMapEntry {
        key: key.to_string(),
        value: value.to_string(),
    }
}

fn gnmi_resource() -> MetricResource {
    MetricResource {
        device_id: "switch-core-01".to_string(),
        host_ip: "192.0.2.10".to_string(),
        partition: "default".to_string(),
        ..Default::default()
    }
}

fn gnmi_counter_metric(name: &str) -> Metric {
    Metric {
        name: name.to_string(),
        metric_type: "gnmi".to_string(),
        kind: MetricKind::Sum as i32,
        temporality: MetricTemporality::Cumulative as i32,
        is_monotonic: true,
        counter_width: 64,
        ..Default::default()
    }
}

fn gnmi_if_point(if_name: &str, raw_value: &str, observed_at_unix_nano: u64) -> MetricPoint {
    MetricPoint {
        raw_value: raw_value.to_string(),
        observed_at_unix_nano,
        if_index: 0,
        attributes: vec![entry("interface", if_name)],
        ..Default::default()
    }
}

#[test]
fn gnmi_interface_metrics_classify_as_interface_and_preserve_existing_classes() {
    for name in [
        "gnmi.interface.in_octets",
        "gnmi.interface.out_octets",
        "gnmi.interface.in_errors",
        "gnmi.interface.out_errors",
        "gnmi.interface.in_discards",
        "gnmi.interface.out_discards",
        "gnmi.interface.fcs_errors",
    ] {
        let metric = gnmi_counter_metric(name);
        assert_eq!(
            metric_profile_class(&metric, metric_class(&metric)),
            "interface",
            "{name} must map to interface class"
        );
    }

    // Static gauge and non-interface gNMI families stay out of "interface".
    let mtu = Metric {
        name: "gnmi.interface.mtu".to_string(),
        metric_type: "gnmi".to_string(),
        ..Default::default()
    };
    assert_eq!(metric_profile_class(&mtu, metric_class(&mtu)), "other");

    for name in ["gnmi.qos.ecn_marked", "gnmi.transceiver.rx_power_dbm"] {
        let metric = Metric {
            name: name.to_string(),
            metric_type: "gnmi".to_string(),
            ..Default::default()
        };
        assert_eq!(
            metric_profile_class(&metric, metric_class(&metric)),
            "other"
        );
    }

    // Existing SNMP, ICMP, and sysmon classifications remain unchanged.
    for (name, mtype, expected) in [
        ("ifInOctets", "snmp", "interface"),
        ("ifHCOutOctets", "snmp.interface", "interface"),
        ("icmp.rtt_ms", "icmp", "icmp"),
        ("cpu.usage_percent", "sysmon.cpu", "cpu"),
        ("memory.used_percent", "sysmon.memory", "memory"),
        ("disk.used_percent", "sysmon.disk", "disk"),
    ] {
        let metric = Metric {
            name: name.to_string(),
            metric_type: mtype.to_string(),
            ..Default::default()
        };
        assert_eq!(
            metric_profile_class(&metric, metric_class(&metric)),
            expected,
            "{mtype}/{name}"
        );
    }
}

#[test]
fn should_skip_metric_excludes_static_gnmi_self_telemetry_and_process() {
    for (name, mtype) in [
        ("gnmi.interface.mtu", "gnmi"),
        ("gnmi.collector.active_sessions", "gnmi"),
        ("gnmi.collector.publish_queue_depth", "gnmi"),
        ("gnmi.collector.reconnects", "gnmi"),
        ("gnmi.collector.dropped_points", "gnmi"),
        ("gnmi.collector.gap_events", "gnmi"),
        ("gnmi.collector.puback_latency_ns", "gnmi"),
        ("process.cpu_seconds", "process"),
        ("process.rss_bytes", "sysmon.host"),
    ] {
        let metric = Metric {
            name: name.to_string(),
            metric_type: mtype.to_string(),
            ..Default::default()
        };
        assert!(
            should_skip_metric(&metric),
            "{mtype}/{name} must be skipped"
        );
    }

    for (name, mtype) in [
        ("gnmi.interface.in_octets", "gnmi"),
        ("gnmi.interface.in_errors", "gnmi"),
        ("gnmi.interface.fcs_errors", "gnmi"),
        ("ifInOctets", "snmp"),
    ] {
        let metric = Metric {
            name: name.to_string(),
            metric_type: mtype.to_string(),
            ..Default::default()
        };
        assert!(
            !should_skip_metric(&metric),
            "{mtype}/{name} must not be skipped"
        );
    }
}

#[test]
fn gnmi_counter_profiles_apply_byte_floors_only_to_traffic_octets() {
    for name in ["gnmi.interface.in_octets", "gnmi.interface.out_octets"] {
        let profile = counter_series_profile(&gnmi_counter_metric(name));
        assert_eq!(profile.min_std_floor, 32.0 * 1024.0, "{name}");
        assert_eq!(profile.abs_effect_floor, 128.0 * 1024.0, "{name}");
        assert_eq!(profile.min_cv, 0.20, "{name}");
        assert_eq!(profile.drift_mode, DriftMode::DeseasonalizedOnly, "{name}");
        assert_eq!(profile.drift_min_cv, 0.05, "{name}");
        assert_eq!(profile.spike_adopt_after_samples, Some(300), "{name}");
        assert!(profile.burst_envelope.is_some(), "{name}");
    }

    for name in [
        "gnmi.interface.in_errors",
        "gnmi.interface.out_errors",
        "gnmi.interface.in_discards",
        "gnmi.interface.out_discards",
        "gnmi.interface.fcs_errors",
    ] {
        let profile = counter_series_profile(&gnmi_counter_metric(name));
        assert_eq!(profile.min_std_floor, 0.0, "{name}");
        assert_eq!(profile.min_cv, 0.0, "{name}");
        assert_eq!(profile.abs_effect_floor, 0.0, "{name}");
        assert_eq!(profile.drift_mode, DriftMode::DeseasonalizedOnly, "{name}");
        assert_eq!(profile.drift_min_cv, 0.05, "{name}");
        assert_eq!(profile.spike_adopt_after_samples, Some(300), "{name}");
        assert!(profile.burst_envelope.is_none(), "{name}");
    }
}

#[test]
fn gnmi_identity_preserves_slash_interface_names_without_collisions() {
    let resource = gnmi_resource();
    let metric = gnmi_counter_metric("gnmi.interface.in_octets");

    let eth_a = gnmi_if_point("ethernet-1/1", "1000", BASE_TS_NS);
    let eth_b = gnmi_if_point("Ethernet1/1", "1000", BASE_TS_NS);
    let numeric_name = gnmi_if_point("7", "1000", BASE_TS_NS);
    let snmp_metric = Metric {
        name: "ifInOctets".to_string(),
        metric_type: "snmp".to_string(),
        ..Default::default()
    };
    let snmp_point = MetricPoint {
        if_index: 7,
        attributes: vec![entry("interface", "ignored-when-if-index-set")],
        ..Default::default()
    };

    assert_eq!(
        seasonal_series_key(&resource, "gnmi", &metric, &eth_a),
        "switch-core-01|gnmi.interface.in_octets|if_name=ethernet-1/1"
    );
    assert_eq!(
        seasonal_series_key(&resource, "gnmi", &metric, &eth_b),
        "switch-core-01|gnmi.interface.in_octets|if_name=Ethernet1/1"
    );
    // Numeric interface name under if_index == 0 cannot collide with SNMP if_index 7.
    assert_eq!(
        seasonal_series_key(&resource, "gnmi", &metric, &numeric_name),
        "switch-core-01|gnmi.interface.in_octets|if_name=7"
    );
    assert_eq!(
        seasonal_series_key(&resource, "snmp", &snmp_metric, &snmp_point),
        "switch-core-01|ifInOctets|7"
    );

    let key_a = series_key_for(&resource, &metric, &eth_a);
    let key_b = series_key_for(&resource, &metric, &eth_b);
    let expected_tag_a = safe_component("tag_696e74657266616365", "ethernet-1/1");
    let expected_tag_b = safe_component("tag_696e74657266616365", "Ethernet1/1");

    assert_ne!(key_a, key_b);
    assert!(key_a.contains(&expected_tag_a), "key_a={key_a}");
    assert!(key_b.contains(&expected_tag_b), "key_b={key_b}");
    assert!(!key_a.contains("ethernet-1/1"));
}

#[test]
fn counter_rate_normalization_handles_warmup_reset_wrap_and_gap() {
    let mut engine = DetectorEngine::new(EngineConfig::default());
    let key = "switch-core-01|Ethernet1/1|in_octets";

    // Warmup returns None and records the baseline reading (using raw_value).
    let p0 = gnmi_if_point("Ethernet1/1", "10000", BASE_TS_NS);
    assert_eq!(
        engine.normalize_counter_with_max_rate(
            key,
            counter_raw_value(&p0),
            p0.observed_at_unix_nano,
            "boot-1",
            64,
            None,
        ),
        None
    );

    // Normal 10s increment -> 2000 bytes / 10s = 200 B/s.
    let rate = engine.normalize_counter_with_max_rate(
        key,
        12_000.0,
        BASE_TS_NS + 10 * SEC_NS,
        "boot-1",
        64,
        None,
    );
    assert_eq!(rate, Some(200.0));

    // Reset lineage change drops the interval and re-anchors on boot-2.
    assert_eq!(
        engine.normalize_counter_with_max_rate(
            key,
            500.0,
            BASE_TS_NS + 20 * SEC_NS,
            "boot-2",
            64,
            None,
        ),
        None
    );
    assert_eq!(
        engine.normalize_counter_with_max_rate(
            key,
            1_500.0,
            BASE_TS_NS + 30 * SEC_NS,
            "boot-2",
            64,
            None,
        ),
        Some(100.0)
    );

    // Gap longer than COUNTER_MAX_GAP_NS drops as a discontinuity.
    let after_gap = BASE_TS_NS + 30 * SEC_NS + COUNTER_MAX_GAP_NS + SEC_NS;
    assert_eq!(
        engine.normalize_counter_with_max_rate(key, 50_000.0, after_gap, "boot-2", 64, None),
        None
    );

    // 32-bit wrap within plausible max rate is salvaged.
    let wrap_key = "switch-core-01|Ethernet1/2|in_octets_32";
    let near_max = COUNTER32_MODULUS - 100.0;
    assert_eq!(
        engine.normalize_counter_with_max_rate(wrap_key, near_max, BASE_TS_NS, "boot-1", 32, None),
        None
    );
    assert_eq!(
        engine.normalize_counter_with_max_rate(
            wrap_key,
            900.0,
            BASE_TS_NS + 10 * SEC_NS,
            "boot-1",
            32,
            None,
        ),
        Some(100.0)
    );

    // 64-bit decrease drops as implausible_delta.
    let counts_before = engine.counter_drop_counts;
    assert_eq!(
        engine.normalize_counter_with_max_rate(
            key,
            10.0,
            after_gap + 10 * SEC_NS,
            "boot-2",
            64,
            None
        ),
        None
    );
    assert_eq!(
        engine.counter_drop_counts.implausible_delta,
        counts_before.implausible_delta + 1
    );
    assert_eq!(counts_before.warmup, 2);
    assert_eq!(counts_before.reset_lineage, 1);
    assert_eq!(counts_before.gap, 1);
}

#[test]
fn ten_second_slot_aggregation_emits_spike_preserving_max_per_closed_slot() {
    let mut engine = DetectorEngine::new(EngineConfig {
        window_size: 30,
        min_samples: 5,
        confirm_slots: 1,
        ..EngineConfig::default()
    });
    let profile = SeriesProfile {
        evaluation_interval_ns: Some(10 * SEC_NS),
        ..SeriesProfile::default()
    };
    let key = "switch-core-01|Ethernet1/1|rate";

    // Slot 0 [0s, 10s): three 1s samples; nothing emits until slot 1 opens.
    assert!(
        engine
            .evaluate_transition(key, 100.0, BASE_TS_NS, profile)
            .is_none()
    );
    assert!(
        engine
            .evaluate_transition(key, 450.0, BASE_TS_NS + 2 * SEC_NS, profile)
            .is_none()
    );
    assert!(
        engine
            .evaluate_transition(key, 120.0, BASE_TS_NS + 5 * SEC_NS, profile)
            .is_none()
    );

    // First sample in slot 1 [10s, 20s) closes slot 0 and emits its peak (450.0 at +2s).
    let slot0 = engine
        .evaluate_transition(key, 110.0, BASE_TS_NS + 10 * SEC_NS, profile)
        .expect("closed 10s slot must emit");
    assert_eq!(slot0.verdict.sample_value, 450.0);
    assert_eq!(
        slot0.verdict.observed_at_unix_nano,
        Some(BASE_TS_NS + 2 * SEC_NS)
    );

    // Out-of-order sample belonging to the already-closed slot 0 is dropped.
    assert!(
        engine
            .evaluate_transition(key, 999.0, BASE_TS_NS + 7 * SEC_NS, profile)
            .is_none()
    );
}

#[test]
fn verdict_payload_parameterizes_producer_and_preserves_if_name() {
    let resource = gnmi_resource();
    let metric = gnmi_counter_metric("gnmi.interface.in_octets");
    let point = gnmi_if_point("Ethernet1/1", "1000", BASE_TS_NS);
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 5,
        score: 6.5,
        reason: "sustained spike".to_string(),
        baseline_count: 30,
        next_rolling_acc: WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 250_000.0,
        observed_at_unix_nano: Some(BASE_TS_NS),
        signals: Vec::new(),
    };

    let spike = build_verdict_payload(
        VerdictProducer {
            producer_id: "anomaly-scorer",
            producer_version: "0.1.0",
            collector: "anomaly_scorer",
            verdict_source: "jetstream-spike",
        },
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        VerdictRecordOptions {
            transition: AnomalyTransition::Open,
            episode: None,
            critical_min_duration_secs: 600,
            abs_effect_floor: 0.0,
            severity_policy: SeverityPolicy::default(),
            clear_reason: None,
            update_reason: None,
            reopen_count: 0,
        },
    );
    assert_eq!(spike.payload["producer_id"], "anomaly-scorer");
    assert_eq!(spike.payload["producer_version"], "0.1.0");
    assert_eq!(spike.payload["collector"], "anomaly_scorer");
    assert_eq!(spike.payload["verdict_source"], "jetstream-spike");
    assert_eq!(spike.payload["source_identity"]["if_index"], 0);
    assert_eq!(
        spike.payload["source_identity"]["interface_name"],
        "Ethernet1/1"
    );
    assert_eq!(
        spike.payload["source_identity"]["tags"]["interface"],
        "Ethernet1/1"
    );
    assert_eq!(spike.payload["anomaly"]["interface_name"], "Ethernet1/1");

    let drift = build_cusum_drift_payload(
        VerdictProducer {
            producer_id: "anomaly-scorer",
            producer_version: "0.1.0",
            collector: "anomaly_scorer",
            verdict_source: "jetstream-drift",
        },
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        CusumDrift {
            pos: 10.0,
            neg: 0.0,
            direction: CusumDirection::Up,
            target: 100.0,
            scale: 10.0,
            level: 130.0,
            shift_estimate: 3.0,
            transition: AnomalyTransition::Open,
            episode: None,
            clear_reason: None,
            update_reason: None,
            reopen_count: 0,
        },
        CusumDriftRecordOptions {
            drift_escalate_after_secs: 3600,
            severity_policy: SeverityPolicy::default(),
        },
    );
    assert_eq!(drift.payload["verdict_source"], "jetstream-drift");
    assert_eq!(drift.payload["collector"], "anomaly_scorer");
    assert_eq!(drift.payload["anomaly"]["interface_name"], "Ethernet1/1");
}
