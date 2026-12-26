//! Focused unit tests for the Devices scale page and large-installation SRQL additions.
//! All fixtures are 100% synthetic.

use super::*;
use crate::config::{TraceLayout, TraceSummaryRead};

fn translate_pg(query: &str) -> TranslateResponse {
    translate_request(&test_config(), request_for(query))
        .unwrap_or_else(|err| panic!("{query} must compile on CNPG: {err}"))
}

fn translate_sr(query: &str) -> TranslateResponse {
    let config = AppConfig {
        trace_summary_read: Some(TraceSummaryRead {
            horizon_seconds: 4 * 3600,
            layout: TraceLayout::Partitioned,
        }),
        ..test_config()
    };
    let request = QueryRequest {
        mode: Some("starrocks".into()),
        ..request_for(query)
    };
    translate_request(&config, request)
        .unwrap_or_else(|err| panic!("{query} must compile on StarRocks: {err}"))
}

#[test]
fn devices_grouped_stats_support_cidr_vendor_alias_network_and_availability_bucket() {
    let res = translate_pg(
        r#"in:devices ip:"192.0.2.0/24" vendor:"Acme" stats:"count() as n by network,availability_changed_at""#,
    );
    assert!(!res.sql.contains("pg_input_is_valid"), "{}", res.sql);
    assert!(res.sql.contains("split_part(ip, ',', 1)"), "{}", res.sql);
    assert!(res.sql.contains("~ '\\A"), "{}", res.sql);
    assert!(
        res.sql.contains("1[0-9]{2}|[1-9][0-9]|[0-9]"),
        "embedded IPv4 in IPv6 regex must reject leading zeros: {}",
        res.sql
    );
    assert!(res.sql.contains("<<= $1::text::cidr"), "{}", res.sql);
    assert!(res.sql.contains("vendor_name = $2"), "{}", res.sql);
    assert!(res.sql.contains("network(set_masklen("), "{}", res.sql);
    assert!(res.sql.contains("24)))"), "{}", res.sql);
    assert!(res.sql.contains("64)))"), "{}", res.sql);
    assert!(
        res.sql
            .contains("date_bin('5 minutes'::interval, availability_changed_at AT TIME ZONE 'UTC'"),
        "{}",
        res.sql
    );
    assert_eq!(max_dollar_placeholder(&res.sql), res.params.len());
}

#[test]
fn devices_support_availability_changed_at_last_seen_name_and_missing_vendor() {
    let res = translate_pg(
        r#"in:devices availability_changed_at:>=2026-01-10T00:00:00Z last_seen:last_24h name:%edge% vendor_name:"" sort:name:asc,availability_changed_at:desc"#,
    );
    assert!(
        res.sql.contains("::timestamptz AT TIME ZONE 'UTC'"),
        "{}",
        res.sql
    );
    assert!(res.sql.contains("\"last_seen_time\" >="), "{}", res.sql);
    assert!(res.sql.contains("\"name\" ILIKE"), "{}", res.sql);
    assert!(
        res.sql
            .contains("(vendor_name IS NULL OR trim(vendor_name) = '')"),
        "{}",
        res.sql
    );
    assert!(
        res.sql
            .contains("\"ocsf_devices\".\"availability_changed_at\" DESC NULLS LAST"),
        "{}",
        res.sql
    );
    assert_eq!(max_dollar_placeholder(&res.sql), res.params.len());

    let not_missing = translate_pg(r#"in:devices !vendor:"""#);
    assert!(
        not_missing
            .sql
            .contains("(vendor_name IS NOT NULL AND trim(vendor_name) <> '')"),
        "{}",
        not_missing.sql
    );
    assert_eq!(
        max_dollar_placeholder(&not_missing.sql),
        not_missing.params.len()
    );

    let grouped_missing = translate_pg(r#"in:devices vendor_name:"" stats:"count() as n by type""#);
    assert!(
        grouped_missing
            .sql
            .contains("(vendor_name IS NULL OR trim(vendor_name) = '')"),
        "{}",
        grouped_missing.sql
    );
    assert_eq!(
        max_dollar_placeholder(&grouped_missing.sql),
        grouped_missing.params.len()
    );
}

#[test]
fn bmp_peer_sessions_support_filters_sorts_and_grouping() {
    for alias in ["bmp_peer_sessions", "bgp_peers"] {
        let res = translate_pg(&format!(
            "in:{alias} confidence:live state:down router_ip:192.0.2.1 peer_ip:203.0.113.1 peer_asn:64512 device_uid:sr:dev-1 unknown_or_down_since:>=2026-01-10T00:00:00Z last_transition_at:last_24h sort:last_transition_at:desc"
        ));
        assert!(
            res.sql.contains("FROM platform.bmp_peer_sessions"),
            "{}",
            res.sql
        );
        assert!(
            res.sql.contains("AT TIME ZONE 'UTC' AS last_transition_at"),
            "{}",
            res.sql
        );
        assert!(
            res.sql
                .contains("unknown_or_down_since >= ($7::timestamptz AT TIME ZONE 'UTC')"),
            "{}",
            res.sql
        );
        assert_eq!(max_dollar_placeholder(&res.sql), res.params.len());
    }

    let stats = translate_pg(
        r#"in:bmp_peer_sessions stats:"count() as peers by confidence,state,router_ip" limit:20"#,
    );
    assert!(
        stats.sql.contains("GROUP BY confidence, state, router_ip"),
        "{}",
        stats.sql
    );
    assert_eq!(max_dollar_placeholder(&stats.sql), stats.params.len());
}

#[test]
fn anomaly_episodes_support_count_and_distinct_device_stats() {
    let res = translate_pg(
        r#"in:anomaly_episodes stats:"count() as total, count(distinct device_uid) as devices by device_uid,severity_id,peak_severity_id,metric_class,status""#,
    );
    assert!(
        res.sql
            .contains("COUNT(DISTINCT device_uid)::bigint AS \"devices\""),
        "{}",
        res.sql
    );
    assert!(
        res.sql
            .contains("GROUP BY device_uid, severity_id, peak_severity_id, metric_class, status"),
        "{}",
        res.sql
    );
    assert_eq!(max_dollar_placeholder(&res.sql), res.params.len());

    let mut no_window_plan = plan_for(r#"in:anomaly_episodes stats:"count() as total""#);
    no_window_plan.time_range = None;
    let (ungrouped_sql, ungrouped_params) =
        anomalies::to_sql_and_params(&no_window_plan).expect("ungrouped anomaly stats");
    assert!(!ungrouped_sql.contains("WHERE "), "{ungrouped_sql}");
    assert_eq!(
        max_dollar_placeholder(&ungrouped_sql),
        ungrouped_params.len()
    );
    assert!(
        translate_request(
            &test_config(),
            request_for(r#"in:anomaly_transitions stats:"count() as total""#),
        )
        .is_err()
    );
}

#[test]
fn trace_summaries_grouped_sort_matches_group_field_case_insensitively() {
    let query = r#"in:otel_trace_summaries time:last_1h stats:"count() as total by root_service_name" sort:ROOT_SERVICE_NAME:asc limit:10"#;
    let pg = translate_pg(query);
    assert!(pg.sql.contains("ORDER BY root_service_name ASC NULLS LAST"), "{}", pg.sql);
    let sr = translate_sr(query);
    assert!(sr.sql.contains("ORDER BY `root_service_name` ASC NULLS LAST"), "{}", sr.sql);
}

#[test]
fn anomaly_episodes_quote_reserved_word_stats_alias() {
    let res = translate_pg(r#"in:anomaly_episodes stats:"count() as order by status""#);
    assert!(res.sql.contains("::bigint AS \"order\""), "{}", res.sql);
    assert!(!res.sql.contains("::bigint AS order"), "{}", res.sql);
}

#[test]
fn devices_grouped_stats_sort_nullable_group_column_nulls_last() {
    let res = translate_pg(
        r#"in:devices stats:"count() as n by availability_changed_at" sort:availability_changed_at:desc"#,
    );
    assert!(res.sql.contains("DESC NULLS LAST"), "{}", res.sql);

    let by_count = translate_pg(
        r#"in:devices stats:"count() as n by availability_changed_at" sort:n:desc"#,
    );
    assert!(by_count.sql.contains("COUNT(*) DESC"), "{}", by_count.sql);
    assert!(!by_count.sql.contains("COUNT(*) DESC NULLS LAST"), "{}", by_count.sql);
}

#[test]
fn vulnerability_assessments_support_distinct_and_package_groups() {
    let res = translate_pg(
        r#"in:endpoint_vulnerability_assessments stats:"count() as rows, count(distinct cve_id) as cves, count(distinct device_uid) as devices by package_name,fixed_version""#,
    );
    for fragment in [
        "COUNT(DISTINCT a.cve_id)::bigint",
        "COUNT(DISTINCT a.device_uid)::bigint",
        "GROUP BY a.package_name, a.fixed_version",
    ] {
        assert!(
            res.sql.contains(fragment),
            "missing {fragment}: {}",
            res.sql
        );
    }
    assert_eq!(max_dollar_placeholder(&res.sql), res.params.len());
}

#[test]
fn events_support_grouped_count_by_severity_log_name_and_device() {
    let res = translate_pg(
        r#"in:events time:last_1h severity_id:4 stats:"count() as n by severity_id,log_name,device" limit:15"#,
    );
    assert!(
        res.sql.contains("GROUP BY src.severity_id, src.log_name,"),
        "{}",
        res.sql
    );
    assert!(res.sql.contains("service_radar,device_uid"), "{}", res.sql);
    assert!(res.sql.contains("LIMIT 15 OFFSET 0"), "{}", res.sql);
    assert_eq!(max_dollar_placeholder(&res.sql), res.params.len());
}

#[test]
fn events_grouped_count_by_device_compiles_on_starrocks() {
    for group in ["device", "device_uid"] {
        let res = translate_sr(&format!(
            r#"in:events time:last_24h stats:"count() as events by severity_id,log_name,{group}" limit:500"#
        ));
        assert!(
            res.sql.contains(r#"get_json_string(device, '$."uid"')"#),
            "{}",
            res.sql
        );
        assert!(
            res.sql
                .contains(r#"get_json_string(metadata, '$."service_radar"."device_uid"')"#),
            "{}",
            res.sql
        );
        assert!(res.sql.contains("AS device"), "{}", res.sql);
    }
}

#[test]
fn events_grouped_stats_fields_are_case_insensitive_on_both_backends() {
    let by_upper = r#"in:events time:last_24h stats:"count() as events by SEVERITY_ID" limit:10"#;
    translate_pg(by_upper);
    let sr = translate_sr(by_upper);
    assert!(sr.sql.contains("AS severity_id"), "{}", sr.sql);

    let sort_upper = r#"in:events time:last_24h stats:"count() as events by severity_id" sort:SEVERITY_ID:desc limit:10"#;
    translate_pg(sort_upper);
    let sr = translate_sr(sort_upper);
    assert!(
        sr.sql.contains("ORDER BY severity_id DESC NULLS LAST"),
        "{}",
        sr.sql
    );

    let sort_alias = r#"in:events time:last_24h stats:"count() as events by severity_id" sort:EVENTS:desc limit:10"#;
    translate_pg(sort_alias);
    let sr = translate_sr(sort_alias);
    assert!(sr.sql.contains("ORDER BY events DESC"), "{}", sr.sql);
}

#[test]
fn events_grouped_device_sort_and_default_order_match_cnpg() {
    for sort in ["device", "device_uid", "DEVICE"] {
        let query = format!(
            r#"in:events time:last_24h stats:"count() as events by severity_id,device_uid" sort:{sort}:desc limit:500"#
        );
        let pg = translate_pg(&query);
        assert!(
            pg.sql.contains(
                "ORDER BY COALESCE(NULLIF(src.device->>'uid', ''), NULLIF(src.metadata #>> '{service_radar,device_uid}', ''), 'Unknown') DESC NULLS LAST, src.severity_id ASC NULLS LAST"
            ),
            "{}",
            pg.sql
        );
        let sr = translate_sr(&query);
        assert!(
            sr.sql
                .contains("ORDER BY device DESC NULLS LAST, severity_id ASC NULLS LAST LIMIT"),
            "{}",
            sr.sql
        );
    }

    let duplicate = translate_sr(
        r#"in:events time:last_24h stats:"count() as events by DEVICE,device_uid" limit:500"#,
    );
    assert_eq!(
        duplicate.sql.matches("AS device").count(),
        1,
        "{}",
        duplicate.sql
    );

    let query = r#"in:events time:last_24h stats:"count() as events by severity_id,device" limit:500"#;
    let sr = translate_sr(query);
    assert!(
        sr.sql.contains(
            "ORDER BY events DESC, severity_id ASC NULLS LAST, device ASC NULLS LAST LIMIT"
        ),
        "{}",
        sr.sql
    );
    let pg = translate_pg(query);
    assert!(
        pg.sql
            .contains("ORDER BY COUNT(*) DESC, src.severity_id ASC NULLS LAST"),
        "{}",
        pg.sql
    );
}

#[test]
fn grouped_stats_sort_on_group_column_puts_nulls_last_on_both_backends() {
    let pg = translate_pg(
        r#"in:events time:last_24h stats:"count() as events by severity_id" sort:severity_id:desc"#,
    );
    assert!(
        pg.sql.contains("ORDER BY src.severity_id DESC NULLS LAST"),
        "{}",
        pg.sql
    );

    let query = r#"in:otel_trace_summaries time:last_1h stats:"count() as total by root_service_name" sort:root_service_name:desc limit:10"#;
    assert!(
        translate_pg(query)
            .sql
            .contains("ORDER BY root_service_name DESC NULLS LAST"),
    );
    assert!(
        translate_sr(query)
            .sql
            .contains("ORDER BY `root_service_name` DESC NULLS LAST"),
    );

    let by_count = translate_pg(
        r#"in:events time:last_24h stats:"count() as events by severity_id" sort:events:desc"#,
    );
    assert!(
        by_count
            .sql
            .contains("ORDER BY COUNT(*) DESC, src.severity_id ASC NULLS LAST"),
        "{}",
        by_count.sql
    );
}

#[test]
fn events_ungrouped_count_accepts_a_custom_alias_on_cnpg() {
    for query in [
        r#"in:events time:last_24h stats:"count() as events""#,
        r#"in:events time:last_24h stats:"count(*) as Matching_Events""#,
    ] {
        let res = translate_pg(query);
        assert!(
            res.sql.to_ascii_lowercase().contains("count(*)"),
            "{}",
            res.sql
        );
    }
    for query in [
        r#"in:events time:last_24h stats:"count() as ""#,
        r#"in:events time:last_24h stats:"count() as bad-alias""#,
        r#"in:events time:last_24h stats:"sum(severity_id) as total""#,
    ] {
        assert!(
            translate_request(&test_config(), request_for(query)).is_err(),
            "{query}"
        );
    }
}

#[test]
fn trace_summaries_support_group_by_percentiles_and_min_count_on_both_backends() {
    let query = r#"in:otel_trace_summaries time:last_1h min_count:5 stats:"count() as total, p95(duration_ms) as p95_ms, p99(duration_ms) as p99_ms by root_service_name,root_span_name" sort:p95_ms:desc limit:10"#;
    let pg = translate_pg(query);
    for fragment in [
        "percentile_cont(0.95) WITHIN GROUP (ORDER BY duration_ms)",
        "percentile_cont(0.99) WITHIN GROUP (ORDER BY duration_ms)",
        "GROUP BY root_service_name, root_span_name",
        "HAVING COUNT(*) >= $3",
        "LIMIT $4 OFFSET $5",
    ] {
        assert!(pg.sql.contains(fragment), "missing {fragment}: {}", pg.sql);
    }
    assert_eq!(max_dollar_placeholder(&pg.sql), pg.params.len());

    let sr = translate_sr(query);
    for fragment in [
        "percentile_cont(`duration_ms`, 0.95)",
        "percentile_cont(`duration_ms`, 0.99)",
        "GROUP BY `root_service_name`, `root_span_name`",
        "HAVING COUNT(*) >= 5",
        "ORDER BY `p95_ms` DESC NULLS FIRST",
        "LIMIT 10 OFFSET 0",
    ] {
        assert!(sr.sql.contains(fragment), "missing {fragment}: {}", sr.sql);
    }

    assert!(
        translate_request(
            &test_config(),
            request_for("in:otel_trace_summaries min_count:5 limit:10"),
        )
        .is_err()
    );
    assert!(
        translate_request(
            &test_config(),
            request_for(r#"in:otel_trace_summaries stats:"p95(span_count) as p95_s""#),
        )
        .is_err()
    );
}

#[test]
fn agents_support_only_status_grouping() {
    let agents = translate_pg(r#"in:agents stats:"count() as n by status""#);
    assert!(agents.sql.contains("GROUP BY src.status"), "{}", agents.sql);
    assert!(agents.sql.contains("superseded_at"), "{}", agents.sql);
    assert!(
        translate_request(
            &test_config(),
            request_for(r#"in:agents stats:"count() as n by vendor_name""#),
        )
        .is_err()
    );
}

#[test]
fn grouped_stats_honor_explicit_sort_by_aggregate_or_group_key() {
    let by_cves = translate_pg(
        r#"in:endpoint_vulnerability_assessments stats:"count() as rows, count(distinct cve_id) as cves by package_name" sort:cves:desc"#,
    );
    assert!(
        by_cves
            .sql
            .contains("ORDER BY COUNT(DISTINCT a.cve_id) DESC, a.package_name ASC NULLS LAST"),
        "{}",
        by_cves.sql
    );

    let by_status = translate_pg(
        r#"in:anomaly_episodes stats:"count() as total by status,severity_id" sort:status:asc"#,
    );
    assert!(
        by_status
            .sql
            .contains("ORDER BY status ASC NULLS LAST, severity_id ASC NULLS LAST LIMIT"),
        "{}",
        by_status.sql
    );

    let unknown_sort = translate_pg(
        r#"in:anomaly_episodes stats:"count() as total by status" sort:opened_at:desc"#,
    );
    assert!(
        unknown_sort
            .sql
            .contains("ORDER BY COUNT(*) DESC, status ASC NULLS LAST LIMIT"),
        "{}",
        unknown_sort.sql
    );
}

#[test]
fn grouped_stats_reject_duplicate_or_colliding_result_columns() {
    for query in [
        r#"in:anomaly_episodes stats:"count() as status by status""#,
        r#"in:endpoint_vulnerability_assessments stats:"count() as n, count(distinct cve_id) as n by package_name""#,
        r#"in:bmp_peer_sessions stats:"count() as state by state""#,
        r#"in:otel_trace_summaries time:last_1h stats:"count() as root_service_name by root_service_name""#,
        r#"in:otel_trace_summaries time:last_1h stats:"count() as n, p95(duration_ms) as n""#,
        r#"in:interfaces stats:"count() as device_id by device_id""#,
    ] {
        let result = translate_request(&test_config(), request_for(query));
        assert!(
            matches!(result, Err(crate::error::ServiceError::InvalidRequest(_))),
            "{query} must be rejected as an invalid request, got {result:?}"
        );
    }
}

#[test]
fn stats_parsers_reject_non_ascii_case_folding_input_without_panicking() {
    for query in [
        "in:interfaces stats:\"\u{130}\u{130}\u{130} count() as n\"",
        "in:otel_trace_summaries time:last_1h stats:\"\u{130}\u{130}\u{130} count() as n\"",
        "in:interfaces stats:\"\u{130}\u{130}\u{130}\u{130}\u{130} count() as n by device_id\"",
        "in:events time:last_1h stats:\"\u{130}\u{130}\u{130}\u{130}\u{130} count() as n by severity_id\"",
        "in:anomaly_episodes stats:\"\u{130}\u{130}\u{130}\u{130}\u{130} count() as n by status\"",
        "in:otel_trace_summaries time:last_1h stats:\"\u{130}\u{130}\u{130}\u{130}\u{130} count() as n by service_name\"",
    ] {
        let result = translate_request(&test_config(), request_for(query));
        assert!(
            matches!(result, Err(crate::error::ServiceError::InvalidRequest(_))),
            "{query} must be rejected as an invalid request, got {result:?}"
        );
    }
}
