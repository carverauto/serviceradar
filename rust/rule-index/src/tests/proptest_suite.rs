use proptest::prelude::*;
use serde_json::{Map, Value, json};

use super::event_rule;
use crate::{CompiledRuleIndex, RecordView, RuleSetSnapshot, event_candidate};

#[test]
fn scale_index_with_1000_rules_returns_exact_matches() {
    let mut event_rules = Vec::with_capacity(1000);
    for i in 0..1000 {
        event_rules.push(event_rule(
            &format!("rule-{i}"),
            &format!("rule_{i}"),
            json!({
                "subject_prefix": format!("svc.shard{}.team{}.", i % 50, i % 20),
                "attribute_equals": {"code": format!("E{i:04}")}
            }),
            &["device"],
        ));
    }
    let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
        version: 1,
        event_rules,
        ..Default::default()
    })
    .unwrap();

    let ev = json!({
        "log_name": "svc.shard23.team3.alert",
        "device": {"uid": "sr:dev-42"},
        "unmapped": {"code": "E0423"}
    });
    let matched = idx.match_event(&RecordView::from_event(&ev));
    assert_eq!(matched.len(), 1);
    assert_eq!(matched[0].rule_id, "rule-423");
}

proptest! {
    #[test]
    fn compiled_index_matches_linear_scan_for_events(
        shard in 0usize..10,
        sev in proptest::option::of(0i64..25),
        code in 0usize..10,
    ) {
        let mut rules = Vec::new();
        for i in 0..40 {
            let m = if i % 4 == 0 {
                json!({"subject_prefix": format!("svc.s{}.", i % 10), "severity_number_min": (i % 6) * 3})
            } else if i % 4 == 1 {
                json!({"service_name": format!("worker-{}", i % 5)})
            } else if i % 4 == 2 {
                json!({"severity_number_min": 12, "attribute_equals": {"code": format!("C{}", i % 10)}})
            } else {
                json!({"class_uid": 2000 + (i % 4)})
            };
            rules.push(event_rule(&format!("r-{i}"), &format!("r_{i}"), m, &[]));
        }

        let idx = CompiledRuleIndex::compile(RuleSetSnapshot {
            version: 1,
            event_rules: rules.clone(),
            ..Default::default()
        }).unwrap();

        let mut ev_map = Map::new();
        ev_map.insert("log_name".to_owned(), json!(format!("svc.s{shard}.ev")));
        ev_map.insert("log_provider".to_owned(), json!(format!("worker-{}", code % 5)));
        ev_map.insert("class_uid".to_owned(), json!(2000 + (shard % 4)));
        ev_map.insert("unmapped".to_owned(), json!({"code": format!("C{code}")}));
        if let Some(s) = sev {
            ev_map.insert("severity_id".to_owned(), json!(s));
        }
        let ev = Value::Object(ev_map);

        let indexed_ids: Vec<String> = idx
            .match_event(&RecordView::from_event(&ev))
            .into_iter()
            .map(|m| m.rule_id)
            .collect();
        let linear_ids: Vec<String> = rules
            .iter()
            .filter(|r| event_candidate(&ev, r))
            .map(|r| r.rule_id.clone())
            .collect();
        prop_assert_eq!(indexed_ids, linear_ids);
    }
}
