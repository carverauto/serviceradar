use super::*;

#[test]
fn memory_saturation_requires_duration_before_critical() {
    let ts = 1_812_456_040_000_000_000;
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "memory.used_percent".to_string(),
        metric_type: "sysmon.memory".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 92.0,
        observed_at_unix_nano: ts,
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 20,
        score: 12.0,
        reason: "breach confirmed".to_string(),
        baseline_count: 300,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 92.0,
        observed_at_unix_nano: Some(ts),
        signals: vec![SignalVerdict {
            name: "rolling_zscore".to_string(),
            enabled: true,
            ready: true,
            breached: true,
            score: 12.0,
            threshold: 3.0,
            sample_count: 300,
            mean: Some(60.0),
            stddev: Some(2.0),
            reason: "rolling_zscore breach".to_string(),
        }],
    };
    let episode = AnomalyEpisode {
        started_at_unix_nano: ts - 601 * 1_000_000_000,
        ended_at_unix_nano: ts,
        peak_value: 92.0,
        peak_at_unix_nano: ts,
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

    assert_eq!(event["severity_id"], 5);
}

#[test]
fn per_core_cpu_is_high_capped_even_when_saturated_long_enough() {
    let ts = 1_812_456_040_000_000_000;
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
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
        observed_at_unix_nano: ts,
        attributes: vec![entry("core_id", "4")],
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 20,
        score: 12.0,
        reason: "breach confirmed".to_string(),
        baseline_count: 300,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 99.0,
        observed_at_unix_nano: Some(ts),
        signals: vec![SignalVerdict {
            name: "rolling_zscore".to_string(),
            enabled: true,
            ready: true,
            breached: true,
            score: 12.0,
            threshold: 3.0,
            sample_count: 300,
            mean: Some(20.0),
            stddev: Some(2.0),
            reason: "rolling_zscore breach".to_string(),
        }],
    };
    let episode = AnomalyEpisode {
        started_at_unix_nano: ts - 900 * 1_000_000_000,
        ended_at_unix_nano: ts,
        peak_value: 99.0,
        peak_at_unix_nano: ts,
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

    assert_eq!(event["severity_id"], 4);
}

#[test]
fn percent_gauge_practical_significance_gate_caps_low() {
    let ts = 1_812_456_040_000_000_000;
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "memory.used_percent".to_string(),
        metric_type: "sysmon.memory".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 82.0,
        observed_at_unix_nano: ts,
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 20,
        score: 12.0,
        reason: "breach confirmed".to_string(),
        baseline_count: 300,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 82.0,
        observed_at_unix_nano: Some(ts),
        signals: vec![SignalVerdict {
            name: "rolling_zscore".to_string(),
            enabled: true,
            ready: true,
            breached: true,
            score: 12.0,
            threshold: 3.0,
            sample_count: 300,
            mean: Some(79.0),
            stddev: Some(0.25),
            reason: "rolling_zscore breach".to_string(),
        }],
    };
    let episode = AnomalyEpisode {
        started_at_unix_nano: ts - 900 * 1_000_000_000,
        ended_at_unix_nano: ts,
        peak_value: 82.0,
        peak_at_unix_nano: ts,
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

    assert_eq!(event["severity_id"], 2);
}

#[test]
fn pending_verdict_record_clamps_severity_even_when_surfaced() {
    // Simulate a (stale) producer emitting a still-pending breadcrumb as if it
    // were an open transition: the high z-score must not raise a High-severity
    // event because the anomaly is not yet confirmed.
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "cpu.usage_percent".to_string(),
        metric_type: "sysmon.cpu".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 92.0,
        observed_at_unix_nano: 1_812_456_040_000_000_000,
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "pending_anomaly".to_string(),
        anomalous: false,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 1,
        score: 4.82,
        reason: "breach pending confirmation at 1/5 consecutive anomalous slots".to_string(),
        baseline_count: 300,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 92.0,
        observed_at_unix_nano: Some(point.observed_at_unix_nano),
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

    assert_eq!(event["anomaly"]["detector_state"], "pending_anomaly");
    assert_eq!(event["severity_id"], 2);
}
