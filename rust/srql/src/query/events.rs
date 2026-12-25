mod filters;
mod order;
mod query;
mod rollup;
mod types;

use self::{
    filters::collect_filter_params,
    query::{build_count_query, build_query},
    rollup::{EventsRollupPayload, bind_param_from_rollup, build_rollup_stats_query},
};
use super::{
    BindParam, QueryPlan, bind_sql_param, rewrite_placeholders,
    stats_common::{
        GroupedCountSpec, group_by_clause, grouped_order_clause, jsonb_payload_expr,
        parse_grouped_count_spec, sanitize_stats_alias,
    },
};
use crate::{
    error::{Result, ServiceError},
    models::EventRow,
    parser::{Entity, OrderClause, split_stats_group_by},
    time::TimeRange,
};
use diesel::prelude::*;
use diesel_async::{AsyncPgConnection, RunQueryDsl};

pub(super) fn event_ids(filter: &crate::parser::Filter) -> Result<Vec<uuid::Uuid>> {
    let values = filter.value.as_list()?;
    if !(1..=20).contains(&values.len()) {
        return Err(ServiceError::InvalidRequest(
            "event ID set requires 1 to 20 UUIDs".into(),
        ));
    }
    values
        .iter()
        .map(|value| {
            uuid::Uuid::parse_str(value)
                .map_err(|_| ServiceError::InvalidRequest("event ID must be a valid UUID".into()))
        })
        .collect()
}

pub(super) async fn execute(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<serde_json::Value>> {
    ensure_entity(plan)?;

    if let Some(rollup_sql) = build_rollup_stats_query(plan)? {
        let query = rollup_sql.to_boxed_query();
        let rows: Vec<EventsRollupPayload> = query
            .load::<EventsRollupPayload>(conn)
            .await
            .map_err(|err| ServiceError::Internal(err.into()))?;

        return Ok(rows
            .into_iter()
            .filter_map(|row| row.payload.map(serde_json::Value::from))
            .collect());
    }

    if let Some(spec) = parse_grouped_stats(plan)? {
        let sql = build_grouped_stats_sql(plan, &spec)?;
        let mut params = Vec::new();
        push_event_filter_params(&mut params, plan)?;
        let mut query = diesel::sql_query(sql).into_boxed();
        for param in params {
            query = bind_sql_param(query, param)?;
        }
        let rows: Vec<EventsRollupPayload> = query
            .load::<EventsRollupPayload>(conn)
            .await
            .map_err(|err| ServiceError::Internal(err.into()))?;
        return Ok(rows
            .into_iter()
            .filter_map(|row| row.payload.map(serde_json::Value::from))
            .collect());
    }

    if let Some(alias) = count_stats_alias(plan)? {
        let total = build_count_query(plan)?
            .count()
            .get_result::<i64>(conn)
            .await
            .map_err(|err| ServiceError::Internal(err.into()))?;

        let mut row = serde_json::json!({"count": total, "total": total});
        row[alias.as_str()] = serde_json::json!(total);
        return Ok(vec![row]);
    }

    let query = build_query(plan)?;
    let rows: Vec<EventRow> = query
        .select(EventRow::as_select())
        .limit(plan.limit)
        .offset(plan.offset)
        .load::<EventRow>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows.into_iter().map(EventRow::into_json).collect())
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    ensure_entity(plan)?;

    if let Some(rollup_sql) = build_rollup_stats_query(plan)? {
        let sql = rewrite_placeholders(&rollup_sql.sql);
        let params = rollup_sql
            .binds
            .into_iter()
            .map(bind_param_from_rollup)
            .collect();
        return Ok((sql, params));
    }

    if let Some(spec) = parse_grouped_stats(plan)? {
        let sql = build_grouped_stats_sql(plan, &spec)?;
        let mut params = Vec::new();
        push_event_filter_params(&mut params, plan)?;
        return Ok((sql, params));
    }

    if count_stats_alias(plan)?.is_some() {
        let query = build_count_query(plan)?.count();
        let sql = super::diesel_sql(&query)?;

        let mut params = Vec::new();
        push_event_filter_params(&mut params, plan)?;

        #[cfg(any(test, debug_assertions))]
        {
            let bind_count = super::diesel_bind_count(&query)?;
            if bind_count != params.len() {
                return Err(ServiceError::Internal(anyhow::anyhow!(
                    "bind count mismatch (diesel {bind_count} vs params {})",
                    params.len()
                )));
            }
        }

        return Ok((sql, params));
    }

    let query = build_query(plan)?.limit(plan.limit).offset(plan.offset);
    let sql = super::diesel_sql(&query)?;

    let mut params = Vec::new();
    push_event_filter_params(&mut params, plan)?;
    super::reconcile_limit_offset_binds(&sql, &mut params, plan.limit, plan.offset)?;

    #[cfg(any(test, debug_assertions))]
    {
        let bind_count = super::diesel_bind_count(&query)?;
        if bind_count != params.len() {
            return Err(ServiceError::Internal(anyhow::anyhow!(
                "bind count mismatch (diesel {bind_count} vs params {})",
                params.len()
            )));
        }
    }

    Ok((sql, params))
}

fn push_event_filter_params(params: &mut Vec<BindParam>, plan: &QueryPlan) -> Result<()> {
    if let Some(TimeRange { start, end }) = &plan.time_range {
        params.push(BindParam::timestamptz(*start));
        params.push(BindParam::timestamptz(*end));
    }

    for filter in &plan.filters {
        collect_filter_params(params, filter)?;
    }

    Ok(())
}

fn parse_grouped_stats(plan: &QueryPlan) -> Result<Option<GroupedCountSpec>> {
    let raw = match plan.stats.as_ref().map(|s| s.as_raw().trim()) {
        Some(raw) if !raw.is_empty() => raw,
        _ => return Ok(None),
    };
    let (_, group_part) = split_stats_group_by(raw);
    if group_part.is_none() {
        return Ok(None);
    }
    parse_grouped_count_spec(raw, "events", false, |_| None, resolve_event_group).map(Some)
}

fn resolve_event_group(field: &str) -> Option<(&'static str, &'static str)> {
    match field {
        "severity_id" => Some(("severity_id", "src.severity_id")),
        "log_name" => Some(("log_name", "src.log_name")),
        "device" | "device_uid" => Some((
            "device",
            "COALESCE(NULLIF(src.device->>'uid', ''), NULLIF(src.metadata #>> '{service_radar,device_uid}', ''), 'Unknown')",
        )),
        _ => None,
    }
}

fn build_grouped_stats_sql(plan: &QueryPlan, spec: &GroupedCountSpec) -> Result<String> {
    let inner = super::diesel_sql(&build_count_query(plan)?)?;
    let payload = jsonb_payload_expr(spec);
    let group_sql = group_by_clause(&spec.groups);
    let order = plan
        .order
        .iter()
        .map(|clause| OrderClause {
            field: resolve_event_group(&clause.field.to_ascii_lowercase())
                .map_or_else(|| clause.field.clone(), |(key, _)| key.to_string()),
            direction: clause.direction,
        })
        .collect::<Vec<_>>();
    let order_sql = grouped_order_clause(&order, spec);
    let limit = plan.limit.max(1);
    let offset = plan.offset.max(0);
    Ok(format!(
        "SELECT {payload} FROM ({inner}) src{group_sql}{order_sql} LIMIT {limit} OFFSET {offset}"
    ))
}

fn count_stats_alias(plan: &QueryPlan) -> Result<Option<String>> {
    let stats = match plan.stats.as_ref() {
        Some(stats) => stats.as_raw().trim(),
        None => return Ok(None),
    };

    if stats.is_empty() {
        return Ok(None);
    }

    let normalized = stats.to_ascii_lowercase();
    let alias = ["count() as ", "count(*) as "]
        .iter()
        .find(|prefix| normalized.starts_with(*prefix))
        .map(|prefix| &stats[prefix.len()..]);

    match alias {
        Some(alias) => sanitize_stats_alias(alias, "events").map(Some),
        None => Err(ServiceError::InvalidRequest(format!(
            "events stats only support count() as total, got: {stats}"
        ))),
    }
}

fn ensure_entity(plan: &QueryPlan) -> Result<()> {
    match plan.entity {
        Entity::Events => Ok(()),
        Entity::SecurityFindings | Entity::ScanActivity | Entity::DnsActivity => {
            if plan.filters.iter().any(|filter| {
                filter.field == "id" && matches!(filter.op, crate::parser::FilterOp::In)
            }) {
                return Err(ServiceError::InvalidRequest(
                    "id lists are only supported for events".into(),
                ));
            }
            Ok(())
        }
        _ => Err(ServiceError::InvalidRequest(
            "entity not supported by events query".into(),
        )),
    }
}
