//! SRQL support for timeseries-backed metrics (generic, SNMP, and rperf).

mod filters;
mod hourly;
mod interface_profile;
mod profiles;
mod rows;
mod stats;
mod stats_parser;
mod timezone;

#[cfg(test)]
mod tests;

use super::{
    BindParam, QueryPlan, cagg_column_for_entity, hourly_cagg_lower_bound_clause,
    hourly_cagg_upper_bound_clause, rewrite_placeholders, should_route_plan_to_hourly_cagg,
};
use crate::{
    error::{Result, ServiceError},
    jsonb::DbJson,
    models::TimeseriesMetricRow,
    parser::Entity,
    time::TimeRange,
};
use chrono::{DateTime, Utc};
use diesel::pg::Pg;
use diesel::prelude::*;
use diesel::query_builder::{BoxedSqlQuery, SqlQuery as DieselSqlQuery};
use diesel::sql_query;
use diesel::sql_types::{Array, BigInt, Jsonb, Nullable, Text, Timestamptz};
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

use hourly::{
    build_disk_hourly_query, build_interface_hourly_query, build_interface_hourly_stats_query,
    execute_disk_hourly, execute_interface_hourly, execute_interface_hourly_stats,
};
use profiles::{build_profile_hour_of_week_peak_query, build_profile_hour_of_week_query};
use rows::{build_query, collect_filter_params};
use stats::{build_cagg_stats_query, build_stats_query, should_route_stats_to_cagg};
use stats_parser::parse_stats_spec;

pub(super) use hourly::{disk_hourly_order_column, interface_hourly_order_column};
pub(super) use interface_profile::build_interface_profile_order_clause;
pub(crate) use timezone::normalize_profile_timezone;

#[derive(Debug, Clone)]
struct TimeseriesStatsSpec {
    aggregations: Vec<TimeseriesAggregationSpec>,
    group_by: Vec<TimeseriesGroupSpec>,
    profile_hour_of_week: Option<String>,
    /// Full `(dow, hod)` profile for edge baseline delivery.  The established
    /// `profile_hour_of_week` route deliberately remains latest-bucket-only
    /// for central disposition compatibility.
    profile_hour_of_week_full: Option<String>,
    profile_hour_of_week_peak: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TimeseriesAggFunc {
    Avg,
    Sum,
    Count,
}

#[derive(Debug, Clone)]
struct TimeseriesAggregationSpec {
    func: TimeseriesAggFunc,
    field: Option<String>,
    alias: String,
}

#[derive(Debug, Clone)]
struct TimeseriesGroupSpec {
    field: String,
}

impl TimeseriesStatsSpec {
    fn is_profile_hour_of_week(&self) -> bool {
        self.profile_hour_of_week.is_some() || self.profile_hour_of_week_full.is_some()
    }

    fn is_profile_hour_of_week_full(&self) -> bool {
        self.profile_hour_of_week_full.is_some()
    }

    fn profile_hour_of_week_field(&self) -> Option<&str> {
        self.profile_hour_of_week
            .as_deref()
            .or(self.profile_hour_of_week_full.as_deref())
    }

    fn is_profile_hour_of_week_peak(&self) -> bool {
        self.profile_hour_of_week_peak.is_some()
    }

    fn is_profile_route(&self) -> bool {
        self.is_profile_hour_of_week() || self.is_profile_hour_of_week_peak()
    }

    fn is_cagg_average(&self) -> bool {
        !self.is_profile_route()
            && self.aggregations.len() == 1
            && self.group_by.len() == 1
            && self.group_by[0].field == "device_id"
            && self.aggregations[0].func == TimeseriesAggFunc::Avg
            && self.aggregations[0].field.as_deref() == Some("value")
    }
}

#[derive(Debug, Clone)]
struct TimeseriesStatsSql {
    sql: String,
    binds: Vec<SqlBindValue>,
}

#[derive(Debug, Clone)]
enum SqlBindValue {
    Text(String),
    TextArray(Vec<String>),
    IntArray(Vec<i64>),
    Timestamp(DateTime<Utc>),
}

impl SqlBindValue {
    fn apply<'a>(
        &self,
        query: BoxedSqlQuery<'a, Pg, DieselSqlQuery>,
    ) -> BoxedSqlQuery<'a, Pg, DieselSqlQuery> {
        match self {
            SqlBindValue::Text(value) => query.bind::<Text, _>(value.clone()),
            SqlBindValue::TextArray(values) => query.bind::<Array<Text>, _>(values.clone()),
            SqlBindValue::IntArray(values) => query.bind::<Array<BigInt>, _>(values.clone()),
            SqlBindValue::Timestamp(value) => query.bind::<Timestamptz, _>(*value),
        }
    }
}

#[derive(Debug, QueryableByName)]
#[diesel(check_for_backend(diesel::pg::Pg))]
struct TimeseriesStatsPayload {
    #[diesel(sql_type = Nullable<Jsonb>)]
    payload: Option<DbJson>,
}

const RPERF_METRIC_TYPE: &str = "rperf";
const SNMP_METRIC_TYPE: &str = "snmp";
const GNMI_METRIC_TYPE: &str = "gnmi";
const INTERFACE_HOURLY_TABLE: &str = "timeseries_metrics_interface_hourly";
const DISK_HOURLY_TABLE: &str = "timeseries_metrics_disk_hourly";

#[derive(Clone, Copy)]
enum MetricScope<'a> {
    Any,
    Forced(&'a str),
}

struct HourlySql {
    sql: String,
    binds: Vec<BindParam>,
}

pub(super) async fn execute(conn: &mut AsyncPgConnection, plan: &QueryPlan) -> Result<Vec<Value>> {
    if matches!(plan.entity, Entity::TimeseriesMetricInterfaceHourly) {
        if let Some(spec) = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))? {
            return execute_interface_hourly_stats(conn, plan, &spec).await;
        }

        return execute_interface_hourly(conn, plan).await;
    }

    if matches!(plan.entity, Entity::TimeseriesMetricDiskHourly) {
        return execute_disk_hourly(conn, plan).await;
    }

    let scope = ensure_entity(plan)?;

    if let Some(spec) = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))? {
        return execute_stats(conn, plan, scope, &spec).await;
    }

    let query = build_query(plan, scope)?;
    let rows: Vec<TimeseriesMetricRow> = query
        .select(TimeseriesMetricRow::as_select())
        .limit(plan.limit)
        .offset(plan.offset)
        .load::<TimeseriesMetricRow>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows
        .into_iter()
        .map(TimeseriesMetricRow::into_json)
        .collect())
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    if matches!(plan.entity, Entity::TimeseriesMetricInterfaceHourly) {
        if let Some(spec) = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))? {
            let sql = build_interface_hourly_stats_query(plan, &spec)?;
            let params = sql.binds.into_iter().map(bind_param_from_stats).collect();
            return Ok((rewrite_placeholders(&sql.sql), params));
        }

        let sql = build_interface_hourly_query(plan, false)?;
        return Ok((rewrite_placeholders(&sql.sql), sql.binds));
    }

    if matches!(plan.entity, Entity::TimeseriesMetricDiskHourly) {
        let sql = build_disk_hourly_query(plan, false)?;
        return Ok((rewrite_placeholders(&sql.sql), sql.binds));
    }

    let scope = ensure_entity(plan)?;

    if let Some(spec) = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))? {
        let sql = if spec.is_profile_hour_of_week_peak() {
            // mirror execute_stats: the to_sql path was missing the peak branch, so a
            // profile_hour_of_week_peak query fell through to the non-profile builder
            // and errored "requires the profile stats route".
            build_profile_hour_of_week_peak_query(plan, scope, &spec)?
        } else if spec.is_profile_hour_of_week() {
            build_profile_hour_of_week_query(plan, scope, &spec)?
        } else if should_route_stats_to_cagg(plan, &spec) {
            build_cagg_stats_query(plan, scope, &spec)?
        } else {
            build_stats_query(plan, scope, &spec)?
        };
        let params = sql.binds.into_iter().map(bind_param_from_stats).collect();
        return Ok((rewrite_placeholders(&sql.sql), params));
    }

    let query = build_query(plan, scope)?
        .limit(plan.limit)
        .offset(plan.offset);
    let sql = super::diesel_sql(&query)?;

    let mut params = Vec::new();

    if let MetricScope::Forced(metric_type) = scope {
        params.push(BindParam::Text(metric_type.to_string()));
    }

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

pub(super) fn legacy_sysmon_stats_sql(
    plan: &QueryPlan,
    alias: &str,
    grouped: bool,
) -> Result<(String, Vec<BindParam>)> {
    super::validate_stats_alias(alias)?;
    let spec = TimeseriesStatsSpec {
        aggregations: vec![TimeseriesAggregationSpec {
            func: TimeseriesAggFunc::Avg,
            field: Some("value".into()),
            alias: alias.into(),
        }],
        group_by: if grouped {
            vec![TimeseriesGroupSpec {
                field: "device_id".into(),
            }]
        } else {
            Vec::new()
        },
        profile_hour_of_week: None,
        profile_hour_of_week_full: None,
        profile_hour_of_week_peak: None,
    };
    let compiled = build_stats_query(plan, MetricScope::Any, &spec)?;
    let sql = format!(
        "SELECT {}(payload ->> '{alias}')::double precision AS \"{alias}\" FROM ({}) stats",
        if grouped {
            "payload ->> 'device_id' AS device_id, "
        } else {
            ""
        },
        rewrite_placeholders(&compiled.sql)
    );
    Ok((
        sql,
        compiled
            .binds
            .into_iter()
            .map(bind_param_from_stats)
            .collect(),
    ))
}

fn ensure_entity(plan: &QueryPlan) -> Result<MetricScope<'static>> {
    match plan.entity {
        Entity::TimeseriesMetrics => Ok(MetricScope::Any),
        Entity::SnmpMetrics => Ok(MetricScope::Forced(SNMP_METRIC_TYPE)),
        Entity::GnmiMetrics => Ok(MetricScope::Forced(GNMI_METRIC_TYPE)),
        Entity::NetperfMetrics => Ok(MetricScope::Forced(RPERF_METRIC_TYPE)),
        _ => Err(ServiceError::InvalidRequest(
            "entity not supported by timeseries metrics query".into(),
        )),
    }
}

fn bind_param_from_stats(value: SqlBindValue) -> BindParam {
    match value {
        SqlBindValue::Text(value) => BindParam::Text(value),
        SqlBindValue::TextArray(values) => BindParam::TextArray(values),
        SqlBindValue::IntArray(values) => BindParam::IntArray(values),
        SqlBindValue::Timestamp(value) => BindParam::timestamptz(value),
    }
}

async fn execute_stats(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
    scope: MetricScope<'static>,
    spec: &TimeseriesStatsSpec,
) -> Result<Vec<Value>> {
    let sql = if spec.is_profile_hour_of_week_peak() {
        build_profile_hour_of_week_peak_query(plan, scope, spec)?
    } else if spec.is_profile_hour_of_week() {
        build_profile_hour_of_week_query(plan, scope, spec)?
    } else if should_route_stats_to_cagg(plan, spec) {
        build_cagg_stats_query(plan, scope, spec)?
    } else {
        build_stats_query(plan, scope, spec)?
    };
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
