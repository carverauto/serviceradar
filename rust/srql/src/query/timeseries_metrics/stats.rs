//! Grouped statistics, source selection and ranked rollups.

use super::{
    MetricScope, SqlBindValue, TimeseriesAggFunc, TimeseriesAggregationSpec, TimeseriesStatsSpec,
    TimeseriesStatsSql,
    filters::{build_stats_filter_clause, filters_are_cagg_expressible, group_sql_expr},
};
use crate::{
    error::{Result, ServiceError},
    parser::OrderDirection,
    query::{QueryPlan, build_other_rollup_sql},
    time::TimeRange,
};

pub(super) fn should_route_stats_to_cagg(plan: &QueryPlan, spec: &TimeseriesStatsSpec) -> bool {
    if plan.other || !spec.is_cagg_average() || !super::should_route_plan_to_hourly_cagg(plan) {
        return false;
    }

    filters_are_cagg_expressible(plan)
}

pub(super) fn build_stats_query(
    plan: &QueryPlan,
    scope: MetricScope<'static>,
    spec: &TimeseriesStatsSpec,
) -> Result<TimeseriesStatsSql> {
    build_stats_query_with_source(
        plan,
        scope,
        spec,
        "timeseries_metrics",
        "timestamp",
        None,
        false,
    )
}

pub(super) fn build_cagg_stats_query(
    plan: &QueryPlan,
    scope: MetricScope<'static>,
    spec: &TimeseriesStatsSpec,
) -> Result<TimeseriesStatsSql> {
    if spec.is_profile_route() {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week cannot use hourly CAGG stats routing".into(),
        ));
    }

    if !spec.is_cagg_average() {
        return Err(ServiceError::InvalidRequest(
            "hourly CAGG stats routing only supports avg(value) by device_id".into(),
        ));
    }

    let avg_col = super::cagg_column_for_entity(&plan.entity, "avg", "value").ok_or_else(|| {
        ServiceError::InvalidRequest("missing CAGG mapping for avg(value)".into())
    })?;
    let agg_expr = format!(
        "CASE WHEN SUM(sample_count) = 0 THEN NULL ELSE SUM({avg_col} * sample_count)::float8 / SUM(sample_count)::float8 END"
    );
    build_stats_query_with_source(
        plan,
        scope,
        spec,
        "timeseries_metrics_hourly",
        "bucket",
        Some(&agg_expr),
        true,
    )
}

fn build_stats_query_with_source(
    plan: &QueryPlan,
    scope: MetricScope<'static>,
    spec: &TimeseriesStatsSpec,
    table: &str,
    time_col: &str,
    cagg_avg_expr: Option<&str>,
    cagg_mode: bool,
) -> Result<TimeseriesStatsSql> {
    if spec.is_profile_route() {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week requires the profile stats route".into(),
        ));
    }

    let mut clauses = Vec::new();
    let mut binds = Vec::new();

    if let MetricScope::Forced(metric_type) = scope {
        clauses.push("metric_type = ?".to_string());
        binds.push(SqlBindValue::Text(metric_type.to_string()));
    }

    if let Some(TimeRange { start, end }) = &plan.time_range {
        clauses.push(if cagg_mode {
            super::hourly_cagg_lower_bound_clause(time_col)
        } else {
            format!("{time_col} >= ?")
        });
        binds.push(SqlBindValue::Timestamp(*start));
        clauses.push(if cagg_mode {
            super::hourly_cagg_upper_bound_clause(time_col)
        } else {
            // Half-open, like the StarRocks dialect and the CAGG bound above.
            format!("{time_col} < ?")
        });
        binds.push(SqlBindValue::Timestamp(*end));
    }

    for filter in &plan.filters {
        match build_stats_filter_clause(filter, cagg_mode)? {
            Some((clause, mut values)) => {
                clauses.push(clause);
                binds.append(&mut values);
            }
            // Never skip a filter we could not apply. Dropping it here returned
            // a fleet-wide aggregate for a query that asked for one slice of the
            // fleet, with nothing to indicate the difference. In CAGG mode this
            // is unreachable — `should_route_stats_to_cagg` only routes queries
            // whose filters the aggregate can express — so an error there means
            // routing and filtering have drifted apart, which should be loud.
            None => {
                return Err(ServiceError::InvalidRequest(format!(
                    "unsupported filter field for timeseries_metrics: '{}'",
                    filter.field
                )));
            }
        }
    }

    let group_keys: Vec<&str> = spec
        .group_by
        .iter()
        .map(|group| group.field.as_str())
        .collect();
    let group_exprs: Vec<String> = spec
        .group_by
        .iter()
        .map(|group| group_sql_expr(&group.field))
        .collect::<Result<Vec<_>>>()?;
    let agg_sqls: Vec<String> = spec
        .aggregations
        .iter()
        .map(|agg| timeseries_agg_sql(agg, cagg_avg_expr))
        .collect::<Result<Vec<_>>>()?;

    let select_groups = group_exprs
        .iter()
        .enumerate()
        .map(|(idx, expr)| format!("{expr} AS group_value_{idx}"))
        .collect::<Vec<_>>()
        .join(", ");
    let select_aggs = agg_sqls
        .iter()
        .enumerate()
        .map(|(idx, expr)| format!("{expr} AS agg_value_{idx}"))
        .collect::<Vec<_>>()
        .join(", ");

    let selections = if select_groups.is_empty() {
        select_aggs
    } else {
        format!("{select_groups}, {select_aggs}")
    };
    let mut inner = format!("SELECT {selections} FROM {table}");
    if !clauses.is_empty() {
        inner.push_str("\nWHERE ");
        inner.push_str(&clauses.join(" AND "));
    }

    if !group_exprs.is_empty() {
        inner.push_str("\nGROUP BY ");
        inner.push_str(&group_exprs.join(", "));
    }

    let agg_aliases: Vec<&str> = spec
        .aggregations
        .iter()
        .map(|aggregation| aggregation.alias.as_str())
        .collect();

    let mut json_parts: Vec<String> =
        Vec::with_capacity(group_keys.len() * 2 + spec.aggregations.len() * 2);
    for (idx, key) in group_keys.iter().enumerate() {
        json_parts.push(format!("'{key}'"));
        json_parts.push(format!("group_value_{idx}"));
    }
    for (idx, agg) in spec.aggregations.iter().enumerate() {
        json_parts.push(format!("'{}'", agg.alias));
        json_parts.push(format!("agg_value_{idx}"));
    }

    let sql = if plan.other {
        validate_timeseries_other_rollup(spec)?;

        let rank_order_sql =
            build_timeseries_stats_rank_order_sql(plan, &group_keys, &agg_aliases)?;
        let mut top_json_parts = json_parts.clone();
        top_json_parts.push("'__other__'".to_string());
        top_json_parts.push("false".to_string());

        let mut other_json_parts: Vec<String> =
            Vec::with_capacity(group_keys.len() * 2 + spec.aggregations.len() * 2 + 2);
        for key in &group_keys {
            other_json_parts.push(format!("'{key}'"));
            other_json_parts.push("NULL".to_string());
        }
        for (idx, agg) in spec.aggregations.iter().enumerate() {
            other_json_parts.push(format!("'{}'", agg.alias));
            other_json_parts.push(format!("COALESCE(SUM(agg_value_{idx}), 0)"));
        }
        other_json_parts.push("'__other__'".to_string());
        other_json_parts.push("true".to_string());

        build_other_rollup_sql(
            &inner,
            &rank_order_sql,
            &top_json_parts,
            &other_json_parts,
            "payload",
            plan.limit,
        )
    } else {
        let order_sql = build_timeseries_stats_order_sql(plan, &group_keys, &agg_aliases)?;
        format!(
            "SELECT jsonb_build_object({json_args}) AS payload FROM ({inner}) t{order_sql} LIMIT {limit} OFFSET {offset}",
            json_args = json_parts.join(", "),
            inner = inner,
            order_sql = order_sql,
            limit = plan.limit,
            offset = plan.offset
        )
    };

    Ok(TimeseriesStatsSql { sql, binds })
}

fn timeseries_agg_sql(
    aggregation: &TimeseriesAggregationSpec,
    cagg_avg_expr: Option<&str>,
) -> Result<String> {
    match aggregation.func {
        TimeseriesAggFunc::Avg => cagg_avg_expr
            .map(str::to_string)
            .or_else(|| {
                aggregation
                    .field
                    .as_deref()
                    .map(|field| format!("AVG({field})"))
            })
            .ok_or_else(|| ServiceError::InvalidRequest("avg aggregation requires a field".into())),
        TimeseriesAggFunc::Sum => aggregation
            .field
            .as_deref()
            .map(|field| format!("SUM({field})"))
            .ok_or_else(|| ServiceError::InvalidRequest("sum aggregation requires a field".into())),
        TimeseriesAggFunc::Count => Ok("COUNT(*)".to_string()),
    }
}

fn validate_timeseries_other_rollup(spec: &TimeseriesStatsSpec) -> Result<()> {
    for agg in &spec.aggregations {
        if !matches!(agg.func, TimeseriesAggFunc::Sum | TimeseriesAggFunc::Count) {
            return Err(ServiceError::InvalidRequest(
                "other:true currently supports only sum(...) and count(...) aggregations".into(),
            ));
        }
    }

    Ok(())
}

fn build_timeseries_stats_order_sql(
    plan: &QueryPlan,
    group_keys: &[&str],
    agg_aliases: &[&str],
) -> Result<String> {
    let parts = build_timeseries_stats_order_parts(plan, group_keys, agg_aliases)?;
    Ok(if parts.is_empty() {
        String::new()
    } else {
        format!(" ORDER BY {}", parts.join(", "))
    })
}

fn build_timeseries_stats_rank_order_sql(
    plan: &QueryPlan,
    group_keys: &[&str],
    agg_aliases: &[&str],
) -> Result<String> {
    let mut parts = build_timeseries_stats_order_parts(plan, group_keys, agg_aliases)?;
    for idx in 0..group_keys.len() {
        let group_expr = format!("group_value_{idx}");
        if !parts.iter().any(|part| part.starts_with(&group_expr)) {
            parts.push(format!("{group_expr} ASC"));
        }
    }

    Ok(format!("ORDER BY {}", parts.join(", ")))
}

fn build_timeseries_stats_order_parts(
    plan: &QueryPlan,
    group_keys: &[&str],
    agg_aliases: &[&str],
) -> Result<Vec<String>> {
    if plan.order.is_empty() {
        return Ok(vec!["agg_value_0 DESC".to_string()]);
    }

    let mut parts: Vec<String> = Vec::new();
    for clause in &plan.order {
        let expr = if let Some(idx) = agg_aliases.iter().position(|a| clause.field == *a) {
            format!("agg_value_{idx}")
        } else if let Some(idx) = group_keys.iter().position(|k| *k == clause.field) {
            format!("group_value_{idx}")
        } else {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported sort field '{}' for timeseries stats",
                clause.field
            )));
        };

        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        parts.push(format!("{expr} {dir}"));
    }

    Ok(parts)
}
