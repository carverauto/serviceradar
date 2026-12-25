//! `in:deleted_device_sightings` -- what still finds a device an operator deleted.
//!
//! One row per deleted device, observer kind and observer reference. A repeat
//! updates the row, so this is current state in CNPG, with or without the
//! StarRocks telemetry warehouse. Each row carries the deleted device's own name,
//! addresses and deletion beside what the observer reported, because a different
//! device may be answering at the address now.
//!
//! The time columns are `timestamp without time zone` holding UTC. They are
//! projected and compared as UTC explicitly, so the answer does not depend on
//! the session's time zone.

use super::{
    BuiltSql, JsonPayload, numeric_condition, order_by, rewrite_placeholders, scalar_bool,
    text_condition,
};
use crate::{
    error::{Result, ServiceError},
    parser::{Entity, Filter, FilterOp, FilterValue, split_stats_group_by},
    query::{BindParam, QueryPlan, bind_sql_param, normalize_mac_value, validate_stats_alias},
    time::TimeRange,
};
use chrono::{DateTime, Utc};
use diesel::pg::Pg;
use diesel::sql_query;
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

const ORDERABLE: &[(&str, &str)] = &[
    ("last_seen_at", "s.last_seen_at"),
    ("time", "s.last_seen_at"),
    ("first_seen_at", "s.first_seen_at"),
    ("acknowledged_at", "s.acknowledged_at"),
    ("seen_count", "s.seen_count"),
    ("device_uid", "s.device_uid"),
    ("observer_kind", "s.observer_kind"),
    ("observer_ref", "s.observer_ref"),
    ("address", "s.address"),
    ("hostname", "s.hostname"),
    ("acknowledged", "s.acknowledged"),
];

const GROUPABLE: &[(&str, &str)] = &[
    ("observer_kind", "s.observer_kind"),
    ("observer_ref", "s.observer_ref"),
    ("device_uid", "s.device_uid"),
    ("address", "s.address"),
    ("acknowledged", "s.acknowledged"),
];

pub(in crate::query) async fn execute(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<Value>> {
    // Execute exactly the SQL translate returns; see device_revival_audit.
    let (sql, binds) = to_sql_and_params(plan)?;
    let mut query = sql_query(&sql).into_boxed::<Pg>();
    for bind in binds {
        query = bind_sql_param(query, bind)?;
    }

    let rows: Vec<JsonPayload> = query
        .load::<JsonPayload>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows
        .into_iter()
        .map(|row| Value::from(row.payload))
        .collect())
}

pub(in crate::query) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    ensure_entity(plan)?;
    let built = match &plan.stats {
        Some(stats) => build_stats_sql(plan, stats.as_raw())?,
        None => build_row_sql(plan)?,
    };
    Ok((rewrite_placeholders(&built.sql), built.binds))
}

fn ensure_entity(plan: &QueryPlan) -> Result<()> {
    if !matches!(plan.entity, Entity::DeletedDeviceSightings) {
        return Err(ServiceError::InvalidRequest(
            "entity not supported by deleted_device_sightings query".into(),
        ));
    }
    if plan.downsample.is_some() || plan.rollup_stats.is_some() {
        return Err(ServiceError::InvalidRequest(
            "deleted_device_sightings does not support downsample or rollup_stats".into(),
        ));
    }
    Ok(())
}

fn build_row_sql(plan: &QueryPlan) -> Result<BuiltSql> {
    let (where_sql, mut binds) = where_clause(plan)?;
    let order_sql = order_by(&plan.order, ORDERABLE, "s.last_seen_at DESC")?;

    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

    // `id` breaks ties, so that offset pages neither repeat nor skip a row.
    let sql = format!(
        "SELECT to_jsonb(sub) AS payload FROM (\
           SELECT s.id, s.device_uid, s.observer_kind, s.observer_ref, \
                  s.address, s.hostname, s.mac, \
                  s.first_seen_at AT TIME ZONE 'UTC' AS first_seen_at, \
                  s.last_seen_at AT TIME ZONE 'UTC' AS last_seen_at, \
                  s.seen_count, s.acknowledged, \
                  s.acknowledged_at AT TIME ZONE 'UTC' AS acknowledged_at, \
                  s.acknowledged_by, s.acknowledged_hostname, s.acknowledged_mac, \
                  d.name AS device_name, d.hostname AS device_hostname, \
                  d.ip AS device_ip, d.mac AS device_mac, \
                  d.deleted_at AT TIME ZONE 'UTC' AS deleted_at, \
                  d.deleted_by, d.deleted_reason \
           FROM platform.deleted_device_sightings s \
           JOIN platform.ocsf_devices d ON d.uid = s.device_uid\
           {where_sql} \
           ORDER BY {order_sql}, s.id ASC \
           LIMIT ? OFFSET ?\
         ) sub"
    );

    Ok(BuiltSql { sql, binds })
}

/// `stats:count() as <alias> [by <field>[, <field>]]`.
fn build_stats_sql(plan: &QueryPlan, raw: &str) -> Result<BuiltSql> {
    let (alias, groups) = parse_stats(raw)?;
    let (where_sql, mut binds) = where_clause(plan)?;

    let mut pairs: Vec<String> = groups
        .iter()
        .map(|(field, column)| format!("'{field}', {column}"))
        .collect();
    pairs.push(format!("'{alias}', COUNT(*)"));

    let columns = groups
        .iter()
        .map(|(_, column)| *column)
        .collect::<Vec<_>>()
        .join(", ");
    let group_sql = if groups.is_empty() {
        String::new()
    } else {
        let mut sortable = groups.clone();
        sortable.push((alias.as_str(), "COUNT(*)"));
        let order_sql = order_by(&plan.order, &sortable, "COUNT(*) DESC")?;
        format!(" GROUP BY {columns} ORDER BY {order_sql}, {columns}")
    };

    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

    let sql = format!(
        "SELECT jsonb_build_object({}) AS payload \
         FROM platform.deleted_device_sightings s{where_sql}{group_sql} \
         LIMIT ? OFFSET ?",
        pairs.join(", ")
    );

    Ok(BuiltSql { sql, binds })
}

type GroupColumn = (&'static str, &'static str);

fn parse_stats(raw: &str) -> Result<(String, Vec<GroupColumn>)> {
    let (aggregation, group_by) = split_stats_group_by(raw);
    let aggregation = aggregation.to_ascii_lowercase();
    let tokens: Vec<&str> = aggregation.split_whitespace().collect();
    let ["count()", "as", alias] = tokens.as_slice() else {
        return Err(ServiceError::InvalidRequest(
            "deleted_device_sightings stats must be of the form 'count() as alias'".into(),
        ));
    };
    validate_stats_alias(alias)?;

    let mut groups: Vec<GroupColumn> = Vec::new();
    for field in group_by.iter().flat_map(|fields| fields.split(',')) {
        let field = field.trim();
        let group = GROUPABLE
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case(field))
            .ok_or_else(|| {
                ServiceError::InvalidRequest(format!(
                    "unsupported deleted_device_sightings stats group field '{field}'"
                ))
            })?;
        groups.push(*group);
    }

    if groups.iter().any(|(name, _)| name == alias) {
        return Err(ServiceError::InvalidRequest(format!(
            "stats alias '{alias}' is also a group field"
        )));
    }

    Ok((alias.to_string(), groups))
}

fn where_clause(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    let mut binds = Vec::new();
    let mut parts: Vec<String> = Vec::new();

    if let Some(TimeRange { start, end }) = &plan.time_range {
        parts.push(timestamp_comparison(
            "s.last_seen_at",
            ">=",
            *start,
            &mut binds,
        ));
        parts.push(timestamp_comparison(
            "s.last_seen_at",
            "<=",
            *end,
            &mut binds,
        ));
    }

    for filter in &plan.filters {
        parts.push(filter_condition(filter, &mut binds)?);
    }

    let where_sql = if parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", parts.join(" AND "))
    };
    Ok((where_sql, binds))
}

fn filter_condition(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.field.as_str() {
        "id" => text_condition("s.id::text", filter, binds),
        "device_uid" | "device_id" | "device" | "uid" => {
            text_condition("s.device_uid", filter, binds)
        }
        "address" | "ip" => text_condition("s.address", filter, binds),
        "hostname" => text_condition("s.hostname", filter, binds),
        "mac" => text_condition("s.mac", &stored_mac_filter(filter)?, binds),
        "observer_kind" | "kind" => text_condition("s.observer_kind", filter, binds),
        "observer_ref" | "observer" => text_condition("s.observer_ref", filter, binds),
        "acknowledged" => acknowledged_condition(filter),
        "acknowledged_by" => text_condition("s.acknowledged_by", filter, binds),
        "seen_count" => numeric_condition("s.seen_count", filter, binds),
        "first_seen_at" => timestamp_condition("s.first_seen_at", filter, binds),
        "last_seen_at" => timestamp_condition("s.last_seen_at", filter, binds),
        "acknowledged_at" => timestamp_condition("s.acknowledged_at", filter, binds),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported deleted_device_sightings filter '{other}'"
        ))),
    }
}

/// Written without a bind so that the planner can use the partial index on
/// unacknowledged rows.
fn acknowledged_condition(filter: &Filter) -> Result<String> {
    let value = scalar_bool(filter)?;
    let wanted = match filter.op {
        FilterOp::Eq => value,
        FilterOp::NotEq => !value,
        _ => {
            return Err(ServiceError::InvalidRequest(
                "acknowledged filter only supports equality".into(),
            ));
        }
    };
    Ok(if wanted {
        "s.acknowledged".to_string()
    } else {
        "NOT s.acknowledged".to_string()
    })
}

/// MACs are stored as twelve upper-case hex digits, so any notation the caller
/// writes is reduced to that first.
fn stored_mac_filter(filter: &Filter) -> Result<Filter> {
    let stored = |raw: &str| {
        normalize_mac_value(raw, raw.contains('%')).map(|value| value.to_ascii_uppercase())
    };
    let value = match &filter.value {
        FilterValue::Scalar(raw) => FilterValue::Scalar(stored(raw)?),
        FilterValue::List(values) => FilterValue::List(
            values
                .iter()
                .map(|raw| stored(raw))
                .collect::<Result<Vec<_>>>()?,
        ),
    };
    Ok(Filter {
        field: filter.field.clone(),
        op: filter.op.clone(),
        value,
    })
}

fn timestamp_condition(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<String> {
    let operator = match filter.op {
        FilterOp::Eq => "=",
        FilterOp::NotEq => "<>",
        FilterOp::Gt => ">",
        FilterOp::Gte => ">=",
        FilterOp::Lt => "<",
        FilterOp::Lte => "<=",
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "{} supports equality and ordered comparisons",
                filter.field
            )));
        }
    };
    let raw = filter.value.as_scalar()?;
    let value = DateTime::parse_from_rfc3339(raw).map_err(|_| {
        ServiceError::InvalidRequest(format!(
            "{} expects an RFC3339 timestamp, got '{raw}'",
            filter.field
        ))
    })?;
    Ok(timestamp_comparison(
        column,
        operator,
        value.with_timezone(&Utc),
        binds,
    ))
}

fn timestamp_comparison(
    column: &str,
    operator: &str,
    value: DateTime<Utc>,
    binds: &mut Vec<BindParam>,
) -> String {
    binds.push(BindParam::timestamptz(value));
    format!("{column} {operator} (?::timestamptz AT TIME ZONE 'UTC')")
}
