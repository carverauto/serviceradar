//! SRQL queries for control-plane routing observability and persisted L2
//! switching inventory entities:
//!
//! - `in:bgp_peers` -> `platform.routing_bgp_peers`
//! - `in:igp_adjacencies` -> `platform.routing_igp_adjacencies`
//! - `in:bfd_sessions` -> `platform.routing_bfd_sessions`
//! - `in:l2vpn_services` -> `platform.routing_l2vpn_services`
//! - `in:vlans` -> `platform.device_vlans`
//! - `in:stp_ports` -> `platform.device_stp_ports`
//! - `in:arp_entries` -> `platform.device_arp_entries`
//! - `in:fdb_entries` -> `platform.device_fdb_entries`
//! - `in:subnets` -> current-revision configured prefixes (`platform.network_config_interface_facts`
//!   joined to latest `platform.network_config_revisions` per device)

use super::{
    BindParam, QueryPlan,
    advisory::{
        bool_condition, integer_condition, numeric_condition, reject_downsample_and_rollup,
        text_condition,
    },
    bind_sql_param,
    identity::JsonPayload,
    rewrite_placeholders,
    stats_common::{
        group_by_clause, grouped_order_clause, jsonb_payload_expr, parse_grouped_count_spec,
    },
};
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp, FilterValue, OrderClause, OrderDirection},
};
use diesel::{pg::Pg, sql_query};
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

#[path = "routing_l2_specs.rs"]
mod specs;

use specs::{EntitySpec, spec_for};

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
    let spec = spec_for(&plan.entity)?;
    reject_downsample_and_rollup(plan, spec.name)?;

    let mut binds = Vec::new();
    let mut conditions = Vec::new();

    if let Some(range) = &plan.time_range {
        conditions.push(format!(
            "{col} >= (?::timestamptz AT TIME ZONE 'UTC') \
             AND {col} <= (?::timestamptz AT TIME ZONE 'UTC')",
            col = spec.time_column
        ));
        binds.push(BindParam::timestamptz(range.start));
        binds.push(BindParam::timestamptz(range.end));
    }

    for filter in &plan.filters {
        conditions.push(filter_condition(&spec, filter, &mut binds)?);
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
        let stats_spec = parse_grouped_count_spec(
            raw_stats,
            spec.name,
            true,
            |field| resolve_stats_column(&spec, field),
            |field| resolve_stats_column(&spec, field).map(|col| (col, col)),
        )?;
        let payload = jsonb_payload_expr(&stats_spec);
        let group_sql = group_by_clause(&stats_spec.groups);
        if stats_spec.groups.is_empty() {
            let sql = format!("SELECT {payload} FROM {}{where_sql}", spec.from_sql);
            return Ok((rewrite_placeholders(&sql), binds));
        }
        let order_sql = grouped_order_clause(&plan.order, &stats_spec);
        binds.push(BindParam::Int(plan.limit.max(1)));
        binds.push(BindParam::Int(plan.offset.max(0)));
        let sql = format!(
            "SELECT {payload} FROM {}{where_sql}{group_sql}{order_sql} LIMIT ? OFFSET ?",
            spec.from_sql
        );
        return Ok((rewrite_placeholders(&sql), binds));
    }

    let order_sql = order_clause(&spec, &plan.order)?;
    binds.push(BindParam::Int(plan.limit.max(1)));
    binds.push(BindParam::Int(plan.offset.max(0)));
    let sql = format!(
        "SELECT to_jsonb(r) AS payload FROM \
         (SELECT {} FROM {}{}{order_sql} LIMIT ? OFFSET ?) r",
        spec.select_columns, spec.from_sql, where_sql
    );
    Ok((rewrite_placeholders(&sql), binds))
}

fn resolve_stats_column(spec: &EntitySpec, raw: &str) -> Option<&'static str> {
    let normalized = match raw {
        "mac" if spec.mac_fields.contains(&"mac_address") => "mac_address",
        "flapping" if spec.bool_fields.contains(&"is_flapping") => "is_flapping",
        other => other,
    };

    for list in [
        spec.text_fields,
        spec.int_fields,
        spec.float_fields,
        spec.bool_fields,
        spec.mac_fields,
    ] {
        if let Some(&col) = list.iter().find(|&&c| c == normalized) {
            return Some(col);
        }
    }
    None
}

fn canonicalize_mac(raw: &str) -> String {
    let trimmed = raw.trim();
    let hex: String = trimmed
        .chars()
        .filter(|c| !matches!(c, ':' | '-' | '.' | ' ' | '\t'))
        .map(|c| c.to_ascii_lowercase())
        .collect();

    if hex.len() == 12 && hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        format!(
            "{}:{}:{}:{}:{}:{}",
            &hex[0..2],
            &hex[2..4],
            &hex[4..6],
            &hex[6..8],
            &hex[8..10],
            &hex[10..12]
        )
    } else {
        trimmed.to_ascii_lowercase()
    }
}

fn mac_condition(field: &str, filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.op {
        FilterOp::Eq => {
            let mac = canonicalize_mac(filter.value.as_scalar()?);
            binds.push(BindParam::Text(mac));
            Ok(format!("lower({field}) = ?"))
        }
        FilterOp::NotEq => {
            let mac = canonicalize_mac(filter.value.as_scalar()?);
            binds.push(BindParam::Text(mac));
            Ok(format!("lower({field}) <> ?"))
        }
        FilterOp::Like => {
            let pat = filter.value.as_scalar()?.trim().to_ascii_lowercase();
            binds.push(BindParam::Text(pat));
            Ok(format!("lower({field}) LIKE ?"))
        }
        FilterOp::NotLike => {
            let pat = filter.value.as_scalar()?.trim().to_ascii_lowercase();
            binds.push(BindParam::Text(pat));
            Ok(format!("lower({field}) NOT LIKE ?"))
        }
        FilterOp::In | FilterOp::NotIn => {
            let values: Vec<String> = match &filter.value {
                FilterValue::List(items) => items.iter().map(|s| canonicalize_mac(s)).collect(),
                FilterValue::Scalar(s) => vec![canonicalize_mac(s)],
            };
            if values.is_empty() {
                return Err(ServiceError::InvalidRequest(format!(
                    "empty list for filter '{field}'"
                )));
            }
            binds.push(BindParam::TextArray(values));
            if matches!(filter.op, FilterOp::In) {
                Ok(format!("lower({field}) = ANY(?)"))
            } else {
                Ok(format!("NOT (lower({field}) = ANY(?))"))
            }
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported operator for MAC filter '{field}'"
        ))),
    }
}

fn filter_condition(
    spec: &EntitySpec,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<String> {
    let raw_field = filter.field.as_str();
    let field = match raw_field {
        "mac" if spec.mac_fields.contains(&"mac_address") => "mac_address",
        "flapping" if spec.bool_fields.contains(&"is_flapping") => "is_flapping",
        other => other,
    };

    if spec.mac_fields.contains(&field) {
        return mac_condition(field, filter, binds);
    }

    if spec.text_fields.contains(&field) {
        return text_condition(field, filter, binds, false);
    }

    if spec.int_fields.contains(&field) {
        return integer_condition(field, filter, binds);
    }

    if spec.float_fields.contains(&field) {
        return numeric_condition(field, filter, binds);
    }

    if spec.bool_fields.contains(&field) {
        return bool_condition(field, filter, binds);
    }

    Err(ServiceError::InvalidRequest(format!(
        "unsupported filter field for {}: '{raw_field}'",
        spec.name
    )))
}

fn order_clause(spec: &EntitySpec, order: &[OrderClause]) -> Result<String> {
    if order.is_empty() {
        return Ok(format!(" ORDER BY {}, id ASC", spec.default_order));
    }
    let mut parts = Vec::with_capacity(order.len() + 1);
    for clause in order {
        let field = clause.field.as_str();
        if !spec.sort_fields.contains(&field) {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported sort field for {}: '{field}'",
                spec.name
            )));
        }
        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        parts.push(format!("{field} {dir} NULLS LAST"));
    }
    parts.push("id ASC".to_string());
    Ok(format!(" ORDER BY {}", parts.join(", ")))
}

#[cfg(test)]
#[path = "routing_l2_tests.rs"]
mod tests;
