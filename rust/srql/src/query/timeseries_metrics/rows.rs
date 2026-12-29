//! Raw metric rows, their Diesel predicates and the corresponding bind order.

use super::{
    MetricScope,
    filters::{parse_f64, parse_i32_list, tag_expr, tag_key},
};
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp, OrderClause, OrderDirection},
    query::{BindParam, QueryPlan},
    schema::timeseries_metrics::dsl::{
        agent_id as col_agent_id, device_id as col_device_id, gateway_id as col_gateway_id,
        if_index as col_if_index, metric_name as col_metric_name, metric_type as col_metric_type,
        partition as col_partition, target_device_ip as col_target_device_ip, timeseries_metrics,
        timestamp as col_timestamp, value as col_value,
    },
    time::TimeRange,
};
use diesel::PgTextExpressionMethods;
use diesel::pg::Pg;
use diesel::prelude::*;
use diesel::query_builder::{AsQuery, BoxedSelectStatement, FromClause};
use diesel::sql_types::{Array, Text};

type TimeseriesTable = crate::schema::timeseries_metrics::table;
type TimeseriesFromClause = FromClause<TimeseriesTable>;
type TimeseriesQuery<'a> =
    BoxedSelectStatement<'a, <TimeseriesTable as AsQuery>::SqlType, TimeseriesFromClause, Pg>;

pub(super) fn build_query(
    plan: &QueryPlan,
    scope: MetricScope<'static>,
) -> Result<TimeseriesQuery<'static>> {
    let mut query = timeseries_metrics.into_boxed::<Pg>();

    if let MetricScope::Forced(metric_type) = scope {
        query = query.filter(col_metric_type.eq(metric_type));
    }

    if let Some(TimeRange { start, end }) = &plan.time_range {
        // Half-open, matching the StarRocks dialect: a sample on `end` is the next window's.
        query = query.filter(col_timestamp.ge(*start).and(col_timestamp.lt(*end)));
    }

    for filter in &plan.filters {
        query = apply_filter(query, filter)?;
    }

    Ok(apply_ordering(query, &plan.order))
}

fn apply_filter<'a>(
    mut query: TimeseriesQuery<'a>,
    filter: &Filter,
) -> Result<TimeseriesQuery<'a>> {
    match filter.field.as_str() {
        "gateway_id" => {
            query = apply_text_filter!(query, filter, col_gateway_id)?;
        }
        "agent_id" => {
            query = apply_text_filter!(query, filter, col_agent_id)?;
        }
        "metric_name" => {
            query = apply_text_filter!(query, filter, col_metric_name)?;
        }
        "metric_type" => {
            query = apply_text_filter!(query, filter, col_metric_type)?;
        }
        "device_id" => {
            query = apply_text_filter!(query, filter, col_device_id)?;
        }
        "target_device_ip" => {
            query = apply_text_filter!(query, filter, col_target_device_ip)?;
        }
        "partition" => {
            query = apply_text_filter!(query, filter, col_partition)?;
        }
        "if_index" => {
            query = apply_if_index_filter(query, filter)?;
        }
        "interface" => {
            query = apply_tag_key_filter(query, filter, "interface")?;
        }
        "collector_id" => {
            query = apply_tag_key_filter(query, filter, "producer_id")?;
        }
        "value" => {
            query = apply_value_filter(query, filter)?;
        }
        field if field.starts_with("tags.") => {
            query = apply_tag_filter(query, filter)?;
        }
        other => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported filter field for timeseries_metrics: '{other}'"
            )));
        }
    }

    Ok(query)
}

/// Filter on a single-level JSONB tag, e.g. `tags.site_code:ORD`.
///
/// Values are bound, never interpolated; only the validated key becomes part of
/// the expression text. `NotEq`/`NotLike` deliberately also match rows where the
/// tag is absent, matching the devices entity and the plain-column macro — a row
/// with no `site_code` genuinely is "not ORD", and excluding it would quietly
/// shrink the result.
fn apply_tag_filter<'a>(
    query: TimeseriesQuery<'a>,
    filter: &Filter,
) -> Result<TimeseriesQuery<'a>> {
    let key = tag_key(&filter.field)?;
    apply_tag_key_filter(query, filter, &key)
}

fn apply_tag_key_filter<'a>(
    query: TimeseriesQuery<'a>,
    filter: &Filter,
    key: &str,
) -> Result<TimeseriesQuery<'a>> {
    use diesel::dsl::sql;
    use diesel::sql_types::Bool;

    let expr = tag_expr(key);

    let next = match filter.op {
        FilterOp::Eq => {
            let value = filter.value.as_scalar()?.to_string();
            query.filter(sql::<Bool>(&format!("{expr} = ")).bind::<Text, _>(value))
        }
        FilterOp::NotEq => {
            let value = filter.value.as_scalar()?.to_string();
            query.filter(
                sql::<Bool>(&format!("({expr} IS NULL OR {expr} <> "))
                    .bind::<Text, _>(value)
                    .sql(")"),
            )
        }
        FilterOp::Like => {
            let value = filter.value.as_scalar()?.to_string();
            query.filter(sql::<Bool>(&format!("{expr} ILIKE ")).bind::<Text, _>(value))
        }
        FilterOp::NotLike => {
            let value = filter.value.as_scalar()?.to_string();
            query.filter(
                sql::<Bool>(&format!("({expr} IS NULL OR {expr} NOT ILIKE "))
                    .bind::<Text, _>(value)
                    .sql(")"),
            )
        }
        FilterOp::In => {
            let values = filter.value.as_list()?.to_vec();
            if values.is_empty() {
                // An empty IN list matches nothing. Returning the query
                // unchanged would silently match everything instead.
                return Ok(query.filter(sql::<Bool>("1=0")));
            }
            query.filter(
                sql::<Bool>(&format!("{expr} = ANY("))
                    .bind::<Array<Text>, _>(values)
                    .sql(")"),
            )
        }
        FilterOp::NotIn => {
            let values = filter.value.as_list()?.to_vec();
            if values.is_empty() {
                return Ok(query);
            }
            query.filter(
                sql::<Bool>(&format!("({expr} IS NULL OR {expr} <> ALL("))
                    .bind::<Array<Text>, _>(values)
                    .sql("))"),
            )
        }
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for tag filter '{}'",
                filter.field
            )));
        }
    };

    Ok(next)
}

fn collect_text_params(params: &mut Vec<BindParam>, filter: &Filter) -> Result<()> {
    match filter.op {
        FilterOp::Eq | FilterOp::NotEq | FilterOp::Like | FilterOp::NotLike => {
            params.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
            Ok(())
        }
        FilterOp::In | FilterOp::NotIn => {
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

pub(super) fn collect_filter_params(params: &mut Vec<BindParam>, filter: &Filter) -> Result<()> {
    match filter.field.as_str() {
        "gateway_id" | "agent_id" | "metric_name" | "metric_type" | "device_id"
        | "target_device_ip" | "partition" | "interface" | "collector_id" => {
            collect_text_params(params, filter)
        }
        "if_index" => match filter.op {
            FilterOp::In | FilterOp::NotIn => {
                let values = parse_i32_list(filter.value.as_list()?)?;
                if values.is_empty() {
                    return Ok(());
                }
                params.push(BindParam::IntArray(
                    values.into_iter().map(i64::from).collect(),
                ));
                Ok(())
            }
            _ => {
                let value =
                    filter.value.as_scalar()?.parse::<i32>().map_err(|_| {
                        ServiceError::InvalidRequest("invalid if_index value".into())
                    })?;
                params.push(BindParam::Int(i64::from(value)));
                Ok(())
            }
        },
        "value" => {
            let value = parse_f64(filter.value.as_scalar()?)?;
            params.push(BindParam::Float(value));
            Ok(())
        }
        field if field.starts_with("tags.") => {
            // Validate here too: this runs on the SQL-string path, where the key
            // reaches the query text.
            tag_key(field)?;
            collect_text_params(params, filter)
        }
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for timeseries_metrics: '{other}'"
        ))),
    }
}

fn apply_if_index_filter<'a>(
    query: TimeseriesQuery<'a>,
    filter: &Filter,
) -> Result<TimeseriesQuery<'a>> {
    match filter.op {
        FilterOp::In | FilterOp::NotIn => {
            let values = parse_i32_list(filter.value.as_list()?)?;
            if values.is_empty() {
                return Ok(query);
            }
            let query = match filter.op {
                FilterOp::In => query.filter(col_if_index.eq_any(values)),
                FilterOp::NotIn => query.filter(diesel::dsl::not(col_if_index.eq_any(values))),
                _ => query,
            };
            Ok(query)
        }
        FilterOp::Eq | FilterOp::NotEq => {
            let value = filter
                .value
                .as_scalar()?
                .parse::<i32>()
                .map_err(|_| ServiceError::InvalidRequest("invalid if_index value".into()))?;

            let query = match filter.op {
                FilterOp::Eq => query.filter(col_if_index.eq(value)),
                FilterOp::NotEq => query.filter(col_if_index.ne(value)),
                _ => query,
            };

            Ok(query)
        }
        _ => Err(ServiceError::InvalidRequest(
            "if_index filter only supports equality comparisons".into(),
        )),
    }
}

fn apply_value_filter<'a>(
    query: TimeseriesQuery<'a>,
    filter: &Filter,
) -> Result<TimeseriesQuery<'a>> {
    let value = parse_f64(filter.value.as_scalar()?)?;
    let query = match filter.op {
        FilterOp::Eq => query.filter(col_value.eq(value)),
        FilterOp::NotEq => query.filter(col_value.ne(value)),
        FilterOp::Gt => query.filter(col_value.gt(value)),
        FilterOp::Gte => query.filter(col_value.ge(value)),
        FilterOp::Lt => query.filter(col_value.lt(value)),
        FilterOp::Lte => query.filter(col_value.le(value)),
        _ => {
            return Err(ServiceError::InvalidRequest(
                "value filter does not support this operator".into(),
            ));
        }
    };

    Ok(query)
}

fn apply_ordering<'a>(
    mut query: TimeseriesQuery<'a>,
    order: &[OrderClause],
) -> TimeseriesQuery<'a> {
    let mut applied = false;
    for clause in order {
        query = if !applied {
            applied = true;
            apply_primary_order(query, clause.field.as_str(), clause.direction)
        } else {
            apply_secondary_order(query, clause.field.as_str(), clause.direction)
        };
    }

    if !applied {
        query = query.order(col_timestamp.desc());
    }

    query
}

fn apply_primary_order<'a>(
    query: TimeseriesQuery<'a>,
    field: &str,
    direction: OrderDirection,
) -> TimeseriesQuery<'a> {
    match field {
        "timestamp" => match direction {
            OrderDirection::Asc => query.order(col_timestamp.asc()),
            OrderDirection::Desc => query.order(col_timestamp.desc()),
        },
        "gateway_id" => match direction {
            OrderDirection::Asc => query.order(col_gateway_id.asc()),
            OrderDirection::Desc => query.order(col_gateway_id.desc()),
        },
        "metric_name" => match direction {
            OrderDirection::Asc => query.order(col_metric_name.asc()),
            OrderDirection::Desc => query.order(col_metric_name.desc()),
        },
        "metric_type" => match direction {
            OrderDirection::Asc => query.order(col_metric_type.asc()),
            OrderDirection::Desc => query.order(col_metric_type.desc()),
        },
        "device_id" => match direction {
            OrderDirection::Asc => query.order(col_device_id.asc()),
            OrderDirection::Desc => query.order(col_device_id.desc()),
        },
        "value" => match direction {
            OrderDirection::Asc => query.order(col_value.asc()),
            OrderDirection::Desc => query.order(col_value.desc()),
        },
        _ => query,
    }
}

fn apply_secondary_order<'a>(
    query: TimeseriesQuery<'a>,
    field: &str,
    direction: OrderDirection,
) -> TimeseriesQuery<'a> {
    match field {
        "timestamp" => match direction {
            OrderDirection::Asc => query.then_order_by(col_timestamp.asc()),
            OrderDirection::Desc => query.then_order_by(col_timestamp.desc()),
        },
        "gateway_id" => match direction {
            OrderDirection::Asc => query.then_order_by(col_gateway_id.asc()),
            OrderDirection::Desc => query.then_order_by(col_gateway_id.desc()),
        },
        "metric_name" => match direction {
            OrderDirection::Asc => query.then_order_by(col_metric_name.asc()),
            OrderDirection::Desc => query.then_order_by(col_metric_name.desc()),
        },
        "metric_type" => match direction {
            OrderDirection::Asc => query.then_order_by(col_metric_type.asc()),
            OrderDirection::Desc => query.then_order_by(col_metric_type.desc()),
        },
        "device_id" => match direction {
            OrderDirection::Asc => query.then_order_by(col_device_id.asc()),
            OrderDirection::Desc => query.then_order_by(col_device_id.desc()),
        },
        "value" => match direction {
            OrderDirection::Asc => query.then_order_by(col_value.asc()),
            OrderDirection::Desc => query.then_order_by(col_value.desc()),
        },
        _ => query,
    }
}
