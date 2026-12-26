use super::*;

#[test]
fn seeded_core_health_promotion_fires_and_recovers_for_json_and_otlp() {
    let reg = SnapshotRegistry::new();
    let rules = serde_json::json!({
        "promotion_rules": [{
            "rule_id": "core_health_state_change_events",
            "match": {"subject_prefix":"logs.", "attribute_equals":{"health.entity_type":"core"}},
            "event": {"log_name":"health.core.state_change", "alert":false}
        }],
        "event_rules": [{
            "rule_id":"core_health_check_unhealthy", "signal":"event",
            "group_by":["health.entity_id"],
            "match": {
                "subject_prefix":"health.core.state_change",
                "attribute_equals":{"health.new_state":"unhealthy"},
                "recovery":{"subject_prefix":"health.core.state_change",
                            "attribute_equals":{"health.new_state":"healthy"}}
            }
        }]
    });
    apply_test_snapshot(&reg, "rule_set", &serde_json::to_vec(&rules).unwrap());
    let ctx = TransformContext { snapshots: &reg, starrocks_enabled: true, msg_idx: 0 };
    for (state, kind) in [("unhealthy", CandidateKind::Match), ("healthy", CandidateKind::RecoveryMatch)] {
        let attrs = serde_json::json!({
            "health.entity_type":"core","health.entity_id":"check-a","health.new_state":state
        });
        let json = serde_json::to_vec(&serde_json::json!({
            "body":"change", "attributes":attrs, "resource_attributes":{"service.name":"svc-swapped"}
        })).unwrap();
        let mut record = Vec::new();
        pb::bytes(5, &pb::any_str("change"), &mut record);
        for (k, v) in attrs.as_object().unwrap() {
            pb::bytes(6, &pb::kv_str(k, v.as_str().unwrap()), &mut record);
        }
        let req = swapped_order_request(&record);
        for m in [msg("logs.internal.health", &json), msg("logs.otel", &req)] {
            let mut sinks = ndjson_sinks();
            let mut out = TransformOutputs::default();
            assert_eq!(transform(&m, &ctx, &mut ScratchArena::with_defaults(), &mut sinks, &mut out)
                .unwrap(), TransformOutcome::Stored);
            let stored = &rows(&sinks, TableId::Events)[0];
            assert_eq!(stored["log_name"], "health.core.state_change");
            assert_eq!(stored["unmapped"]["log_attributes"]["health.new_state"], state);
            assert_eq!(out.candidates.len(), 1);
            let c = &out.candidates[0];
            assert_eq!(c.rule_id, "core_health_check_unhealthy");
            assert_eq!(c.group_key, "health.entity_id=check-a");
            assert_eq!(c.kind_enum(), kind);
            let event: Value = serde_json::from_str(&c.inline_payload_json).unwrap();
            assert_eq!(event["unmapped"]["log_resource_attributes"]["service.name"], "svc-swapped");
        }
    }
}
