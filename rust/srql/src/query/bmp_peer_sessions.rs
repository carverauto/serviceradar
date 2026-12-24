//! SRQL queries for current BGP peer sessions (`platform.bmp_peer_sessions`).
//!
//! Timestamp columns store naive UTC (`:utc_datetime_usec`), so binds convert
//! through `AT TIME ZONE 'UTC'` and projected timestamps convert back to UTC.

use super::{
    BindParam, QueryPlan,
    advisory::{integer_condition, reject_downsample_and_rollup, text_condition, uuid_condition},
    bind_sql_param,
    filters_common::{parse_timestamp_bound, parse_timestamp_or_range},
    identity::JsonPayload,
    rewrite_placeholders,
    stats_common::{
        default_order_clause, group_by_clause, jsonb_payload_expr, parse_grouped_count_spec,
    },
};
use crate::{
    error::{Result, ServiceError},
    parser::{Entity, Filter, FilterOp, OrderClause, OrderDirection},
};
use chrono::Utc;
use diesel::{pg::Pg, sql_query};
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

const ENTITY: &str = "bmp_peer_sessions";

const SELECT_COLUMNS: &str = "id, router_ip, peer_type, peer_distinguisher, peer_ip, peer_asn, \
    peer_bgp_id, local_asn, state, confidence, \
    last_transition_at AT TIME ZONE 'UTC' AS last_transition_at, \
    last_reason_code, last_reason, connection_id, last_stream_seq, \
    unknown_or_down_since AT TIME ZONE 'UTC' AS unknown_or_down_since, \
    device_uid, interface_uid, interface_join_status, interface_join_candidates, \
    inserted_at AT TIME ZONE 'UTC' AS inserted_at, \
    updated_at AT TIME ZONE 'UTC' AS updated_at";

pub(super) async fn execute(conn: &mut AsyncPgConnection, plan: &QueryPlan) -> Result<Vec<Value>> {
    let (sql, binds) = to_sql_and_params(plan)?;
    let mut query = sql_query(&sql).into_boxed::<Pg>();
    for bind in binds {
        query = bind_sql_param(query, bind)?;
    }
    let rows: Vec<JsonPayload> = query
        .load(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;
    Ok(rows
        .into_iter()
        .map(|row| Value::from(row.payload))
        .collect())
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    if !matches!(plan.entity, Entity::BmpPeerSessions) {
        return Err(ServiceError::InvalidRequest(
            "entity not supported by bmp_peer_sessions query".into(),
        ));
    }
    reject_downsample_and_rollup(plan, ENTITY)?;

    let now = Utc::now();
    let mut binds = Vec::new();
    let mut conditions = Vec::new();

    if let Some(range) = &plan.time_range {
        conditions.push(
            "last_transition_at >= (?::timestamptz AT TIME ZONE 'UTC') \
             AND last_transition_at <= (?::timestamptz AT TIME ZONE 'UTC')"
                .to_string(),
        );
        binds.push(BindParam::timestamptz(range.start));
        binds.push(BindParam::timestamptz(range.end));
    }

    for filter in &plan.filters {
        conditions.push(filter_condition(filter, &mut binds, now)?);
    }

    let where_sql = if conditions.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", conditions.join(" AND "))
    };

    if let Some(raw_stats) = plan
        .stats
        .as_ref()
        .map(|s| s.as_raw().trim())
        .filter(|s| !s.is_empty())
    {
        let spec =
            parse_grouped_count_spec(raw_stats, ENTITY, true, resolve_distinct, resolve_group)?;
        let payload = jsonb_payload_expr(&spec);
        let group_sql = group_by_clause(&spec.groups);
        if spec.groups.is_empty() {
            let sql = format!("SELECT {payload} FROM platform.bmp_peer_sessions{where_sql}");
            return Ok((rewrite_placeholders(&sql), binds));
        }
        let order_sql = stats_order_sql(&plan.order, &spec);
        binds.push(BindParam::Int(plan.limit.max(1)));
        binds.push(BindParam::Int(plan.offset.max(0)));
        let sql = format!(
            "SELECT {payload} FROM platform.bmp_peer_sessions{where_sql}{group_sql}{order_sql} LIMIT ? OFFSET ?"
        );
        return Ok((rewrite_placeholders(&sql), binds));
    }

    let order_sql = row_order_sql(&plan.order)?;
    binds.push(BindParam::Int(plan.limit.max(1)));
    binds.push(BindParam::Int(plan.offset.max(0)));
    let sql = format!(
        "SELECT to_jsonb(r) AS payload FROM \
         (SELECT {SELECT_COLUMNS} FROM platform.bmp_peer_sessions{where_sql}{order_sql} LIMIT ? OFFSET ?) r"
    );
    Ok((rewrite_placeholders(&sql), binds))
}

fn filter_condition(
    filter: &Filter,
    binds: &mut Vec<BindParam>,
    now: chrono::DateTime<Utc>,
) -> Result<String> {
    match filter.field.as_str() {
        "id" => uuid_condition("id", filter, binds),
        "router_ip"
        | "peer_ip"
        | "peer_bgp_id"
        | "peer_distinguisher"
        | "state"
        | "confidence"
        | "last_reason"
        | "connection_id"
        | "device_uid"
        | "interface_uid"
        | "interface_join_status" => text_condition(filter.field.as_str(), filter, binds, false),
        "peer_asn" | "local_asn" | "peer_type" | "last_reason_code" | "last_stream_seq" => {
            integer_condition(filter.field.as_str(), filter, binds)
        }
        "last_transition_at" | "unknown_or_down_since" | "inserted_at" | "updated_at" => {
            naive_utc_timestamp_condition(filter.field.as_str(), filter, binds, now)
        }
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for {ENTITY}: '{other}'"
        ))),
    }
}

fn naive_utc_timestamp_condition(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
    now: chrono::DateTime<Utc>,
) -> Result<String> {
    match filter.op {
        FilterOp::Eq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            if range.start == range.end {
                binds.push(BindParam::timestamptz(range.start));
                Ok(format!("{column} = (?::timestamptz AT TIME ZONE 'UTC')"))
            } else {
                binds.push(BindParam::timestamptz(range.start));
                binds.push(BindParam::timestamptz(range.end));
                Ok(format!(
                    "{column} >= (?::timestamptz AT TIME ZONE 'UTC') \
                     AND {column} <= (?::timestamptz AT TIME ZONE 'UTC')"
                ))
            }
        }
        FilterOp::NotEq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            if range.start == range.end {
                binds.push(BindParam::timestamptz(range.start));
                Ok(format!(
                    "({column} IS NULL OR {column} <> (?::timestamptz AT TIME ZONE 'UTC'))"
                ))
            } else {
                binds.push(BindParam::timestamptz(range.start));
                binds.push(BindParam::timestamptz(range.end));
                Ok(format!(
                    "({column} IS NULL OR {column} < (?::timestamptz AT TIME ZONE 'UTC') \
                     OR {column} > (?::timestamptz AT TIME ZONE 'UTC'))"
                ))
            }
        }
        FilterOp::Gt | FilterOp::Gte | FilterOp::Lt | FilterOp::Lte => {
            let ts = parse_timestamp_bound(filter.value.as_scalar()?, now)?;
            let op = match filter.op {
                FilterOp::Gt => ">",
                FilterOp::Gte => ">=",
                FilterOp::Lt => "<",
                FilterOp::Lte => "<=",
                _ => unreachable!("matched above"),
            };
            binds.push(BindParam::timestamptz(ts));
            Ok(format!("{column} {op} (?::timestamptz AT TIME ZONE 'UTC')"))
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported operator for {column}: {:?}",
            filter.op
        ))),
    }
}

fn resolve_distinct(field: &str) -> Option<&'static str> {
    match field {
        "device_uid" | "device_id" => Some("device_uid"),
        "router_ip" => Some("router_ip"),
        "peer_ip" => Some("peer_ip"),
        _ => None,
    }
}

fn resolve_group(field: &str) -> Option<(&'static str, &'static str)> {
    match field {
        "confidence" => Some(("confidence", "confidence")),
        "state" => Some(("state", "state")),
        "router_ip" => Some(("router_ip", "router_ip")),
        "peer_ip" => Some(("peer_ip", "peer_ip")),
        "peer_asn" => Some(("peer_asn", "peer_asn")),
        "local_asn" => Some(("local_asn", "local_asn")),
        "device_uid" => Some(("device_uid", "device_uid")),
        "interface_join_status" => Some(("interface_join_status", "interface_join_status")),
        _ => None,
    }
}

fn stats_order_sql(order: &[OrderClause], spec: &super::stats_common::GroupedCountSpec) -> String {
    if order.is_empty() {
        return default_order_clause(spec);
    }
    let mut parts = Vec::new();
    for clause in order {
        let expr = if let Some(agg) = spec
            .aggs
            .iter()
            .find(|agg| agg.alias.eq_ignore_ascii_case(&clause.field))
        {
            agg.sql_expr.as_str()
        } else if let Some((_, col)) = spec
            .groups
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(&clause.field))
        {
            *col
        } else {
            continue;
        };
        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        parts.push(format!("{expr} {dir}"));
    }
    if parts.is_empty() {
        return default_order_clause(spec);
    }
    for (_, col) in &spec.groups {
        if !parts.iter().any(|part| part.starts_with(col)) {
            parts.push(format!("{col} ASC NULLS LAST"));
        }
    }
    format!(" ORDER BY {}", parts.join(", "))
}

fn row_order_sql(order: &[OrderClause]) -> Result<String> {
    if order.is_empty() {
        return Ok(" ORDER BY last_transition_at DESC, id ASC".to_string());
    }
    let mut parts = Vec::with_capacity(order.len() + 1);
    for clause in order {
        let col = match clause.field.as_str() {
            "last_transition_at" | "time" => "last_transition_at",
            "unknown_or_down_since" => "unknown_or_down_since",
            "router_ip" => "router_ip",
            "peer_ip" => "peer_ip",
            "peer_asn" => "peer_asn",
            "local_asn" => "local_asn",
            "state" => "state",
            "confidence" => "confidence",
            "device_uid" => "device_uid",
            "updated_at" => "updated_at",
            "inserted_at" => "inserted_at",
            other => {
                return Err(ServiceError::InvalidRequest(format!(
                    "unsupported sort field for {ENTITY}: '{other}'"
                )));
            }
        };
        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        parts.push(format!("{col} {dir} NULLS LAST"));
    }
    if !order.iter().any(|c| c.field == "id") {
        parts.push("id ASC".to_string());
    }
    Ok(format!(" ORDER BY {}", parts.join(", ")))
}
