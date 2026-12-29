//! Hour-of-week rate profiles at interface grain.

use super::{
    INTERFACE_HOURLY_TABLE, SqlBindValue, TimeseriesStatsSpec, TimeseriesStatsSql,
    filters::{build_text_clause, parse_i32_list},
    timezone::profile_timezone,
};
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp, OrderDirection},
    query::QueryPlan,
    time::TimeRange,
};

pub(super) fn build_interface_profile_hour_of_week_query(
    plan: &QueryPlan,
    spec: &TimeseriesStatsSpec,
) -> Result<TimeseriesStatsSql> {
    let Some(field) = spec.profile_hour_of_week_field() else {
        return Err(ServiceError::InvalidRequest(
            "interface profile route requires profile_hour_of_week stats".into(),
        ));
    };

    if field != "value" {
        return Err(ServiceError::InvalidRequest(
            "interface profile_hour_of_week only supports value".into(),
        ));
    }

    let mut clauses = vec![
        "device_id IS NOT NULL".to_string(),
        "if_index IS NOT NULL".to_string(),
        "avg_rate_per_second IS NOT NULL".to_string(),
    ];
    let mut binds = Vec::new();

    if let Some(TimeRange { start, end }) = &plan.time_range {
        clauses.push(super::hourly_cagg_lower_bound_clause("bucket"));
        binds.push(SqlBindValue::Timestamp(*start));
        clauses.push(super::hourly_cagg_upper_bound_clause("bucket"));
        binds.push(SqlBindValue::Timestamp(*end));
    } else {
        return Err(ServiceError::InvalidRequest(
            "interface profile_hour_of_week requires an explicit time range".into(),
        ));
    }

    let timezone = profile_timezone(plan)?;

    for filter in &plan.filters {
        if filter.field.eq_ignore_ascii_case("timezone") {
            continue;
        }

        match build_interface_profile_filter_clause(filter)? {
            Some((clause, mut values)) => {
                clauses.push(clause);
                binds.append(&mut values);
            }
            None => {
                return Err(ServiceError::InvalidRequest(format!(
                    "unsupported filter field for interface profile_hour_of_week: '{}'",
                    filter.field
                )));
            }
        }
    }

    let where_sql = format!("WHERE {}", clauses.join(" AND "));

    for _ in 0..4 {
        binds.push(SqlBindValue::Text(timezone.clone()));
    }

    let selected_rows = if spec.is_profile_hour_of_week_full() {
        "profile_rows"
    } else {
        "latest"
    };

    let sql = format!(
        r#"WITH hourly AS (
  SELECT
    device_id AS series,
    MIN(partition) AS partition,
    target_device_ip,
    if_index,
    metric_type,
    metric_name,
    bucket,
    AVG(avg_rate_per_second)::float8 AS sample_value
  FROM {INTERFACE_HOURLY_TABLE}
  {where_sql}
  GROUP BY device_id, target_device_ip, if_index, metric_type, metric_name, bucket
),
local_hourly AS (
  SELECT
    series,
    partition,
    target_device_ip,
    if_index,
    metric_type,
    metric_name,
    bucket,
    sample_value,
    EXTRACT(DOW FROM timezone(?, bucket))::int AS dow,
    EXTRACT(HOUR FROM timezone(?, bucket))::int AS hod
  FROM hourly
),
latest AS (
  SELECT DISTINCT ON (series, if_index, metric_name, target_device_ip)
    series,
    partition,
    target_device_ip,
    if_index,
    metric_type,
    metric_name,
    bucket,
    sample_value,
    EXTRACT(DOW FROM timezone(?, bucket))::int AS dow,
    EXTRACT(HOUR FROM timezone(?, bucket))::int AS hod
  FROM hourly
  ORDER BY series, if_index, metric_name, target_device_ip, bucket DESC
),
profile_rows AS (
  SELECT DISTINCT ON (series, if_index, metric_name, target_device_ip, dow, hod)
    series,
    partition,
    target_device_ip,
    if_index,
    metric_type,
    metric_name,
    bucket,
    sample_value,
    dow,
    hod
  FROM local_hourly
  ORDER BY series, if_index, metric_name, target_device_ip, dow, hod, bucket DESC
),
profile_keys AS (
  SELECT DISTINCT series, if_index, metric_name, target_device_ip, dow, hod
  FROM {selected_rows}
),
mean_profile AS (
  SELECT
    h.series,
    h.if_index,
    h.metric_name,
    h.target_device_ip,
    h.dow,
    h.hod,
    COUNT(*)::bigint AS bucket_count,
    SUM(sample_value)::float8 AS bucket_sum,
    SUM(sample_value * sample_value)::float8 AS bucket_sum_sq
  FROM local_hourly h
  JOIN profile_keys k
    ON k.series = h.series
   AND k.if_index = h.if_index
   AND k.metric_name = h.metric_name
   AND k.target_device_ip IS NOT DISTINCT FROM h.target_device_ip
   AND k.dow = h.dow
   AND k.hod = h.hod
  GROUP BY 1, 2, 3, 4, 5, 6
),
robust_values AS (
  SELECT h.*
  FROM local_hourly h
  JOIN profile_keys k
    ON k.series = h.series
   AND k.if_index = h.if_index
   AND k.metric_name = h.metric_name
   AND k.target_device_ip IS NOT DISTINCT FROM h.target_device_ip
   AND k.dow = h.dow
   AND k.hod = h.hod
  LEFT JOIN latest l
    ON l.series = h.series
   AND l.if_index = h.if_index
   AND l.metric_name = h.metric_name
   AND l.target_device_ip IS NOT DISTINCT FROM h.target_device_ip
   AND l.bucket = h.bucket
  WHERE l.bucket IS NULL
),
robust_base AS (
  SELECT
    series,
    if_index,
    metric_name,
    target_device_ip,
    dow,
    hod,
    percentile_cont(0.5) WITHIN GROUP (ORDER BY sample_value)::float8 AS center,
    percentile_cont(0.05) WITHIN GROUP (ORDER BY sample_value)::float8 AS p05,
    percentile_cont(0.95) WITHIN GROUP (ORDER BY sample_value)::float8 AS p95
  FROM robust_values
  GROUP BY 1, 2, 3, 4, 5, 6
),
robust_profile AS (
  SELECT
    b.series,
    b.if_index,
    b.metric_name,
    b.target_device_ip,
    b.dow,
    b.hod,
    b.center,
    COUNT(v.sample_value)::bigint AS robust_bucket_count,
    percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(v.sample_value - b.center))::float8 AS mad,
    b.p05,
    b.p95
  FROM robust_base b
  JOIN robust_values v
    ON v.series = b.series
   AND v.if_index = b.if_index
   AND v.metric_name = b.metric_name
   AND v.target_device_ip IS NOT DISTINCT FROM b.target_device_ip
   AND v.dow = b.dow
   AND v.hod = b.hod
  GROUP BY b.series, b.if_index, b.metric_name, b.target_device_ip, b.dow, b.hod, b.center, b.p05, b.p95
)
SELECT jsonb_build_object(
  'series', l.series,
  'partition', l.partition,
  'target_device_ip', l.target_device_ip,
  'if_index', l.if_index,
  'metric_type', l.metric_type,
  'metric_name', l.metric_name,
  'dow', l.dow,
  'hod', l.hod,
  'sample_value', l.sample_value,
  'bucket', l.bucket,
  'bucket_count', p.bucket_count,
  'robust_bucket_count', COALESCE(r.robust_bucket_count, 0),
  'bucket_sum', p.bucket_sum,
  'bucket_sum_sq', p.bucket_sum_sq,
  'center', r.center,
  'mad', r.mad,
  'p05', r.p05,
  'p95', r.p95
) AS payload
FROM {selected_rows} l
JOIN mean_profile p
  ON p.series = l.series
 AND p.if_index = l.if_index
 AND p.metric_name = l.metric_name
 AND p.target_device_ip IS NOT DISTINCT FROM l.target_device_ip
 AND p.dow = l.dow
 AND p.hod = l.hod
LEFT JOIN robust_profile r
  ON r.series = l.series
 AND r.if_index = l.if_index
 AND r.metric_name = l.metric_name
 AND r.target_device_ip IS NOT DISTINCT FROM l.target_device_ip
 AND r.dow = l.dow
 AND r.hod = l.hod{}
LIMIT {} OFFSET {}"#,
        build_interface_profile_order_clause(plan),
        plan.limit,
        plan.offset
    );

    Ok(TimeseriesStatsSql { sql, binds })
}

fn build_interface_profile_filter_clause(
    filter: &Filter,
) -> Result<Option<(String, Vec<SqlBindValue>)>> {
    match filter.field.as_str() {
        "partition" | "device_id" | "target_device_ip" | "metric_type" | "metric_name"
        | "series_key" => Ok(Some(build_text_clause(filter.field.as_str(), filter)?)),
        "if_index" if matches!(filter.op, FilterOp::In) => {
            let values = parse_i32_list(filter.value.as_list()?)?;
            Ok(Some((
                "if_index = ANY(?)".to_string(),
                vec![SqlBindValue::IntArray(
                    values.into_iter().map(i64::from).collect(),
                )],
            )))
        }
        _ => Ok(None),
    }
}

pub(in crate::query) fn build_interface_profile_order_clause(plan: &QueryPlan) -> String {
    let mut parts = Vec::new();
    for clause in &plan.order {
        let column = match clause.field.as_str() {
            "series" | "series_key" => "l.series",
            "if_index" => "l.if_index",
            "target_device_ip" => "l.target_device_ip",
            "metric_name" => "l.metric_name",
            "dow" => "l.dow",
            "hod" => "l.hod",
            "bucket" => "l.bucket",
            "sample_value" => "l.sample_value",
            "bucket_count" => "p.bucket_count",
            _ => continue,
        };

        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        parts.push(format!("{column} {dir}"));
    }

    // `profile_hour_of_week_full` is paged with OFFSET.  The requested sort
    // normally prioritizes the presentation order (for example dow/hod), but
    // it must end in the complete profile-row identity or pages can duplicate
    // and skip buckets when several interfaces share the same hour.
    for (field, column) in [
        ("series", "l.series"),
        ("if_index", "l.if_index"),
        ("metric_name", "l.metric_name"),
        ("dow", "l.dow"),
        ("hod", "l.hod"),
        ("target_device_ip", "l.target_device_ip"),
    ] {
        if !plan.order.iter().any(|clause| {
            matches!(field, "series") && matches!(clause.field.as_str(), "series" | "series_key")
                || clause.field == field
        }) {
            parts.push(format!("{column} ASC"));
        }
    }

    format!("\nORDER BY {}", parts.join(", "))
}
