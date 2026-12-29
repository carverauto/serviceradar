mod profile_validation;
mod profiles;
mod stats;

use super::{
    MetricScope, TimeseriesAggFunc, TimeseriesAggregationSpec, TimeseriesGroupSpec,
    TimeseriesStatsSpec, build_query, build_stats_query, should_route_stats_to_cagg,
    stats_parser::parse_timeseries_group, to_sql_and_params,
};
use crate::{
    parser::{Entity, Filter, FilterOp, FilterValue},
    query::{BindParam, QueryPlan, max_dollar_placeholder},
    time::TimeRange,
};
use chrono::{Duration as ChronoDuration, TimeZone, Utc};

/// Build a plan for the stats path with the supplied filters.
fn stats_plan(filters: Vec<Filter>, group: &str) -> (QueryPlan, TimeseriesStatsSpec) {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::hours(1);
    let spec = TimeseriesStatsSpec {
        aggregations: vec![TimeseriesAggregationSpec {
            func: TimeseriesAggFunc::Avg,
            field: Some("value".to_string()),
            alias: "v".to_string(),
        }],
        group_by: vec![parse_timeseries_group(group).expect("group should parse")],
        profile_hour_of_week: None,
        profile_hour_of_week_full: None,
        profile_hour_of_week_peak: None,
    };
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters,
        order: Vec::new(),
        limit: 100,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: None,
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };
    (plan, spec)
}

fn eq_filter(field: &str, value: &str) -> Filter {
    Filter {
        field: field.into(),
        op: FilterOp::Eq,
        value: FilterValue::Scalar(value.to_string()),
    }
}

// The bug this change exists to fix: the stats path used to return
// Ok(None) for any field it did not recognise, drop the predicate, and
// report a fleet-wide aggregate as though it were scoped. Verified
// end-to-end before the fix: the SQL carried no site predicate and only the
// two time-bound binds.
#[test]
fn stats_path_errors_instead_of_dropping_an_unknown_filter() {
    let (plan, spec) = stats_plan(vec![eq_filter("nonsense_field", "x")], "device_id");
    let err = build_stats_query(&plan, MetricScope::Any, &spec)
        .expect_err("an inapplicable filter must not be silently dropped");

    assert!(
        err.to_string().contains("unsupported filter field"),
        "unexpected error: {err}"
    );
}

// A typo is the common way to hit this, and silently widening the query is
// the worst possible response to one.
#[test]
fn stats_path_errors_on_a_misspelled_field() {
    let (plan, spec) = stats_plan(vec![eq_filter("metric_nmae", "cpu")], "device_id");
    assert!(build_stats_query(&plan, MetricScope::Any, &spec).is_err());
}

#[test]
fn stats_path_matches_the_non_stats_path_on_unknown_fields() {
    let (plan, spec) = stats_plan(vec![eq_filter("nonsense_field", "x")], "device_id");
    let stats_err = build_stats_query(&plan, MetricScope::Any, &spec).unwrap_err();
    let raw_err = match build_query(&plan, MetricScope::Any) {
        Err(err) => err,
        // The boxed select statement is not Debug, so this cannot use
        // unwrap_err().
        Ok(_) => panic!("the raw path should also reject an unknown field"),
    };

    assert_eq!(
        stats_err.to_string(),
        raw_err.to_string(),
        "the two paths should reject identical input identically"
    );
}

#[test]
fn stats_path_applies_a_tag_filter() {
    let (plan, spec) = stats_plan(vec![eq_filter("tags.site_code", "ORD")], "device_id");
    let sql = build_stats_query(&plan, MetricScope::Any, &spec).expect("tag filter applies");

    assert!(
        sql.sql.contains("tags->>'site_code'"),
        "expected a tag predicate: {}",
        sql.sql
    );
    // Two time bounds plus the site value.
    assert_eq!(
        sql.binds.len(),
        3,
        "site value should be bound: {}",
        sql.sql
    );
}

#[test]
fn stats_groups_by_a_tag() {
    let (plan, spec) = stats_plan(Vec::new(), "tags.site_code");
    let sql = build_stats_query(&plan, MetricScope::Any, &spec).expect("tag group builds");

    assert!(
        sql.sql.contains("tags->>'site_code' AS group_value_0"),
        "expected a tag group expression: {}",
        sql.sql
    );
    // The projected key keeps the caller's spelling so it is distinguishable
    // from a real column of the same name.
    assert!(
        sql.sql.contains("'tags.site_code'"),
        "expected the tag projected under its own key: {}",
        sql.sql
    );
}

// Group expressions are interpolated into the SELECT and GROUP BY lists, so
// an unvalidated key would be a straightforward injection.
#[test]
fn tag_group_rejects_keys_that_could_escape_the_literal() {
    for bad in [
        "tags.a'b",
        "tags.a\"b",
        "tags.a b",
        "tags.",
        "tags.a;DROP TABLE x--",
    ] {
        assert!(
            parse_timeseries_group(bad).is_err(),
            "{bad} should be rejected as a group field"
        );
    }
}

#[test]
fn tag_filter_rejects_an_unsafe_key() {
    let (plan, spec) = stats_plan(vec![eq_filter("tags.a'b", "x")], "device_id");
    let err = build_stats_query(&plan, MetricScope::Any, &spec)
        .expect_err("an unsafe tag key must be rejected");

    assert!(
        err.to_string().contains("invalid tag key"),
        "unexpected error: {err}"
    );
}

// CAGG routing already refuses queries whose filters the aggregate cannot
// express, so this guards the invariant rather than a reachable bug.
#[test]
fn cagg_routing_is_refused_when_a_filter_is_not_expressible() {
    let now = Utc::now();
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![eq_filter("gateway_id", "g1")],
        order: Vec::new(),
        limit: 100,
        offset: 0,
        time_range: Some(TimeRange {
            start: now - ChronoDuration::hours(24),
            end: now,
        }),
        stats: None,
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };
    let spec = TimeseriesStatsSpec {
        aggregations: vec![TimeseriesAggregationSpec {
            func: TimeseriesAggFunc::Avg,
            field: Some("value".to_string()),
            alias: "v".to_string(),
        }],
        group_by: vec![TimeseriesGroupSpec {
            field: "device_id".into(),
        }],
        profile_hour_of_week: None,
        profile_hour_of_week_full: None,
        profile_hour_of_week_peak: None,
    };

    assert!(
        !should_route_stats_to_cagg(&plan, &spec),
        "a gateway_id filter must keep the query on the raw table"
    );

    let sql = build_stats_query(&plan, MetricScope::Any, &spec).expect("raw path builds");
    assert!(
        sql.sql.contains("gateway_id"),
        "the predicate must survive: {}",
        sql.sql
    );
}

#[test]
fn unknown_filter_field_returns_error() {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::hours(1);
    let plan = QueryPlan {
        entity: Entity::TimeseriesMetrics,
        filters: vec![Filter {
            field: "unknown_field".into(),
            op: FilterOp::Eq,
            value: FilterValue::Scalar("test".to_string()),
        }],
        order: Vec::new(),
        limit: 100,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: None,
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let result = build_query(&plan, MetricScope::Any);
    match result {
        Err(err) => {
            assert!(
                err.to_string().contains("unsupported filter field"),
                "error should mention unsupported filter field: {}",
                err
            );
        }
        Ok(_) => panic!("expected error for unknown filter field"),
    }
}

#[hegel::test]
fn hourly_queries_keep_scalar_list_and_page_binds_in_order(tc: hegel::TestCase) {
    use hegel::generators as gs;

    let device = format!("device-{}?", tc.draw(gs::integers::<u32>()));
    let length = tc.draw(gs::integers::<u8>().min_value(1).max_value(8));
    let series: Vec<_> = (0..length).map(|n| format!("series-{n}")).collect();
    let count = tc.draw(gs::integers::<i64>().min_value(1).max_value(3600));
    let filters = vec![
        eq_filter("device_id", &device),
        Filter {
            field: "series_key".into(),
            op: FilterOp::In,
            value: FilterValue::List(series.clone()),
        },
        eq_filter("sample_count", &count.to_string()),
    ];
    let (mut plan, _) = stats_plan(filters, "device_id");
    plan.limit = tc.draw(gs::integers::<i64>().min_value(1).max_value(50));
    plan.offset = tc.draw(gs::integers::<i64>().min_value(0).max_value(500));

    for entity in [
        Entity::TimeseriesMetricInterfaceHourly,
        Entity::TimeseriesMetricDiskHourly,
    ] {
        plan.entity = entity;
        let (sql, binds) = to_sql_and_params(&plan).unwrap();
        assert_eq!(max_dollar_placeholder(&sql), binds.len());
        assert!(!sql.contains(&device) && !sql.contains(&series[0]));
        assert!(matches!(binds.as_slice(), [
            BindParam::Timestamptz(_), BindParam::Timestamptz(_),
            BindParam::Text(id), BindParam::TextArray(keys), BindParam::Int(samples),
            BindParam::Int(limit), BindParam::Int(offset)
        ] if *id == device && *keys == series && *samples == count
            && *limit == plan.limit && *offset == plan.offset));
    }
}
