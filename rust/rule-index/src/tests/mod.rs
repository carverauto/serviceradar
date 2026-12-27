mod proptest_suite;
mod review_parity;

use super::*;
use serde_json::{Map, Value, json};

fn map_from(value: Value) -> Map<String, Value> {
    value.as_object().cloned().unwrap()
}

pub(super) fn event_rule(
    id: &str,
    name: &str,
    match_val: Value,
    group_by: &[&str],
) -> StatefulRule {
    StatefulRule {
        rule_id: id.to_owned(),
        rule_revision: 1,
        name: name.to_owned(),
        enabled: true,
        priority: 50,
        signal: Signal::Event,
        match_clause: map_from(match_val),
        group_by: group_by.iter().map(|s| (*s).to_owned()).collect(),
        event: Map::new(),
        alert: Map::new(),
    }
}

fn metric_rule(id: &str, match_val: Value, group_by: &[&str]) -> StatefulRule {
    StatefulRule {
        rule_id: id.to_owned(),
        rule_revision: 1,
        name: id.to_owned(),
        enabled: true,
        priority: 50,
        signal: Signal::Metric,
        match_clause: map_from(match_val),
        group_by: group_by.iter().map(|s| (*s).to_owned()).collect(),
        event: Map::new(),
        alert: Map::new(),
    }
}

fn log_rule(id: &str, match_val: Value, group_by: &[&str]) -> StatefulRule {
    StatefulRule {
        rule_id: id.to_owned(),
        rule_revision: 2,
        name: id.to_owned(),
        enabled: true,
        priority: 50,
        signal: Signal::Log,
        match_clause: map_from(match_val),
        group_by: group_by.iter().map(|s| (*s).to_owned()).collect(),
        event: Map::new(),
        alert: Map::new(),
    }
}

fn promo_rule(id: &str, priority: i64, match_val: Value, event_val: Value) -> PromotionRule {
    PromotionRule {
        rule_id: id.to_owned(),
        rule_revision: 1,
        name: id.to_owned(),
        enabled: true,
        priority,
        match_clause: map_from(match_val),
        event: map_from(event_val),
    }
}

fn anomaly_finding_row(state: &str) -> Value {
    json!({
        "id": "0b6a5d9e-45f8-4c58-9d3e-1f2a7c9e4b21",
        "class_uid": 2004,
        "log_name": "signals.analytics.predictions.v2|partition=70726f642d65617374|identity=sr:demo-device|metric=memory_used_percent",
        "severity_id": 4,
        "device": {"uid": "sr:demo-device"},
        "unmapped": {
            "signal_type": "prediction",
            "event_type": "anomaly",
            "anomaly": {
                "series_key": "v2|partition=prod-east|identity=sr:demo-device|metric=memory.used_percent",
                "metric_class": "sysmon.memory",
                "state": state
            }
        },
        "metadata": {"signal_type": "prediction", "event_type": "anomaly"}
    })
}

fn core_health_event_row(new_state: &str, entity_id: &str) -> Value {
    json!({
        "id": "7d1c2a54-3f7e-4d0b-9b2e-6a1f0c9d8e21",
        "class_uid": 1008,
        "log_name": "health.core.state_change",
        "severity_id": if new_state == "unhealthy" { 4 } else { 1 },
        "unmapped": {
            "log_attributes": {
                "serviceradar.ingest": {"subject": "logs.internal.health"},
                "health": {
                    "entity_type": "core",
                    "entity_id": entity_id,
                    "old_state": if new_state == "unhealthy" { "healthy" } else { "unhealthy" },
                    "new_state": new_state,
                    "reason": "health_check_failed"
                }
            },
            "log_resource_attributes": {},
            "rule_match": {}
        }
    })
}

#[test]
fn subject_trie_selects_root_and_nested_prefix_candidates() {
    let mut trie = SubjectTrie::new();
    trie.insert_prefix("logs.internal.health", 1);
    trie.insert_prefix("logs.", 2);
    trie.insert_prefix("falco", 3);

    let mut out = Vec::new();
    trie.lookup("logs.internal.health_v2", &mut out);
    out.sort_unstable();
    assert_eq!(out, vec![1, 2, 3]);

    out.clear();
    trie.lookup("logs.syslog", &mut out);
    out.sort_unstable();
    assert_eq!(out, vec![2, 3]);

    out.clear();
    trie.lookup("falcon", &mut out);
    assert_eq!(out, vec![3]);
}

#[test]
fn snapshot_digest_rejects_tampered_snapshots() {
    let mut snap = RuleSetSnapshot {
        version: 7,
        digest: None,
        event_rules: vec![event_rule(
            "r1",
            "test",
            json!({"subject_prefix": "logs."}),
            &[],
        )],
        ..Default::default()
    };
    snap.digest = Some(snap.compute_digest());
    assert!(CompiledRuleIndex::compile(snap.clone()).is_ok());

    snap.digest = Some("sha256:0000".to_owned());
    assert!(matches!(
        CompiledRuleIndex::compile(snap),
        Err(IndexError::DigestMismatch { .. })
    ));
}

#[test]
fn event_matching_recovery_and_group_key_match_elixir_rule_matcher() {
    let core_rule = StatefulRule {
        event: map_from(json!({
            "message": "Core health check {health.entity_id} is unhealthy ({health.reason})"
        })),
        ..event_rule(
            "core-health",
            "core_health_check_unhealthy",
            json!({
                "subject_prefix": "health.core.state_change",
                "attribute_equals": {"health.new_state": "unhealthy"},
                "recovery": {
                    "subject_prefix": "health.core.state_change",
                    "attribute_equals": {"health.new_state": "healthy"}
                }
            }),
            &["health.entity_id"],
        )
    };

    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        event_rules: vec![core_rule],
        ..Default::default()
    })
    .unwrap();

    let unhealthy = core_health_event_row("unhealthy", "seasonal-baseline-freshness");
    let matched = idx.match_event(&RecordView::from_event(&unhealthy));
    assert_eq!(matched.len(), 1);
    assert_eq!(
        matched[0].group_key,
        "health.entity_id=seasonal-baseline-freshness"
    );
    assert!(!matched[0].recovery_match);
    assert!(!matched[0].requires_seasonal_disposition);
    assert!(
        matched[0]
            .rule_read_fields
            .contains(&"health.entity_id".to_owned())
    );
    assert!(
        matched[0]
            .rule_read_fields
            .contains(&"health.reason".to_owned())
    );

    let healthy = core_health_event_row("healthy", "anomaly-ingest-silence");
    let recovered = idx.match_event(&RecordView::from_event(&healthy));
    assert_eq!(recovered.len(), 1);
    assert_eq!(
        recovered[0].group_key,
        "health.entity_id=anomaly-ingest-silence"
    );
    assert!(recovered[0].recovery_match);
}

#[test]
fn anomaly_open_rule_admits_on_subject_only_and_stamps_seasonal_flag() {
    let anomaly_rule = event_rule(
        "causal-anomaly",
        "causal_prediction_health_finding",
        json!({
            "subject_prefix": "signals.analytics.predictions",
            "attribute_equals": {
                "signal_type": "prediction",
                "event_type": ["anomaly", "anomaly_detection"],
                "anomaly.state": ["anomaly_open", "anomaly_drift_open"]
            },
            "recovery": {
                "subject_prefix": "signals.analytics.predictions",
                "attribute_equals": {
                    "signal_type": "prediction",
                    "event_type": ["anomaly", "anomaly_detection"],
                    "anomaly.state": ["anomaly_clear"]
                }
            }
        }),
        &["anomaly.series_key"],
    );

    let other_rule = event_rule(
        "falco-rule",
        "falco_high",
        json!({"subject_prefix": "falco.", "severity_number_min": 5}),
        &[],
    );

    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        event_rules: vec![anomaly_rule, other_rule],
        ..Default::default()
    })
    .unwrap();

    // On-subject finding that does not yet match is admitted for seasonal disposition.
    let pending = anomaly_finding_row("pending_seasonal_disposition");
    let view = RecordView::from_event(&pending);
    assert!(!idx.visit_matches(
        Signal::Event,
        &view,
        &mut Vec::new(),
        |_, _, _, _, _, _| panic!("seasonal candidate emitted before fallback")
    ));
    let matches = idx.match_event(&view);
    assert_eq!(matches.len(), 1);
    assert_eq!(matches[0].rule_id, "causal-anomaly");
    assert!(matches[0].requires_seasonal_disposition);
    assert!(!matches[0].recovery_match);

    let mut inventory = pending.clone();
    inventory["log_name"] = json!("signals.analytics.inventory.vulnerability_assessment");
    let view = RecordView::from_event(&inventory);
    assert!(idx.visit_matches(
        Signal::Event,
        &view,
        &mut Vec::new(),
        |_, _, _, _, _, _| panic!("off-subject anomaly admitted")
    ));

    // Off-subject event is not admitted by the anomaly rule.
    let falco = json!({
        "id": "5d1c2a7e-8b3f-4e6a-9c21-7f0e3b4a6d18",
        "class_uid": 2004,
        "log_name": "falco.logs",
        "severity_id": 5,
        "message": "synthetic shell spawned in container",
        "unmapped": {"rule": "Synthetic Terminal Shell"},
        "metadata": {}
    });
    let falco_matches = idx.match_event(&RecordView::from_event(&falco));
    assert_eq!(falco_matches.len(), 1);
    assert_eq!(falco_matches[0].rule_id, "falco-rule");
}

#[test]
fn metric_matching_and_condition_violation_increment() {
    let cpu_rule = metric_rule(
        "cpu-high",
        json!({
            "metric_name": "cpu_usage",
            "condition": {
                "comparison": "gte",
                "threshold": 80.0
            }
        }),
        &["device_id"],
    );

    let baseline_rule = metric_rule(
        "mem-baseline",
        json!({
            "metric_name": "mem_usage",
            "condition": {
                "comparison": "gt",
                "baseline_path": "tags.baseline",
                "baseline_multiplier": 1.2,
                "baseline_offset": 5.0
            }
        }),
        &["device_id"],
    );

    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        metric_rules: vec![cpu_rule, baseline_rule],
        ..Default::default()
    })
    .unwrap();

    let high_cpu = json!({"metric_name": "CPU_USAGE", "device_id": "sr:dev-1", "value": 85.0});
    let m1 = idx.match_metric(&RecordView::from_metric(&high_cpu));
    assert_eq!(m1.len(), 1);
    assert_eq!(m1[0].metric_violation_increment, Some(1));
    assert_eq!(m1[0].group_key, "device_id=sr:dev-1");

    let low_cpu = json!({"metric_name": "cpu_usage", "device_id": "sr:dev-1", "value": 42.0});
    let m2 = idx.match_metric(&RecordView::from_metric(&low_cpu));
    assert_eq!(m2.len(), 1);
    assert_eq!(m2[0].metric_violation_increment, Some(0));

    let mem_hit = json!({
        "metric_name": "mem_usage",
        "device_id": "sr:dev-2",
        "value": "70.0%",
        "tags": {"baseline": 50.0}
    });
    // 50.0 * 1.2 + 5.0 = 65.0; 70.0 > 65.0 => violation!
    let m3 = idx.match_metric(&RecordView::from_metric(&mem_hit));
    assert_eq!(m3.len(), 1);
    assert_eq!(m3[0].metric_violation_increment, Some(1));
}

#[test]
fn log_matching_and_promotion_alert_policy_match_log_promotion() {
    let stateful_log = log_rule(
        "burst-errors",
        json!({"service_name": "auth", "severity_number_min": 17, "body_contains": "timeout"}),
        &["service_name"],
    );

    let promo_disabled = promo_rule(
        "p-off",
        10,
        json!({"subject_prefix": "logs.internal.health"}),
        json!({"log_name": "health.core.state_change", "alert": false}),
    );
    let promo_explicit_true = promo_rule(
        "p-on",
        20,
        json!({"subject_prefix": "logs.explicit"}),
        json!({"alert": true, "severity": "info"}),
    );
    let promo_map = promo_rule(
        "p-map",
        30,
        json!({"subject_prefix": "logs.mapped"}),
        json!({"alert": {"title": "Custom"}}),
    );
    let promo_default_sev = promo_rule(
        "p-default",
        40,
        json!({"subject_prefix": "logs.app"}),
        json!({}),
    );

    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 3,
        log_rules: vec![stateful_log],
        promotion_rules: vec![
            promo_default_sev,
            promo_map,
            promo_explicit_true,
            promo_disabled,
        ],
        ..Default::default()
    })
    .unwrap();

    // Case 1: stateful log matches + default promotion omits alert with severity_number 17 (High = 4) -> alert!
    let log_high = json!({
        "service_name": "Auth",
        "severity_number": 17,
        "body": "Request TIMEOUT waiting for upstream",
        "attributes": {"serviceradar.ingest": {"subject": "logs.app.auth"}}
    });
    let out1 = idx.match_log(&RecordView::from_log(&log_high));
    assert_eq!(out1.candidates.len(), 1);
    assert_eq!(out1.candidates[0].rule_id, "burst-errors");
    assert_eq!(out1.promotions.len(), 1);
    assert_eq!(out1.promotions[0].rule_id, "p-default");
    assert!(out1.promotions[0].should_create_promotion_alert);
    assert_eq!(out1.promotions[0].resolved_severity_id, 4);

    // Case 2: default promotion omits alert with severity_number 9 (Info = 1) -> NO alert!
    let log_info = json!({
        "service_name": "auth",
        "severity_number": 9,
        "body": "ok",
        "attributes": {"serviceradar.ingest": {"subject": "logs.app.auth"}}
    });
    let out2 = idx.match_log(&RecordView::from_log(&log_info));
    assert!(out2.candidates.is_empty());
    assert_eq!(out2.promotions.len(), 1);
    assert!(!out2.promotions[0].should_create_promotion_alert);
    assert_eq!(out2.promotions[0].alert_config, None);

    // Case 3: explicit alert: false suppresses even at Fatal severity.
    let log_health = json!({
        "severity_number": 21,
        "attributes": {"serviceradar.ingest": {"subject": "logs.internal.health"}}
    });
    let out3 = idx.match_log(&RecordView::from_log(&log_health));
    assert_eq!(out3.promotions[0].rule_id, "p-off");
    assert!(!out3.promotions[0].should_create_promotion_alert);

    // Case 4: explicit alert: true creates alert even at Info severity.
    let log_explicit = json!({
        "severity_number": 9,
        "attributes": {
            "serviceradar.ingest": {"subject": "logs.explicit"},
            "serviceradar.ingest.subject": "logs.internal.health",
            "serviceradar": {"ingest": {"subject": "logs.internal.health"}}
        }
    });
    let out4 = idx.match_log(&RecordView::from_log(&log_explicit));
    assert_eq!(out4.promotions[0].rule_id, "p-on");
    assert!(out4.promotions[0].should_create_promotion_alert);
    assert_eq!(out4.promotions[0].alert_config, Some(Map::new()));

    // Case 5: map alert config passes through verbatim.
    let log_map = json!({
        "severity_number": 9,
        "attributes": {"serviceradar.ingest": {"subject": "logs.mapped"}}
    });
    let out5 = idx.match_log(&RecordView::from_log(&log_map));
    assert_eq!(out5.promotions[0].rule_id, "p-map");
    assert!(out5.promotions[0].should_create_promotion_alert);
    assert_eq!(
        out5.promotions[0].alert_config,
        Some(map_from(json!({"title": "Custom"})))
    );
}

#[test]
fn missing_severity_number_still_matches_floor_rules() {
    let rule = event_rule(
        "sev-floor",
        "sev_floor",
        json!({"severity_number_min": 5}),
        &[],
    );
    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        event_rules: vec![rule],
        ..Default::default()
    })
    .unwrap();

    let no_sev = json!({"log_name": "anything", "message": "hello"});
    assert_eq!(idx.match_event(&RecordView::from_event(&no_sev)).len(), 1);

    let low_sev = json!({"log_name": "anything", "severity_id": 2});
    assert!(
        idx.match_event(&RecordView::from_event(&low_sev))
            .is_empty()
    );
}

#[test]
fn unknown_match_keys_reports_top_level_and_recovery_keys() {
    let clause = map_from(json!({
        "subject_prefix": "logs.",
        "bogus_key": true,
        "recovery": {"also_bad": 1, "recovery": {}}
    }));
    assert_eq!(
        unknown_match_keys(&clause),
        vec!["bogus_key", "recovery.also_bad", "recovery.recovery"]
    );
}
