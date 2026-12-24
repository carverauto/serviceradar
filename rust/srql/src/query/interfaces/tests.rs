use super::{stats::parse_stats_spec, to_sql_and_params};
use crate::{
    parser::{Entity, Filter, FilterOp, FilterValue, OrderClause, OrderDirection},
    query::{BindParam, QueryPlan},
    time::TimeRange,
};
use chrono::{Duration as ChronoDuration, TimeZone, Utc};

#[test]
fn stats_count_interfaces_emits_valid_sql_for_latest_and_historical() {
    let historical = stats_plan("count() as interface_count");
    let spec = parse_stats_spec(historical.stats.as_ref().map(|s| s.as_raw()))
        .expect("stats parse should succeed")
        .expect("stats expected");
    assert_eq!(spec.alias, "interface_count");

    let (sql, binds) = to_sql_and_params(&historical).expect("historical stats SQL");
    let lower = sql.to_lowercase();
    assert!(lower.contains("count("), "unexpected stats SQL: {sql}");
    assert!(
        lower.contains("from discovered_interfaces di"),
        "historical stats must query FROM discovered_interfaces di directly, got: {sql}"
    );
    assert!(!lower.contains("from select"), "broken SQL: {sql}");
    assert_eq!(binds.len(), 3);

    let mut latest = stats_plan("count() as interface_count");
    latest.filters.push(Filter {
        field: "latest".into(),
        value: FilterValue::Scalar("true".into()),
        op: FilterOp::Eq,
    });
    let (latest_sql, latest_binds) = to_sql_and_params(&latest).expect("latest stats SQL");
    let latest_lower = latest_sql.to_lowercase();
    assert!(
        latest_lower.contains(
            "from (select distinct on (di.device_id, di.interface_uid) di.device_id, di.interface_uid from discovered_interfaces di"
        ),
        "broken latest stats SQL: {latest_sql}"
    );
    assert!(
        !latest_lower.contains(") select "),
        "duplicate SELECT in DISTINCT ON subquery: {latest_sql}"
    );
    assert_eq!(latest_binds.len(), 3);
}

#[test]
fn stats_group_by_device_status_and_site_with_latest_and_historical() {
    let mut plan = stats_plan("count() as n by device_id,if_oper_status,if_admin_status,tags.site");
    plan.filters.push(Filter {
        field: "latest".into(),
        value: FilterValue::Scalar("true".into()),
        op: FilterOp::Eq,
    });
    let (sql, binds) = to_sql_and_params(&plan).expect("grouped latest stats");
    assert!(
        sql.contains("LEFT JOIN platform.ocsf_devices d ON d.uid = di.device_id"),
        "{sql}"
    );
    assert!(
        sql.contains("GROUP BY latest.device_id, latest.if_oper_status, latest.if_admin_status, latest.tags_site"),
        "{sql}"
    );
    assert!(sql.contains("LIMIT $4 OFFSET $5"), "{sql}");
    assert_eq!(binds.len(), 5);
}

#[test]
fn interfaces_support_state_transition_columns_classifications_and_has_neighbor() {
    let mut plan = base_plan_with_filter(Filter {
        field: "classifications".into(),
        value: FilterValue::List(vec!["wan".into(), "uplink".into()]),
        op: FilterOp::In,
    });
    plan.filters.push(Filter {
        field: "has_neighbor".into(),
        value: FilterValue::Scalar("true".into()),
        op: FilterOp::Eq,
    });
    plan.filters.push(Filter {
        field: "prev_if_oper_status".into(),
        value: FilterValue::Scalar("1".into()),
        op: FilterOp::Eq,
    });
    plan.filters.push(Filter {
        field: "oper_status_changed_at".into(),
        value: FilterValue::Scalar("2026-01-10T00:00:00Z".into()),
        op: FilterOp::Gte,
    });
    plan.filters.push(Filter {
        field: "last_up_at".into(),
        value: FilterValue::Scalar("last_24h".into()),
        op: FilterOp::Eq,
    });
    plan.order.push(OrderClause {
        field: "oper_status_changed_at".into(),
        direction: OrderDirection::Desc,
    });

    let (sql, binds) = to_sql_and_params(&plan).expect("interfaces SQL");
    for fragment in [
        "di.oper_status_changed_at",
        "di.prev_if_oper_status",
        "di.last_up_at",
        "coalesce(di.classifications, ARRAY[]::text[]) && $1",
        "EXISTS (SELECT 1 FROM platform.mapper_topology_links mtl",
        "di.prev_if_oper_status = $2",
        "di.oper_status_changed_at >= ($3::timestamptz AT TIME ZONE 'UTC')",
        "di.last_up_at >= ($4::timestamptz AT TIME ZONE 'UTC') AND di.last_up_at <= ($5::timestamptz AT TIME ZONE 'UTC')",
        "paged.oper_status_changed_at AT TIME ZONE 'UTC' AS oper_status_changed_at",
        "paged.last_up_at AT TIME ZONE 'UTC' AS last_up_at",
        "ORDER BY di.oper_status_changed_at DESC NULLS LAST",
        "LIMIT $6 OFFSET $7",
    ] {
        assert!(sql.contains(fragment), "missing {fragment} in: {sql}");
    }
    assert_eq!(binds.len(), 7);
}

#[test]
fn interfaces_query_includes_error_metric_joins() {
    let plan = QueryPlan {
        entity: Entity::Interfaces,
        filters: vec![Filter {
            field: "device_id".into(),
            value: FilterValue::Scalar("dev-1".into()),
            op: FilterOp::Eq,
        }],
        order: vec![OrderClause {
            field: "timestamp".into(),
            direction: OrderDirection::Desc,
        }],
        limit: 10,
        offset: 0,
        time_range: None,
        stats: None,
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let (sql, _) = to_sql_and_params(&plan).expect("interfaces SQL should be generated");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains("timeseries_metrics"),
        "expected timeseries_metrics join, got: {sql}"
    );
    assert!(
        lower.contains("ifinerrors"),
        "expected ifInErrors join, got: {sql}"
    );
    assert!(
        lower.contains("ifouterrors"),
        "expected ifOutErrors join, got: {sql}"
    );
    assert!(
        lower.find(" limit ").expect("expected limit")
            < lower
                .find("left join lateral")
                .expect("expected metric lateral join"),
        "expected pagination before error metric joins, got: {sql}"
    );
    assert!(
        lower.contains("tm.device_id = paged.device_id"),
        "expected timeseries join on paged rows, got: {sql}"
    );
    assert!(
        lower.contains("order by di.timestamp desc, di.device_id asc, di.interface_uid asc"),
        "expected stable historical interface ordering, got: {sql}"
    );
    assert!(
        lower.contains(
            "order by paged.timestamp desc, paged.device_id asc, paged.interface_uid asc"
        ),
        "expected stable outer interface ordering after metric joins, got: {sql}"
    );
}

#[test]
fn historical_interfaces_default_order_is_stable() {
    let plan = base_plan_with_filter(Filter {
        field: "device_id".into(),
        value: FilterValue::Scalar("dev-1".into()),
        op: FilterOp::Eq,
    });

    let (sql, _) = to_sql_and_params(&plan).expect("interfaces SQL should be generated");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains(
            "order by di.timestamp desc, di.created_at desc, di.device_id asc, di.interface_uid asc"
        ),
        "expected stable default historical interface ordering, got: {sql}"
    );
    assert!(
        lower.contains(
            "order by paged.timestamp desc, paged.created_at desc, paged.device_id asc, paged.interface_uid asc"
        ),
        "expected stable outer default historical interface ordering, got: {sql}"
    );
}

#[test]
fn latest_interfaces_query_defers_error_metric_joins_until_after_dedupe() {
    let plan = QueryPlan {
        entity: Entity::Interfaces,
        filters: vec![
            Filter {
                field: "device_id".into(),
                value: FilterValue::Scalar("dev-1".into()),
                op: FilterOp::Eq,
            },
            Filter {
                field: "latest".into(),
                value: FilterValue::Scalar("true".into()),
                op: FilterOp::Eq,
            },
        ],
        order: vec![OrderClause {
            field: "if_name".into(),
            direction: OrderDirection::Asc,
        }],
        limit: 10,
        offset: 0,
        time_range: None,
        stats: None,
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    };

    let (sql, _) = to_sql_and_params(&plan).expect("interfaces SQL should be generated");
    let lower = sql.to_lowercase();

    assert!(
        lower.contains("from (select * from (select distinct on"),
        "expected latest pagination subquery, got: {sql}"
    );
    assert!(
        lower.contains("ifs.device_id = di.device_id"),
        "expected interface settings join before latest dedupe, got: {sql}"
    );
    assert!(
        lower.find(" limit ").expect("expected limit")
            < lower
                .find("left join lateral")
                .expect("expected metric lateral join"),
        "expected pagination before latest error metric joins, got: {sql}"
    );
    assert!(
        lower.contains("tm.device_id = paged.device_id"),
        "expected timeseries join on paged latest rows, got: {sql}"
    );
    assert!(
        !lower.contains("tm.device_id = latest.device_id")
            && !lower.contains("tm.device_id = di.device_id"),
        "expected no pre-page timeseries join, got: {sql}"
    );
    assert!(
        lower.contains(
            "order by latest.if_name asc, latest.timestamp desc, latest.device_id asc, latest.interface_uid asc limit"
        ),
        "latest interfaces should keep the requested order and end on a unique key, got: {sql}"
    );
}

#[test]
fn latest_interfaces_default_order_is_stable() {
    let plan = base_plan_with_filter(Filter {
        field: "latest".into(),
        value: FilterValue::Scalar("true".into()),
        op: FilterOp::Eq,
    });

    let (sql, _) = to_sql_and_params(&plan).expect("interfaces SQL should be generated");
    let lower = sql.to_lowercase();
    assert!(
        lower.contains(
            ") as latest order by latest.timestamp desc, latest.created_at desc, latest.device_id asc, latest.interface_uid asc limit"
        ),
        "expected latest page ordering to end on device_id/interface_uid, got: {sql}"
    );
    assert!(
        lower.ends_with(
            "order by paged.timestamp desc, paged.created_at desc, paged.device_id asc, paged.interface_uid asc"
        ),
        "expected outer latest ordering to end on device_id/interface_uid, got: {sql}"
    );
}

#[test]
fn interfaces_mac_filter_normalizes_exact_match() {
    let plan = base_plan_with_filter(Filter {
        field: "mac".into(),
        value: FilterValue::Scalar("0E-EA-14-32-D2-78".into()),
        op: FilterOp::Eq,
    });

    let (sql, binds) = to_sql_and_params(&plan).expect("mac SQL should be generated");
    assert!(
        sql.contains("regexp_replace"),
        "expected mac normalization in SQL, got: {sql}"
    );

    match binds.as_slice().first() {
        Some(BindParam::Text(value)) => assert_eq!(value, "0eea1432d278"),
        other => panic!("unexpected binds: {other:?}"),
    }
}

#[test]
fn interfaces_mac_filter_preserves_wildcards() {
    let plan = base_plan_with_filter(Filter {
        field: "mac".into(),
        value: FilterValue::Scalar("%0e:ea:14:32:d2:78%".into()),
        op: FilterOp::Like,
    });

    let (sql, binds) = to_sql_and_params(&plan).expect("mac LIKE SQL should be generated");
    assert!(
        sql.to_lowercase().contains("like"),
        "expected LIKE clause for mac filter, got: {sql}"
    );

    match binds.as_slice().first() {
        Some(BindParam::Text(value)) => assert_eq!(value, "%0eea1432d278%"),
        other => panic!("unexpected binds: {other:?}"),
    }
}

fn stats_plan(stats: &str) -> QueryPlan {
    let start = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    let end = start + ChronoDuration::hours(1);
    QueryPlan {
        entity: Entity::Interfaces,
        filters: vec![Filter {
            field: "device_id".into(),
            value: FilterValue::Scalar("dev-1".into()),
            op: FilterOp::Eq,
        }],
        order: vec![OrderClause {
            field: "timestamp".into(),
            direction: OrderDirection::Desc,
        }],
        limit: 50,
        offset: 0,
        time_range: Some(TimeRange { start, end }),
        stats: Some(crate::parser::StatsSpec::from_raw(stats)),
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    }
}

fn base_plan_with_filter(filter: Filter) -> QueryPlan {
    QueryPlan {
        entity: Entity::Interfaces,
        filters: vec![filter],
        order: vec![],
        limit: 25,
        offset: 0,
        time_range: None,
        stats: None,
        downsample: None,
        rollup_stats: None,
        other: false,
        include_deleted: false,
        exhaustive_window: false,
        keyset: None,
    }
}
