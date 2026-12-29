//! Hour-of-week profiles over the average and peak metric rollups.

use super::{
    MetricScope, SqlBindValue, TimeseriesStatsSpec, TimeseriesStatsSql,
    filters::build_stats_filter_clause, timezone::profile_timezone,
};
use crate::{
    error::{Result, ServiceError},
    parser::OrderDirection,
    query::QueryPlan,
    time::TimeRange,
};

pub(super) fn build_profile_hour_of_week_query(
    plan: &QueryPlan,
    scope: MetricScope<'static>,
    spec: &TimeseriesStatsSpec,
) -> Result<TimeseriesStatsSql> {
    let Some(field) = spec.profile_hour_of_week_field() else {
        return Err(ServiceError::InvalidRequest(
            "profile route requires profile_hour_of_week stats".into(),
        ));
    };

    if field != "value" {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week only supports value".into(),
        ));
    }

    let mut clauses = vec!["device_id IS NOT NULL".to_string()];
    let mut binds = Vec::new();

    if let MetricScope::Forced(metric_type) = scope {
        clauses.push("metric_type = ?".to_string());
        binds.push(SqlBindValue::Text(metric_type.to_string()));
    }

    if let Some(TimeRange { start, end }) = &plan.time_range {
        clauses.push(super::hourly_cagg_lower_bound_clause("bucket"));
        binds.push(SqlBindValue::Timestamp(*start));
        clauses.push(super::hourly_cagg_upper_bound_clause("bucket"));
        binds.push(SqlBindValue::Timestamp(*end));
    } else {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week requires an explicit time range".into(),
        ));
    }

    let timezone = profile_timezone(plan)?;

    for filter in &plan.filters {
        if filter.field.eq_ignore_ascii_case("timezone") {
            continue;
        }

        match build_stats_filter_clause(filter, true)? {
            Some((clause, mut values)) => {
                clauses.push(clause);
                binds.append(&mut values);
            }
            None => {
                return Err(ServiceError::InvalidRequest(format!(
                    "unsupported filter field for profile_hour_of_week: '{}'",
                    filter.field
                )));
            }
        }
    }

    let where_sql = if clauses.is_empty() {
        String::new()
    } else {
        format!("WHERE {}", clauses.join(" AND "))
    };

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
    bucket,
    avg_value::float8 AS sample_value
  FROM timeseries_metrics_hourly
  {where_sql}
),
local_hourly AS (
  SELECT
    series,
    bucket,
    sample_value,
    EXTRACT(DOW FROM timezone(?, bucket))::int AS dow,
    EXTRACT(HOUR FROM timezone(?, bucket))::int AS hod
  FROM hourly
),
latest AS (
  SELECT DISTINCT ON (series)
    series,
    bucket,
    sample_value,
    EXTRACT(DOW FROM timezone(?, bucket))::int AS dow,
    EXTRACT(HOUR FROM timezone(?, bucket))::int AS hod
  FROM hourly
  ORDER BY series, bucket DESC
),
profile_rows AS (
  SELECT DISTINCT ON (series, dow, hod)
    series,
    bucket,
    sample_value,
    dow,
    hod
  FROM local_hourly
  ORDER BY series, dow, hod, bucket DESC
),
profile_keys AS (
  SELECT DISTINCT series, dow, hod
  FROM {selected_rows}
),
mean_profile AS (
  SELECT
    h.series,
    h.dow,
    h.hod,
    COUNT(*)::bigint AS bucket_count,
    SUM(sample_value)::float8 AS bucket_sum,
    SUM(sample_value * sample_value)::float8 AS bucket_sum_sq
  FROM local_hourly h
  JOIN profile_keys k
    ON k.series = h.series
   AND k.dow = h.dow
   AND k.hod = h.hod
  GROUP BY 1, 2, 3
),
robust_values AS (
  SELECT h.*
  FROM local_hourly h
  JOIN profile_keys k
    ON k.series = h.series
   AND k.dow = h.dow
   AND k.hod = h.hod
  LEFT JOIN latest l
    ON l.series = h.series
   AND l.bucket = h.bucket
  WHERE l.bucket IS NULL
),
robust_base AS (
  SELECT
    series,
    dow,
    hod,
    percentile_cont(0.5) WITHIN GROUP (ORDER BY sample_value)::float8 AS center,
    percentile_cont(0.05) WITHIN GROUP (ORDER BY sample_value)::float8 AS p05,
    percentile_cont(0.95) WITHIN GROUP (ORDER BY sample_value)::float8 AS p95
  FROM robust_values
  GROUP BY 1, 2, 3
),
robust_profile AS (
  SELECT
    b.series,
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
   AND v.dow = b.dow
   AND v.hod = b.hod
  GROUP BY b.series, b.dow, b.hod, b.center, b.p05, b.p95
)
SELECT jsonb_build_object(
  'series', l.series,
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
 AND p.dow = l.dow
 AND p.hod = l.hod
LEFT JOIN robust_profile r
  ON r.series = l.series
 AND r.dow = l.dow
 AND r.hod = l.hod{}
LIMIT {} OFFSET {}"#,
        build_profile_order_clause(plan, "p"),
        plan.limit,
        plan.offset
    );

    Ok(TimeseriesStatsSql { sql, binds })
}

pub(super) fn build_profile_hour_of_week_peak_query(
    plan: &QueryPlan,
    scope: MetricScope<'static>,
    spec: &TimeseriesStatsSpec,
) -> Result<TimeseriesStatsSql> {
    let Some(field) = spec.profile_hour_of_week_peak.as_deref() else {
        return Err(ServiceError::InvalidRequest(
            "profile route requires profile_hour_of_week_peak stats".into(),
        ));
    };

    if field != "value" {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week_peak only supports value".into(),
        ));
    }

    let mut clauses = vec!["device_id IS NOT NULL".to_string()];
    let mut binds = Vec::new();

    if let MetricScope::Forced(metric_type) = scope {
        clauses.push("metric_type = ?".to_string());
        binds.push(SqlBindValue::Text(metric_type.to_string()));
    }

    if let Some(TimeRange { start, end }) = &plan.time_range {
        clauses.push(super::hourly_cagg_lower_bound_clause("bucket"));
        binds.push(SqlBindValue::Timestamp(*start));
        clauses.push(super::hourly_cagg_upper_bound_clause("bucket"));
        binds.push(SqlBindValue::Timestamp(*end));
    } else {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week_peak requires an explicit time range".into(),
        ));
    }

    let timezone = profile_timezone(plan)?;

    for filter in &plan.filters {
        if filter.field.eq_ignore_ascii_case("timezone") {
            continue;
        }

        match build_stats_filter_clause(filter, true)? {
            Some((clause, mut values)) => {
                clauses.push(clause);
                binds.append(&mut values);
            }
            None => {
                return Err(ServiceError::InvalidRequest(format!(
                    "unsupported filter field for profile_hour_of_week_peak: '{}'",
                    filter.field
                )));
            }
        }
    }

    let where_sql = if clauses.is_empty() {
        String::new()
    } else {
        format!("WHERE {}", clauses.join(" AND "))
    };

    for _ in 0..4 {
        binds.push(SqlBindValue::Text(timezone.clone()));
    }

    let sql = format!(
        r#"WITH hourly AS (
  SELECT
    device_id AS series,
    bucket,
    max_value::float8 AS sample_value
  FROM timeseries_metrics_hourly
  {where_sql}
),
local_hourly AS (
  SELECT
    series,
    bucket,
    sample_value,
    EXTRACT(DOW FROM timezone(?, bucket))::int AS dow,
    EXTRACT(HOUR FROM timezone(?, bucket))::int AS hod
  FROM hourly
),
latest AS (
  SELECT DISTINCT ON (series)
    series,
    bucket,
    sample_value,
    EXTRACT(DOW FROM timezone(?, bucket))::int AS dow,
    EXTRACT(HOUR FROM timezone(?, bucket))::int AS hod
  FROM hourly
  ORDER BY series, bucket DESC
),
profile_values AS (
  SELECT h.*
  FROM local_hourly h
  JOIN latest l
    ON l.series = h.series
   AND l.hod = h.hod
  WHERE h.bucket <> l.bucket
),
prior_values AS (
  SELECT h.*
  FROM local_hourly h
  JOIN latest l
    ON l.series = h.series
  WHERE h.bucket <> l.bucket
),
cell_profile AS (
  SELECT
    series,
    hod,
    COUNT(*)::bigint AS bucket_count,
    percentile_cont(0.5) WITHIN GROUP (ORDER BY sample_value)::float8 AS center,
    percentile_cont(0.05) WITHIN GROUP (ORDER BY sample_value)::float8 AS p05,
    percentile_cont(0.95) WITHIN GROUP (ORDER BY sample_value)::float8 AS p95
  FROM profile_values
  GROUP BY 1, 2
),
series_prior AS (
  SELECT
    series,
    percentile_cont(0.05) WITHIN GROUP (ORDER BY sample_value)::float8 AS prior_p05,
    percentile_cont(0.95) WITHIN GROUP (ORDER BY sample_value)::float8 AS prior_p95
  FROM prior_values
  GROUP BY 1
)
SELECT jsonb_build_object(
  'series', l.series,
  'dow', l.dow,
  'hod', l.hod,
  'sample_value', l.sample_value,
  'bucket', l.bucket,
  'bucket_count', c.bucket_count,
  'center', c.center,
  'p05', c.p05,
  'p95', c.p95,
  'q95', c.p95,
  'scale', ((c.p95 - c.p05) * 0.30398)::float8,
  'prior_scale', ((p.prior_p95 - p.prior_p05) * 0.30398)::float8
) AS payload
FROM latest l
LEFT JOIN cell_profile c
  ON c.series = l.series
 AND c.hod = l.hod
LEFT JOIN series_prior p
  ON p.series = l.series{}
LIMIT {} OFFSET {}"#,
        build_profile_order_clause(plan, "c"),
        plan.limit,
        plan.offset
    );

    Ok(TimeseriesStatsSql { sql, binds })
}

fn build_profile_order_clause(plan: &QueryPlan, bucket_count_alias: &str) -> String {
    let mut parts = Vec::new();
    for clause in &plan.order {
        let column = match clause.field.as_str() {
            "series" | "series_key" => "l.series",
            "dow" => "l.dow",
            "hod" => "l.hod",
            "bucket" => "l.bucket",
            "sample_value" => "l.sample_value",
            "bucket_count" => {
                if bucket_count_alias == "c" {
                    "c.bucket_count"
                } else {
                    "p.bucket_count"
                }
            }
            _ => continue,
        };

        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        parts.push(format!("{column} {dir}"));
    }

    // Complete the order with the unique profile-row identity.  This is a
    // correctness property for OFFSET pagination, not merely a performance
    // preference: without it two pages can overlap or leave gaps.
    for (field, column) in [("series", "l.series"), ("dow", "l.dow"), ("hod", "l.hod")] {
        if !plan.order.iter().any(|clause| {
            matches!(field, "series") && matches!(clause.field.as_str(), "series" | "series_key")
                || clause.field == field
        }) {
            parts.push(format!("{column} ASC"));
        }
    }

    format!("\nORDER BY {}", parts.join(", "))
}
