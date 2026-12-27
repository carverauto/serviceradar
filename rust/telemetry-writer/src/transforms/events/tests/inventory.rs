use super::*;

#[test]
fn lifecycle_reopens_get_distinct_warehouse_rows_and_match_candidates() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(
        &reg,
        "rule_set",
        br#"{"event_rules":[{
        "rule_id":"inventory-open","rule_revision":1,"name":"inventory-open",
        "enabled":true,"priority":50,"signal":"event",
        "match":{"subject_prefix":"signals.analytics.inventory"}
    }]}"#,
    );
    let candidate = |id: &str, version: u64| {
        let payload = serde_json::json!({
            "id":id, "time":1765500000123_i64, "class_uid":2002, "category_uid":2,
            "type_uid":200202, "activity_id":2, "status":"open",
            "log_name":"signals.analytics.inventory.vulnerability_assessment",
            "unmapped":{"finding_id":"019b1000-0000-7000-8000-0000000000a1","finding_version":version}
        }).to_string();
        let mut sinks = make_sinks();
        let mut out = TransformOutputs::default();
        let msg = base_msg("events.analytics.inventory.lifecycle", payload.as_bytes());
        let result = transform_events(
            DatasetId::Events,
            &msg,
            &ctx_for(&reg),
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap();
        assert_eq!(result, TransformOutcome::Stored);
        let row: Value =
            serde_json::from_slice(sink_for(&mut sinks, TableId::Events).unwrap().bytes()).unwrap();
        assert_eq!(row["id"], id);
        assert_eq!(json_col(&row, "unmapped")["finding_version"], version);
        assert_eq!(out.candidates.len(), 1);
        let matched = out.candidates.pop().unwrap();
        assert_eq!(matched.record_id, id);
        assert_eq!(matched.stored_record_ref, id);
        matched.candidate_id
    };
    let first = candidate("019b1000-177b-7817-8d1e-b0b6f4fbc340", 1);
    assert_ne!(first, candidate("019b1000-177b-7744-b0f6-88222340ff3b", 3));
    assert_eq!(first, candidate("019b1000-177b-7817-8d1e-b0b6f4fbc340", 1));
}
