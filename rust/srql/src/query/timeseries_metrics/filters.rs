//! Filter validation, tag expressions and bound predicates for aggregate and hourly SQL.

use super::SqlBindValue;
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp},
    query::{BindParam, QueryPlan, filters_common::is_valid_jsonb_key},
};

pub(super) fn parse_f64(raw: &str) -> Result<f64> {
    raw.parse::<f64>()
        .map_err(|_| ServiceError::InvalidRequest("invalid numeric value".into()))
}

pub(super) fn parse_i32_list(values: &[String]) -> Result<Vec<i32>> {
    values
        .iter()
        .map(|value| {
            value
                .parse::<i32>()
                .map_err(|_| ServiceError::InvalidRequest("invalid if_index value".into()))
        })
        .collect()
}

pub(super) fn build_hourly_text_filter(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<Option<String>> {
    match filter.op {
        FilterOp::Eq | FilterOp::NotEq | FilterOp::Like | FilterOp::NotLike => {
            binds.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
            let op = match filter.op {
                FilterOp::Eq => "=",
                FilterOp::NotEq => "<>",
                FilterOp::Like => "ILIKE",
                FilterOp::NotLike => "NOT ILIKE",
                _ => unreachable!(),
            };
            Ok(Some(format!("{column} {op} ?")))
        }
        FilterOp::In | FilterOp::NotIn => {
            let values = filter.value.as_list()?.to_vec();
            if values.is_empty() {
                return Ok(None);
            }
            binds.push(BindParam::TextArray(values));
            let op = if matches!(filter.op, FilterOp::In) {
                "= ANY"
            } else {
                "<> ALL"
            };
            Ok(Some(format!("{column} {op}(?)")))
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported operator for text filter: {:?}",
            filter.op
        ))),
    }
}

pub(super) fn build_hourly_int_filter(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<Option<String>> {
    match filter.op {
        FilterOp::Eq
        | FilterOp::NotEq
        | FilterOp::Gt
        | FilterOp::Gte
        | FilterOp::Lt
        | FilterOp::Lte => {
            let value = filter
                .value
                .as_scalar()?
                .parse::<i64>()
                .map_err(|_| ServiceError::InvalidRequest(format!("invalid {column} value")))?;
            binds.push(BindParam::Int(value));
            Ok(Some(format!(
                "{column} {} ?",
                comparison_operator(&filter.op).expect("comparison op")
            )))
        }
        FilterOp::In | FilterOp::NotIn => {
            let values = parse_i32_list(filter.value.as_list()?)?;
            if values.is_empty() {
                return Ok(None);
            }
            binds.push(BindParam::IntArray(
                values.into_iter().map(i64::from).collect(),
            ));
            let op = if matches!(filter.op, FilterOp::In) {
                "= ANY"
            } else {
                "<> ALL"
            };
            Ok(Some(format!("{column} {op}(?)")))
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported operator for integer filter: {:?}",
            filter.op
        ))),
    }
}

pub(super) fn build_hourly_float_filter(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<Option<String>> {
    match filter.op {
        FilterOp::Eq
        | FilterOp::NotEq
        | FilterOp::Gt
        | FilterOp::Gte
        | FilterOp::Lt
        | FilterOp::Lte => {
            binds.push(BindParam::Float(parse_f64(filter.value.as_scalar()?)?));
            Ok(Some(format!(
                "{column} {} ?",
                comparison_operator(&filter.op).expect("comparison op")
            )))
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported operator for numeric filter: {:?}",
            filter.op
        ))),
    }
}

fn comparison_operator(op: &FilterOp) -> Option<&'static str> {
    match op {
        FilterOp::Eq => Some("="),
        FilterOp::NotEq => Some("<>"),
        FilterOp::Gt => Some(">"),
        FilterOp::Gte => Some(">="),
        FilterOp::Lt => Some("<"),
        FilterOp::Lte => Some("<="),
        _ => None,
    }
}

/// Columns the hourly CAGG projection actually carries.
///
/// A filter on anything else cannot be evaluated against the aggregate, which
/// is why `filters_are_cagg_expressible` refuses to route such a query there
/// rather than dropping the predicate.
const CAGG_FILTERABLE_FIELDS: [&str; 3] = ["device_id", "metric_type", "metric_name"];

/// Whether every filter in the plan can be expressed against the hourly CAGG.
///
/// Routing is decided by time range alone, so without this check the same query
/// meant two different things either side of the six-hour threshold: at
/// `time:last_1h` a `gateway_id` filter was applied, and at `time:last_24h` it
/// was silently discarded and the answer widened to the whole fleet.
pub(super) fn filters_are_cagg_expressible(plan: &QueryPlan) -> bool {
    plan.filters
        .iter()
        .all(|filter| CAGG_FILTERABLE_FIELDS.contains(&filter.field.as_str()))
}

/// Build the WHERE clause for one filter on the stats path.
///
/// `Ok(None)` means "this field cannot be applied here" and is a signal to the
/// caller, not permission to ignore the filter — the profile routes turn it
/// into their own error, and `build_stats_query_with_source` now does the same.
/// It used to be silently discarded there, so an unrecognised field (a tag key,
/// or simply a typo) dropped out of the query and the aggregate ran unfiltered,
/// reporting a fleet-wide number as though it were scoped.
pub(super) fn build_stats_filter_clause(
    filter: &Filter,
    cagg_mode: bool,
) -> Result<Option<(String, Vec<SqlBindValue>)>> {
    if cagg_mode {
        return match filter.field.as_str() {
            field if CAGG_FILTERABLE_FIELDS.contains(&field) => {
                Ok(Some(build_text_clause(field, filter)?))
            }
            _ => Ok(None),
        };
    }

    match filter.field.as_str() {
        "gateway_id" => Ok(Some(build_text_clause("gateway_id", filter)?)),
        "agent_id" => Ok(Some(build_text_clause("agent_id", filter)?)),
        "metric_name" => Ok(Some(build_text_clause("metric_name", filter)?)),
        "metric_type" => Ok(Some(build_text_clause("metric_type", filter)?)),
        "device_id" => Ok(Some(build_text_clause("device_id", filter)?)),
        "target_device_ip" => Ok(Some(build_text_clause("target_device_ip", filter)?)),
        "partition" => Ok(Some(build_text_clause("partition", filter)?)),
        "interface" => Ok(Some(build_text_clause(&tag_expr("interface"), filter)?)),
        "collector_id" => Ok(Some(build_text_clause(&tag_expr("producer_id"), filter)?)),
        field if field.starts_with("tags.") => {
            let key = tag_key(field)?;
            Ok(Some(build_text_clause(&tag_expr(&key), filter)?))
        }
        _ => Ok(None),
    }
}

/// Extract and validate the key from a `tags.<key>` field reference.
///
/// Validation is not cosmetic here: the returned expression is interpolated
/// into SQL by `format!`, both as a WHERE predicate and — for grouping — into
/// the SELECT and GROUP BY lists. `is_valid_jsonb_key` excludes quotes, so the
/// key cannot escape the string literal.
pub(super) fn tag_key(field: &str) -> Result<String> {
    let key = field.strip_prefix("tags.").unwrap_or_default();
    if !is_valid_jsonb_key(key) {
        return Err(ServiceError::InvalidRequest(format!(
            "invalid tag key '{key}'"
        )));
    }

    Ok(key.to_string())
}

/// Single-level JSONB text extraction, matching what the devices entity emits.
pub(super) fn tag_expr(key: &str) -> String {
    format!("tags->>'{key}'")
}

/// SQL expression for a stats group field.
///
/// Plain columns pass through; `tags.<key>` becomes a JSONB extraction. The
/// result is interpolated straight into the SELECT and GROUP BY lists, so the
/// tag branch revalidates the key here rather than trusting that parsing
/// already did.
pub(super) fn group_sql_expr(field: &str) -> Result<String> {
    if field == "interface" {
        return Ok(tag_expr("interface"));
    }
    if field == "collector_id" {
        return Ok(tag_expr("producer_id"));
    }
    if field.starts_with("tags.") {
        return Ok(tag_expr(&tag_key(field)?));
    }

    Ok(field.to_string())
}

pub(super) fn build_text_clause(
    column: &str,
    filter: &Filter,
) -> Result<(String, Vec<SqlBindValue>)> {
    let mut binds = Vec::new();
    let clause = match filter.op {
        FilterOp::Eq => {
            binds.push(SqlBindValue::Text(filter.value.as_scalar()?.to_string()));
            format!("{column} = ?")
        }
        FilterOp::NotEq => {
            binds.push(SqlBindValue::Text(filter.value.as_scalar()?.to_string()));
            format!("{column} <> ?")
        }
        FilterOp::Like => {
            binds.push(SqlBindValue::Text(filter.value.as_scalar()?.to_string()));
            format!("{column} ILIKE ?")
        }
        FilterOp::NotLike => {
            binds.push(SqlBindValue::Text(filter.value.as_scalar()?.to_string()));
            format!("NOT ({column} ILIKE ?)")
        }
        FilterOp::In => {
            let values = filter.value.as_list()?.to_vec();
            if values.is_empty() {
                return Ok(("1=0".to_string(), Vec::new()));
            }
            binds.push(SqlBindValue::TextArray(values));
            format!("{column} = ANY(?)")
        }
        FilterOp::NotIn => {
            let values = filter.value.as_list()?.to_vec();
            if values.is_empty() {
                return Ok(("1=1".to_string(), Vec::new()));
            }
            binds.push(SqlBindValue::TextArray(values));
            format!("{column} <> ALL(?)")
        }
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "text filter {column} does not support operator {:?}",
                filter.op
            )));
        }
    };
    Ok((clause, binds))
}
