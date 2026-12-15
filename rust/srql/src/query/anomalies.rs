//! Control-plane anomaly history. Only expose selected fields: producer payloads
//! also contain routing metadata and raw source identities.
use super::{
    BindParam, QueryPlan, bind_sql_param,
    filters_common::{NumericComparison, NumericKind},
    identity::{JsonPayload, order_by, reject_aggregations, rewrite_placeholders, text_condition},
};
use crate::{
    error::{Result, ServiceError},
    parser::{Entity, Filter, FilterOp},
};
use diesel::{pg::Pg, sql_query};
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

pub(super) async fn execute(conn: &mut AsyncPgConnection, plan: &QueryPlan) -> Result<Vec<Value>> {
    let (sql, binds) = to_sql_and_params(plan)?;
    let mut query =
        sql_query(format!("SELECT to_jsonb(r) AS payload FROM ({sql}) r")).into_boxed::<Pg>();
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

struct Source {
    table: &'static str,
    timestamp: &'static str,
    key: &'static str,
    columns: &'static str,
    sorts: &'static [(&'static str, &'static str)],
}

const EPISODES: Source = Source {
    table: "anomaly_episodes",
    timestamp: "last_seen_at",
    key: "episode_uid",
    columns: "finding_uid, metric_class, status, severity_id, peak_severity_id, effect_size,
        peak_score, opened_at AT TIME ZONE 'UTC' AS opened_at,
        cleared_at AT TIME ZONE 'UTC' AS cleared_at, clear_reason, occurrence_count,
        reopen_count, producer_version, last_transition",
    sorts: &[
        ("time", "last_seen_at"),
        ("last_seen_at", "last_seen_at"),
        ("opened_at", "opened_at"),
        ("severity_id", "severity_id"),
        ("peak_severity_id", "peak_severity_id"),
        ("peak_score", "peak_score"),
    ],
};

const TRANSITIONS: Source = Source {
    table: "anomaly_transitions",
    timestamp: "observed_at",
    key: "id",
    columns: "id, transition, reason,
        evidence->'sample_value' AS sample_value, evidence->'score' AS score,
        evidence->'drift_target' AS drift_target, evidence->'drift_scale' AS drift_scale,
        evidence->'drift_level' AS drift_level, evidence->'drift_shift_sigma' AS drift_shift_sigma,
        evidence->'cusum_pos' AS cusum_pos, evidence->'cusum_neg' AS cusum_neg,
        evidence->'reopen_count' AS reopen_count, evidence->>'update_reason' AS update_reason,
        evidence->>'clear_reason' AS clear_reason",
    sorts: &[("time", "observed_at"), ("observed_at", "observed_at")],
};

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    let source = match plan.entity {
        Entity::AnomalyEpisodes => EPISODES,
        Entity::AnomalyTransitions => TRANSITIONS,
        _ => {
            return Err(ServiceError::InvalidRequest(
                "expected an anomaly entity".into(),
            ));
        }
    };
    reject_aggregations(plan, source.table)?;
    let mut binds = Vec::new();
    let mut conditions = Vec::new();
    let time = source.timestamp;
    if let Some(range) = &plan.time_range {
        // Both control-plane tables store naive UTC. Convert binds instead of
        // the indexed columns to avoid session timezone dependence.
        conditions.push(format!(
            "{time} >= (?::timestamptz AT TIME ZONE 'UTC') AND {time} <= (?::timestamptz AT TIME ZONE 'UTC')"
        ));
        binds.push(BindParam::timestamptz(range.start));
        binds.push(BindParam::timestamptz(range.end));
    }
    for filter in &plan.filters {
        conditions.push(condition(&plan.entity, filter, &mut binds)?);
    }
    let mut order = order_by(&plan.order, source.sorts, &format!("{time} DESC"))?;
    order.push_str(&format!(", {} DESC", source.key));
    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));
    let sql = format!(
        "SELECT episode_uid, device_uid, detector, metric_name, if_index, {time} AT TIME ZONE 'UTC' AS {time}, {}
         FROM platform.{} WHERE {} ORDER BY {order} LIMIT ? OFFSET ?",
        source.columns, source.table, conditions.join(" AND ")
    );
    Ok((rewrite_placeholders(&sql), binds))
}

fn condition(entity: &Entity, filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    let field = filter.field.as_str();
    let episodes = matches!(entity, Entity::AnomalyEpisodes);
    match field {
        "device_uid" | "episode_uid" | "detector" | "metric_name" => {}
        "status" | "finding_uid" | "metric_class" if episodes => {}
        "transition" if !episodes => {}
        "if_index" | "severity_id" | "peak_severity_id" if episodes || field == "if_index" => {
            let cmp = NumericComparison::parse(filter, NumericKind::Int8)?;
            binds.push(cmp.value.bind_param());
            return Ok(format!("{field} {} ?", cmp.op_sql));
        }
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported anomaly filter '{field}'"
            )));
        }
    }
    if matches!(
        filter.op,
        FilterOp::Gt | FilterOp::Gte | FilterOp::Lt | FilterOp::Lte
    ) {
        return Err(ServiceError::InvalidRequest(format!(
            "unsupported comparison for '{field}'"
        )));
    }
    text_condition(field, filter, binds)
}
