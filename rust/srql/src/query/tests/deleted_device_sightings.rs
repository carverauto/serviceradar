//! `in:deleted_device_sightings` parsing and translation, without a database.

use super::{plan_for, request_for, test_config};
use crate::error::ServiceError;
use crate::query::{
    BindParam, identity::deleted_device_sightings::to_sql_and_params, translate_request,
};

fn sql_for(query: &str) -> (String, Vec<String>) {
    let (sql, binds) =
        to_sql_and_params(&plan_for(query)).unwrap_or_else(|err| panic!("{query}: {err}"));
    assert!(!sql.contains('?'), "{query} left a bare `?` in: {sql}");
    let texts = binds
        .into_iter()
        .filter_map(|bind| match bind {
            BindParam::Text(value) => Some(value),
            BindParam::TextArray(values) => Some(values.join(",")),
            BindParam::Timestamptz(value) => Some(value),
            _ => None,
        })
        .collect();
    (sql, texts)
}

fn rejection(query: &str) -> String {
    match to_sql_and_params(&plan_for(query)) {
        Err(ServiceError::InvalidRequest(message)) => message,
        other => panic!("{query} must be refused, got {other:?}"),
    }
}

#[test]
fn every_alias_translates_through_the_public_entry_point() {
    for alias in [
        "deleted_device_sightings",
        "deleted_device_sighting",
        "deleted_sightings",
    ] {
        let response = translate_request(
            &test_config(),
            request_for(&format!("in:{alias} address:192.0.2.10 limit:5")),
        )
        .unwrap_or_else(|err| panic!("{alias}: {err}"));

        assert!(
            response
                .sql
                .contains("FROM platform.deleted_device_sightings s"),
            "{alias}: {}",
            response.sql
        );
        assert_eq!(response.params.len(), 3, "{alias}");
    }
}

#[test]
fn what_one_sweep_job_still_finds_most_recent_first() {
    let (sql, texts) = sql_for(
        "in:deleted_device_sightings observer_kind:sweep observer_ref:sweep-a acknowledged:false sort:last_seen_at:desc",
    );
    assert!(
        sql.contains(
            "WHERE s.observer_kind = $1 AND s.observer_ref = $2 AND NOT s.acknowledged \
             ORDER BY s.last_seen_at DESC, s.id ASC LIMIT $3 OFFSET $4"
        ),
        "{sql}"
    );
    assert_eq!(texts, ["sweep", "sweep-a"]);
}

#[test]
fn newest_sighting_comes_first_without_a_sort() {
    let (sql, _) = sql_for("in:deleted_device_sightings");
    assert!(
        sql.contains("ORDER BY s.last_seen_at DESC, s.id ASC"),
        "{sql}"
    );
    assert!(!sql.contains("WHERE"), "no hidden default filter: {sql}");
}

#[test]
fn a_mac_matches_in_any_notation() {
    for (mac, stored) in [
        ("02:00:5e:00:53:0a", "02005E00530A"),
        ("0200.5e00.530a", "02005E00530A"),
        (
            "(02-00-5e-00-53-0a,02005e00530b)",
            "02005E00530A,02005E00530B",
        ),
        ("02:00:5e:%", "02005E%"),
    ] {
        let (_, texts) = sql_for(&format!("in:deleted_device_sightings mac:{mac}"));
        assert_eq!(texts, [stored], "{mac}");
    }
}

#[test]
fn acknowledged_accepts_negation() {
    let (sql, _) = sql_for("in:deleted_device_sightings !acknowledged:false");
    assert!(sql.contains("WHERE s.acknowledged ORDER BY"), "{sql}");
    assert!(rejection("in:deleted_device_sightings acknowledged:maybe").contains("boolean"));
}

#[test]
fn last_seen_filters_compare_utc_whatever_the_session_time_zone() {
    let (sql, texts) =
        sql_for("in:deleted_device_sightings last_seen_at:>=2026-01-02T03:04:05+02:00");
    assert!(
        sql.contains("s.last_seen_at >= ($1::timestamptz AT TIME ZONE 'UTC')"),
        "{sql}"
    );
    assert_eq!(texts, ["2026-01-02T01:04:05+00:00"]);

    let (sql, _) = sql_for("in:deleted_device_sightings time:last_24h");
    assert!(
        sql.contains(
            "s.last_seen_at >= ($1::timestamptz AT TIME ZONE 'UTC') \
             AND s.last_seen_at <= ($2::timestamptz AT TIME ZONE 'UTC')"
        ),
        "{sql}"
    );

    assert!(rejection("in:deleted_device_sightings last_seen_at:>yesterday").contains("RFC3339"));
}

#[test]
fn counts_the_filtered_sightings() {
    let (sql, texts) = sql_for(
        "in:deleted_device_sightings acknowledged:false address:192.0.2.% stats:count() as total",
    );
    assert_eq!(
        sql,
        "SELECT jsonb_build_object('total', COUNT(*)) AS payload \
         FROM platform.deleted_device_sightings s \
         WHERE NOT s.acknowledged AND s.address ILIKE $1 LIMIT $2 OFFSET $3"
    );
    assert_eq!(texts, ["192.0.2.%"]);
}

#[test]
fn counts_by_observer() {
    let by = "in:deleted_device_sightings stats:count() as n by observer_kind,observer_ref";
    let (sql, _) = sql_for(by);
    assert!(
        sql.contains(
            "jsonb_build_object('observer_kind', s.observer_kind, 'observer_ref', s.observer_ref, 'n', COUNT(*))"
        ),
        "{sql}"
    );
    assert!(
        sql.contains(
            "GROUP BY s.observer_kind, s.observer_ref \
             ORDER BY COUNT(*) DESC, s.observer_kind, s.observer_ref LIMIT"
        ),
        "{sql}"
    );

    let (sql, _) = sql_for(&format!("{by} sort:n:asc"));
    assert!(sql.contains("ORDER BY COUNT(*) ASC,"), "{sql}");
}

#[test]
fn unsupported_requests_are_refused_by_name() {
    for (query, named) in [
        ("nonsense:1", "nonsense"),
        ("sort:nonsense:asc", "nonsense"),
        ("stats:\"sum(seen_count) as n\"", "count() as alias"),
        ("stats:count() as n by hostname", "hostname"),
        ("stats:\"count() as address by address\"", "address"),
        (
            "stats:count() as n by address sort:hostname:asc",
            "hostname",
        ),
        ("rollup_stats:summary", "rollup_stats"),
        ("bucket:1h", "downsample"),
    ] {
        let message = rejection(&format!("in:deleted_device_sightings {query}"));
        assert!(message.contains(named), "{query}: {message}");
    }
}
