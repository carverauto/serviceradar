use serde_json::{Value, json};

use super::{event_rule, log_rule, promo_rule};
use crate::{
    CompiledRuleIndex, RecordView, RuleSetSnapshot, build_group, event_candidate, rule_matches_log,
    rule_matches_promotion,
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
fn metric_default_matches_all_and_compound_requires_metadata() {
    let index = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        metric_rules: vec![
            super::metric_rule("all", json!({}), &[]),
            super::metric_rule(
                "specific",
                json!({
                    "metric_name":"counter", "metric_type":"snmp", "metadata_equals":{"oid":"1.2"},
                    "condition":{"comparison":"gt", "threshold":4}
                }),
                &[],
            ),
        ],
        ..Default::default()
    })
    .unwrap();
    let mut scratch = Vec::new();
    for (oid, expected) in [("1.2", vec!["all", "specific"]), ("1.3", vec!["all"])] {
        let raw =
            json!({"metric_name":"counter","metric_type":"snmp","metadata":{"oid":oid},"value":5});
        let view = RecordView::from_metric(&raw);
        let mut ids = Vec::new();
        assert!(index.visit_matches(
            crate::Signal::Metric,
            &view,
            &mut scratch,
            |id, _, _, _, violated, _| {
                assert!(violated);
                ids.push(id.to_owned());
            }
        ));
        assert_eq!(ids, expected);
        assert_eq!(
            index
                .match_metric(&view)
                .into_iter()
                .map(|m| m.rule_id)
                .collect::<Vec<_>>(),
            ids
        );
    }
}

#[test]
fn preview_matches_service_names_without_case_sensitive_filtering() {
    let index = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        promotion_rules: vec![promo_rule(
            "p-billing",
            1,
            json!({"service_name":"billing"}),
            json!({}),
        )],
        ..Default::default()
    })
    .unwrap();
    for (name, count) in [("Billing", 1), ("billing-api", 0)] {
        let log = json!({"service_name":name});
        assert_eq!(
            index
                .match_log(&RecordView::from_log(&log))
                .promotions
                .len(),
            count
        );
    }
}

#[test]
fn adjacent_integer_attributes_stay_distinct_in_routing_and_preview() {
    for expected in [1_i128 << 53, -(1_i128 << 53), i128::from(u64::MAX) - 1] {
        let clause = json!({"attribute_equals":{"sequence": expected}});
        let rule = promo_rule("sequence", 1, clause.clone(), json!({}));
        let index = CompiledRuleIndex::compile(RuleSetSnapshot {
            version: 1,
            log_rules: vec![log_rule("sequence-log", clause, &[])],
            promotion_rules: vec![rule.clone()],
            ..Default::default()
        })
        .unwrap();
        for (value, matches) in [(expected, true), (expected + expected.signum(), false)] {
            let log = json!({"attributes":{"sequence":value}});
            let result = index.match_log(&RecordView::from_log(&log));
            assert_eq!(!result.candidates.is_empty(), matches);
            assert_eq!(!result.promotions.is_empty(), matches);
            assert_eq!(rule_matches_promotion(&log, &rule), matches);
        }
    }
}

#[test]
fn duplicate_group_fields_suppress_only_the_invalid_rule() {
    let keys = ["service_name", "service_name"];
    let log = json!({"service_name":"api"});
    let view = RecordView::from_log(&log);
    let index = log_index(vec![
        log_rule("duplicate", json!({"service_name":"api"}), &keys),
        log_rule("single", json!({"service_name":"api"}), &["service_name"]),
    ]);
    assert!(build_group(&keys.map(String::from), &log).is_none());
    assert_eq!(indexed_log_ids(&index, &log), ["single"]);
    let mut groups = Vec::new();
    assert!(index.visit_matches(
        crate::Signal::Log,
        &view,
        &mut Vec::new(),
        |id, _, _, fields, _, _| {
            groups.push((id.to_owned(), fields.count()));
        }
    ));
    assert_eq!(groups, [("single".to_owned(), 1)]);
}

#[test]
fn body_contains_uses_lowercase_substrings_in_routing_and_preview() {
    for (body, needle, expected) in [
        ("reading Kelvin", "kelvin", true),
        ("KELVIN", "Kelvin", true),
        ("ſ", "S", false),
        ("S", "ſ", false),
        ("İ", "\u{307}", true),
    ] {
        let clause = json!({"body_contains":needle});
        let promo = promo_rule("temperature", 1, clause.clone(), json!({}));
        let index = CompiledRuleIndex::compile(RuleSetSnapshot {
            log_rules: vec![log_rule("log", clause.clone(), &[])],
            event_rules: vec![event_rule("event", "event", clause, &[])],
            promotion_rules: vec![promo.clone()],
            ..Default::default()
        })
        .unwrap();
        let log = json!({"body":body});
        let event = json!({"message":body});
        let view = RecordView::from_log(&log);
        let result = index.match_log(&view);
        assert_eq!(!result.candidates.is_empty(), expected);
        assert_eq!(!result.promotions.is_empty(), expected);
        assert_eq!(
            index.borrowed_promotion(&view, &mut Vec::new()).is_some(),
            expected
        );
        assert_eq!(rule_matches_promotion(&log, &promo), expected);
        assert_eq!(
            !index
                .match_event(&RecordView::from_event(&event))
                .is_empty(),
            expected
        );
    }
}

#[test]
fn engine_output_cannot_reenter_broad_event_rules() {
    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        event_rules: vec![event_rule("all", "all", json!({"always":true}), &[])],
        ..Default::default()
    })
    .unwrap();
    let mut arena = crate::RecordArena::default();
    for (row, count) in [
        (
            json!({"metadata":{"serviceradar":{"stateful_rule":true}}}),
            0,
        ),
        (
            json!({"log_name":"alert.rule.threshold","log_provider":"serviceradar.core"}),
            0,
        ),
        (
            json!({"log_name":"alert.rule.threshold","log_provider":"other"}),
            1,
        ),
        (
            json!({"metadata":{"serviceradar":{"stateful_rule":false}}}),
            1,
        ),
    ] {
        assert_eq!(idx.match_event(&RecordView::from_event(&row)).len(), count);
        assert!(arena.decode(&row.to_string()));
        let mut hits = 0;
        assert!(idx.visit_matches(
            crate::Signal::Event,
            &RecordView::from_event(arena.root()),
            &mut Vec::new(),
            |_, _, _, _, _, _| hits += 1
        ));
        assert_eq!(hits, count);
    }
}

#[test]
fn oversized_group_keys_use_fixed_deterministic_sha256_cap() {
    use sha2::{Digest, Sha256};
    let exact = "a".repeat(crate::MAX_GROUP_KEY_BYTES);
    let mut kept = exact.clone();
    crate::canonicalize_group_key(&mut kept);
    assert_eq!(kept, exact);

    let body_a = "x".repeat(200 * 1024);
    let mut body_b = body_a.clone();
    body_b.push('y');
    let raw_a = format!("body={body_a}");
    let expected_a = format!(
        "grp-sha256:{}",
        hex::encode(Sha256::digest(raw_a.as_bytes()))
    );
    assert_eq!(expected_a.len(), 75);

    let (key_a, _) = build_group(&["body".to_owned()], &json!({"body": body_a})).unwrap();
    let (key_b, _) = build_group(&["body".to_owned()], &json!({"body": body_b})).unwrap();
    assert_eq!(key_a, expected_a);
    assert_ne!(key_a, key_b);
    assert!(key_b.starts_with("grp-sha256:") && key_b.len() == 75);

    let mut streamed = String::with_capacity(96);
    let mut builder = crate::GroupKeyBuilder::new(&mut streamed);
    builder.push_str("body=");
    builder.push_str(&body_a);
    builder.finish();
    assert_eq!(streamed, expected_a);
    assert_eq!(streamed.capacity(), 96);

    let mut empty = String::new();
    let empty_builder = crate::GroupKeyBuilder::new(&mut empty);
    empty_builder.finish();
    assert_eq!(empty, "global");
}
