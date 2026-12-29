use super::super::{
    MetricScope, SqlBindValue, build_profile_hour_of_week_query, normalize_profile_timezone,
    parse_stats_spec, timezone::DEFAULT_PROFILE_TIMEZONE,
};
use crate::{
    parser::{Entity, Filter, FilterOp, FilterValue},
    query::QueryPlan,
    time::TimeRange,
};
use chrono::{Duration as ChronoDuration, TimeZone, Utc};

#[test]
fn profile_hour_of_week_falls_back_for_unknown_or_unsafe_timezone() {
    assert_eq!(normalize_profile_timezone("UTC"), DEFAULT_PROFILE_TIMEZONE);
    assert_eq!(
        normalize_profile_timezone("Foo/Bar"),
        DEFAULT_PROFILE_TIMEZONE
    );
    assert_eq!(
        normalize_profile_timezone("Etc/UTC\" sort:sample_value:desc"),
        DEFAULT_PROFILE_TIMEZONE
    );

    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::days(30);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![Filter {
            field: "timezone".into(),
            op: FilterOp::Eq,
            value: FilterValue::Scalar("Foo/Bar".to_string()),
        }],
        order: Vec::new(),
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
        .expect("profile SQL should build with fallback timezone");

    assert!(sql.binds.iter().rev().take(4).all(|bind| {
        matches!(bind, SqlBindValue::Text(value) if value == DEFAULT_PROFILE_TIMEZONE)
    }));
}

#[test]
fn profile_hour_of_week_rejects_non_value_field() {
    let err = parse_stats_spec(Some("profile_hour_of_week(avg_value)")).unwrap_err();

    assert!(
        err.to_string()
            .contains("profile_hour_of_week only supports value"),
        "unexpected error: {err}"
    );
}

#[test]
fn profile_hour_of_week_peak_rejects_non_value_field() {
    let err = parse_stats_spec(Some("profile_hour_of_week_peak(avg_value)")).unwrap_err();

    assert!(
        err.to_string()
            .contains("profile_hour_of_week_peak only supports value"),
        "unexpected error: {err}"
    );
}

#[test]
fn profile_hour_of_week_requires_time_range() {
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: Vec::new(),
        order: Vec::new(),
        limit: 100,
        offset: 0,
        time_range: None,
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
    let err = build_profile_hour_of_week_query(&plan, MetricScope::Any, &spec).unwrap_err();

    assert!(
        err.to_string()
            .contains("profile_hour_of_week requires an explicit time range"),
        "unexpected error: {err}"
    );
}

#[test]
fn profile_hour_of_week_rejects_filters_not_available_on_hourly_rollup() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::days(30);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![Filter {
            field: "partition".into(),
            op: FilterOp::Eq,
            value: FilterValue::Scalar("demo".to_string()),
        }],
        order: Vec::new(),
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
    let err = build_profile_hour_of_week_query(&plan, MetricScope::Any, &spec).unwrap_err();

    assert!(
        err.to_string()
            .contains("unsupported filter field for profile_hour_of_week: 'partition'"),
        "unexpected error: {err}"
    );
}
