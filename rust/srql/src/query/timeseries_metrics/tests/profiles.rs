use super::super::{
    MetricScope, build_profile_hour_of_week_peak_query, build_profile_hour_of_week_query,
    interface_profile::build_interface_profile_hour_of_week_query, parse_stats_spec,
    should_route_stats_to_cagg,
};
use crate::{
    parser::{Entity, Filter, FilterOp, FilterValue, OrderClause, OrderDirection},
    query::QueryPlan,
    time::TimeRange,
};
use chrono::{Duration as ChronoDuration, TimeZone, Utc};

#[test]
fn profile_hour_of_week_builds_timezone_aware_profile_sql() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::days(30);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![
            Filter {
                field: "metric_type".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("sysmon.cpu".to_string()),
            },
            Filter {
                field: "metric_name".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("cpu.usage_percent".to_string()),
            },
            Filter {
                field: "timezone".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("America/Chicago".to_string()),
            },
        ],
        order: vec![
            OrderClause {
                field: "dow".into(),
                direction: OrderDirection::Asc,
            },
            OrderClause {
                field: "hod".into(),
                direction: OrderDirection::Asc,
            },
        ],
        limit: 100,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "profile_hour_of_week(value)",
        )),
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let spec = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))
        .unwrap()
        .unwrap();
    let sql = build_profile_hour_of_week_query(&plan, MetricScope::Any, &spec)
        .expect("profile SQL should build");

    assert!(
        sql.sql.contains("FROM timeseries_metrics_hourly")
            && sql.sql.contains("EXTRACT(DOW FROM timezone")
            && sql.sql.contains("robust_profile")
            && sql.sql.contains("profile_keys AS")
            && sql.sql.contains("JOIN profile_keys k")
            && sql.sql.contains("ORDER BY l.dow ASC, l.hod ASC"),
        "unexpected profile SQL: {}",
        sql.sql
    );
    assert_eq!(sql.binds.len(), 8);
    assert!(
        sql.sql
            .contains("COUNT(v.sample_value)::bigint AS robust_bucket_count")
    );
    assert!(
        sql.sql
            .contains("'robust_bucket_count', COALESCE(r.robust_bucket_count, 0)")
    );
    assert!(
        !should_route_stats_to_cagg(&plan, &spec),
        "profile stats must use the dedicated hourly profile route"
    );
}

#[test]
fn interface_profile_hour_of_week_builds_ifindex_rate_profile_sql() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::days(30);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetricInterfaceHourly,
        filters: vec![
            Filter {
                field: "metric_name".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("ifInOctets".to_string()),
            },
            Filter {
                field: "timezone".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("America/Chicago".to_string()),
            },
        ],
        order: vec![
            OrderClause {
                field: "series".into(),
                direction: OrderDirection::Asc,
            },
            OrderClause {
                field: "if_index".into(),
                direction: OrderDirection::Asc,
            },
            OrderClause {
                field: "dow".into(),
                direction: OrderDirection::Asc,
            },
            OrderClause {
                field: "hod".into(),
                direction: OrderDirection::Asc,
            },
        ],
        limit: 100,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "profile_hour_of_week(value)",
        )),
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let spec = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))
        .unwrap()
        .unwrap();
    let sql = build_interface_profile_hour_of_week_query(&plan, &spec)
        .expect("interface profile SQL should build");

    assert!(
        sql.sql.contains("FROM timeseries_metrics_interface_hourly")
            && sql
                .sql
                .contains("AVG(avg_rate_per_second)::float8 AS sample_value")
            && sql
                .sql
                .contains("SELECT DISTINCT ON (series, if_index, metric_name, target_device_ip)")
            && sql.sql.contains("profile_keys AS")
            && sql.sql.contains("JOIN profile_keys k")
            && sql.sql.contains("'if_index', l.if_index")
            && sql.sql.contains("'target_device_ip', l.target_device_ip")
            && sql.sql.contains(
                "ORDER BY l.series ASC, l.if_index ASC, l.dow ASC, l.hod ASC, l.metric_name ASC"
            ),
        "unexpected interface profile SQL: {}",
        sql.sql
    );
    assert_eq!(sql.binds.len(), 7);
    assert!(
        sql.sql
            .contains("COUNT(v.sample_value)::bigint AS robust_bucket_count")
    );
    assert!(
        sql.sql
            .contains("'robust_bucket_count', COALESCE(r.robust_bucket_count, 0)")
    );
}

#[test]
fn full_profile_hour_of_week_returns_each_populated_bucket_for_edge_delivery() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::days(30);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![Filter {
            field: "metric_type".into(),
            op: FilterOp::Eq,
            value: FilterValue::Scalar("sysmon.cpu".to_string()),
        }],
        order: vec![
            OrderClause {
                field: "dow".into(),
                direction: OrderDirection::Asc,
            },
            OrderClause {
                field: "hod".into(),
                direction: OrderDirection::Asc,
            },
        ],
        limit: 50_000,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "profile_hour_of_week_full(value)",
        )),
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let spec = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))
        .unwrap()
        .unwrap();
    let sql = build_profile_hour_of_week_query(&plan, MetricScope::Any, &spec)
        .expect("full profile SQL should build");

    assert!(spec.is_profile_hour_of_week_full());
    assert!(sql.sql.contains("profile_rows AS"));
    assert!(sql.sql.contains("FROM profile_rows l"));
    assert!(sql.sql.contains("WHERE l.bucket IS NULL"));
    assert!(
        sql.sql
            .contains("'robust_bucket_count', COALESCE(r.robust_bucket_count, 0)")
    );
    assert!(!sql.sql.contains("FROM latest l\nJOIN mean_profile"));
}

#[test]
fn full_interface_profile_hour_of_week_returns_each_populated_bucket() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::days(30);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetricInterfaceHourly,
        filters: vec![Filter {
            field: "metric_name".into(),
            op: FilterOp::Eq,
            value: FilterValue::Scalar("ifInOctets".to_string()),
        }],
        order: vec![],
        limit: 50_000,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "profile_hour_of_week_full(value)",
        )),
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let spec = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))
        .unwrap()
        .unwrap();
    let sql = build_interface_profile_hour_of_week_query(&plan, &spec)
        .expect("full interface profile SQL should build");

    assert!(spec.is_profile_hour_of_week_full());
    assert!(sql.sql.contains("profile_rows AS"));
    assert!(sql.sql.contains("FROM profile_rows l"));
    assert!(sql.sql.contains("WHERE l.bucket IS NULL"));
    assert!(
        sql.sql
            .contains("'robust_bucket_count', COALESCE(r.robust_bucket_count, 0)")
    );
}

#[test]
fn profile_hour_of_week_peak_builds_matched_resolution_peak_sql() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::days(30);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![
            Filter {
                field: "metric_type".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("sysmon.cpu".to_string()),
            },
            Filter {
                field: "metric_name".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("cpu.usage_percent".to_string()),
            },
            Filter {
                field: "timezone".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("America/Chicago".to_string()),
            },
        ],
        order: vec![
            OrderClause {
                field: "dow".into(),
                direction: OrderDirection::Asc,
            },
            OrderClause {
                field: "hod".into(),
                direction: OrderDirection::Asc,
            },
        ],
        limit: 100,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "profile_hour_of_week_peak(value)",
        )),
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let spec = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))
        .unwrap()
        .unwrap();
    let sql = build_profile_hour_of_week_peak_query(&plan, MetricScope::Any, &spec)
        .expect("peak profile SQL should build");

    assert!(
        sql.sql.contains("FROM timeseries_metrics_hourly")
            && sql.sql.contains("max_value::float8 AS sample_value")
            && sql.sql.contains("prior_values AS")
            && sql.sql.contains("cell_profile")
            && sql.sql.contains("FROM prior_values")
            && sql
                .sql
                .contains("'scale', ((c.p95 - c.p05) * 0.30398)::float8")
            && sql
                .sql
                .contains("'prior_scale', ((p.prior_p95 - p.prior_p05) * 0.30398)::float8")
            && sql.sql.contains("ORDER BY l.dow ASC, l.hod ASC"),
        "unexpected peak profile SQL: {}",
        sql.sql
    );
    assert!(
        !sql.sql.contains("l.dow = h.dow"),
        "peak profile cells must collapse DOW and match history on (series, hod): {}",
        sql.sql
    );
    assert_eq!(sql.binds.len(), 8);
    assert!(
        !should_route_stats_to_cagg(&plan, &spec),
        "peak profile stats must use the dedicated hourly profile route"
    );
}

#[test]
fn profile_hour_of_week_peak_sort_bucket_count_uses_cell_profile_alias() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::days(30);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![
            Filter {
                field: "metric_type".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("sysmon.cpu".to_string()),
            },
            Filter {
                field: "metric_name".into(),
                op: FilterOp::Eq,
                value: FilterValue::Scalar("cpu.usage_percent".to_string()),
            },
        ],
        order: vec![OrderClause {
            field: "bucket_count".into(),
            direction: OrderDirection::Desc,
        }],
        limit: 25,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "profile_hour_of_week_peak(value)",
        )),
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let spec = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))
        .unwrap()
        .unwrap();
    let sql = build_profile_hour_of_week_peak_query(&plan, MetricScope::Any, &spec)
        .expect("peak profile SQL should build");

    assert!(
        sql.sql.contains("ORDER BY c.bucket_count DESC"),
        "peak profile bucket_count sort must use the cell_profile alias: {}",
        sql.sql
    );
    assert!(
        !sql.sql.contains("ORDER BY p.bucket_count"),
        "series_prior does not expose bucket_count: {}",
        sql.sql
    );
}
