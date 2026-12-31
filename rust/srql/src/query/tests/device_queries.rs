use super::*;

#[test]
fn devices_kev_pivot_uses_actionable_assessments_and_keeps_device_grain() {
    let query = "in:devices kev:true";
    let plan = plan_for(query);
    let (sql, params) = devices::to_sql_and_params(&plan).expect("sql");
    assert!(
        sql.contains("endpoint_vulnerability_assessments"),
        "expected EXISTS against assessments, got {sql}"
    );
    assert!(
        sql.to_lowercase().contains("from \"ocsf_devices\""),
        "device grain must be preserved, got {sql}"
    );
    assert!(
        sql.contains("EXISTS (SELECT 1 FROM endpoint_vulnerability_assessments"),
        "expected EXISTS subquery, got {sql}"
    );
    assert!(sql.contains("a.status = 'active'"));
    assert!(sql.contains("a.assessment = 'confirmed'"));
    assert!(sql.contains("a.disposition = 'affected'"));
    assert!(
        params
            .iter()
            .any(|param| matches!(param, crate::query::BindParam::Bool(true))),
        "kev EXISTS must bind true, got {params:?}"
    );
}

#[test]
fn devices_cve_pivot_binds_uppercase_cve() {
    let query = "in:devices cve:cve-2026-0001";
    let plan = plan_for(query);
    let (sql, params) = devices::to_sql_and_params(&plan).expect("sql");
    assert!(sql.contains("a.cve_id"));
    assert!(
        params.iter().any(|param| matches!(param, crate::query::BindParam::TextArray(values) if values == &["CVE-2026-0001".to_string()])),
        "CVE must be bound uppercased, got {params:?}"
    );
}

#[test]
fn devices_docs_example_available_true() {
    let query = "in:devices time:last_7d sort:last_seen:desc limit:20 is_available:true";
    let plan = plan_for(query);

    assert!(matches!(plan.entity, Entity::Devices));
    assert_eq!(plan.limit, 20);
    assert_eq!(plan.offset, 0);
    assert!(plan.time_range.is_some());
    assert_eq!(plan.order.len(), 1);
    assert_eq!(plan.order[0].field, "last_seen");
    assert!(matches!(plan.order[0].direction, OrderDirection::Desc));
    assert!(has_availability_filter(&plan, true));

    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build SQL for docs query");
    assert!(
        sql.to_lowercase()
            .contains("\"ocsf_devices\".\"is_available\" = $3"),
        "expected SQL to include availability predicate, got: {sql}"
    );
}

#[test]
fn devices_docs_example_available_false() {
    let query = "in:devices time:last_7d sort:last_seen:desc limit:20 is_available:false";
    let plan = plan_for(query);

    assert!(matches!(plan.entity, Entity::Devices));
    assert_eq!(plan.limit, 20);
    assert!(plan.time_range.is_some());
    assert!(has_availability_filter(&plan, false));

    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build SQL for docs query");
    assert!(
        sql.to_lowercase()
            .contains("\"ocsf_devices\".\"is_available\" = $3"),
        "expected SQL to include availability predicate, got: {sql}"
    );
}

#[test]
fn devices_docs_example_discovery_sources_matches_any_source() {
    let query = "in:devices discovery_sources:(sweep,armis) time:last_7d sort:last_seen:desc";
    let plan = plan_for(query);

    assert!(matches!(plan.entity, Entity::Devices));
    assert_eq!(plan.order[0].field, "last_seen");
    let range = plan
        .time_range
        .as_ref()
        .expect("docs example includes explicit time window");
    let span = range.end.signed_duration_since(range.start);
    assert_eq!(span, ChronoDuration::days(7));

    let discovery_filters: Vec<_> = plan
        .filters
        .iter()
        .filter(|filter| filter.field == "discovery_sources")
        .collect();
    assert_eq!(
        discovery_filters.len(),
        1,
        "expected one discovery_sources filter"
    );
    assert!(
        matches!(&discovery_filters[0].value, FilterValue::List(values) if values == &vec!["sweep".to_string(), "armis".to_string()])
    );

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    assert!(
        sql.contains("coalesce(discovery_sources, ARRAY[]::text[]) &&"),
        "expected discovery_sources overlap filter, got: {sql}"
    );
    assert!(
        !sql.contains("@>"),
        "discovery_sources should not require contains-all semantics, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::TextArray(values) if values == &vec!["sweep".to_string(), "armis".to_string()])),
        "expected sweep/armis text-array bind param, got: {params:?}"
    );
}

#[test]
fn devices_external_inventory_source_and_metadata_filters_are_bound() {
    let query = r#"in:devices discovery_sources:(example-inventory) metadata.source_instance:"example-prod" metadata.site:IAD"#;
    let plan = plan_for(query);

    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("should build external inventory device query");

    assert!(sql.contains("coalesce(discovery_sources, ARRAY[]::text[]) &&"));
    assert!(sql.contains("metadata"));
    assert!(sql.contains("source_instance"));
    assert!(sql.contains("site"));
    assert!(params.iter().any(
        |param| matches!(param, BindParam::TextArray(values) if values == &vec!["example-inventory".to_string()])
    ));
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::Text(value) if value == "example-prod"))
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::Text(value) if value == "IAD"))
    );
}

#[test]
fn devices_discovery_sources_negation_builds_negative_array_filter() {
    let query = "in:devices !discovery_sources:(armis)";
    let plan = plan_for(query);

    assert!(matches!(plan.entity, Entity::Devices));
    assert!(plan.filters.iter().any(|filter| {
            filter.field == "discovery_sources"
                && matches!(filter.op, FilterOp::NotIn)
                && matches!(&filter.value, FilterValue::List(values) if values == &vec!["armis".to_string()])
        }));

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    assert!(
        sql.contains("NOT (coalesce(discovery_sources, ARRAY[]::text[]) &&"),
        "expected SQL to negate discovery_sources overlap, got: {sql}"
    );
    assert!(
            params
                .iter()
                .any(|param| matches!(param, BindParam::TextArray(values) if values == &vec!["armis".to_string()])),
            "expected an armis text-array bind param, got: {params:?}"
        );
}

#[test]
fn devices_awx_managed_true_builds_metadata_predicate() {
    let query = "in:devices awx_managed:true";
    let plan = plan_for(query);

    assert!(matches!(plan.entity, Entity::Devices));
    assert!(
        plan.filters
            .iter()
            .any(|filter| filter.field == "awx_managed" && matches!(filter.op, FilterOp::Eq))
    );

    // to_sql_and_params reconciles diesel bind count against collected params, so
    // a successful build proves the derived predicate contributes zero binds.
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    assert!(
        sql.contains("metadata -> 'awx' ->> 'host_id' IS NOT NULL")
            && sql.contains("metadata -> 'awx' ->> 'controller_id' IS NOT NULL")
            && sql.contains(
                "COALESCE(discovery_sources, ARRAY[]::text[]) && ARRAY['awx', 'ansible']"
            ),
        "expected awx_managed metadata predicate, got: {sql}"
    );
    assert!(
        !sql.contains("NOT (metadata -> 'awx'"),
        "awx_managed:true should not negate the predicate, got: {sql}"
    );
}

#[test]
fn devices_awx_managed_false_negates_predicate() {
    let query = "in:devices awx_managed:false";
    let plan = plan_for(query);

    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    assert!(
        sql.contains("NOT (") && sql.contains("metadata -> 'awx' ->> 'host_id' IS NOT NULL"),
        "expected awx_managed:false to negate the metadata predicate, got: {sql}"
    );
}

#[test]
fn devices_awx_managed_negation_operator_matches_false() {
    // `!awx_managed:true` should be equivalent to `awx_managed:false`.
    let plan = plan_for("in:devices !awx_managed:true");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    assert!(
        sql.contains("NOT (") && sql.contains("metadata -> 'awx' ->> 'host_id' IS NOT NULL"),
        "expected !awx_managed:true to negate the metadata predicate, got: {sql}"
    );
}

#[test]
fn devices_stats_awx_managed_uses_metadata_predicate() {
    let query = "in:devices awx_managed:true stats:count() as total by type limit:10";
    let plan = plan_for(query);

    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("metadata -> 'awx' ->> 'host_id' is not null"),
        "expected grouped stats awx_managed predicate, got: {sql}"
    );
}

#[test]
fn devices_stats_discovery_sources_uses_overlap() {
    let query =
        "in:devices discovery_sources:(sweep,armis) stats:count() as total by type limit:10";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("coalesce(discovery_sources, array[]::text[]) &&"),
        "expected grouped stats discovery_sources overlap filter, got: {sql}"
    );
    assert!(
        !lower.contains("@>"),
        "grouped stats discovery_sources should not require contains-all semantics, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::TextArray(values) if values == &vec!["sweep".to_string(), "armis".to_string()])),
        "expected sweep/armis text-array bind param, got: {params:?}"
    );
}

#[test]
fn devices_negative_uid_filter_keeps_null_population_in_rows_and_stats() {
    let row_plan = plan_for("in:devices !uid:sr:device-1");
    let (row_sql, row_params) =
        devices::to_sql_and_params(&row_plan).expect("should build devices SQL");
    let row_lower = row_sql.to_lowercase();

    assert!(
        row_lower.contains("\"ocsf_devices\".\"uid\" is null"),
        "negative row filter should keep NULL uid rows, got: {row_sql}"
    );
    assert!(
        row_lower.contains("\"ocsf_devices\".\"uid\" != $1"),
        "negative row filter should still exclude matching uid rows, got: {row_sql}"
    );
    assert!(
        matches!(row_params.first(), Some(BindParam::Text(value)) if value == "sr:device-1"),
        "expected uid bind param, got: {row_params:?}"
    );

    let stats_plan =
        plan_for("in:devices !uid:sr:device-1 stats:count() as total by type limit:10");
    let (stats_sql, stats_params) =
        devices::to_sql_and_params(&stats_plan).expect("should build grouped stats SQL");
    let stats_lower = stats_sql.to_lowercase();

    assert!(
        stats_lower.contains("(uid is null or uid <> $1)"),
        "negative stats filter should keep NULL uid rows, got: {stats_sql}"
    );
    assert!(
        matches!(stats_params.first(), Some(BindParam::Text(value)) if value == "sr:device-1"),
        "expected stats uid bind param, got: {stats_params:?}"
    );
}

#[test]
fn devices_not_like_filter_keeps_null_population_in_rows_and_stats() {
    let row_plan = plan_for("in:devices !hostname:%edge%");
    let (row_sql, row_params) =
        devices::to_sql_and_params(&row_plan).expect("should build devices SQL");
    let row_lower = row_sql.to_lowercase();

    assert!(
        row_lower.contains("\"ocsf_devices\".\"hostname\" is null"),
        "negative row filter should keep NULL hostname rows, got: {row_sql}"
    );
    assert!(
        row_lower.contains("\"ocsf_devices\".\"hostname\" not ilike $1"),
        "negative row filter should still exclude matching hostname rows, got: {row_sql}"
    );
    assert!(
        matches!(row_params.first(), Some(BindParam::Text(value)) if value == "%edge%"),
        "expected hostname bind param, got: {row_params:?}"
    );

    let stats_plan =
        plan_for("in:devices !hostname:%edge% stats:count() as total by type limit:10");
    let (stats_sql, stats_params) =
        devices::to_sql_and_params(&stats_plan).expect("should build grouped stats SQL");
    let stats_lower = stats_sql.to_lowercase();

    assert!(
        stats_lower.contains("(hostname is null or hostname not ilike $1)"),
        "negative stats filter should keep NULL hostname rows, got: {stats_sql}"
    );
    assert!(
        matches!(stats_params.first(), Some(BindParam::Text(value)) if value == "%edge%"),
        "expected stats hostname bind param, got: {stats_params:?}"
    );
}

#[test]
fn devices_default_order_uses_safe_ip_cast() {
    let query = "in:devices";
    let plan = plan_for(query);

    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("coalesce(\"ocsf_devices\".\"is_active\", true) = true"),
        "expected default active-device predicate, got: {sql}"
    );
    assert!(lower.contains("split_part(ip, ',', 1)"));
    assert!(lower.contains("~ '\\a"));
    assert!(!lower.contains("pg_input_is_valid"));
    let order_by = &lower[lower.find("order by").expect("default order")..];
    assert!(
        order_by.starts_with(
            "order by case availability_state when 'available' then 0 when 'unavailable' then 1 else 2 end asc"
        ),
        "default device order must lead with the canonical availability rank, got: {sql}"
    );
    assert!(
        !lower.contains("try_inet(nullif(ip, ''))"),
        "expected default device ordering to tolerate malformed IP strings, got: {sql}"
    );
    assert!(
        !lower.contains("nullif(ip, '')::inet"),
        "default device ordering should not cast malformed IP strings directly, got: {sql}"
    );
}

#[test]
fn devices_include_inactive_suppresses_default_active_filter() {
    let query = "in:devices include_inactive:true";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        !lower.contains("coalesce(\"ocsf_devices\".\"is_active\", true) = true"),
        "include_inactive:true should not add default active predicate, got: {sql}"
    );
    assert!(
        params
            .iter()
            .all(|param| !matches!(param, BindParam::Bool(_))),
        "include_inactive is a control token and should not bind a bool param, got: {params:?}"
    );
}

const RETIRED_HIDDEN: &str = "\"ocsf_devices\".\"source_retired_at\" is null";

// The lowercased predicates of a device query: the select list names `source_retired_at` too.
fn device_predicates(sql: &str) -> String {
    let lower = sql.to_lowercase();
    lower
        .split_once(" from ")
        .map_or(lower.clone(), |(_, predicates)| predicates.to_string())
}

#[test]
fn devices_hide_source_retired_records_by_default() {
    let plan = plan_for("in:devices");

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains(RETIRED_HIDDEN),
        "a default device query must hide records marked source_retired, got: {sql}"
    );
    assert!(
        params
            .iter()
            .all(|param| !matches!(param, BindParam::Bool(_))),
        "the default retired filter binds nothing, got: {params:?}"
    );
}

#[test]
fn devices_queries_that_ask_for_retired_records_see_them() {
    for query in [
        "in:devices include_retired:true",
        "in:devices include_deleted:true",
    ] {
        let plan = plan_for(query);
        let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");

        assert!(
            !device_predicates(&sql).contains("source_retired_at"),
            "{query} must not filter on the retired mark, got: {sql}"
        );
        assert!(
            params
                .iter()
                .all(|param| !matches!(param, BindParam::Bool(_))),
            "{query} is a control token and binds nothing, got: {params:?}"
        );
    }

    let plan = plan_for("in:devices include_retired:false");
    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    assert!(
        sql.to_lowercase().contains(RETIRED_HIDDEN),
        "include_retired:false keeps the default, got: {sql}"
    );
}

#[test]
fn devices_source_retired_filter_replaces_the_default() {
    for (query, marked) in [
        ("in:devices source_retired:true", true),
        ("in:devices !source_retired:false", true),
        ("in:devices source_retired:false", false),
        ("in:devices !source_retired:true", false),
    ] {
        let plan = plan_for(query);
        let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
        let lower = device_predicates(&sql);
        let marked_only = "\"ocsf_devices\".\"source_retired_at\" is not null";

        assert_eq!(
            lower.contains(marked_only),
            marked,
            "{query}: expected marked records only = {marked}, got: {sql}"
        );
        assert_eq!(
            lower.matches(RETIRED_HIDDEN).count(),
            usize::from(!marked),
            "{query}: the filter replaces the default rather than adding to it, got: {sql}"
        );
        assert!(
            params
                .iter()
                .all(|param| matches!(param, BindParam::Int(_))),
            "{query} binds only the limit and offset, got: {params:?}"
        );
    }
}

#[test]
fn devices_counts_hide_source_retired_records_by_default() {
    let plan = plan_for(r#"in:devices stats:"count() as total""#);
    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build count SQL");
    assert!(
        sql.to_lowercase().contains(RETIRED_HIDDEN),
        "a default count must leave out records marked source_retired, got: {sql}"
    );

    let plan = plan_for("in:devices stats:count() as count by type");
    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped SQL");
    assert!(
        sql.contains("source_retired_at IS NULL"),
        "a default grouped count must leave out records marked source_retired, got: {sql}"
    );
    assert!(
        params.is_empty(),
        "the default binds nothing, got: {params:?}"
    );

    let plan = plan_for("in:devices include_retired:true stats:count() as count by type");
    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build grouped SQL");
    assert!(
        !sql.contains("source_retired_at"),
        "include_retired:true counts every live record, got: {sql}"
    );

    let plan = plan_for("in:devices source_retired:true stats:count() as count by type");
    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped SQL");
    assert!(
        sql.contains("source_retired_at IS NOT NULL") && !sql.contains("source_retired_at IS NULL"),
        "source_retired:true counts the marked records only, got: {sql}"
    );
    assert!(
        params.is_empty(),
        "the filter binds nothing, got: {params:?}"
    );
}

#[test]
fn devices_retired_controls_reject_unsupported_forms() {
    for query in [
        "in:devices !include_retired:true",
        "in:devices include_retired:perhaps",
        "in:devices source_retired:perhaps",
        "in:devices source_retired:(true,false)",
    ] {
        let plan = plan_for(query);
        assert!(
            devices::to_sql_and_params(&plan).is_err(),
            "{query} must be refused"
        );
    }
}

#[test]
fn devices_ip_cidr_filter_generates_inet_clause() {
    let query = "in:devices ip:10.0.0.0/8";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(lower.contains("split_part(ip, ',', 1)"));
    assert!(lower.contains("~ '\\a"));
    assert!(!lower.contains("pg_input_is_valid"));
    assert!(
        lower.contains("<<="),
        "expected CIDR inet containment, got: {sql}"
    );

    assert!(
        params
            .iter()
            .any(|param| { matches!(param, BindParam::Text(value) if value == "10.0.0.0/8") })
    );
}

#[test]
fn devices_ip_range_filter_generates_range_clause() {
    let query = "in:devices ip:10.0.0.10-10.0.0.50";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(lower.contains("split_part(ip, ',', 1)"));
    assert!(lower.contains("~ '\\a"));
    assert!(!lower.contains("pg_input_is_valid"));
    assert!(
        lower.contains(">= $1::text::inet") && lower.contains("<= $2::text::inet"),
        "expected IP range inet comparison cast through text, got: {sql}"
    );

    assert!(
        params
            .iter()
            .any(|param| { matches!(param, BindParam::Text(value) if value == "10.0.0.10") })
    );
    assert!(
        params
            .iter()
            .any(|param| { matches!(param, BindParam::Text(value) if value == "10.0.0.50") })
    );
}

#[test]
fn devices_vendor_filter_default_order_uses_safe_ip_cast() {
    let query = r#"in:devices vendor_name:"Axis Communications""#;
    let plan = plan_for(query);

    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(lower.contains("vendor_name"));
    assert!(lower.contains("split_part(ip, ',', 1)"));
    assert!(lower.contains("~ '\\a"));
    assert!(!lower.contains("pg_input_is_valid"));
    assert!(
        !lower.contains("nullif(ip, '')::inet"),
        "default device ordering must not cast raw comma-separated ip values: {sql}"
    );
}

// Regression: the plain device path wired vendor_name/model to an equality-only
// filter while the stats path used the LIKE-capable text clause builder, so a
// `vendor_name:%aruba%` pattern compiled to `vendor_name = '%aruba%'` and
// matched zero devices even though the vendor existed.
#[test]
fn devices_vendor_name_wildcard_filter_generates_ilike() {
    let plan = plan_for("in:devices vendor_name:%aruba%");

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("ilike") && lower.contains("vendor_name"),
        "expected an ILIKE on vendor_name, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::Text(value) if value == "%aruba%")),
        "expected the vendor_name pattern as a text bind, got: {params:?}"
    );
}

// `vendor` is the alias the device stats path and several docs use
// (`in:devices vendor:"Ubiquiti"`); the plain path rejected it outright as an
// unsupported filter field.
#[test]
fn devices_vendor_alias_wildcard_filter_generates_ilike() {
    let plan = plan_for("in:devices vendor:%aruba%");

    let (sql, params) = devices::to_sql_and_params(&plan).expect("vendor alias must build");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("ilike") && lower.contains("vendor_name"),
        "expected vendor to resolve to a vendor_name ILIKE, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::Text(value) if value == "%aruba%")),
        "expected the vendor pattern as a text bind, got: {params:?}"
    );
}

#[test]
fn devices_vendor_alias_equality_filter_builds() {
    let plan = plan_for(r#"in:devices vendor:"Ubiquiti""#);

    let (sql, _params) = devices::to_sql_and_params(&plan).expect("vendor alias must build");
    assert!(sql.to_lowercase().contains("vendor_name"));
}

#[test]
fn devices_model_wildcard_filter_generates_ilike() {
    let plan = plan_for("in:devices model:%2920%");

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("ilike") && lower.contains("model"),
        "expected an ILIKE on model, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::Text(value) if value == "%2920%")),
        "expected the model pattern as a text bind, got: {params:?}"
    );
}

// vendor_name/model resolve through apply_text_filter!, which accepts list
// membership, so the separate bind-param collector must accept it too --
// otherwise the row builder emits `= ANY($n)` and the translate path rejects
// the same query as a non-scalar value.
#[test]
fn devices_vendor_name_list_filter_binds_one_text_array() {
    let plan = plan_for("in:devices vendor_name:(aruba,cisco)");

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");

    assert!(
        sql.to_lowercase().contains("\"vendor_name\" = any("),
        "expected an ANY(...) membership test on vendor_name, got: {sql}"
    );
    let arrays: Vec<_> = params
        .iter()
        .filter(|param| matches!(param, BindParam::TextArray(_)))
        .collect();
    assert!(
        matches!(arrays.as_slice(), [BindParam::TextArray(values)] if values == &vec!["aruba".to_string(), "cisco".to_string()]),
        "expected exactly one vendor_name text-array bind, got: {params:?}"
    );
}

#[test]
fn devices_model_list_filter_binds_one_text_array() {
    let plan = plan_for("in:devices model:(2920,2930)");

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");

    assert!(
        sql.to_lowercase().contains("\"model\" = any("),
        "expected an ANY(...) membership test on model, got: {sql}"
    );
    let arrays: Vec<_> = params
        .iter()
        .filter(|param| matches!(param, BindParam::TextArray(_)))
        .collect();
    assert!(
        matches!(arrays.as_slice(), [BindParam::TextArray(values)] if values == &vec!["2920".to_string(), "2930".to_string()]),
        "expected exactly one model text-array bind, got: {params:?}"
    );
}

#[test]
fn devices_stats_group_by_type() {
    let query = "in:devices stats:count() as count by type";
    let plan = plan_for(query);

    assert!(matches!(plan.entity, Entity::Devices));
    assert!(plan.stats.is_some());

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("group by"),
        "expected GROUP BY in SQL, got: {sql}"
    );
    assert!(
        lower.contains("jsonb_build_object"),
        "expected jsonb_build_object in SQL, got: {sql}"
    );
    assert!(
        lower.contains("device_type") || lower.contains("type"),
        "expected type column in SQL, got: {sql}"
    );
    assert!(
        lower.contains("count(*)"),
        "expected COUNT(*) in SQL, got: {sql}"
    );
    assert!(
        params.is_empty(),
        "grouped stats without filters should have no params"
    );
}

#[test]
fn devices_inventory_summary_rollup_returns_all_type_and_vendor_buckets() {
    let query = "in:devices rollup_stats:inventory_summary";
    let plan = plan_for(query);

    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("should build inventory summary SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("device_inventory_type_counts"),
        "expected type rollup table in SQL, got: {sql}"
    );
    assert!(
        lower.contains("device_inventory_vendor_counts"),
        "expected vendor rollup table in SQL, got: {sql}"
    );
    assert!(
        !lower.contains("limit 10"),
        "inventory summary should not truncate facet buckets, got: {sql}"
    );
    assert!(
        lower.contains("'unknown', coalesce((select value from device_inventory_counts where key = 'unknown'), 0)"),
        "inventory summary must report the canonical unknown count, got: {sql}"
    );
    assert!(params.is_empty(), "rollup summary should not bind params");
}

/// The merged-availability filters are built by three paths (row query, bind
/// collector, grouped stats). Each case must translate on every path with matching
/// bind counts (`to_sql_and_params` checks diesel's count against the collector's),
/// and a value outside the keyword set must be refused rather than match nothing.
#[test]
fn devices_merged_availability_filters_translate_on_every_path() {
    let cases = [
        ("availability:unknown", "availability_state = any(", 1),
        (
            "!availability:available",
            "not (availability_state = any(",
            1,
        ),
        (
            "availability:(available,unknown)",
            "availability_state = any(",
            1,
        ),
        (
            "availability_source:wifi_map",
            "coalesce(availability_decided_by ->> 'source_kind', '') = any(",
            1,
        ),
        (
            "availability_class:managing_controller",
            "coalesce(availability_decided_by ->> 'authority_class', '') = any(",
            1,
        ),
        (
            "agent_reachability:partial",
            "coalesce((availability_agents ->> 'up')::bigint, 0) > 0 and coalesce((availability_agents ->> 'down')::bigint, 0) > 0",
            0,
        ),
        (
            "availability_policy:violation",
            "coalesce((availability_agents ->> 'policy_violation')::bigint, 0) > 0",
            0,
        ),
    ];

    for (filter, predicate, binds) in cases {
        let plan = plan_for(&format!("in:devices include_inactive:true {filter}"));
        let (sql, params) = devices::to_sql_and_params(&plan)
            .unwrap_or_else(|err| panic!("{filter} should build row SQL: {err:?}"));
        assert!(
            sql.to_lowercase().contains(predicate),
            "{filter}: expected `{predicate}` in row SQL, got: {sql}"
        );
        // The row query also binds its limit and offset.
        assert_eq!(params.len(), binds + 2, "{filter}: row binds {params:?}");

        let plan = plan_for(&format!(
            "in:devices include_inactive:true {filter} stats:count() as total by availability"
        ));
        let (sql, params) = devices::to_sql_and_params(&plan)
            .unwrap_or_else(|err| panic!("{filter} should build grouped stats SQL: {err:?}"));
        let lower = sql.to_lowercase();
        assert!(
            lower.contains(predicate),
            "{filter}: expected `{predicate}` in grouped SQL, got: {sql}"
        );
        assert!(
            lower.contains("'availability', availability_state"),
            "{filter}: expected the availability group key, got: {sql}"
        );
        assert!(
            !sql.contains('?'),
            "{filter}: unrewritten placeholder in {sql}"
        );
        assert_eq!(params.len(), binds, "{filter}: grouped binds {params:?}");
    }

    for filter in [
        "availability:down",
        "availability_class:sweep",
        "agent_reachability:some",
        "availability_policy:ok",
        "availability:%avail%",
    ] {
        let plan = plan_for(&format!("in:devices {filter}"));
        assert!(
            devices::to_sql_and_params(&plan).is_err(),
            "{filter} must be rejected"
        );
    }
}

#[test]
fn devices_type_like_filter_uses_normalized_ilike() {
    let query = "in:devices include_inactive:true type:%kiosk% sort:last_seen:desc limit:100";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("coalesce(nullif(trim(\"ocsf_devices\".\"type\"), ''), 'unknown') ilike $1"),
        "expected normalized type ILIKE in SQL, got: {sql}"
    );
    assert!(
        matches!(params.first(), Some(BindParam::Text(value)) if value == "%kiosk%"),
        "expected %kiosk% bind, got: {params:?}"
    );
}

#[test]
fn devices_stats_type_like_filter_uses_normalized_ilike() {
    let query = r#"in:devices type:%kiosk% stats:"count() as count by type""#;
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("coalesce(nullif(trim(type), ''), 'unknown') ilike $1"),
        "expected normalized type ILIKE in grouped SQL, got: {sql}"
    );
    assert_eq!(params.len(), 1, "expected one type filter param");
    assert!(
        matches!(params.first(), Some(BindParam::Text(value)) if value == "%kiosk%"),
        "expected %kiosk% bind, got: {params:?}"
    );
}

#[test]
fn devices_partition_filter_uses_partition_column() {
    let query = "in:devices partition:lab sort:hostname:asc limit:500";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("\"ocsf_devices\".\"partition\" = $"),
        "expected partition equality in SQL, got: {sql}"
    );
    assert!(
        matches!(params.first(), Some(BindParam::Text(value)) if value == "lab"),
        "expected lab partition bind, got: {params:?}"
    );
}

#[test]
fn devices_type_unknown_filter_matches_normalized_type_bucket() {
    let query = r#"in:devices type:"Unknown""#;
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("coalesce(nullif(trim(\"ocsf_devices\".\"type\"), ''), 'unknown')"),
        "expected normalized type expression in SQL, got: {sql}"
    );
    assert_eq!(params.len(), 3, "expected type, limit, and offset params");
    assert!(
        matches!(params.first(), Some(BindParam::Text(value)) if value == "Unknown"),
        "expected Unknown type bind, got: {params:?}"
    );
}

#[test]
fn devices_stats_type_filter_uses_normalized_type_column() {
    let query = r#"in:devices type:"Unknown" stats:"count() as count by type""#;
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("coalesce(nullif(trim(type), ''), 'unknown') = $1"),
        "expected normalized type filter in grouped SQL, got: {sql}"
    );
    assert!(
        lower.contains("group by coalesce(nullif(trim(type), ''), 'unknown')"),
        "expected grouped stats to use normalized type bucket, got: {sql}"
    );
    assert_eq!(params.len(), 1, "expected one type filter param");
    assert!(
        matches!(params.first(), Some(BindParam::Text(value)) if value == "Unknown"),
        "expected Unknown type bind, got: {params:?}"
    );
}

#[test]
fn devices_stats_supports_metadata_like_filter() {
    let query =
        r#"in:devices metadata.armis_tags:%development% stats:"count() as count by is_available""#;
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("metadata->>'armis_tags' ilike $1"),
        "expected metadata JSONB filter in grouped SQL, got: {sql}"
    );
    assert!(
        lower.contains("group by coalesce(is_available, false)"),
        "expected availability grouping, got: {sql}"
    );
    assert_eq!(params.len(), 1, "expected one metadata filter param");
    assert!(
        matches!(params.first(), Some(BindParam::Text(value)) if value == "%development%"),
        "expected development LIKE bind, got: {params:?}"
    );
}

#[test]
fn devices_stats_supports_type_list_filter() {
    let query = r#"in:devices type:(Router,Switch) stats:"count() as count by is_available""#;
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("coalesce(nullif(trim(type), ''), 'unknown') = any($1)"),
        "expected normalized type list filter in grouped SQL, got: {sql}"
    );
    assert_eq!(params.len(), 1, "expected one type-list param");
    assert!(
        matches!(params.first(), Some(BindParam::TextArray(values)) if values == &vec!["Router".to_string(), "Switch".to_string()]),
        "expected Router/Switch bind, got: {params:?}"
    );
}

#[test]
fn devices_stats_group_by_vendor() {
    let query = "in:devices stats:count() as count by vendor_name";
    let plan = plan_for(query);

    assert!(matches!(plan.entity, Entity::Devices));
    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("vendor_name"),
        "expected vendor_name column in SQL, got: {sql}"
    );
    assert!(
        lower.contains("order by count(*) desc"),
        "expected ORDER BY COUNT(*) DESC in SQL, got: {sql}"
    );
}

#[test]
fn devices_stats_group_by_vendor_and_type_for_pivot_tables() {
    let query = "in:devices stats:count() as count by vendor_name,type";
    let plan = plan_for(query);

    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("'vendor_name'") && lower.contains("'type'"),
        "expected both pivot dimensions in payload, got: {sql}"
    );
    assert!(
        lower.contains("group by")
            && lower.contains("coalesce(nullif(trim(vendor_name), ''), 'unknown')")
            && lower.contains("coalesce(nullif(trim(type), ''), 'unknown')"),
        "expected GROUP BY for both pivot dimensions, got: {sql}"
    );
    assert!(
        lower.contains("count(*)"),
        "expected COUNT(*) measure in pivot stats SQL, got: {sql}"
    );
}

#[test]
fn devices_stats_group_by_availability() {
    let query = "in:devices stats:count() as count by is_available";
    let plan = plan_for(query);

    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("is_available"),
        "expected is_available column in SQL, got: {sql}"
    );
}

#[test]
fn devices_docs_example_active_false() {
    let query = "in:devices is_active:false";
    let plan = plan_for(query);

    assert!(matches!(plan.entity, Entity::Devices));

    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("should build SQL for active state query");
    assert!(
        sql.to_lowercase()
            .contains("coalesce(\"ocsf_devices\".\"is_active\", true) = $1"),
        "expected SQL to include active lifecycle predicate, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::Bool(false))),
        "expected false active-state bind param, got: {params:?}"
    );
}

#[test]
fn devices_stats_group_by_active_state() {
    let query = "in:devices stats:count() as count by is_active";
    let plan = plan_for(query);

    let (sql, _) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("coalesce(is_active, true)"),
        "expected active lifecycle column in SQL, got: {sql}"
    );
}

#[test]
fn devices_stats_group_by_with_filter() {
    let query = "in:devices vendor_name:Cisco stats:count() as count by type";
    let plan = plan_for(query);

    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("should build filtered grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("where") && lower.contains("vendor_name"),
        "expected WHERE clause with vendor_name filter in SQL, got: {sql}"
    );
    assert!(
        lower.contains("group by") && lower.contains("coalesce(nullif(trim(type)"),
        "expected GROUP BY with type column in SQL, got: {sql}"
    );
    assert_eq!(
        params.len(),
        1,
        "should have one param for vendor_name filter"
    );
}

#[test]
fn devices_stats_group_by_unsupported_field_returns_error() {
    for query in [
        "in:devices stats:count() as count by hostname",
        "in:devices stats:count() as count by availability_state",
    ] {
        let plan = plan_for(query);
        let result = devices::to_sql_and_params(&plan);
        assert!(result.is_err(), "{query} should be rejected as a group key");
        let err = result.unwrap_err();
        assert!(
            err.to_string().contains("unsupported"),
            "{query} should mention unsupported field, got: {err}"
        );
    }
}

// This is the exact query the Device Details "find similar devices" links emit:
// an equality filter on an arbitrary metadata sub-key. It must translate to a
// parameterized `metadata->>'<key>' = $n` predicate with the value bound (never
// concatenated), so it is safe to feed operator-supplied metadata values in.
#[test]
fn devices_supports_metadata_equality_filter() {
    let query = r#"in:devices metadata.proxmox_node:"pve-01""#;
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build metadata SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("metadata->>'proxmox_node' = $"),
        "expected parameterized metadata equality predicate, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|p| matches!(p, BindParam::Text(v) if v == "pve-01")),
        "expected metadata value bound as a parameter, got: {params:?}"
    );
}

// The metadata KEY is interpolated into the SQL fragment (Postgres has no bind
// placeholder for a JSONB key), so it must be whitelisted. A key carrying a SQL
// metacharacter (here a single quote that would otherwise close the `->>'...'`
// string) has to be rejected outright rather than reaching the database.
#[test]
fn devices_rejects_unsafe_metadata_key() {
    let plan = plan_for(r#"in:devices metadata.node'or'1:x"#);

    let result = devices::to_sql_and_params(&plan);
    assert!(result.is_err(), "unsafe metadata key must be rejected");
    let err = result.unwrap_err().to_string();
    assert!(
        err.contains("invalid metadata key"),
        "error should flag the invalid metadata key, got: {err}"
    );
}

#[test]
fn devices_stats_groups_by_tag_subkey() {
    let query = "in:devices stats:count() as total by tags.gate limit:100";
    let plan = plan_for(query);

    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("coalesce(tags->>'gate', 'unknown')"),
        "expected group expression over the tags sub-key, got: {sql}"
    );
    assert!(
        lower.contains("group by coalesce(tags->>'gate'"),
        "tag sub-key should appear in GROUP BY, got: {sql}"
    );
    assert!(
        sql.contains("'tags.gate'"),
        "response key should name the full tag path, got: {sql}"
    );
}

// The dashboard case: narrow to one airport, then count devices per gate.
#[test]
fn devices_stats_filters_and_groups_by_different_tags() {
    let query = "in:devices tags.site:ZZA stats:count() as total by tags.gate limit:100";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("tags->>'site' = $"),
        "expected the tags.site filter in the stats path, got: {sql}"
    );
    assert!(
        lower.contains("coalesce(tags->>'gate', 'unknown')"),
        "expected the tags.gate group expression, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::Text(value) if value == "ZZA")),
        "tag value must be bound, not interpolated, got: {params:?}"
    );
}

// `?` is both a bind placeholder in the grouped-stats SQL builder and the
// Postgres JSONB existence operator. If the key-existence check is spelled with
// the operator, `rewrite_placeholders` turns it into a `$n` and the query no
// longer parses -- so this path must use jsonb_exists.
#[test]
fn devices_stats_tag_existence_does_not_collide_with_placeholders() {
    let query = "in:devices tags:gate stats:count() as total by type limit:10";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    assert!(
        sql.contains("jsonb_exists(coalesce(tags, '{}'::jsonb), $"),
        "expected jsonb_exists rather than the ? operator, got: {sql}"
    );
    assert_eq!(
        sql.matches('?').count(),
        0,
        "no raw ? may survive placeholder rewriting, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::Text(value) if value == "gate")),
        "expected the tag key bound as a parameter, got: {params:?}"
    );
}

#[test]
fn devices_tag_subkey_supports_list_form() {
    let query = "in:devices tags.gate:(B40,B41)";
    let plan = plan_for(query);

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build SQL");
    assert!(
        sql.to_lowercase().contains("tags->>'gate' = any("),
        "expected an ANY(...) membership test, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::TextArray(values) if values == &vec!["B40".to_string(), "B41".to_string()])),
        "expected the gate list bound as a text array, got: {params:?}"
    );
}

#[test]
fn devices_negated_tag_subkey_list_keeps_devices_missing_the_tag() {
    let query = "in:devices !tags.gate:(B40,B41)";
    let plan = plan_for(query);

    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("tags->>'gate' is null or not"),
        "a device with no gate tag is 'not in' the list, got: {sql}"
    );
}

// Same whitelist reasoning as the metadata key test above: the tag key is
// interpolated, so an unsafe one must never reach SQL -- via a filter or a
// GROUP BY.
#[test]
fn devices_rejects_unsafe_tag_key() {
    let plan = plan_for(r#"in:devices tags.node'or'1:x"#);
    let result = devices::to_sql_and_params(&plan);
    assert!(result.is_err(), "unsafe tag key must be rejected");
    assert!(
        result.unwrap_err().to_string().contains("invalid tags key"),
        "error should flag the invalid tag key"
    );

    let plan = plan_for(r#"in:devices stats:count() as total by tags.a'b"#);
    let result = devices::to_sql_and_params(&plan);
    assert!(
        result.is_err(),
        "unsafe tag key must be rejected in a group-by too"
    );
}

// JSONB keys are case-sensitive in Postgres and tag ingestion preserves the
// operator's casing, so `tags.Gate` must not be folded to `tags->>'gate'` --
// in a filter or in a GROUP BY, and identically in both.
#[test]
fn devices_preserves_tag_key_casing() {
    let plan = plan_for("in:devices tags.Gate:B40");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build SQL");
    assert!(
        sql.contains("tags->>'Gate'"),
        "filter must probe the key as written, got: {sql}"
    );

    let plan = plan_for("in:devices stats:count() as total by tags.Gate");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    assert!(
        sql.contains("tags->>'Gate'"),
        "group-by must probe the key as written, got: {sql}"
    );

    // The namespace itself stays case-insensitive.
    let plan = plan_for("in:devices TAGS.Gate:B40");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build SQL");
    assert!(
        sql.contains("tags->>'Gate'"),
        "namespace should fold while the key does not, got: {sql}"
    );
}

// os.* / hw_info.* share apply_jsonb_text_filter with tags.*, so the row filter
// and its separate bind-param collector must accept the same operator set.
#[test]
fn devices_fixed_jsonb_fields_support_list_form() {
    let plan = plan_for("in:devices os.name:(Linux,Windows)");
    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build SQL");
    assert!(
        sql.to_lowercase().contains("os->>'name' = any("),
        "expected an ANY(...) membership test, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::TextArray(values) if values == &vec!["Linux".to_string(), "Windows".to_string()])),
        "expected the os.name list bound as a text array, got: {params:?}"
    );
}

#[test]
fn devices_grouped_stats_fixed_jsonb_filters_match_row_query_operators() {
    let plan =
        plan_for("in:devices os.name:(Linux,Windows) stats:count() as total by type limit:10");
    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("grouped stats should accept the list filter");

    assert!(
        sql.to_lowercase().contains("os->>'name' = any("),
        "expected grouped stats to use JSONB list membership, got: {sql}"
    );
    assert!(
        params
            .iter()
            .any(|param| matches!(param, BindParam::TextArray(values) if values == &vec!["Linux".to_string(), "Windows".to_string()])),
        "expected the grouped query to bind the OS list as a text array, got: {params:?}"
    );
}

#[test]
fn devices_tag_wildcards_generate_like_clauses() {
    for (query, expected) in [
        ("in:devices tags.Role:%edge%", "tags->>'Role' ILIKE"),
        ("in:devices !tags.Role:%edge%", "tags->>'Role' NOT ILIKE"),
    ] {
        let plan = plan_for(query);
        let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build SQL");
        assert!(
            sql.contains(expected),
            "expected `{expected}` for `{query}`, got: {sql}"
        );
    }
}

#[test]
fn devices_jsonb_group_sort_keeps_sub_key_casing() {
    for (sort_field, expected_key, unexpected_key) in
        [("tags.Gate", "Gate", "gate"), ("tags.gate", "gate", "Gate")]
    {
        let plan = plan_for(&format!(
            "in:devices stats:count() as total by tags.Gate,tags.gate sort:{sort_field}:asc"
        ));
        let (sql, _params) =
            devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
        let order = sql
            .split("ORDER BY ")
            .nth(1)
            .expect("grouped SQL should include ORDER BY")
            .split("\nLIMIT")
            .next()
            .expect("ORDER BY should precede LIMIT");

        assert!(
            order.contains(&format!("tags->>'{expected_key}'")),
            "sort:{sort_field} selected the wrong JSONB expression: {order}"
        );
        assert!(
            !order.contains(&format!("tags->>'{unexpected_key}'")),
            "sort:{sort_field} must not fold onto a different key: {order}"
        );
    }
}

// The grouped-stats builder emits `?`; Postgres wants `$n`. Translation always
// rewrote, execution did not -- so a *filtered* grouped query was a syntax
// error in production while these tests passed. Both paths now share the
// rewrite, and no raw `?` may survive on either.
#[test]
fn devices_grouped_stats_sql_never_leaks_a_raw_placeholder() {
    for query in [
        "in:devices vendor_name:Cisco stats:count() as total by type limit:10",
        "in:devices tags.site:ZZA stats:count() as total by tags.gate limit:100",
        "in:devices hostname:%core% stats:count() as total by is_available limit:10",
    ] {
        let plan = plan_for(query);
        let (sql, params) =
            devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
        assert_eq!(
            sql.matches('?').count(),
            0,
            "raw ? survived rewriting for `{query}`, got: {sql}"
        );
        assert!(
            sql.contains("$1"),
            "expected a rewritten $n placeholder for `{query}`, got: {sql}"
        );
        assert!(
            !params.is_empty(),
            "expected bind params for `{query}`, got none"
        );
    }
}

#[test]
fn devices_grouped_stats_apply_the_documented_limits() {
    let plan = plan_for("in:devices stats:count() as total by type");
    assert_eq!(plan.limit, 20, "grouped stats default to twenty groups");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    assert!(sql.contains("LIMIT 20"), "unexpected default limit: {sql}");

    let plan = plan_for("in:devices stats:count() as total by type limit:101");
    assert_eq!(plan.limit, 101, "grouped stats honor an explicit limit");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build grouped stats SQL");
    assert!(
        sql.contains("LIMIT 101"),
        "explicit limit was reduced: {sql}"
    );

    let plan = plan_for("in:devices stats:count() as by");
    assert_eq!(
        plan.limit, 100,
        "an ungrouped query whose alias is `by` must retain the global default"
    );
}

#[test]
fn devices_first_seen_relative_window_filters_first_seen_time() {
    let query = "in:devices first_seen:last_7d sort:first_seen:desc limit:20";
    let plan = plan_for(query);

    assert!(plan.time_range.is_none(), "first_seen must not reuse time:");
    assert!(
        plan.filters
            .iter()
            .any(|filter| filter.field == "first_seen" && matches!(filter.op, FilterOp::Eq))
    );
    assert_eq!(plan.order[0].field, "first_seen");

    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build first_seen SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("\"first_seen_time\" >= $1") && lower.contains("\"first_seen_time\" <= $2"),
        "expected first_seen_time window, got: {sql}"
    );
    assert!(
        !lower.contains("\"last_seen_time\" >=") && !lower.contains("\"last_seen_time\" <="),
        "first_seen must not filter last_seen_time, got: {sql}"
    );

    let timestamps: Vec<_> = params
        .iter()
        .filter_map(|param| match param {
            BindParam::Timestamptz(value) => Some(value.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(
        timestamps.len(),
        2,
        "expected start/end first_seen binds, got: {params:?}"
    );

    let start = chrono::DateTime::parse_from_rfc3339(timestamps[0])
        .expect("start bind should be rfc3339")
        .with_timezone(&chrono::Utc);
    let end = chrono::DateTime::parse_from_rfc3339(timestamps[1])
        .expect("end bind should be rfc3339")
        .with_timezone(&chrono::Utc);
    assert_eq!(end.signed_duration_since(start), ChronoDuration::days(7));
}

#[test]
fn devices_first_seen_time_alias_matches_first_seen() {
    let plan = plan_for("in:devices first_seen_time:last_30d");
    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("should build first_seen_time SQL");
    assert!(
        sql.to_lowercase().contains("first_seen_time"),
        "expected first_seen_time window, got: {sql}"
    );
    let timestamps = params
        .iter()
        .filter(|param| matches!(param, BindParam::Timestamptz(_)))
        .count();
    assert_eq!(
        timestamps, 2,
        "expected two first_seen binds, got: {params:?}"
    );
}

#[test]
fn devices_stats_first_seen_filters_grouped_query() {
    let plan = plan_for("in:devices first_seen:last_7d stats:count() as total by type limit:10");
    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("should build grouped first_seen SQL");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("first_seen_time >= $") && lower.contains("first_seen_time <= $"),
        "expected grouped stats first_seen window, got: {sql}"
    );
    assert!(
        params
            .iter()
            .filter(|param| matches!(param, BindParam::Timestamptz(_)))
            .count()
            >= 2,
        "expected first_seen timestamp binds, got: {params:?}"
    );
}

#[test]
fn devices_first_seen_rejects_comparison_operators() {
    let plan = plan_for("in:devices first_seen:>=last_7d");
    let err =
        devices::to_sql_and_params(&plan).expect_err("comparison ops are not first_seen windows");
    assert!(
        err.to_string().contains("first_seen"),
        "expected first_seen operator error, got: {err}"
    );
}

#[test]
fn composite_verdict_filter_compiles_to_a_correlated_exists() {
    let plan = plan_for("in:devices composite.pci-isolation:not_isolated");
    let (sql, _params) =
        devices::to_sql_and_params(&plan).expect("should build composite filter SQL");

    assert!(sql.contains("EXISTS"), "expected EXISTS, got: {sql}");
    assert!(
        sql.contains("device_composite_check_results"),
        "expected the results table, got: {sql}"
    );
    assert!(
        sql.contains("composite_checks"),
        "expected the checks table, got: {sql}"
    );
    assert!(
        sql.contains("r.device_uid = ocsf_devices.uid"),
        "expected the correlation predicate, got: {sql}"
    );
    // DeviceQuery is boxed over ocsf_devices alone; a join on the outer query
    // would change its type across the module.
    assert!(
        !sql.contains("JOIN device_composite_check_results"),
        "composite results must be correlated, not joined onto the device query: {sql}"
    );
}

#[test]
fn composite_verdict_filter_binds_slug_then_values() {
    let plan = plan_for("in:devices composite.pci-isolation:not_isolated");
    let (_sql, params) =
        devices::to_sql_and_params(&plan).expect("should build composite filter SQL");

    // apply_filter binds the slug then the value array; collect_filter_params
    // must push them in the same order. A drift here fails at query time rather
    // than at compile time, so the positions are asserted explicitly. The
    // trailing binds are the standard limit/offset.
    assert!(
        matches!(&params[0], BindParam::Text(slug) if slug == "pci-isolation"),
        "first bind must be the slug, got: {params:?}"
    );
    assert!(
        matches!(&params[1], BindParam::TextArray(values) if values == &["not_isolated"]),
        "second bind must be the value array, got: {params:?}"
    );
}

#[test]
fn composite_status_filter_targets_the_status_column() {
    let plan = plan_for("in:devices composite.pci-isolation.status:degraded");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build status filter SQL");

    assert!(sql.contains("r.status"), "expected r.status, got: {sql}");
    assert!(
        !sql.contains("r.verdict"),
        "status filter must not compare the verdict column: {sql}"
    );
}

#[test]
fn composite_verdict_filter_supports_lists() {
    let plan = plan_for("in:devices composite.pci-isolation:(not_isolated,inverted_reachability)");
    let (sql, params) = devices::to_sql_and_params(&plan).expect("should build list filter SQL");

    assert!(sql.contains("ANY("), "expected ANY(), got: {sql}");
    assert!(
        matches!(
            &params[1],
            BindParam::TextArray(values)
                if values == &["not_isolated", "inverted_reachability"]
        ),
        "a list must bind as one array, not one param per value: {params:?}"
    );
}

#[test]
fn a_negated_composite_filter_compiles_to_not_exists() {
    let plan = plan_for("in:devices !composite.pci-isolation:not_isolated");
    let (sql, _params) =
        devices::to_sql_and_params(&plan).expect("should build negated composite SQL");

    let lower = sql.to_lowercase();
    assert!(lower.contains("not"), "expected a negation, got: {sql}");
    assert!(lower.contains("exists"), "expected EXISTS, got: {sql}");
    // NOT EXISTS also matches devices with no result row for this check. That is
    // the intended reading of "does not hold that verdict" -- a device outside
    // the check's scope does not hold it either. Changing this is a behaviour
    // change, not a refactor.
}

#[test]
fn a_malformed_composite_field_is_a_query_error() {
    for query in [
        "in:devices composite.:x",
        "in:devices composite.-leading:x",
        "in:devices composite.trailing-:x",
        "in:devices composite.a.b.c:x",
    ] {
        let plan = plan_for(query);
        assert!(
            devices::to_sql_and_params(&plan).is_err(),
            "expected a query error for {query}"
        );
    }
}

#[test]
fn a_mixed_case_composite_field_is_normalized_rather_than_rejected() {
    // normalize_field_name lowercases any field outside the tags/metadata
    // namespaces, and slugs are lowercase by construction, so `composite.PCI`
    // addresses the check slugged `pci` rather than failing.
    let plan = plan_for("in:devices composite.PCI-Isolation:not_isolated");
    let (_sql, params) =
        devices::to_sql_and_params(&plan).expect("mixed case should normalize, not error");

    assert!(
        matches!(&params[0], BindParam::Text(slug) if slug == "pci-isolation"),
        "expected the slug to be lowercased, got: {params:?}"
    );
}

#[test]
fn declarative_verdict_filter_compiles_to_a_correlated_exists() {
    let plan = plan_for("in:devices declarative.edge-tls-expiry:cert_expiring_soon");
    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("should build declarative filter SQL");

    assert!(sql.contains("EXISTS"), "expected EXISTS, got: {sql}");
    assert!(
        sql.contains("declarative_check_instances"),
        "expected declarative_check_instances table, got: {sql}"
    );
    assert!(
        sql.contains("declarative_checks"),
        "expected declarative_checks table, got: {sql}"
    );
    assert!(
        sql.contains("r.device_uid = ocsf_devices.uid"),
        "expected device_uid correlation predicate, got: {sql}"
    );
    assert!(
        !sql.contains("JOIN declarative_check_instances"),
        "declarative instances must be correlated, not outer-joined: {sql}"
    );
    assert!(
        matches!(&params[0], BindParam::Text(slug) if slug == "edge-tls-expiry"),
        "first bind must be slug, got: {params:?}"
    );
    assert!(
        matches!(&params[1], BindParam::TextArray(values) if values == &["cert_expiring_soon"]),
        "second bind must be value array, got: {params:?}"
    );
}

#[test]
fn declarative_status_list_and_negated_filters_compile_cleanly() {
    let plan = plan_for("in:devices declarative.edge-tls-expiry.status:(degraded,down)");
    let (sql, params) =
        devices::to_sql_and_params(&plan).expect("should build declarative status list SQL");

    assert!(sql.contains("r.status"), "expected r.status, got: {sql}");
    assert!(
        !sql.contains("r.verdict"),
        "status filter must not compare verdict column: {sql}"
    );
    assert!(
        matches!(
            &params[1],
            BindParam::TextArray(values) if values == &["degraded", "down"]
        ),
        "expected list bind, got: {params:?}"
    );

    let neg_plan = plan_for("in:devices !declarative.edge-tls-expiry.status:healthy");
    let (neg_sql, _neg_params) =
        devices::to_sql_and_params(&neg_plan).expect("should build negated declarative SQL");
    let lower = neg_sql.to_lowercase();
    assert!(
        lower.contains("not") && lower.contains("exists"),
        "expected NOT EXISTS, got: {neg_sql}"
    );
}

#[test]
fn malformed_declarative_device_fields_fail_cleanly() {
    for query in [
        "in:devices declarative.:x",
        "in:devices declarative.-leading:x",
        "in:devices declarative.trailing-:x",
        "in:devices declarative.edge-tls-expiry.verdict:x",
    ] {
        let plan = plan_for(query);
        assert!(
            devices::to_sql_and_params(&plan).is_err(),
            "expected a query error for {query}"
        );
    }
}

#[test]
fn devices_sort_hostname_asc_orders_by_hostname_then_uid() {
    let plan = plan_for("in:devices type:\"IP Camera\" sort:hostname:asc");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("order by \"ocsf_devices\".\"hostname\" asc"),
        "expected ORDER BY hostname ASC, got: {sql}"
    );
    assert!(
        lower.contains("\"ocsf_devices\".\"uid\" asc"),
        "expected uid ASC tie-breaker after hostname sort, got: {sql}"
    );
    assert!(
        !lower.contains("coalesce(is_available"),
        "hostname sort should not add the default availability fallback, got: {sql}"
    );
}

#[test]
fn devices_sort_hostname_desc_orders_by_hostname_desc_then_uid() {
    let plan = plan_for("in:devices type:\"Router\" sort:hostname:desc");
    let (sql, _params) = devices::to_sql_and_params(&plan).expect("should build devices SQL");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("order by \"ocsf_devices\".\"hostname\" desc"),
        "expected ORDER BY hostname DESC, got: {sql}"
    );
    assert!(
        lower.contains("\"ocsf_devices\".\"uid\" asc"),
        "expected uid ASC tie-breaker after hostname desc sort, got: {sql}"
    );
}

#[test]
fn devices_boolean_attribute_filters_support_equality_negation_and_stats() {
    for field in ["is_managed", "is_compliant", "is_trusted"] {
        for (query, expected_bool) in [
            (format!("in:devices {field}:true limit:20"), true),
            (format!("in:devices {field}:false limit:20"), false),
        ] {
            let plan = plan_for(&query);
            let (sql, params) =
                devices::to_sql_and_params(&plan).unwrap_or_else(|err| panic!("{query}: {err}"));
            let lower = sql.to_lowercase();
            assert!(
                lower.contains(&format!("\"ocsf_devices\".\"{field}\" = $1")),
                "expected {field} equality predicate for '{query}', got: {sql}"
            );
            assert!(
                matches!(params.first(), Some(crate::query::BindParam::Bool(v)) if *v == expected_bool),
                "expected Bool({expected_bool}) bind param for '{query}', got: {params:?}"
            );
        }

        let negated_query = format!("in:devices !{field}:true limit:20");
        let negated_plan = plan_for(&negated_query);
        let (negated_sql, negated_params) = devices::to_sql_and_params(&negated_plan)
            .unwrap_or_else(|err| panic!("{negated_query}: {err}"));
        let negated_lower = negated_sql.to_lowercase();
        assert!(
            negated_lower.contains(&format!(
                "(\"ocsf_devices\".\"{field}\" is null) or (\"ocsf_devices\".\"{field}\" != $1)"
            )),
            "expected NULL-safe negated predicate for '{negated_query}', got: {negated_sql}"
        );
        assert!(
            matches!(
                negated_params.first(),
                Some(crate::query::BindParam::Bool(true))
            ),
            "expected Bool(true) bind param for '{negated_query}', got: {negated_params:?}"
        );

        let count_query = format!(r#"in:devices {field}:true stats:"count() as total" limit:1"#);
        let count_plan = plan_for(&count_query);
        let (count_sql, count_params) = devices::to_sql_and_params(&count_plan)
            .unwrap_or_else(|err| panic!("{count_query}: {err}"));
        assert!(
            count_sql
                .to_lowercase()
                .contains(&format!("\"ocsf_devices\".\"{field}\" = $1")),
            "expected {field} predicate in ungrouped stats SQL, got: {count_sql}"
        );
        assert!(
            matches!(
                count_params.first(),
                Some(crate::query::BindParam::Bool(true))
            ),
            "expected Bool(true) bind param for '{count_query}', got: {count_params:?}"
        );

        let grouped_query = format!(r#"in:devices !{field}:true stats:"count() as count by type""#);
        let grouped_plan = plan_for(&grouped_query);
        let (grouped_sql, grouped_params) = devices::to_sql_and_params(&grouped_plan)
            .unwrap_or_else(|err| panic!("{grouped_query}: {err}"));
        assert!(
            grouped_sql
                .to_lowercase()
                .contains(&format!("({field} is null or {field} <> $1)")),
            "expected NULL-safe negated predicate in grouped stats SQL, got: {grouped_sql}"
        );
        assert_eq!(
            grouped_params.len(),
            1,
            "expected one bind param for '{grouped_query}', got: {grouped_params:?}"
        );
        assert!(
            matches!(
                grouped_params.first(),
                Some(crate::query::BindParam::Bool(true))
            ),
            "expected Bool(true) bind param for '{grouped_query}', got: {grouped_params:?}"
        );
    }
}

#[test]
fn devices_boolean_attribute_filters_combine_with_other_filters_and_negation() {
    let query = "in:devices is_managed:true !is_compliant:true is_trusted:false limit:20";
    let plan = plan_for(query);
    let (sql, params) =
        devices::to_sql_and_params(&plan).unwrap_or_else(|err| panic!("{query}: {err}"));
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("\"ocsf_devices\".\"is_managed\" = $1"),
        "expected is_managed = $1, got: {sql}"
    );
    assert!(
        lower.contains(
            "(\"ocsf_devices\".\"is_compliant\" is null) or (\"ocsf_devices\".\"is_compliant\" != $2)"
        ),
        "expected NULL-safe negated is_compliant != $2, got: {sql}"
    );
    assert!(
        lower.contains("\"ocsf_devices\".\"is_trusted\" = $3"),
        "expected is_trusted = $3, got: {sql}"
    );
    assert!(
        matches!(
            params.as_slice(),
            [
                crate::query::BindParam::Bool(true),
                crate::query::BindParam::Bool(true),
                crate::query::BindParam::Bool(false),
                ..
            ]
        ),
        "expected [Bool(true), Bool(true), Bool(false), ...], got: {params:?}"
    );

    let grouped = r#"in:devices hostname:%edge% !is_managed:true is_trusted:false stats:"count() as count by type""#;
    let grouped_plan = plan_for(grouped);
    let (grouped_sql, grouped_params) =
        devices::to_sql_and_params(&grouped_plan).unwrap_or_else(|err| panic!("{grouped}: {err}"));
    let grouped_lower = grouped_sql.to_lowercase();
    assert!(
        grouped_lower.contains("(is_managed is null or is_managed <> $2)"),
        "expected placeholder $2 for negated is_managed in grouped stats, got: {grouped_sql}"
    );
    assert!(
        grouped_lower.contains("is_trusted = $3"),
        "expected placeholder $3 for is_trusted in grouped stats, got: {grouped_sql}"
    );
    assert!(
        matches!(
            grouped_params.as_slice(),
            [
                crate::query::BindParam::Text(host),
                crate::query::BindParam::Bool(true),
                crate::query::BindParam::Bool(false),
            ] if host == "%edge%"
        ),
        "expected [Text(%edge%), Bool(true), Bool(false)], got: {grouped_params:?}"
    );
}

#[test]
fn devices_boolean_attribute_filters_reject_invalid_ops_and_values() {
    for field in ["is_managed", "is_compliant", "is_trusted"] {
        for query in [
            format!("in:devices {field}:(true,false)"),
            format!("in:devices {field}:>true"),
            format!("in:devices {field}:%true%"),
            format!("in:devices !{field}:%true%"),
            format!("in:devices {field}:maybe"),
            format!(r#"in:devices {field}:>true stats:"count() as count by type""#),
            format!(r#"in:devices {field}:%true% stats:"count() as count by type""#),
            format!(r#"in:devices {field}:maybe stats:"count() as count by type""#),
        ] {
            let plan = plan_for(&query);
            assert!(
                devices::to_sql_and_params(&plan).is_err(),
                "expected invalid filter error for '{query}'"
            );
        }
    }
}

#[test]
fn devices_dpi_protocol_filter_handles_scalar_dotted_list_and_negation() {
    let single = plan_for("in:devices dpi_protocol:TLS");
    let (sql, params) = devices::to_sql_and_params(&single).expect("dpi_protocol scalar SQL");
    assert!(
        sql.contains("jsonb_exists_any(CASE WHEN jsonb_typeof(metadata -> 'dpi') = 'object'"),
        "expected nested metadata.dpi existence check, got: {sql}"
    );
    assert!(
        sql.contains("dpi.' || p.proto || '.last_observed_at")
            && sql.contains("dpi.' || p.proto || '.count"),
        "expected flat dpi key fallback, got: {sql}"
    );
    assert!(
        matches!(
            params.as_slice(),
            [
                BindParam::TextArray(a),
                BindParam::TextArray(b),
                ..
            ] if a == &vec!["tls".to_string()] && b == &vec!["tls".to_string()]
        ),
        "expected normalized lowercase text arrays, got: {params:?}"
    );

    let list = plan_for("in:devices dpi_protocol:(modbus_tcp,GNMI.Candidate)");
    let (list_sql, list_params) = devices::to_sql_and_params(&list).expect("dpi_protocol list SQL");
    assert!(!list_sql.starts_with("NOT "));
    assert!(
        matches!(
            list_params.as_slice(),
            [BindParam::TextArray(a), BindParam::TextArray(b), ..]
                if a == &vec!["modbus_tcp".to_string(), "gnmi.candidate".to_string()]
                    && b == a
        ),
        "expected dotted protocol preserved and lowercased, got: {list_params:?}"
    );

    let negated = plan_for("in:devices !dpi_protocol:tls");
    let (neg_sql, _neg_params) =
        devices::to_sql_and_params(&negated).expect("negated dpi_protocol SQL");
    assert!(
        neg_sql.contains("NOT (jsonb_exists_any("),
        "expected NULL-safe NOT wrapper, got: {neg_sql}"
    );

    let negated_list = plan_for("in:devices !dpi_protocol:(modbus_tcp,gnmi.candidate)");
    let (neg_list_sql, _neg_list_params) =
        devices::to_sql_and_params(&negated_list).expect("negated list dpi_protocol SQL");
    assert!(
        neg_list_sql.contains("NOT (jsonb_exists_any("),
        "expected NULL-safe NOT wrapper for NOT IN, got: {neg_list_sql}"
    );

    let grouped = plan_for(
        r#"in:devices dpi_protocol:(tls,gnmi.candidate) stats:"count() as count by classification_source""#,
    );
    let (grouped_sql, grouped_params) =
        devices::to_sql_and_params(&grouped).expect("grouped stats dpi_protocol SQL");
    assert!(
        grouped_sql.contains("jsonb_exists_any(")
            && !grouped_sql.contains(" ? ")
            && !grouped_sql.contains(" ?| "),
        "grouped stats must avoid bare ? operators, got: {grouped_sql}"
    );
    assert!(
        grouped_sql.contains("$1") && grouped_sql.contains("$2"),
        "expected rewritten placeholders $1/$2, got: {grouped_sql}"
    );
    assert_eq!(grouped_params.len(), 2, "got: {grouped_params:?}");

    for invalid in [
        "in:devices dpi_protocol:%tls%",
        "in:devices dpi_protocol:>tls",
        r#"in:devices dpi_protocol:"""#,
    ] {
        let plan = plan_for(invalid);
        assert!(
            devices::to_sql_and_params(&plan).is_err(),
            "expected error for invalid query '{invalid}'"
        );
    }
}

#[test]
fn devices_ja4_ja4s_and_classification_source_filters_support_exact_like_list_and_negation() {
    let ja4_val = "t13d0000h2_000000000001_000000000002";
    let ja4s_val = "t130200_0001_000000000003";

    let plan = plan_for(&format!(
        "in:devices ja4:{ja4_val} !ja4s:{ja4s_val} classification_source:(passive,snmp)"
    ));
    let (sql, params) = devices::to_sql_and_params(&plan).expect("passive scalar filters SQL");
    assert!(
        sql.contains("metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4'")
            && sql.contains("metadata ->> 'passive_fingerprint.tls.ja4'"),
        "expected nested + flat ja4 lookup, got: {sql}"
    );
    assert!(
        sql.contains("metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4s'")
            && sql.contains("IS NULL OR lower("),
        "expected NULL-safe negated ja4s lookup, got: {sql}"
    );
    assert!(
        sql.contains("metadata ->> 'classification_source'")
            && sql.contains("metadata -> 'passive_classification' ->> 'source'"),
        "expected classification_source lookup with fallback, got: {sql}"
    );
    assert!(
        matches!(
            params.as_slice(),
            [
                BindParam::Text(j4),
                BindParam::Text(j4s),
                BindParam::TextArray(sources),
                ..
            ] if j4 == ja4_val
                && j4s == ja4s_val
                && sources == &vec!["passive".to_string(), "snmp".to_string()]
        ),
        "unexpected params: {params:?}"
    );

    let wildcard = plan_for("in:devices ja4:% ja4s:% classification_source:snmp%");
    let (wild_sql, wild_params) = devices::to_sql_and_params(&wildcard).expect("wildcard SQL");
    assert!(
        wild_sql.contains("ILIKE $1")
            && wild_sql.contains("ILIKE $2")
            && wild_sql.contains("ILIKE $3"),
        "expected implicit LIKE promotion for ja4/ja4s/classification_source, got: {wild_sql}"
    );
    assert!(
        matches!(
            wild_params.as_slice(),
            [
                BindParam::Text(a),
                BindParam::Text(b),
                BindParam::Text(c),
                ..
            ] if a == "%" && b == "%" && c == "snmp%"
        ),
        "unexpected wildcard params: {wild_params:?}"
    );
}

#[test]
fn devices_hassh_and_passive_os_filters_check_all_candidate_paths() {
    let hassh_val = "0123456789abcdef0123456789abcdef";
    let plan = plan_for(&format!(
        "in:devices hassh:{hassh_val} passive_os:%Embedded%"
    ));
    let (sql, params) = devices::to_sql_and_params(&plan).expect("hassh + passive_os SQL");
    for needle in [
        "metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh'",
        "metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh_server'",
        "metadata ->> 'passive_fingerprint.ssh.hassh'",
        "os -> 'passive_fingerprint' ->> 'family'",
        "os -> 'passive_fingerprint' ->> 'name'",
        "metadata -> 'passive_fingerprint' -> 'os' ->> 'family'",
        "metadata -> 'passive_fingerprint' -> 'os' ->> 'name'",
        "metadata -> 'passive_fingerprint' -> 'tcp' ->> 'os_family'",
        "metadata -> 'passive_fingerprint' -> 'tcp' ->> 'os_name'",
        "metadata ->> 'passive_fingerprint.os.family'",
        "metadata ->> 'passive_fingerprint.tcp.os_family'",
    ] {
        assert!(
            sql.contains(needle),
            "missing candidate path {needle}: {sql}"
        );
    }
    assert!(
        matches!(
            params.as_slice(),
            [BindParam::Text(h), BindParam::Text(os), ..]
                if h == hassh_val && os == "%Embedded%"
        ),
        "unexpected params: {params:?}"
    );

    let negated = plan_for(&format!(
        "in:devices !hassh:({hassh_val}) !passive_os:Linux"
    ));
    let (neg_sql, neg_params) =
        devices::to_sql_and_params(&negated).expect("negated hassh/passive_os SQL");
    assert_eq!(
        neg_sql.matches("NOT EXISTS (SELECT 1 FROM unnest(").count(),
        2,
        "expected NULL-safe NOT EXISTS for both hassh and passive_os, got: {neg_sql}"
    );
    assert!(
        matches!(
            neg_params.as_slice(),
            [BindParam::TextArray(hs), BindParam::Text(os), ..]
                if hs == &vec![hassh_val.to_string()] && os == "Linux"
        ),
        "unexpected negated params: {neg_params:?}"
    );
}

#[test]
fn devices_unclassified_filter_is_null_safe_and_binds_nothing() {
    let want_true = plan_for("in:devices unclassified:true");
    let (true_sql, _) = devices::to_sql_and_params(&want_true).expect("unclassified:true SQL");
    assert!(
        true_sql.contains("COALESCE(type_id, 0) = 0")
            && true_sql.contains("type IS NULL")
            && true_sql.contains("trim(type) = ''")
            && true_sql.contains("lower(trim(type)) = 'unknown'"),
        "expected unclassified predicate, got: {true_sql}"
    );
    assert!(
        !true_sql.contains("NOT (COALESCE(type_id, 0) = 0"),
        "unclassified:true must not negate, got: {true_sql}"
    );

    let want_false = plan_for("in:devices unclassified:false");
    let (false_sql, _) = devices::to_sql_and_params(&want_false).expect("unclassified:false SQL");
    let bang_true = plan_for("in:devices !unclassified:true");
    let (bang_sql, _) = devices::to_sql_and_params(&bang_true).expect("!unclassified:true SQL");
    assert!(
        false_sql.contains("NOT (COALESCE(type_id, 0) = 0"),
        "expected negated predicate for unclassified:false, got: {false_sql}"
    );
    assert!(
        bang_sql.contains("NOT (COALESCE(type_id, 0) = 0"),
        "expected negated predicate for !unclassified:true, got: {bang_sql}"
    );

    let grouped =
        plan_for(r#"in:devices unclassified:true stats:"count() as count by confidence_tier""#);
    let (grouped_sql, grouped_params) =
        devices::to_sql_and_params(&grouped).expect("grouped stats unclassified SQL");
    assert!(
        grouped_sql.contains("COALESCE(type_id, 0) = 0"),
        "expected unclassified predicate in grouped stats, got: {grouped_sql}"
    );
    assert!(
        grouped_params.is_empty(),
        "unclassified must bind zero params, got: {grouped_params:?}"
    );

    for invalid in [
        "in:devices unclassified:maybe",
        "in:devices unclassified:(true,false)",
        "in:devices unclassified:>true",
    ] {
        assert!(
            devices::to_sql_and_params(&plan_for(invalid)).is_err(),
            "expected error for '{invalid}'"
        );
    }
}

#[test]
fn devices_stats_group_by_passive_visibility_dimensions_bucket_unknown() {
    for (field, expected_fragment) in [
        (
            "classification_source",
            "metadata->>'classification_source'",
        ),
        ("passive_os_family", "os->'passive_fingerprint'->>'family'"),
        ("ja4", "metadata->'passive_fingerprint'->'tls'->>'ja4'"),
        ("hassh", "metadata->'passive_fingerprint'->'ssh'->>'hassh'"),
        (
            "confidence_tier",
            "metadata->'classification_chain'->>'confidence_tier'",
        ),
    ] {
        let query = format!(r#"in:devices stats:"count() as count by {field}" limit:10"#);
        let plan = plan_for(&query);
        let (sql, params) =
            devices::to_sql_and_params(&plan).unwrap_or_else(|err| panic!("{query}: {err}"));
        assert!(
            sql.contains(expected_fragment)
                && sql.contains("'Unknown'")
                && sql.contains(&format!("'{field}'")),
            "expected Unknown-bucketed grouping for {field}, got: {sql}"
        );
        assert!(
            params.is_empty(),
            "unexpected params for {query}: {params:?}"
        );
    }
}
