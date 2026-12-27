use super::*;

#[test]
fn plugin_gauge_defaults_match_explicit_metric_envelope_and_keep_group_source() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(&reg, "settings", br#"{"candidate_inline_max_bytes":640}"#);
    apply_test_snapshot(&reg, "rule_set", br#"{"metric_rules":[{
        "rule_id":"plugin-gauge","signal":"metric","alert":{"title":"{tags.extra}"},"group_by":["metric_name"],
        "match":{"metric_name":"altitude","metric_type":"gauge","gateway_id":"unknown",
                 "attribute_equals":{"metric_name":"altitude"},
                 "tag_equals":{"metric_name":"tagged"}}
    }]}"#);
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    for edge in [Some(("plugin", "example")), None] {
        let mut first = None;
        for explicit in [None, Some(" "), Some("gauge")] {
            let mut resource = Vec::new();
            let mut metric = Vec::new();
            pb::str(1, "altitude", &mut metric);
            pb::uint(3, 1, &mut metric);
            if let Some(kind) = explicit {
                pb::str(2, kind, &mut metric);
                pb::str(2, if kind == " " { " " } else { "unknown" }, &mut resource);
            }
            pb::bytes(30, &pb::string_entry("metric_name", "tagged"), &mut metric);
            pb::bytes(
                30,
                &pb::string_entry("extra", &"x".repeat(700)),
                &mut metric,
            );
            let mut point = Vec::new();
            pb::fixed64(1, 42.0f64.to_bits(), &mut point);
            pb::bytes(20, &point, &mut metric);
            let mut payload = Vec::new();
            pb::str(1, "serviceradar.metric.v1", &mut payload);
            pb::bytes(2, &resource, &mut payload);
            pb::bytes(20, &metric, &mut payload);

            let mut sinks = ndjson_sinks();
            let mut out = TransformOutputs::default();
            let result = super::super::transform_projected(
                &msg("metrics.example", &payload),
                &ctx,
                &mut ScratchArena::with_defaults(),
                &mut sinks,
                &mut out,
                edge,
            )
            .unwrap();
            assert_eq!(result, TransformOutcome::Stored);
            let row = &rows(&sinks, TableId::TimeseriesMetrics)[0];
            assert_eq!(row["gateway_id"], "unknown");
            assert_eq!(row["metric_type"], "gauge");
            assert_eq!(row["is_delta"], false);
            let [c] = out.deferred_candidates.as_slice() else {
                panic!("expected gauge match")
            };
            let key: serde_json::Value = serde_json::from_str(&c.stored_record_ref).unwrap();
            assert_eq!(key["gateway_id"], "unknown");
            assert_eq!(key["series_key"], row["series_key"]);
            let fields: serde_json::Value = serde_json::from_str(&c.rule_read_fields_json).unwrap();
            assert_eq!(fields["metric_name"], "altitude");
            assert_eq!(fields["attributes.metric_name"], "altitude");
            assert_eq!(fields["tags.metric_name"], "tagged");
            assert_eq!(fields["group.metric_name"], "tagged");
            let identity = (key, c.candidate_id.clone());
            if let Some(prior) = first.replace(identity.clone()) {
                assert_eq!(prior, identity);
            }
        }
    }
}

#[test]
fn blank_metric_names_and_types_use_envelope_kind_and_delta_defaults() {
    for (kind, expected) in [(0, "gauge"), (2, "sum"), (3, "histogram")] {
        let mut metric = Vec::new();
        pb::str(1, " ", &mut metric);
        pb::str(2, " ", &mut metric);
        pb::uint(3, kind, &mut metric);
        pb::uint(4, 1, &mut metric);
        let mut point = Vec::new();
        pb::fixed64(1, 7.0f64.to_bits(), &mut point);
        pb::bytes(20, &point, &mut metric);
        let mut payload = Vec::new();
        pb::str(1, "serviceradar.metric.v1", &mut payload);
        pb::bytes(20, &metric, &mut payload);
        let mut sinks = ndjson_sinks();
        assert_eq!(run(&payload, &mut sinks), TransformOutcome::Stored);
        let row = &rows(&sinks, TableId::TimeseriesMetrics)[0];
        assert_eq!(row["metric_name"], "unknown");
        assert_eq!(row["metric_type"], expected);
        assert_eq!(row["is_delta"], true);
    }
}
