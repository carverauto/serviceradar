use super::*;

#[test]
fn edge_verdict_includes_signal_evidence_for_operator_explanation() {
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
        value: 92.0,
        observed_at_unix_nano: 1_812_456_040_000_000_000,
        attributes: vec![entry("core_id", "4")],
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 8,
        score: 4.6,
        reason: "breach confirmed after 8/5 consecutive anomalous slots".to_string(),
        baseline_count: 300,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 92.0,
        observed_at_unix_nano: Some(point.observed_at_unix_nano),
        signals: vec![SignalVerdict {
            name: "rolling_zscore".to_string(),
            enabled: true,
            ready: true,
            breached: true,
            score: 4.6,
            threshold: 3.0,
            sample_count: 300,
            mean: Some(11.2),
            stddev: Some(17.6),
            reason: "rolling_zscore breach".to_string(),
        }],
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
    let signal = &event["anomaly"]["signals"][0];

    assert_eq!(event["anomaly"]["consecutive_anomalous"], 8);
    assert_eq!(signal["name"], "rolling_zscore");
    assert_eq!(signal["enabled"], true);
    assert_eq!(signal["ready"], true);
    assert_eq!(signal["breached"], true);
    assert_eq!(signal["score"], 4.6);
    assert_eq!(signal["threshold"], 3.0);
    assert_eq!(signal["sample_count"], 300);
    assert_eq!(signal["mean"], 11.2);
    assert_eq!(signal["stddev"], 17.6);
    assert_eq!(signal["reason"], "rolling_zscore breach");
}

#[test]
fn severity_id_clamps_unconfirmed_breadcrumb_to_low() {
    use crate::verdict::severity_id_from_score;

    // Confirmed base bands cap at High; Critical requires class impact + duration.
    assert_eq!(severity_id_from_score(8.5, true), 4);
    assert_eq!(severity_id_from_score(4.82, true), 3);
    assert_eq!(severity_id_from_score(2.5, true), 2);
    assert_eq!(severity_id_from_score(1.0, true), 2);

    // Unconfirmed (pending breadcrumb): never escalates past Low, regardless of
    // how large the raw score is.
    assert_eq!(severity_id_from_score(6.5, false), 2);
    assert_eq!(severity_id_from_score(4.82, false), 2);
    assert_eq!(severity_id_from_score(2.5, false), 2);
    assert_eq!(severity_id_from_score(1.0, false), 2);
}

#[test]
fn edge_drift_record_caps_score_and_severity() {
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "ifHCInOctets".to_string(),
        metric_type: "snmp".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 12_345.0,
        observed_at_unix_nano: 1_812_456_040_000_000_000,
        if_index: 7,
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "normal".to_string(),
        anomalous: false,
        breached: false,
        include_in_baseline: true,
        next_consecutive_anomalous: 0,
        score: 0.5,
        reason: "normal".to_string(),
        baseline_count: 30,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 12_345.0,
        observed_at_unix_nano: Some(1_812_456_040_000_000_000),
        signals: Vec::new(),
    };

    let record = cusum_drift_record(
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        CusumDrift {
            pos: 1.0e12,
            neg: 0.0,
            direction: CusumDirection::Up,
            target: 100.0,
            scale: 5.0,
            level: 130.0,
            shift_estimate: 1.0e12,
            transition: AnomalyTransition::Open,
            episode: None,
            clear_reason: None,
            update_reason: None,
            reopen_count: 0,
        },
    );
    let event: serde_json::Value = addon_sdk::ocsf::decode(&record.payload).unwrap();

    assert_eq!(event["verdict_source"], "edge-drift");
    assert_eq!(event["severity_id"], 3);
    assert_eq!(event["producer_version"], ADDON_VERSION);
    assert_eq!(event["transition"], "open");
    assert_eq!(event["anomaly"]["producer_version"], ADDON_VERSION);
    assert_eq!(event["anomaly"]["transition"], "open");
    assert_eq!(
        record.event_id,
        format!(
            "anomaly:{}:open:severity-3",
            event["episode_uid"].as_str().unwrap()
        )
    );
    assert_eq!(event["anomaly"]["episode_uid"], event["episode_uid"]);
    assert_eq!(event["anomaly"]["score"], 50.0);
    assert_eq!(event["anomaly"]["cusum_pos"], 1.0e12);
    assert_eq!(event["anomaly"]["drift_target"], 100.0);
    assert_eq!(event["anomaly"]["drift_scale"], 5.0);
    assert_eq!(event["anomaly"]["drift_level"], 130.0);
    assert_eq!(event["anomaly"]["drift_shift_sigma"], 1.0e12);
}

#[test]
fn edge_drift_update_escalates_to_high_only_after_delay() {
    let ts = 1_812_456_040_000_000_000;
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let metric = Metric {
        name: "ifHCInOctets".to_string(),
        metric_type: "snmp".to_string(),
        ..Default::default()
    };
    let point = MetricPoint {
        value: 12_345.0,
        observed_at_unix_nano: ts,
        if_index: 7,
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "normal".to_string(),
        anomalous: false,
        breached: false,
        include_in_baseline: true,
        next_consecutive_anomalous: 0,
        score: 0.5,
        reason: "normal".to_string(),
        baseline_count: 30,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 12_345.0,
        observed_at_unix_nano: Some(ts),
        signals: Vec::new(),
    };
    let episode = AnomalyEpisode {
        started_at_unix_nano: ts - 3_601 * 1_000_000_000,
        ended_at_unix_nano: ts,
        peak_value: 12_345.0,
        peak_at_unix_nano: ts,
    };

    let record = cusum_drift_record(
        &resource,
        &metric,
        &point,
        &series_key,
        &verdict,
        CusumDrift {
            pos: 12.0,
            neg: 0.0,
            direction: CusumDirection::Up,
            target: 100.0,
            scale: 5.0,
            level: 130.0,
            shift_estimate: 12.0,
            transition: AnomalyTransition::Update,
            episode: Some(episode),
            clear_reason: None,
            update_reason: None,
            reopen_count: 0,
        },
    );
    let event: serde_json::Value = addon_sdk::ocsf::decode(&record.payload).unwrap();

    assert_eq!(event["severity_id"], 4);
    assert_eq!(event["transition"], "update");
}

#[test]
fn edge_spike_record_caps_stored_score() {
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
        observed_at_unix_nano: 1_812_456_040_000_000_000,
        ..Default::default()
    };
    let series_key = series_key_for(&resource, &metric, &point);
    let verdict = ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 5,
        score: 1.0e12,
        reason: "breach confirmed".to_string(),
        baseline_count: 30,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value: 99.0,
        observed_at_unix_nano: Some(1_812_456_040_000_000_000),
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

    assert_eq!(event["severity_id"], 4);
    assert_eq!(event["anomaly"]["score"], 50.0);
}

#[test]
fn synthetic_severity_calibration_corpus_bounds_critical_share_and_scores() {
    let ts = 1_812_456_040_000_000_000;
    let resource = MetricResource {
        agent_id: "agent-ns03".to_string(),
        host_id: "ns03".to_string(),
        partition: "demo".to_string(),
        ..Default::default()
    };
    let long_episode = |peak_value| AnomalyEpisode {
        started_at_unix_nano: ts - 900 * 1_000_000_000,
        ended_at_unix_nano: ts,
        peak_value,
        peak_at_unix_nano: ts,
    };
    let verdict = |sample_value, mean| ReasonVerdict {
        state: "anomalous".to_string(),
        anomalous: true,
        breached: true,
        include_in_baseline: false,
        next_consecutive_anomalous: 20,
        score: 1.0e12,
        reason: "synthetic corpus breach".to_string(),
        baseline_count: 300,
        next_rolling_acc: serviceradar_anomaly_core::WelfordAcc::default(),
        next_window_tail: Vec::new(),
        sample_value,
        observed_at_unix_nano: Some(ts),
        signals: vec![SignalVerdict {
            name: "rolling_zscore".to_string(),
            enabled: true,
            ready: true,
            breached: true,
            score: 1.0e12,
            threshold: 3.0,
            sample_count: 300,
            mean: Some(mean),
            stddev: Some(0.25),
            reason: "synthetic corpus breach".to_string(),
        }],
    };
    let event_for = |metric: Metric, point: MetricPoint, verdict: ReasonVerdict| {
        let series_key = series_key_for(&resource, &metric, &point);
        let record = verdict_record(
            &resource,
            &metric,
            &point,
            &series_key,
            &verdict,
            AnomalyTransition::Open,
            Some(long_episode(verdict.sample_value)),
        );
        addon_sdk::ocsf::decode(&record.payload).expect("OCSF protobuf")
    };

    let mut events = Vec::new();
    for index in 0..200 {
        let event = match index % 4 {
            0 => event_for(
                Metric {
                    name: "cpu.usage_percent".to_string(),
                    metric_type: "sysmon.cpu".to_string(),
                    ..Default::default()
                },
                MetricPoint {
                    value: 99.0,
                    observed_at_unix_nano: ts + index,
                    attributes: vec![entry("core_id", &format!("{}", index % 32))],
                    ..Default::default()
                },
                verdict(99.0, 20.0),
            ),
            1 => event_for(
                Metric {
                    name: "memory.used_percent".to_string(),
                    metric_type: "sysmon.memory".to_string(),
                    ..Default::default()
                },
                MetricPoint {
                    value: 82.0,
                    observed_at_unix_nano: ts + index,
                    ..Default::default()
                },
                verdict(82.0, 79.0),
            ),
            2 => event_for(
                Metric {
                    name: "ifHCInOctets".to_string(),
                    metric_type: "snmp".to_string(),
                    ..Default::default()
                },
                MetricPoint {
                    value: 2_000.0,
                    observed_at_unix_nano: ts + index,
                    if_index: index as i32,
                    ..Default::default()
                },
                verdict(2_000.0, 1_000.0),
            ),
            _ => event_for(
                Metric {
                    name: "disk.used_percent".to_string(),
                    metric_type: "sysmon.disk".to_string(),
                    ..Default::default()
                },
                MetricPoint {
                    value: 97.0,
                    observed_at_unix_nano: ts + index,
                    ..Default::default()
                },
                verdict(97.0, 40.0),
            ),
        };
        events.push(event);
    }

    events.push(event_for(
        Metric {
            name: "memory.used_percent".to_string(),
            metric_type: "sysmon.memory".to_string(),
            ..Default::default()
        },
        MetricPoint {
            value: 92.0,
            observed_at_unix_nano: ts + 1_000,
            ..Default::default()
        },
        verdict(92.0, 60.0),
    ));

    let critical_count = events
        .iter()
        .filter(|event| event["severity_id"] == 5)
        .count();
    let critical_share = critical_count as f64 / events.len() as f64;
    assert!(
        critical_share < 0.01,
        "synthetic corpus Critical share must stay below 1%, got {critical_count}/{}",
        events.len()
    );
    assert!(
        events.iter().all(|event| event["anomaly"]["score"]
            .as_f64()
            .is_some_and(|score| score <= 50.0)),
        "stored anomaly scores must stay bounded at 50"
    );
}
