//! Interface and disk rollup rows, including projections for SQL translation and execution.

use super::{
    DISK_HOURLY_TABLE, HourlySql, INTERFACE_HOURLY_TABLE, TimeseriesStatsPayload,
    TimeseriesStatsSpec, TimeseriesStatsSql,
    filters::{build_hourly_float_filter, build_hourly_int_filter, build_hourly_text_filter},
    interface_profile::build_interface_profile_hour_of_week_query,
};
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, OrderClause, OrderDirection},
    query::{BindParam, QueryPlan, rewrite_placeholders},
    time::TimeRange,
};
use chrono::Utc;
use diesel::pg::Pg;
use diesel::query_builder::{BoxedSqlQuery, SqlQuery as DieselSqlQuery};
use diesel::sql_query;
use diesel::sql_types::{Array, BigInt, Float8, Text, Timestamptz};
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

pub(super) async fn execute_interface_hourly(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<Value>> {
    let sql = build_interface_hourly_query(plan, true)?;
    let mut query = sql_query(rewrite_placeholders(&sql.sql)).into_boxed::<Pg>();

    for bind in sql.binds {
        query = bind_hourly_param(query, bind)?;
    }

    let rows: Vec<TimeseriesStatsPayload> = query
        .load::<TimeseriesStatsPayload>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows
        .into_iter()
        .filter_map(|row| row.payload.map(serde_json::Value::from))
        .collect())
}

pub(super) async fn execute_interface_hourly_stats(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
    spec: &TimeseriesStatsSpec,
) -> Result<Vec<Value>> {
    let sql = build_interface_hourly_stats_query(plan, spec)?;
    let mut query = sql_query(rewrite_placeholders(&sql.sql)).into_boxed::<Pg>();

    for bind in &sql.binds {
        query = bind.apply(query);
    }

    let rows: Vec<TimeseriesStatsPayload> = query
        .load::<TimeseriesStatsPayload>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows
        .into_iter()
        .filter_map(|row| row.payload.map(serde_json::Value::from))
        .collect())
}

pub(super) fn build_interface_hourly_query(plan: &QueryPlan, payload: bool) -> Result<HourlySql> {
    if plan.stats.is_some() {
        return Err(ServiceError::InvalidRequest(
            "stats are not supported for timeseries_metrics_interface_hourly".into(),
        ));
    }

    let mut clauses = Vec::new();
    let mut binds = Vec::new();

    if let Some(TimeRange { start, end }) = &plan.time_range {
        clauses.push(format!(
            "{} AND {}",
            super::hourly_cagg_lower_bound_clause("bucket"),
            super::hourly_cagg_upper_bound_clause("bucket")
        ));
        binds.push(BindParam::timestamptz(*start));
        binds.push(BindParam::timestamptz(*end));
    }

    for filter in &plan.filters {
        if let Some(clause) = build_interface_hourly_filter_clause(filter, &mut binds)? {
            clauses.push(clause);
        }
    }

    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

    let select_sql = if payload {
        "jsonb_build_object(\
            'bucket', bucket, \
            'partition', partition, \
            'device_id', device_id, \
            'target_device_ip', target_device_ip, \
            'if_index', if_index, \
            'metric_type', metric_type, \
            'metric_name', metric_name, \
            'series_key', series_key, \
            'avg_value', avg_value, \
            'min_value', min_value, \
            'max_value', max_value, \
            'delta_value', delta_value, \
            'duration_seconds', duration_seconds, \
            'avg_rate_per_second', avg_rate_per_second, \
            'sample_count', sample_count\
        ) AS payload"
    } else {
        "bucket, partition, device_id, target_device_ip, if_index, metric_type, metric_name, \
         series_key, avg_value, min_value, max_value, delta_value, duration_seconds, \
         avg_rate_per_second, sample_count"
    };

    let where_sql = if clauses.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", clauses.join(" AND "))
    };

    Ok(HourlySql {
        sql: format!(
            "SELECT {select_sql} FROM {INTERFACE_HOURLY_TABLE}{where_sql}{} LIMIT ? OFFSET ?",
            build_interface_hourly_order_clause(&plan.order)
        ),
        binds,
    })
}

pub(super) fn build_interface_hourly_stats_query(
    plan: &QueryPlan,
    spec: &TimeseriesStatsSpec,
) -> Result<TimeseriesStatsSql> {
    if spec.is_profile_hour_of_week() {
        build_interface_profile_hour_of_week_query(plan, spec)
    } else if spec.is_profile_hour_of_week_peak() {
        Err(ServiceError::InvalidRequest(
            "profile_hour_of_week_peak is not supported for timeseries_metrics_interface_hourly"
                .into(),
        ))
    } else {
        Err(ServiceError::InvalidRequest(
            "only profile_hour_of_week stats are supported for timeseries_metrics_interface_hourly"
                .into(),
        ))
    }
}

fn build_interface_hourly_filter_clause(
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<Option<String>> {
    match filter.field.as_str() {
        "partition" | "device_id" | "target_device_ip" | "metric_type" | "metric_name"
        | "series_key" => build_hourly_text_filter(filter.field.as_str(), filter, binds),
        "if_index" => build_hourly_int_filter("if_index", filter, binds),
        "avg_value"
        | "min_value"
        | "max_value"
        | "delta_value"
        | "duration_seconds"
        | "avg_rate_per_second" => build_hourly_float_filter(filter.field.as_str(), filter, binds),
        "sample_count" => build_hourly_int_filter("sample_count", filter, binds),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for timeseries_metrics_interface_hourly: '{other}'"
        ))),
    }
}

fn build_interface_hourly_order_clause(order: &[OrderClause]) -> String {
    let clauses: Vec<String> = order
        .iter()
        .filter_map(|clause| {
            interface_hourly_order_column(clause.field.as_str()).map(|column| {
                let direction = match clause.direction {
                    OrderDirection::Asc => "ASC",
                    OrderDirection::Desc => "DESC",
                };
                format!("{column} {direction}")
            })
        })
        .collect();

    if clauses.is_empty() {
        " ORDER BY bucket DESC".to_string()
    } else {
        format!(" ORDER BY {}", clauses.join(", "))
    }
}

pub(in crate::query) fn interface_hourly_order_column(field: &str) -> Option<&'static str> {
    match field {
        "bucket" | "time" | "timestamp" => Some("bucket"),
        "partition" => Some("partition"),
        "device_id" => Some("device_id"),
        "target_device_ip" => Some("target_device_ip"),
        "if_index" => Some("if_index"),
        "metric_type" => Some("metric_type"),
        "metric_name" => Some("metric_name"),
        "series_key" => Some("series_key"),
        "avg_value" => Some("avg_value"),
        "min_value" => Some("min_value"),
        "max_value" => Some("max_value"),
        "delta_value" => Some("delta_value"),
        "duration_seconds" => Some("duration_seconds"),
        "avg_rate_per_second" => Some("avg_rate_per_second"),
        "sample_count" => Some("sample_count"),
        _ => None,
    }
}

fn bind_hourly_param<'a>(
    query: BoxedSqlQuery<'a, Pg, DieselSqlQuery>,
    param: BindParam,
) -> Result<BoxedSqlQuery<'a, Pg, DieselSqlQuery>> {
    match param {
        BindParam::Text(value) => Ok(query.bind::<Text, _>(value)),
        BindParam::TextArray(values) => Ok(query.bind::<Array<Text>, _>(values)),
        BindParam::IntArray(values) => Ok(query.bind::<Array<BigInt>, _>(values)),
        BindParam::Int(value) => Ok(query.bind::<BigInt, _>(value)),
        BindParam::Float(value) => Ok(query.bind::<Float8, _>(value)),
        BindParam::Timestamptz(value) => {
            let timestamp = chrono::DateTime::parse_from_rfc3339(&value)
                .map(|dt| dt.with_timezone(&Utc))
                .map_err(|err| {
                    ServiceError::Internal(anyhow::anyhow!(
                        "invalid timestamptz bind {value:?}: {err}"
                    ))
                })?;
            Ok(query.bind::<Timestamptz, _>(timestamp))
        }
        BindParam::Bool(_) | BindParam::Uuid(_) | BindParam::Date(_) => Err(
            ServiceError::InvalidRequest("unsupported bind type for hourly metric rollups".into()),
        ),
    }
}

pub(super) async fn execute_disk_hourly(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<Value>> {
    let sql = build_disk_hourly_query(plan, true)?;
    let mut query = sql_query(rewrite_placeholders(&sql.sql)).into_boxed::<Pg>();

    for bind in sql.binds {
        query = bind_hourly_param(query, bind)?;
    }

    let rows: Vec<TimeseriesStatsPayload> = query
        .load::<TimeseriesStatsPayload>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows
        .into_iter()
        .filter_map(|row| row.payload.map(serde_json::Value::from))
        .collect())
}

/// Row query over the mount-keyed disk rollup. Unlike the interface rollup it has
/// no stats route: the aggregate exists so capacity forecasting can read one
/// hourly series per (device, mount) across the raw table's retention.
pub(super) fn build_disk_hourly_query(plan: &QueryPlan, payload: bool) -> Result<HourlySql> {
    if plan.stats.is_some() {
        return Err(ServiceError::InvalidRequest(
            "stats are not supported for timeseries_metrics_disk_hourly".into(),
        ));
    }

    let mut clauses = Vec::new();
    let mut binds = Vec::new();

    if let Some(TimeRange { start, end }) = &plan.time_range {
        clauses.push(format!(
            "{} AND {}",
            super::hourly_cagg_lower_bound_clause("bucket"),
            super::hourly_cagg_upper_bound_clause("bucket")
        ));
        binds.push(BindParam::timestamptz(*start));
        binds.push(BindParam::timestamptz(*end));
    }

    for filter in &plan.filters {
        if let Some(clause) = build_disk_hourly_filter_clause(filter, &mut binds)? {
            clauses.push(clause);
        }
    }

    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

    let select_sql = if payload {
        "jsonb_build_object(\
            'bucket', bucket, \
            'device_id', device_id, \
            'metric_type', metric_type, \
            'metric_name', metric_name, \
            'series_key', series_key, \
            'mount_point', mount_point, \
            'avg_value', avg_value, \
            'min_value', min_value, \
            'max_value', max_value, \
            'sample_count', sample_count\
        ) AS payload"
    } else {
        "bucket, device_id, metric_type, metric_name, series_key, mount_point, avg_value, \
         min_value, max_value, sample_count"
    };

    let where_sql = if clauses.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", clauses.join(" AND "))
    };

    Ok(HourlySql {
        sql: format!(
            "SELECT {select_sql} FROM {DISK_HOURLY_TABLE}{where_sql}{} LIMIT ? OFFSET ?",
            build_disk_hourly_order_clause(&plan.order)
        ),
        binds,
    })
}

fn build_disk_hourly_filter_clause(
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<Option<String>> {
    match filter.field.as_str() {
        "device_id" | "metric_type" | "metric_name" | "series_key" | "mount_point" => {
            build_hourly_text_filter(filter.field.as_str(), filter, binds)
        }
        "avg_value" | "min_value" | "max_value" => {
            build_hourly_float_filter(filter.field.as_str(), filter, binds)
        }
        "sample_count" => build_hourly_int_filter("sample_count", filter, binds),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for timeseries_metrics_disk_hourly: '{other}'"
        ))),
    }
}

fn build_disk_hourly_order_clause(order: &[OrderClause]) -> String {
    let clauses: Vec<String> = order
        .iter()
        .filter_map(|clause| {
            disk_hourly_order_column(clause.field.as_str()).map(|column| {
                let direction = match clause.direction {
                    OrderDirection::Asc => "ASC",
                    OrderDirection::Desc => "DESC",
                };
                format!("{column} {direction}")
            })
        })
        .collect();

    if clauses.is_empty() {
        " ORDER BY bucket DESC".to_string()
    } else {
        format!(" ORDER BY {}", clauses.join(", "))
    }
}

pub(in crate::query) fn disk_hourly_order_column(field: &str) -> Option<&'static str> {
    match field {
        "bucket" | "time" | "timestamp" => Some("bucket"),
        "device_id" => Some("device_id"),
        "metric_type" => Some("metric_type"),
        "metric_name" => Some("metric_name"),
        "series_key" => Some("series_key"),
        "mount_point" => Some("mount_point"),
        "avg_value" => Some("avg_value"),
        "min_value" => Some("min_value"),
        "max_value" => Some("max_value"),
        "sample_count" => Some("sample_count"),
        _ => None,
    }
}
