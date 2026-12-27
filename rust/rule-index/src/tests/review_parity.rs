use serde_json::{Value, json};

use super::{event_rule, log_rule, promo_rule};
use crate::{
    CompiledRuleIndex, IndexError, RecordView, RuleSetSnapshot, build_group, event_candidate,
    log_matches, rule_matches_log, rule_matches_promotion,
};

fn log_index(rules: Vec<crate::StatefulRule>) -> CompiledRuleIndex {
    CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        log_rules: rules,
        ..Default::default()
    })
    .unwrap()
}

fn indexed_log_ids(idx: &CompiledRuleIndex, log: &Value) -> Vec<String> {
    idx.match_log(&RecordView::from_log(log))
        .candidates
        .into_iter()
        .map(|m| m.rule_id)
        .collect()
}

fn linear_log_ids(rules: &[crate::StatefulRule], log: &Value) -> Vec<String> {
    rules
        .iter()
        .filter(|r| rule_matches_log(log, r))
        .map(|r| r.rule_id.clone())
        .collect()
}

#[test]
fn mixed_or_nested_array_anchors_are_not_bucketed_by_their_string_elements() {
    let rules = vec![
        log_rule("mixed-null", json!({"service_name": ["auth", null]}), &[]),
        log_rule(
            "mixed-nested",
            json!({"service_name": ["x", ["auth"]]}),
            &[],
        ),
        log_rule("mixed-number", json!({"service_name": ["auth", 7]}), &[]),
        log_rule("strings", json!({"service_name": ["auth", "billing"]}), &[]),
    ];
    let idx = log_index(rules.clone());
    assert_eq!(idx.stats().catch_all_rules, 3);

    for log in [
        json!({"body": "no service"}),
        json!({"service_name": "auth"}),
        json!({"service_name": "billing"}),
        json!({"service_name": 7}),
        json!({"service_name": "other"}),
    ] {
        assert_eq!(
            indexed_log_ids(&idx, &log),
            linear_log_ids(&rules, &log),
            "{log}"
        );
    }
    assert_eq!(
        indexed_log_ids(&idx, &json!({"body": "no service"})),
        vec!["mixed-null"]
    );
}

#[test]
fn mixed_array_event_anchors_match_the_linear_scan() {
    let rules = vec![event_rule(
        "evt-mixed",
        "evt_mixed",
        json!({"attribute_equals": {"event_type": ["login", null]}}),
        &[],
    )];
    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        event_rules: rules.clone(),
        ..Default::default()
    })
    .unwrap();
    for ev in [
        json!({"log_name": "a", "unmapped": {}}),
        json!({"log_name": "a", "unmapped": {"event_type": "login"}}),
        json!({"log_name": "a", "unmapped": {"event_type": "logout"}}),
    ] {
        let indexed: Vec<String> = idx
            .match_event(&RecordView::from_event(&ev))
            .into_iter()
            .map(|m| m.rule_id)
            .collect();
        let linear: Vec<String> = rules
            .iter()
            .filter(|r| event_candidate(&ev, r))
            .map(|r| r.rule_id.clone())
            .collect();
        assert_eq!(indexed, linear, "{ev}");
    }
}

#[test]
fn malformed_regex_predicates_fail_compilation_and_never_match_linearly() {
    for (id, clause) in [
        ("num-body-regex", json!({"body_regex": 123})),
        ("arr-body-regex", json!({"body_regex": ["a"]})),
        ("str-attr-regex", json!({"attribute_regex": "abc"})),
        ("arr-attr-regex", json!({"attribute_regex": ["abc"]})),
    ] {
        let rule = log_rule(id, clause.clone(), &[]);
        let err = CompiledRuleIndex::compile(RuleSetSnapshot {
            version: 1,
            log_rules: vec![rule],
            ..Default::default()
        })
        .err()
        .unwrap_or_else(|| panic!("{id} compiled"));
        assert!(
            matches!(&err, IndexError::InvalidMatchClause { rule_id, .. } if rule_id == id),
            "{id}: {err:?}"
        );

        let log = json!({"body": "abc", "attributes": {"k": "abc"}});
        assert!(
            !log_matches(&log, clause.as_object().unwrap()),
            "{id} matched linearly"
        );
    }

    let null_regexes = log_rule(
        "null-regexes",
        json!({"body_regex": null, "attribute_regex": null, "service_name": "auth"}),
        &[],
    );
    let idx = log_index(vec![null_regexes]);
    assert_eq!(
        indexed_log_ids(&idx, &json!({"service_name": "auth"})),
        vec!["null-regexes"]
    );
}

#[test]
fn group_fallback_fields_skip_null_and_structured_values() {
    let record = json!({
        "service_name": null,
        "log_provider": "edge-proxy",
        "severity_text": {"nested": true},
        "severity": "WARN",
        "severity_number": null,
        "severity_id": 3,
        "body": null,
        "message": "hello"
    });
    for (key, expected) in [
        ("service_name", "edge-proxy"),
        ("severity_text", "WARN"),
        ("severity_number", "3"),
        ("body", "hello"),
    ] {
        let (group_key, _) = build_group(&[key.to_owned()], &record).expect(key);
        assert_eq!(group_key, format!("{key}={expected}"));
    }

    let primary = json!({"service_name": "auth", "log_provider": "edge-proxy"});
    let (group_key, _) = build_group(&["service_name".to_owned()], &primary).unwrap();
    assert_eq!(group_key, "service_name=auth");
}

#[test]
fn promotion_rules_enforce_attribute_regex() {
    let rule = promo_rule(
        "p-admin",
        10,
        json!({"attribute_regex": {"http.path": "^/admin"}}),
        json!({}),
    );
    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        promotion_rules: vec![rule.clone()],
        ..Default::default()
    })
    .unwrap();

    for (log, expected) in [
        (
            json!({"attributes": {"http": {"path": "/admin/users"}}}),
            true,
        ),
        (json!({"attributes": {"http.path": "/admin"}}), true),
        (json!({"attributes": {"http": {"path": "/public"}}}), false),
        (json!({"attributes": {}}), false),
    ] {
        assert_eq!(rule_matches_promotion(&log, &rule), expected, "{log}");
        let promoted = idx.match_log(&RecordView::from_log(&log)).promotions;
        assert_eq!(!promoted.is_empty(), expected, "{log}");
    }
}

#[test]
fn metric_default_matches_all_and_compound_requires_metadata() {
    let index = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        metric_rules: vec![
            super::metric_rule("all", json!({}), &[]),
            super::metric_rule("specific", json!({
                "metric_name":"counter", "metric_type":"snmp", "metadata_equals":{"oid":"1.2"},
                "condition":{"comparison":"gt", "threshold":4}
            }), &[]),
        ],
        ..Default::default()
    }).unwrap();
    let mut scratch = Vec::new();
    for (oid, expected) in [("1.2", vec!["all", "specific"]), ("1.3", vec!["all"])] {
        let raw = json!({"metric_name":"counter","metric_type":"snmp","metadata":{"oid":oid},"value":5});
        let view = RecordView::from_metric(&raw);
        let mut ids = Vec::new();
        assert!(index.visit_matches(crate::Signal::Metric, &view, &mut scratch, |id, _, _, _, violated, _| {
            assert!(violated);
            ids.push(id.to_owned());
        }));
        assert_eq!(ids, expected);
        assert_eq!(index.match_metric(&view).into_iter().map(|m| m.rule_id).collect::<Vec<_>>(), ids);
    }
}

#[test]
fn preview_matches_service_names_without_case_sensitive_filtering() {
    let index = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        promotion_rules: vec![promo_rule("p-billing", 1, json!({"service_name":"billing"}), json!({}))],
        ..Default::default()
    }).unwrap();
    for (name, count) in [("Billing", 1), ("billing-api", 0)] {
        let log = json!({"service_name":name});
        assert_eq!(index.match_log(&RecordView::from_log(&log)).promotions.len(), count);
    }
}
