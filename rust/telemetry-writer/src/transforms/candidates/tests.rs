use super::*;

#[test]
fn encoded_envelope_and_large_group_force_reference() {
    use prost::Message;
    let mut out = TransformOutputs::default();
    for size in [12, 200, 1_100_000] {
        out.clear();
        for limit in [524_288, 100] {
            let c = Candidate {
                group_key: "x".repeat(size),
                rule_id: "rule".into(),
                recovery_match: limit == 100,
                ..Default::default()
            };
            let row = serde_json::json!({"body":"a".repeat(95)});
            finish(
                &mut out,
                c,
                limit,
                &vec!["body".into()].into(),
                "log",
                "row",
                42,
                (&row).into(),
                false,
            );
        }
        let open = &out.candidates[0];
        let recovery = &out.deferred_candidates[0];
        assert!(recovery.truncated_to_reference && recovery.encoded_len() <= 524_288);
        assert_eq!(recovery.stored_record_ref, "row");
        if size <= 200 {
            assert_eq!(recovery.group_key, "x".repeat(size));
        } else {
            assert!(recovery.group_key.starts_with("grp-sha256:"));
            assert_eq!(recovery.group_key.len(), 75);
        }
        assert_eq!(open.group_key, recovery.group_key);
        assert_eq!(
            (open.block, open.virtual_partition),
            (recovery.block, recovery.virtual_partition)
        );
    }
}

#[test]
fn large_log_fanout_never_buffers_inline_payloads() {
    let mut out = TransformOutputs::default();
    let log = serde_json::json!({"body": "x".repeat(600 * 1024), "service_name": "example"});
    let matches = (0..128)
        .map(|i| serviceradar_rule_index::CandidateMatch {
            rule_id: format!("rule-{i}"),
            rule_revision: 1,
            group_key: "global".into(),
            group_values: Default::default(),
            metric_violation_increment: None,
            metric_condition_details: None,
            recovery_match: false,
            requires_seasonal_disposition: false,
            rule_read_fields: vec!["body".into()].into(),
        })
        .collect();
    emit_json(&mut out, 524_288, matches, "log", "row", 42, &log);
    assert_eq!(out.deferred_candidates.len(), 128);
    for c in &out.deferred_candidates {
        assert!(c.truncated_to_reference);
        assert!(c.inline_payload_json.is_empty() && c.inline_payload_json.capacity() <= 4096);
        assert_eq!(c.rule_read_fields_json, "{}");
    }
    out.clear();
    assert_eq!(out.candidate_pool.len(), 128);
    let retained: usize = out
        .candidate_pool
        .iter()
        .map(|c| c.inline_payload_json.capacity())
        .sum();
    assert!(retained <= 128 * 4096);
}

#[test]
fn oversized_projections_leave_room_for_later_fields_in_both_record_forms() {
    let quotes = "\"".repeat(300 * 1024);
    let log = serde_json::json!({
        "body": quotes, "attributes": {"nested": [quotes]}, "service_name": "example"
    });
    let payload = log.to_string();
    let mut arena = serviceradar_rule_index::RecordArena::default();
    assert!(arena.decode(&payload));
    let fields: Vec<String> = vec![
        "body".into(),
        "attributes.nested".into(),
        "group.body".into(),
        "service_name".into(),
    ];
    let mut out = TransformOutputs::default();
    let rule = serviceradar_rule_index::CandidateMatch {
        rule_id: "example".into(),
        rule_revision: 1,
        group_key: "global".into(),
        group_values: Default::default(),
        metric_violation_increment: None,
        metric_condition_details: None,
        recovery_match: false,
        requires_seasonal_disposition: false,
        rule_read_fields: fields.clone().into(),
    };
    emit_json(&mut out, 524_288, vec![rule; 8], "log", "row", 42, &log);
    emit(
        &mut out,
        524_288,
        "example",
        1,
        &fields.into(),
        false,
        false,
        "log",
        &mut std::iter::empty(),
        "row",
        42,
        arena.root(),
    );
    assert_eq!(out.deferred_candidates.len(), 9);
    for c in &out.deferred_candidates {
        assert_eq!(c.rule_read_fields_json, r#"{"service_name":"example"}"#);
        assert!(c.rule_read_fields_json.capacity() <= 256);
        assert!(c.inline_payload_json.is_empty() && c.inline_payload_json.capacity() <= 4096);
    }
    assert!(out.projection.capacity() <= 524_288);
}

#[test]
fn unrelated_attributes_do_not_count_toward_the_inline_budget() {
    let row = serde_json::json!({"service_name":"example", "attributes":{"unused":"x".repeat(400 * 1024)}});
    let mut out = TransformOutputs::default();
    emit(
        &mut out,
        512,
        "example",
        1,
        &vec!["service_name".into()].into(),
        false,
        false,
        "log",
        &mut std::iter::empty(),
        "row",
        42,
        (&row).into(),
    );
    assert_eq!(
        out.candidates[0].inline_payload_json,
        r#"{"service_name":"example"}"#
    );
}

#[test]
fn core_template_aliases_and_match_values_survive_both_envelopes() {
    use serviceradar_rule_index::{CompiledRuleIndex, RecordArena};
    let index = CompiledRuleIndex::compile(serde_json::from_value(serde_json::json!({
        "metric_rules":[{"rule_id":"example","signal":"metric","match":{"metric_name":"altitude"},
            "alert":{"title":"{serviceradar.metric} {serviceradar.metric_name} {serviceradar.metric_type} {serviceradar.gateway_id} {serviceradar.agent_id} {serviceradar.device_id} {serviceradar.device_uid} {metric_name} {unit} {tags.extra}"}}]
    })).unwrap()).unwrap();
    let row = serde_json::json!({
        "metric_name":"altitude","metric_type":"gauge","gateway_id":"gateway-a","agent_id":"agent-a",
        "device_id":"dev-a","device_uid":"uid-a","unit":"m",
        "tags":{"metric_name":"label","unit":"tag-unit","extra":"x".repeat(4096)}
    });
    let mut arena = RecordArena::default();
    assert!(arena.decode(&row.to_string()));
    for limit in [1024, 8192] {
        let mut out = TransformOutputs::default();
        emit_json(
            &mut out,
            limit,
            index.match_metric(&RecordView::from_metric(&row)),
            "metric",
            "id",
            42,
            &row,
        );
        assert!(index.visit_matches(
            Signal::Metric,
            &RecordView::from_metric(arena.root()),
            &mut Vec::new(),
            |id, rev, fields, group, violated, recovery| {
                emit(
                    &mut out,
                    limit,
                    id,
                    rev,
                    fields,
                    violated,
                    recovery,
                    "metric",
                    group,
                    "id",
                    42,
                    arena.root(),
                );
            }
        ));
        let candidates = if limit == 1024 {
            &out.deferred_candidates
        } else {
            &out.candidates
        };
        assert_eq!(candidates.len(), 2);
        for c in candidates {
            assert_eq!(c.truncated_to_reference, limit == 1024);
            let fields: Value = serde_json::from_str(if c.truncated_to_reference {
                &c.rule_read_fields_json
            } else {
                &c.inline_payload_json
            })
            .unwrap();
            for (key, expected) in [
                ("serviceradar.metric", "altitude"),
                ("serviceradar.metric_name", "altitude"),
                ("serviceradar.metric_type", "gauge"),
                ("serviceradar.gateway_id", "gateway-a"),
                ("serviceradar.agent_id", "agent-a"),
                ("serviceradar.device_id", "dev-a"),
                ("serviceradar.device_uid", "uid-a"),
                ("metric_name", "altitude"),
                ("group.metric_name", "label"),
                ("unit", "tag-unit"),
            ] {
                assert_eq!(fields[key], expected, "{key}");
            }
        }
    }
}

#[test]
fn recycling_large_inline_fanout_respects_pool_budget() {
    let mut out = TransformOutputs::default();
    let row = serde_json::json!({"body":"x".repeat(300 * 1024)});
    let fields = vec!["body".into()].into();
    for _ in 0..64 {
        emit(
            &mut out,
            524_288,
            "example",
            1,
            &fields,
            false,
            false,
            "log",
            &mut std::iter::empty(),
            "row",
            42,
            (&row).into(),
        );
    }
    assert_eq!(out.candidates.len() + out.deferred_candidates.len(), 64);
    assert!(!out.candidates.is_empty() && !out.deferred_candidates.is_empty());
    assert!(
        out.candidates
            .iter()
            .all(|c| c.inline_payload_json.len() > 300 * 1024)
    );
    assert!(
        out.deferred_candidates
            .iter()
            .all(|c| c.truncated_to_reference
                && c.inline_payload_json.is_empty()
                && c.stored_record_ref == "row")
    );
    assert!(out.projected_bytes <= 16 * 1024 * 1024);
    out.clear();
    let retained: usize = out
        .candidate_pool
        .iter()
        .map(TransformOutputs::candidate_bytes)
        .sum();
    assert!((300 * 1024..=16 * 1024 * 1024).contains(&retained));
    assert_eq!(out.candidate_pool_bytes, retained);
}

#[test]
fn large_body_grouped_by_body_bounds_active_and_retained_memory_across_all_fields() {
    let mut out = TransformOutputs::default();
    let body = "z".repeat(200 * 1024);
    let row = serde_json::json!({"body": body});
    let fields = vec!["body".into()].into();
    for idx in 0..96 {
        let mut group = [("body", GroupValue::Text(&body))].into_iter();
        emit(
            &mut out,
            524_288,
            &format!("rule-{idx}"),
            1,
            &fields,
            false,
            false,
            "log",
            &mut group,
            "row-1",
            42,
            (&row).into(),
        );
    }
    assert_eq!(out.candidates.len() + out.deferred_candidates.len(), 96);
    assert!(!out.candidates.is_empty() && !out.deferred_candidates.is_empty());

    let expected_key = out.candidates[0].group_key.clone();
    assert!(expected_key.starts_with("grp-sha256:") && expected_key.len() == 75);
    for c in out.candidates.iter().chain(&out.deferred_candidates) {
        assert_eq!(c.group_key, expected_key);
        assert!(c.group_key.capacity() <= 512);
    }
    let overflowed: Vec<_> = out
        .deferred_candidates
        .iter()
        .filter(|c| c.group_values_json == "{}")
        .collect();
    assert!(
        overflowed.len() >= 50,
        "expected most deferred candidates to skip copying body"
    );
    for c in &out.deferred_candidates {
        assert!(c.truncated_to_reference);
        assert!(c.inline_payload_json.is_empty());
        assert!(c.inline_payload_json.capacity() <= MAX_RETAINED_GROUP_VALUES_CAP);
        if c.group_values_json == "{}" {
            assert!(c.group_values_json.capacity() <= MAX_RETAINED_GROUP_VALUES_CAP);
        } else {
            assert!(c.group_values_json.len() <= 524_288);
        }
    }

    let active_len: usize = out
        .candidates
        .iter()
        .chain(&out.deferred_candidates)
        .map(TransformOutputs::candidate_len)
        .sum();
    assert_eq!(out.projected_bytes, active_len);
    assert!(active_len <= 16 * 1024 * 1024 + 96 * 256);

    out.clear();
    let retained: usize = out
        .candidate_pool
        .iter()
        .map(TransformOutputs::candidate_bytes)
        .sum();
    assert_eq!(out.candidate_pool_bytes, retained);
    assert!(retained <= 16 * 1024 * 1024);

    // Oversized group_values_json cleared during bound_reference releases its heap buffer.
    let mut c = Candidate {
        rule_id: "rule".into(),
        group_values_json: format!(r#"{{"body":"{}"}}"#, "w".repeat(200 * 1024)),
        ..Default::default()
    };
    let mut scratch = vec![0u8; 256];
    bound_reference(
        &mut c,
        128,
        &mut scratch,
        &RecordView::from_log(&row),
        Signal::Log,
        &fields,
    );
    assert_eq!(c.group_values_json, "{}");
    assert!(c.group_values_json.capacity() <= MAX_RETAINED_GROUP_VALUES_CAP);
}
