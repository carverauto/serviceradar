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

#[test]
fn workload_counters_keep_exact_values_and_reset_lineage_on_the_attested_host() {
    let reg = SnapshotRegistry::new();
    apply_test_snapshot(
        &reg,
        "device_attribution",
        br#"{"agents":[{"agent_id":"inventory-agent","device_uid":"sr:inventory-host"}]}"#,
    );
    let mut batch = Vec::new();
    pb::str(1, "serviceradar.metric.v1", &mut batch);
    let mut resource = Vec::new();
    pb::str(1, "inventory-agent", &mut resource);
    pb::str(2, "edge-gateway", &mut resource);
    pb::str(9, "sr:unverified", &mut resource);
    pb::bytes(2, &resource, &mut batch);
    let mut identity = Vec::new();
    pb::str(1, "sysmon-metrics", &mut identity);
    pb::bytes(3, &identity, &mut batch);
    let mut metric = Vec::new();
    pb::str(1, "workload.cpu.usage_usec", &mut metric);
    pb::str(2, "sysmon.workload", &mut metric);
    pb::uint(3, 2, &mut metric);
    pb::uint(4, 2, &mut metric);
    pb::uint(5, 1, &mut metric);
    pb::str(6, "us", &mut metric);
    pb::uint(8, 64, &mut metric);
    for (path, anchor, value, when) in [
        ("/one.slice", "a", (1u64 << 60) + 1, 1),
        ("/two.slice", "b", 3, 1),
        ("/one.slice", "c", 17, 2),
    ] {
        let mut point = Vec::new();
        pb::fixed64(1, (value as f64).to_bits(), &mut point);
        pb::str(2, &value.to_string(), &mut point);
        pb::uint(3, 3, &mut point);
        pb::uint(4, (1_700_000_000 + when) * 1_000_000_000, &mut point);
        pb::str(6, anchor, &mut point);
        pb::bytes(20, &pb::string_entry("cgroup_path", path), &mut point);
        pb::bytes(20, &point, &mut metric);
    }
    pb::bytes(20, &metric, &mut batch);
    let mut sinks = ndjson_sinks();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let outcome = transform(
        &msg(
            "metrics.sysmon.sysmon_workload.workload_cpu_usage_usec",
            &batch,
        ),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut TransformOutputs::default(),
    )
    .unwrap();
    assert_eq!(outcome, TransformOutcome::Stored);
    let stored = rows(&sinks, TableId::TimeseriesMetrics);
    assert_eq!(stored.len(), 3);
    assert_eq!(stored[0]["device_id"], "sr:inventory-host");
    assert_eq!(stored[0]["tags"]["cgroup_path"], "/one.slice");
    assert_eq!(stored[0]["metadata"]["raw_value"], "1152921504606846977");
    assert_eq!(stored[0]["metadata"]["reset_anchor"], "a");
    assert_eq!(stored[2]["metadata"]["reset_anchor"], "c");
    assert_eq!(stored[0]["metadata"]["temporality"], "cumulative");
    assert_eq!(stored[0]["metadata"]["is_monotonic"], true);
    assert_ne!(stored[0]["series_key"], stored[1]["series_key"]);
    assert_eq!(stored[0]["series_key"], stored[2]["series_key"]);
}
