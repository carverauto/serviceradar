use criterion::{Criterion, criterion_group, criterion_main};
use serde_json::{Map, json};
use serviceradar_rule_index::{
    CompiledRuleIndex, PromotionRule, RecordView, RuleSetSnapshot, Signal, StatefulRule,
};
use std::hint::black_box;

fn build_snapshot(rule_count: usize) -> RuleSetSnapshot {
    let mut event_rules = Vec::with_capacity(rule_count);
    let mut metric_rules = Vec::with_capacity(rule_count);
    let mut log_rules = Vec::with_capacity(rule_count / 2);
    let mut promotion_rules = Vec::with_capacity(rule_count / 2);

    for i in 0..rule_count {
        event_rules.push(StatefulRule {
            rule_id: format!("ev-{i}"),
            rule_revision: 1,
            name: format!("ev_{i}"),
            enabled: true,
            priority: 100,
            signal: Signal::Event,
            match_clause: json!({
                "subject_prefix": format!("svc.shard{}.team{}.", i % 50, i % 20),
                "attribute_equals": {"code": format!("E{i:04}")}
            })
            .as_object()
            .cloned()
            .unwrap(),
            group_by: vec!["device".to_owned()],
            event: Map::new(),
            alert: Map::new(),
        });

        metric_rules.push(StatefulRule {
            rule_id: format!("m-{i}"),
            rule_revision: 1,
            name: format!("m_{i}"),
            enabled: true,
            priority: 100,
            signal: Signal::Metric,
            match_clause: json!({
                "metric_name": format!("metric_{}", i % 500),
                "condition": {"comparison": "gt", "threshold": 90.0}
            })
            .as_object()
            .cloned()
            .unwrap(),
            group_by: vec!["device_id".to_owned()],
            event: Map::new(),
            alert: Map::new(),
        });
    }

    for i in 0..(rule_count / 2) {
        log_rules.push(StatefulRule {
            rule_id: format!("log-{i}"),
            rule_revision: 1,
            name: format!("log_{i}"),
            enabled: true,
            priority: 100,
            signal: Signal::Log,
            match_clause: json!({
                "subject_prefix": format!("logs.app{}.", i % 50),
                "service_name": format!("svc-{}", i % 20),
                "severity_number_min": 17
            })
            .as_object()
            .cloned()
            .unwrap(),
            group_by: vec!["service_name".to_owned()],
            event: Map::new(),
            alert: Map::new(),
        });

        promotion_rules.push(PromotionRule {
            rule_id: format!("promo-{i}"),
            rule_revision: 1,
            name: format!("promo_{i}"),
            enabled: true,
            priority: 100,
            match_clause: json!({
                "subject_prefix": format!("logs.promo{}.", i % 50),
                "event_type": format!("evt.{}", i % 20)
            })
            .as_object()
            .cloned()
            .unwrap(),
            event: Map::new(),
        });
    }

    RuleSetSnapshot {
        version: 1,
        digest: None,
        event_rules,
        metric_rules,
        log_rules,
        promotion_rules,
    }
}

fn bench_match_1000_rules(c: &mut Criterion) {
    let index = CompiledRuleIndex::compile(build_snapshot(1_000)).unwrap();

    let event = json!({
        "log_name": "svc.shard23.team3.alert",
        "device": {"uid": "sr:dev-42"},
        "unmapped": {"code": "E0423"}
    });
    let event_view = RecordView::from_event(&event);

    let metric = json!({
        "metric_name": "metric_42",
        "device_id": "sr:dev-42",
        "value": 95.0
    });
    let metric_view = RecordView::from_metric(&metric);

    let log = json!({
        "service_name": "svc-3",
        "severity_number": 17,
        "body": "synthetic error message",
        "attributes": {"serviceradar.ingest": {"subject": "logs.app23.worker"}}
    });
    let log_view = RecordView::from_log(&log);

    c.bench_function("match_event_1000_rules", |b| {
        b.iter(|| black_box(index.match_event(black_box(&event_view))))
    });
    c.bench_function("match_metric_1000_rules", |b| {
        b.iter(|| black_box(index.match_metric(black_box(&metric_view))))
    });
    c.bench_function("match_log_1000_rules", |b| {
        b.iter(|| black_box(index.match_log(black_box(&log_view))))
    });
}

criterion_group!(benches, bench_match_1000_rules);
criterion_main!(benches);
