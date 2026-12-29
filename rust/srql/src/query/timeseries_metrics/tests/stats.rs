use super::super::{
    MetricScope, build_cagg_stats_query, build_stats_query, parse_stats_spec,
    should_route_stats_to_cagg,
};
use crate::{
    parser::{Entity, Filter, FilterOp, FilterValue, OrderClause, OrderDirection},
    query::QueryPlan,
    time::TimeRange,
};
use chrono::{Duration as ChronoDuration, TimeZone, Utc};

#[test]
fn stats_query_supports_timeseries_language_reference() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::hours(1);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![Filter {
            field: "partition".into(),
            op: FilterOp::Eq,
            value: FilterValue::Scalar("demo".to_string()),
        }],
        order: vec![OrderClause {
            field: "avg_value".into(),
            direction: OrderDirection::Desc,
        }],
        limit: 100,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "avg(value) as avg_value by device_id",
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
    let sql = build_stats_query(&plan, MetricScope::Any, &spec).expect("stats SQL should build");
    assert!(
        sql.sql.contains("FROM timeseries_metrics")
            && sql.sql.contains("AVG(value)")
            && sql.sql.contains("GROUP BY device_id"),
        "unexpected stats SQL: {}",
        sql.sql
    );
}

#[test]
fn stats_query_uses_timeseries_hourly_cagg_for_large_windows() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::hours(7);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![Filter {
            field: "device_id".into(),
            op: FilterOp::Eq,
            value: FilterValue::Scalar("dev-1".to_string()),
        }],
        order: vec![OrderClause {
            field: "avg_value".into(),
            direction: OrderDirection::Desc,
        }],
        limit: 100,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "avg(value) as avg_value by device_id",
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
    let sql = build_cagg_stats_query(&plan, MetricScope::Any, &spec)
        .expect("cagg stats SQL should build");
    assert!(
        sql.sql.contains("FROM timeseries_metrics_hourly")
            && sql.sql.contains("avg_value")
            && sql.sql.contains("sample_count"),
        "unexpected cagg stats SQL: {}",
        sql.sql
    );
    assert!(should_route_stats_to_cagg(&plan, &spec));
}

#[test]
fn stats_query_other_rollup_ranks_full_result_and_sums_tail() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::hours(1);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![Filter {
            field: "metric_type".into(),
            op: FilterOp::Eq,
            value: FilterValue::Scalar("snmp".to_string()),
        }],
        order: vec![OrderClause {
            field: "total_value".into(),
            direction: OrderDirection::Desc,
        }],
        limit: 10,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "sum(value) as total_value, count(*) as sample_count by device_id",
        )),
        downsample: None,
        rollup_stats: None,
        other: true,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let spec = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))
        .unwrap()
        .unwrap();
    let sql = build_stats_query(&plan, MetricScope::Any, &spec)
        .expect("other rollup stats SQL should build");

    assert!(
        sql.sql.contains("WITH grouped AS"),
        "expected grouped CTE: {}",
        sql.sql
    );
    assert!(
        sql.sql.contains("ranked AS")
            && sql
                .sql
                .contains("ROW_NUMBER() OVER (ORDER BY agg_value_0 DESC, group_value_0 ASC) AS rn"),
        "expected deterministic ranked CTE: {}",
        sql.sql
    );
    assert!(
        sql.sql.contains("WHERE rn <= 10")
            && sql.sql.contains("UNION ALL")
            && sql.sql.contains("WHERE rn > 10"),
        "expected top-N plus tail union: {}",
        sql.sql
    );
    assert!(
        sql.sql.contains("'device_id', NULL")
            && sql
                .sql
                .contains("'total_value', COALESCE(SUM(agg_value_0), 0)")
            && sql
                .sql
                .contains("'sample_count', COALESCE(SUM(agg_value_1), 0)")
            && sql.sql.contains("'__other__', true"),
        "expected Other JSON payload: {}",
        sql.sql
    );
    assert!(
        !should_route_stats_to_cagg(&plan, &spec),
        "other:true additive stats must stay on raw grouped rows"
    );
}

#[test]
fn other_rollup_rejects_non_additive_timeseries_aggregates() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::hours(1);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: Vec::new(),
        order: vec![OrderClause {
            field: "avg_value".into(),
            direction: OrderDirection::Desc,
        }],
        limit: 10,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(
            "avg(value) as avg_value by device_id",
        )),
        downsample: None,
        rollup_stats: None,
        other: true,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let spec = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))
        .unwrap()
        .unwrap();
    let err = build_stats_query(&plan, MetricScope::Any, &spec)
        .expect_err("avg with other:true should fail");

    assert!(
        err.to_string().contains("sum(...) and count(...)"),
        "expected additive aggregate error, got: {err}"
    );
}
