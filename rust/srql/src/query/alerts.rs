use super::{
    BindParam, QueryPlan, bind_sql_param,
    stats_common::{
        GroupedCountSpec, group_by_clause, grouped_order_clause, jsonb_payload_expr,
        parse_grouped_count_spec,
    },
};
use crate::{
    error::{Result, ServiceError},
    models::AlertRow,
    parser::{Entity, Filter, OrderClause, OrderDirection},
    schema::alerts::dsl::{
        acknowledged_by as col_acknowledged_by, agent_uid as col_agent_uid, alerts,
        comparison as col_comparison, description as col_description, device_uid as col_device_uid,
        escalation_reason as col_escalation_reason, event_id as col_event_id, id as col_id,
        metric_name as col_metric_name, resolved_at as col_resolved_at,
        resolved_by as col_resolved_by, severity as col_severity, source_id as col_source_id,
        source_type as col_source_type, status as col_status, title as col_title,
        triggered_at as col_triggered_at,
    },
    time::TimeRange,
};
use diesel::PgTextExpressionMethods;
use diesel::dsl::sql;
use diesel::expression::SqlLiteral;
use diesel::pg::Pg;
use diesel::prelude::*;
use diesel::query_builder::{AsQuery, BoxedSelectStatement, FromClause};
use diesel::sql_types::{Integer, Nullable, Text};
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use uuid::Uuid;

type AlertsTable = crate::schema::alerts::table;
type AlertsFromClause = FromClause<AlertsTable>;
type AlertsQuery<'a> =
    BoxedSelectStatement<'a, <AlertsTable as AsQuery>::SqlType, AlertsFromClause, Pg>;

pub(super) async fn execute(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<serde_json::Value>> {
    ensure_entity(plan)?;

    if let Some(stats) = &plan.stats {
        let spec = parse_stats_spec(stats.as_raw())?;
        let sql = build_stats_sql(plan, &spec)?;

        let mut query = diesel::sql_query(sql).into_boxed();
        for bind in stats_binds(plan)? {
            query = bind_sql_param(query, bind)?;
        }

        let rows: Vec<AlertStatsPayload> = query
            .load::<AlertStatsPayload>(conn)
            .await
            .map_err(|err| ServiceError::Internal(err.into()))?;

        return Ok(rows
            .into_iter()
            .filter_map(|row| row.payload.map(serde_json::Value::from))
            .collect());
    }

    let query = build_query(plan)?;
    let rows: Vec<AlertRow> = query
        .select(AlertRow::as_select())
        .limit(plan.limit)
        .offset(plan.offset)
        .load::<AlertRow>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows.into_iter().map(AlertRow::into_json).collect())
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    ensure_entity(plan)?;

    if let Some(stats) = &plan.stats {
        let spec = parse_stats_spec(stats.as_raw())?;
        // No limit/offset reconciliation: the stats SQL interpolates its LIMIT
        // and has no OFFSET, so the binds are exactly the inner query's.
        return Ok((build_stats_sql(plan, &spec)?, stats_binds(plan)?));
    }

    // Postgrex.Result has no type metadata. A raw UUID can be valid UTF-8,
    // indistinguishable from a title with the same bytes. Cast only the row
    // projection so filters, ordering and the native Rust reader keep UUIDs.
    // Keep names visible to the mobile contract reader outside each CAST.
    use crate::schema::alerts as a;
    let query = build_query(plan)?
        .select((
            sql::<Text>(r#"CAST("alerts"."id" AS text) AS id"#),
            a::title,
            a::description,
            a::severity,
            a::status,
            a::source_type,
            a::source_id,
            sql::<Nullable<Text>>(
                r#"CAST("alerts"."service_check_id" AS text) AS service_check_id"#,
            ),
            a::device_uid,
            a::agent_uid,
            sql::<Nullable<Text>>(r#"CAST("alerts"."event_id" AS text) AS event_id"#),
            a::event_time,
            a::metric_name,
            a::metric_value,
            a::threshold_value,
            a::comparison,
            a::triggered_at,
            a::acknowledged_at,
            a::acknowledged_by,
            a::resolved_at,
            a::resolved_by,
            a::resolution_note,
            a::escalated_at,
            a::escalation_level,
            a::escalation_reason,
            a::notification_count,
            a::last_notification_at,
            a::suppressed_until,
            a::snooze_until,
            a::metadata,
            a::tags,
            a::created_at,
            a::updated_at,
        ))
        .limit(plan.limit)
        .offset(plan.offset);
    let sql = super::diesel_sql(&query)?;

    let mut params = Vec::new();
    if let Some(TimeRange { start, end }) = &plan.time_range {
        params.push(BindParam::timestamptz(*start));
        params.push(BindParam::timestamptz(*end));
    }

    for filter in &plan.filters {
        collect_filter_params(&mut params, filter)?;
    }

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

fn ensure_entity(plan: &QueryPlan) -> Result<()> {
    match plan.entity {
        Entity::Alerts => Ok(()),
        _ => Err(ServiceError::InvalidRequest(
            "entity not supported by alerts query".into(),
        )),
    }
}

fn build_query(plan: &QueryPlan) -> Result<AlertsQuery<'static>> {
    let mut query = alerts.into_boxed::<Pg>();

    // Use triggered_at for time-based filtering (primary timestamp for alerts)
    if let Some(TimeRange { start, end }) = &plan.time_range {
        query = query.filter(col_triggered_at.ge(*start).and(col_triggered_at.le(*end)));
    }

    for filter in &plan.filters {
        query = apply_filter(query, filter)?;
    }

    Ok(apply_ordering(query, &plan.order))
}

fn apply_filter<'a>(mut query: AlertsQuery<'a>, filter: &Filter) -> Result<AlertsQuery<'a>> {
    match filter.field.as_str() {
        "event_id" if matches!(filter.op, crate::parser::FilterOp::In) => {
            // Use scalar UUID binds across both executors. Group the ORs
            // inside one predicate so other filters still apply to every ID.
            type Predicate = Box<
                dyn BoxableExpression<
                        AlertsTable,
                        Pg,
                        SqlType = diesel::sql_types::Nullable<diesel::sql_types::Bool>,
                    >,
            >;
            let ids = super::events::event_ids(filter)?;
            let mut matches: Predicate = Box::new(col_event_id.eq(ids[0]));
            for id in &ids[1..] {
                matches = Box::new(matches.or(col_event_id.eq(*id)));
            }
            query = query.filter(matches);
        }
        "id" | "event_id" => {
            let value = filter.value.as_scalar()?;
            let uuid = Uuid::parse_str(value).map_err(|_| {
                ServiceError::InvalidRequest(format!("{} must be a valid UUID", filter.field))
            })?;
            query = match (filter.field.as_str(), &filter.op) {
                ("id", crate::parser::FilterOp::Eq) => query.filter(col_id.eq(uuid)),
                ("id", crate::parser::FilterOp::NotEq) => query.filter(col_id.ne(uuid)),
                ("event_id", crate::parser::FilterOp::Eq) => query.filter(col_event_id.eq(uuid)),
                ("event_id", crate::parser::FilterOp::NotEq) => {
                    query.filter(col_event_id.is_null().or(col_event_id.ne(uuid)))
                }
                _ => {
                    return Err(ServiceError::InvalidRequest(format!(
                        "{} filter only supports equality comparisons",
                        filter.field
                    )));
                }
            };
        }
        "title" => {
            query = apply_text_filter!(query, filter, col_title)?;
        }
        "description" => {
            query = apply_text_filter!(query, filter, col_description)?;
        }
        "severity" => {
            query = apply_text_filter!(query, filter, col_severity)?;
        }
        "status" => {
            query = apply_text_filter!(query, filter, col_status)?;
        }
        "source_type" => {
            query = apply_text_filter!(query, filter, col_source_type)?;
        }
        "source_id" => {
            query = apply_text_filter!(query, filter, col_source_id)?;
        }
        "device_uid" => {
            query = apply_text_filter!(query, filter, col_device_uid)?;
        }
        "agent_uid" => {
            query = apply_text_filter!(query, filter, col_agent_uid)?;
        }
        "metric_name" => {
            query = apply_text_filter!(query, filter, col_metric_name)?;
        }
        "comparison" => {
            query = apply_text_filter!(query, filter, col_comparison)?;
        }
        "acknowledged_by" => {
            query = apply_text_filter!(query, filter, col_acknowledged_by)?;
        }
        "resolved_by" => {
            query = apply_text_filter!(query, filter, col_resolved_by)?;
        }
        "escalation_reason" => {
            query = apply_text_filter!(query, filter, col_escalation_reason)?;
        }
        other => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported filter field for alerts: '{other}'"
            )));
        }
    }

    Ok(query)
}

fn collect_text_params(params: &mut Vec<BindParam>, filter: &Filter) -> Result<()> {
    match filter.op {
        crate::parser::FilterOp::Eq
        | crate::parser::FilterOp::NotEq
        | crate::parser::FilterOp::Like
        | crate::parser::FilterOp::NotLike => {
            params.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
            Ok(())
        }
        crate::parser::FilterOp::In | crate::parser::FilterOp::NotIn => {
            let values = filter.value.as_list()?.to_vec();
            if values.is_empty() {
                return Ok(());
            }
            params.push(BindParam::TextArray(values));
            Ok(())
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported operator for text filter: {:?}",
            filter.op
        ))),
    }
}

fn collect_filter_params(params: &mut Vec<BindParam>, filter: &Filter) -> Result<()> {
    match filter.field.as_str() {
        "event_id" if matches!(filter.op, crate::parser::FilterOp::In) => {
            params.extend(
                super::events::event_ids(filter)?
                    .into_iter()
                    .map(BindParam::Uuid),
            );
            Ok(())
        }
        "id" | "event_id" => {
            let value = filter.value.as_scalar()?;
            let uuid = Uuid::parse_str(value).map_err(|_| {
                ServiceError::InvalidRequest(format!("{} must be a valid UUID", filter.field))
            })?;
            params.push(BindParam::Uuid(uuid));
            Ok(())
        }
        "title" | "description" | "severity" | "status" | "source_type" | "source_id"
        | "device_uid" | "agent_uid" | "metric_name" | "comparison" | "acknowledged_by"
        | "resolved_by" | "escalation_reason" => collect_text_params(params, filter),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for alerts: '{other}'"
        ))),
    }
}

/// Severity as a number, so that `desc` means worst first.
fn severity_rank() -> SqlLiteral<Integer> {
    sql::<Integer>(
        r#"CASE "alerts"."severity" WHEN 'emergency' THEN 4 WHEN 'critical' THEN 3 WHEN 'warning' THEN 2 WHEN 'info' THEN 1 ELSE 0 END"#,
    )
}

fn apply_ordering<'a>(mut query: AlertsQuery<'a>, order: &[OrderClause]) -> AlertsQuery<'a> {
    for clause in order {
        query = match clause.field.as_str() {
            "triggered_at" | "timestamp" => match clause.direction {
                OrderDirection::Asc => query.then_order_by(col_triggered_at.asc()),
                OrderDirection::Desc => query.then_order_by(col_triggered_at.desc()),
            },
            "resolved_at" => match clause.direction {
                OrderDirection::Asc => query.then_order_by(col_resolved_at.asc().nulls_last()),
                OrderDirection::Desc => query.then_order_by(col_resolved_at.desc().nulls_last()),
            },
            "severity" => match clause.direction {
                OrderDirection::Asc => query.then_order_by(severity_rank().asc()),
                OrderDirection::Desc => query.then_order_by(severity_rank().desc()),
            },
            "status" => match clause.direction {
                OrderDirection::Asc => query.then_order_by(col_status.asc()),
                OrderDirection::Desc => query.then_order_by(col_status.desc()),
            },
            "title" => match clause.direction {
                OrderDirection::Asc => query.then_order_by(col_title.asc()),
                OrderDirection::Desc => query.then_order_by(col_title.desc()),
            },
            _ => query,
        };
    }

    // Default ordering: newest alerts first
    if order.is_empty() {
        query = query.order(col_triggered_at.desc());
    }

    if breaks_ties_by_id(order) {
        query = query.then_order_by(col_id.desc());
    }

    query
}

/// The two descending orders in which `id:desc` as the last key is honoured.
fn breaks_ties_by_id(order: &[OrderClause]) -> bool {
    let fields: Vec<&str> = order.iter().map(|clause| clause.field.as_str()).collect();

    order
        .iter()
        .all(|clause| matches!(clause.direction, OrderDirection::Desc))
        && matches!(
            fields[..],
            ["triggered_at" | "timestamp", "id"] | ["resolved_at", "triggered_at", "id"]
        )
}

fn resolve_alert_distinct(field: &str) -> Option<&'static str> {
    match field {
        "device_uid" => Some("src.device_uid"),
        _ => None,
    }
}

/// Dimensions an alert may be grouped by; `tags.site` joins `platform.ocsf_devices`.
fn resolve_alert_group(field: &str) -> Option<(&'static str, &'static str)> {
    match field {
        "severity" => Some(("severity", "src.severity")),
        "status" => Some(("status", "src.status")),
        "source_type" => Some(("source_type", "src.source_type")),
        "device_uid" => Some(("device_uid", "src.device_uid")),
        "agent_uid" => Some(("agent_uid", "src.agent_uid")),
        "metric_name" => Some(("metric_name", "src.metric_name")),
        "escalation_level" => Some(("escalation_level", "src.escalation_level")),
        "tags.site" => Some(("tags.site", "COALESCE(d.tags->>'site', 'Unknown')")),
        _ => None,
    }
}

fn parse_stats_spec(raw: &str) -> Result<GroupedCountSpec> {
    parse_grouped_count_spec(
        raw,
        "alerts",
        false,
        resolve_alert_distinct,
        resolve_alert_group,
    )
}

/// Build the stats SQL by wrapping the filtered row query so row and stats
/// filters can never drift.
fn build_stats_sql(plan: &QueryPlan, spec: &GroupedCountSpec) -> Result<String> {
    let inner = super::diesel_sql(&build_query(plan)?)?;
    let payload = jsonb_payload_expr(spec);
    let device_join = if spec.groups.iter().any(|(key, _)| *key == "tags.site") {
        "\nLEFT JOIN platform.ocsf_devices d ON d.uid = src.device_uid"
    } else {
        ""
    };

    if spec.groups.is_empty() {
        return Ok(format!("SELECT {payload}\nFROM ({inner}) src{device_join}"));
    }

    let group_sql = group_by_clause(&spec.groups);
    let order_sql = grouped_order_clause(&plan.order, spec);
    let limit = plan.limit.clamp(1, 1000);

    Ok([
        format!("SELECT {payload}"),
        format!("FROM ({inner}) src{device_join}"),
        group_sql.trim_start().to_string(),
        order_sql.trim_start().to_string(),
        format!("LIMIT {limit}"),
    ]
    .join("\n"))
}

#[derive(diesel::QueryableByName)]
struct AlertStatsPayload {
    #[diesel(sql_type = diesel::sql_types::Nullable<diesel::sql_types::Jsonb>)]
    payload: Option<crate::jsonb::DbJson>,
}

/// Binds for the stats SQL, in the order the inner query's placeholders expect.
fn stats_binds(plan: &QueryPlan) -> Result<Vec<BindParam>> {
    let mut params = Vec::new();

    if let Some(TimeRange { start, end }) = &plan.time_range {
        params.push(BindParam::timestamptz(*start));
        params.push(BindParam::timestamptz(*end));
    }

    for filter in &plan.filters {
        collect_filter_params(&mut params, filter)?;
    }

    Ok(params)
}
