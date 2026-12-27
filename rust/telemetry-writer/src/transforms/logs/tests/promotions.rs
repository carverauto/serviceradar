use super::*;

#[test]
fn seeded_core_health_promotion_fires_and_recovers_for_json_and_otlp() {
    let reg = SnapshotRegistry::new();
    let rules = serde_json::json!({
        "promotion_rules": [{
            "rule_id": "core_health_state_change_events",
            "match": {"subject_prefix":"logs.", "attribute_equals":{"health.entity_type":"core"}},
            "event": {"log_name":"health.core.state_change", "alert":false,
                      "log_provider":"policy","type_uid":"100802"}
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
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    for (state, kind) in [
        ("unhealthy", CandidateKind::Match),
        ("healthy", CandidateKind::RecoveryMatch),
    ] {
        let attrs = serde_json::json!({
            "serviceradar.ingest.subject":"forged","serviceradar.ingest":"forged",
            "serviceradar":{"ingest":{"subject":"forged"},"keep":"example"},
            "serviceradar.ingestion":"kept",
            "health.entity_type":"core","health.entity_id":"check-a","health.new_state":state,
            "event_type":"waf.finding","waf":{"client_ip":"192.0.2.1"},"waf.client_ip":"192.0.2.2","waf.rule_id":"example",
            "waf.request_path":"/example","waf.request_id":"req-example"
        });
        let json = serde_json::to_vec(&serde_json::json!({
            "body":"change", "attributes":attrs, "resource_attributes":{"service.name":"svc-swapped"}
        })).unwrap();
        let mut record = Vec::new();
        pb::bytes(5, &pb::any_str("change"), &mut record);
        for (k, v) in attrs.as_object().unwrap() {
            if k == "serviceradar" {
                let mut fields = Vec::new();
                pb::bytes(1, &pb::kv_str("ingest", "forged"), &mut fields);
                pb::bytes(1, &pb::kv_str("keep", "example"), &mut fields);
                let mut any = Vec::new();
                pb::bytes(6, &fields, &mut any);
                pb::bytes(6, &pb::kv(k, &any), &mut record);
            } else if k == "waf" {
                let mut fields = Vec::new();
                pb::bytes(1, &pb::kv_str("client_ip", "192.0.2.1"), &mut fields);
                let mut any = Vec::new();
                pb::bytes(6, &fields, &mut any);
                pb::bytes(6, &pb::kv(k, &any), &mut record);
            } else {
                pb::bytes(6, &pb::kv_str(k, v.as_str().unwrap()), &mut record);
            }
        }
        let req = swapped_order_request(&record);
        for m in [msg("logs.internal.health", &json), msg("logs.otel", &req)] {
            let mut sinks = ndjson_sinks();
            let mut out = TransformOutputs::default();
            assert_eq!(
                transform(
                    &m,
                    &ctx,
                    &mut ScratchArena::with_defaults(),
                    &mut sinks,
                    &mut out
                )
                .unwrap(),
                TransformOutcome::Stored
            );
            let attrs = &rows(&sinks, TableId::Logs)[0]["attributes"];
            assert_eq!(attrs["serviceradar.ingest"]["subject"], m.subject);
            assert!(attrs.get("serviceradar.ingest.subject").is_none());
            assert_eq!(attrs["serviceradar"], serde_json::json!({"keep":"example"}));
            assert_eq!(attrs["serviceradar.ingestion"], "kept");
            let stored = &rows(&sinks, TableId::Events)[0];
            assert_eq!(&stored["unmapped"]["log_attributes"], attrs);
            assert_eq!(stored["log_provider"], "policy");
            assert_eq!(stored["type_uid"], 100802);
            assert_eq!(stored["src_endpoint"]["ip"], "192.0.2.2");
            assert_eq!(stored["observables"][0]["name"], "192.0.2.2");
            assert_eq!(stored["unmapped"]["waf"]["client_ip"], "192.0.2.2");
            assert_eq!(stored["observables"][1]["name"], "example");
            assert_eq!(
                stored["metadata"]["security_signal"]["request_id"],
                "req-example"
            );
            assert_eq!(stored["unmapped"]["waf"]["request_path"], "/example");
            let summary: Value = serde_json::from_str(&out.event_rows[0]).unwrap();
            assert_eq!(summary["id"], stored["id"]);
            assert_eq!(summary["id"].as_str().unwrap().as_bytes()[14], b'7');
            assert!(summary["time"].as_str().unwrap().ends_with('Z'));
            assert_eq!(stored["log_name"], "health.core.state_change");
            assert_eq!(
                stored["unmapped"]["log_attributes"]["health.new_state"],
                state
            );
            assert_eq!(out.candidates.len(), 1);
            let c = &out.candidates[0];
            assert_eq!(c.rule_id, "core_health_check_unhealthy");
            assert_eq!(c.group_key, "health.entity_id=check-a");
            assert_eq!(c.kind_enum(), kind);
            let event: Value = serde_json::from_str(&c.inline_payload_json).unwrap();
            assert_eq!(
                stored["unmapped"]["log_resource_attributes"]["service.name"],
                "svc-swapped"
            );
            assert_eq!(event["attributes.health.new_state"], state);
            assert!(event.get("unmapped").is_none());
        }
    }
}

#[test]
fn long_source_identities_preserve_the_entire_message_id() {
    let mut m = msg("logs.otel", b"");
    let id = "a".repeat(300);
    let mut buf = wire::StackStr::new();
    m.nats_msg_id = Some(&id);
    assert_eq!(
        wire::format_msg_identity(&m, &mut buf),
        Some("sha256:ed5b7fcbac9890a801636a0800a8d1603bb641e7ef8fa94f63eb50defb8e91c4")
    );
}

#[test]
fn normalized_transport_fields_are_recorded_from_delivery() {
    let mut record = Vec::new();
    pb::bytes(5, &pb::any_str("example"), &mut record);
    let payload = swapped_order_request(&record);
    let mut m = msg("logs.normalized.syslog", &payload);
    m.log_schema = Some("otlp-normalized-v1");
    m.ruleset_id = Some("example-rules");
    m.reply_to = Some("example.reply");
    let mut sinks = ndjson_sinks();
    assert_eq!(run(&m, &mut sinks), TransformOutcome::Stored);
    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(
        row["attributes"]["serviceradar.ingest"],
        serde_json::json!({
            "subject": "logs.normalized.syslog", "source_kind": "syslog",
            "received_at": "2025-06-15T15:06:40.000000Z",
            "reply_to": "example.reply", "ruleset_id": "example-rules"
        })
    );
}
