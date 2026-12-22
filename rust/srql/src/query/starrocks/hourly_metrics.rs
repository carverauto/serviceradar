//! Hourly cells with dimensions the device-level metrics rollup cannot preserve.
//! The freshness fallback must use the same grain as migration 0049.
use super::super::{counter_rate, timeseries_metrics};
use super::{
    BindParam, Entity, Filter, PaginationMeta, ProfileSpec, QueryPlan, Result, ServiceError,
    TranslateResponse, exclusive_hour_end, floor_hour, pg_order_sql, sql_literal, text_predicate,
};

const INTERFACE: &str = "timeseries_metrics_interface_hourly";
const DISK: &str = "timeseries_metrics_disk_hourly";
const COMMON: &str = "bucket, device_id, metric_type, metric_name, series_key, avg_value, min_value, max_value, sample_count";
const PORT: &str =
    "`partition`, target_device_ip, if_index, delta_value, duration_seconds, avg_rate_per_second";

pub(super) fn translate(
    plan: &QueryPlan,
    database: &str,
    rollup: bool,
) -> Result<TranslateResponse> {
    super::refuse_unimplemented_features(plan)?;
    let port = matches!(plan.entity, Entity::TimeseriesMetricInterfaceHourly);
    let profile = plan.stats.is_some();
    if plan.downsample.is_some() || (profile && (!port || plan.time_range.is_none())) {
        return Err(ServiceError::InvalidRequest(
            "hourly metrics only support bounded interface profiles and row queries".into(),
        ));
    }
    let mut params = Vec::new();
    let mut before = Vec::new();
    let mut after = Vec::new();
    if let Some(range) = &plan.time_range {
        let time = if rollup { "bucket" } else { "`timestamp`" };
        let start = floor_hour(range.start)
            .format("%Y-%m-%d %H:%M:%S")
            .to_string();
        let end = exclusive_hour_end(range.end)
            .format("%Y-%m-%d %H:%M:%S")
            .to_string();
        before.push(format!("{time} >= '{start}' AND {time} < '{end}'"));
        // The view is partitioned by day, not by bucket. Give the planner a
        // direct range on the partition column even for a one-hour export.
        if rollup {
            let first_day = range.start.format("%Y-%m-%d");
            let last_day = range.end.format("%Y-%m-%d");
            before.push(format!("day BETWEEN '{first_day}' AND '{last_day}'"));
        }
        params.extend([
            BindParam::timestamptz(range.start),
            BindParam::timestamptz(range.end),
        ]);
    }
    for filter in &plan.filters {
        let field = filter.field.as_str();
        let on_raw = match field {
            "timezone" if profile => continue,
            "device_id" | "metric_type" | "metric_name" | "series_key" => true,
            "partition" | "target_device_ip" | "if_index" if port => true,
            "mount_point" if !port => false,
            "avg_value" | "min_value" | "max_value" | "sample_count" if !profile => false,
            "delta_value" | "duration_seconds" | "avg_rate_per_second" if port && !profile => false,
            _ => {
                return Err(ServiceError::InvalidRequest(format!(
                    "unsupported hourly metric filter: {field}"
                )));
            }
        };
        if let Some(predicate) = predicate(filter)? {
            if on_raw {
                before.push(predicate)
            } else {
                after.push(predicate)
            }
        }
    }
    let source = if rollup {
        let view = if port { INTERFACE } else { DISK };
        let extra = if port { PORT } else { "mount_point" };
        format!(
            "SELECT {COMMON}, {extra} FROM {database}.{view} {}",
            where_sql(&before)
        )
    } else {
        raw_sql(database, port, &before)
    };
    let body = if profile {
        profile_sql(plan, &source)?
    } else {
        let order = row_order(plan, port);
        format!(
            "WITH hourly AS ({source}) SELECT * FROM hourly {} ORDER BY {order}",
            where_sql(&after)
        )
    };
    Ok(TranslateResponse {
        read_model: None,
        sql: format!("{body} LIMIT {} OFFSET {}", plan.limit, plan.offset),
        params,
        pagination: PaginationMeta {
            next_cursor: None,
            prev_cursor: None,
            limit: Some(plan.limit),
            keyset: None,
        },
        viz: super::super::viz::meta_for_plan(plan),
    })
}

fn where_sql(predicates: &[String]) -> String {
    if predicates.is_empty() {
        String::new()
    } else {
        format!("WHERE {}", predicates.join(" AND "))
    }
}

fn predicate(filter: &Filter) -> Result<Option<String>> {
    let field = filter.field.as_str();
    match field {
        "if_index" | "sample_count" => {
            super::integer_filter_sql(field, filter, super::parse_i64).map(Some)
        }
        "avg_value"
        | "min_value"
        | "max_value"
        | "delta_value"
        | "duration_seconds"
        | "avg_rate_per_second" => super::float_filter_sql(field, filter, false).map(Some),
        _ => text_predicate(field, filter, false),
    }
}

fn row_order(plan: &QueryPlan, port: bool) -> String {
    let column = if port {
        timeseries_metrics::interface_hourly_order_column
    } else {
        timeseries_metrics::disk_hourly_order_column
    };
    let mut order = plan
        .order
        .iter()
        .filter_map(|clause| {
            column(&clause.field).map(|name| format!("`{name}` {}", pg_order_sql(clause.direction)))
        })
        .collect::<Vec<_>>();
    // Equal timestamps are the norm for paged hourly exports.
    if !plan
        .order
        .iter()
        .any(|o| column(&o.field) == Some("bucket"))
    {
        order.push("bucket DESC".into());
    }
    order.push("device_id, metric_type, metric_name, series_key".into());
    order.push(
        if port {
            "if_index, `partition`, target_device_ip"
        } else {
            "mount_point"
        }
        .into(),
    );
    order.join(", ")
}

fn raw_sql(database: &str, port: bool, filters: &[String]) -> String {
    let mut predicates = filters.to_vec();
    predicates.push("device_id IS NOT NULL".into());
    if !port {
        predicates.push(
            "metric_type = 'sysmon.disk' AND get_json_string(tags, '$.mount_point') IS NOT NULL"
                .into(),
        );
        return format!(
            r#"SELECT date_trunc('hour', `timestamp`) AS bucket, device_id, metric_type, metric_name,
 series_key, get_json_string(tags, '$.mount_point') AS mount_point, AVG(value) AS avg_value,
 MIN(value) AS min_value, MAX(value) AS max_value, COUNT(*) AS sample_count
 FROM {database}.timeseries_metrics {} GROUP BY 1,2,3,4,5,6"#,
            where_sql(&predicates)
        );
    }
    predicates.push(
        "metric_type = 'snmp' AND if_index IS NOT NULL AND COALESCE(is_delta, false) = false"
            .into(),
    );
    let elapsed = "NULLIF(milliseconds_diff(ts, prev_ts) / 1000.0, 0)";
    let rate = counter_rate::warehouse("v", "prev_v", elapsed);
    // Hour-local pairs allow each refreshed day to be computed independently.
    let window = "PARTITION BY date_trunc('day', `timestamp`), date_trunc('hour', `timestamp`), gateway_id, COALESCE(agent_id, ''), device_id, `partition`, target_device_ip, if_index, metric_type, metric_name, series_key ORDER BY `timestamp`";
    format!(
        r#"SELECT bucket, device_id, metric_type, metric_name, series_key, `partition`, target_device_ip, if_index,
 AVG(v) AS avg_value, MIN(v) AS min_value, MAX(v) AS max_value, COUNT(*) AS sample_count,
 SUM(rate_value * elapsed) AS delta_value, SUM(IF(rate_value IS NULL, 0, elapsed)) AS duration_seconds,
 SUM(rate_value * elapsed) / NULLIF(SUM(IF(rate_value IS NULL, 0, elapsed)), 0) AS avg_rate_per_second
 FROM (SELECT *, {elapsed} AS elapsed, {rate} AS rate_value
 FROM (SELECT date_trunc('hour', `timestamp`) AS bucket, device_id, metric_type, metric_name, series_key,
 `partition`, target_device_ip, if_index, value AS v, `timestamp` AS ts, counter_width,
 LAG(value) OVER ({window}) AS prev_v, LAG(`timestamp`) OVER ({window}) AS prev_ts
 FROM {database}.timeseries_metrics {}) ordered_samples) rated
 GROUP BY 1,2,3,4,5,6,7,8"#,
        where_sql(&predicates)
    )
}

fn profile_sql(plan: &QueryPlan, source: &str) -> Result<String> {
    let spec = ProfileSpec::parse(plan)?;
    if spec.peak {
        return Err(ServiceError::InvalidRequest(
            "unsupported interface profile statistic".into(),
        ));
    }
    let timezone = sql_literal(&spec.timezone);
    let rank = if spec.full {
        "cell_rank"
    } else {
        "series_rank"
    };
    let order = timeseries_metrics::build_interface_profile_order_clause(plan);
    // Distinct targets on one device can share a port number. Multiple producer
    // rows for the same target in a single hour still constitute just one slot.
    Ok(format!(
        r#"WITH hourly AS ({source}),
local_hourly AS (
 SELECT device_id AS series, if_index, metric_type, metric_name, MIN(`partition`) AS `partition`, target_device_ip, bucket,
   AVG(avg_rate_per_second) AS sample_value, DAYOFWEEK(CONVERT_TZ(bucket, 'UTC', {timezone})) - 1 AS dow,
   HOUR(CONVERT_TZ(bucket, 'UTC', {timezone})) AS hod
 FROM hourly WHERE avg_rate_per_second IS NOT NULL
 GROUP BY device_id, if_index, metric_type, metric_name, target_device_ip, bucket
),
ranked AS (
 SELECT *, ROW_NUMBER() OVER (PARTITION BY series, if_index, metric_name, target_device_ip ORDER BY bucket DESC) AS series_rank,
   ROW_NUMBER() OVER (PARTITION BY series, if_index, metric_name, target_device_ip, dow, hod ORDER BY bucket DESC) AS cell_rank
 FROM local_hourly
),
moments AS (
 SELECT series, if_index, metric_name, target_device_ip, dow, hod, COUNT(*) AS bucket_count,
   SUM(sample_value) AS bucket_sum, SUM(sample_value * sample_value) AS bucket_sum_sq,
   PERCENTILE_CONT(IF(series_rank > 1, sample_value, NULL), 0.5) AS center,
   PERCENTILE_CONT(IF(series_rank > 1, sample_value, NULL), 0.05) AS p05,
   PERCENTILE_CONT(IF(series_rank > 1, sample_value, NULL), 0.95) AS p95
 FROM ranked GROUP BY 1,2,3,4,5,6
),
dispersion AS (
 SELECT h.series, h.if_index, h.metric_name, h.target_device_ip, h.dow, h.hod, COUNT(*) AS robust_bucket_count,
   PERCENTILE_CONT(ABS(h.sample_value - p.center), 0.5) AS mad
 FROM ranked h JOIN moments p ON h.series=p.series AND h.if_index=p.if_index AND h.metric_name=p.metric_name
 AND h.target_device_ip <=> p.target_device_ip AND h.dow=p.dow AND h.hod=p.hod
 WHERE h.series_rank > 1 GROUP BY 1,2,3,4,5,6
)
SELECT l.series, l.`partition`, l.target_device_ip, l.if_index, l.metric_type, l.metric_name, l.dow, l.hod,
 l.sample_value, l.bucket, p.bucket_count, COALESCE(d.robust_bucket_count, 0) AS robust_bucket_count,
 p.bucket_sum, p.bucket_sum_sq, p.center, d.mad, p.p05, p.p95
FROM ranked l JOIN moments p ON l.series=p.series AND l.if_index=p.if_index AND l.metric_name=p.metric_name
 AND l.target_device_ip <=> p.target_device_ip AND l.dow=p.dow AND l.hod=p.hod
LEFT JOIN dispersion d ON l.series=d.series AND l.if_index=d.if_index AND l.metric_name=d.metric_name
 AND l.target_device_ip <=> d.target_device_ip AND l.dow=d.dow AND l.hod=d.hod
WHERE l.{rank} = 1 {order}"#
    ))
}
