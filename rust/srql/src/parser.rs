//! Minimal SRQL DSL parser that converts the key:value syntax into a structured AST.

mod ast;
mod duration;
mod entity;
mod filters;
mod order;
mod stats;
#[cfg(test)]
mod tests;
mod tokens;

pub use ast::{
    DownsampleAgg, DownsampleSpec, Entity, Filter, FilterOp, FilterValue, OrderClause,
    OrderDirection, QueryAst, QueryContext, StatsAggType, StatsAggregation, StatsSpec,
};

// Entity stats builders parse their own `by` clause and projection, so they need
// the same duration grammar `bucket:` uses and the same paren-aware comma split.
// Sharing these keeps a builder from disagreeing with the parser about where one
// aggregation ends and the next begins.
pub(crate) use duration::parse_bucket_seconds as parse_group_bucket_seconds;
#[cfg(test)]
pub(crate) use stats::TWO_ARG_AGGREGATES;
pub(crate) use stats::{split_stats_group_by, split_top_level_commas, strip_matching_quotes};

use crate::{
    error::{Result, ServiceError},
    time::parse_time_value,
};

use duration::{normalize_optional_string, parse_bucket_seconds, parse_downsample_agg};
use entity::parse_entity;
use filters::{MAX_FILTER_LIST_VALUES, build_filter, promote_entity_wildcards};
use order::{is_valid_timestamp_order, parse_order};
use stats::{MAX_STATS_EXPR_LEN, merge_stats_exprs, parse_stats_expr};
use tokens::{parse_value, split_token, tokenize, unquote};

pub fn parse(input: &str) -> Result<QueryAst> {
    let mut entity = None;
    // Keep legacy parsing on existing entities. Provider reads must reject
    // ignored hints and repeated selectors before the AST loses that detail.
    let mut provider = false;
    let mut unsupported = false;
    let mut context = None;
    let mut unsupported_context = false;
    let mut unsupported_history = false;
    let mut filters = Vec::new();
    let mut order = Vec::new();
    let mut has_order = false;
    let mut limit = None;
    let mut time_filter = None;
    let mut stats = None;
    let mut downsample_bucket_seconds: Option<i64> = None;
    let mut downsample_agg = DownsampleAgg::Avg;
    let mut downsample_series: Option<String> = None;
    let mut downsample_value_field: Option<String> = None;
    let mut rollup_stats: Option<String> = None;
    let mut other = false;

    let mut tokens = tokenize(input).into_iter().peekable();
    while let Some(token) = tokens.next() {
        let (raw_key, raw_value) = split_token(&token)?;
        let key = raw_key.trim().to_lowercase();
        let value = parse_value(raw_value);

        let ambiguous_or_ignored = match key.as_str() {
            "in" => entity.is_some(),
            "time" | "timeframe" => time_filter.is_some(),
            "limit" => limit.is_some(),
            "agg" | "series" | "value_field" | "value-field" | "other" | "window" | "bounded"
            | "mode" => true,
            _ => false,
        };
        unsupported |= ambiguous_or_ignored || matches!(key.as_str(), "sort" | "order");
        // A quoted empty index explicitly requests a GET. Reject a missing
        // value and ambiguous clauses before normalization erases the difference.
        unsupported_history |= ambiguous_or_ignored
            || (key == "oid_index" && raw_value.is_empty())
            || matches!(key.as_str(), "include_deleted" | "window_scan");
        unsupported_context |=
            ambiguous_or_ignored || matches!(key.as_str(), "select" | "fields" | "project");
        match key.as_str() {
            "context" => {
                if context.is_some() || !value.as_scalar()?.eq_ignore_ascii_case("resource") {
                    return Err(ServiceError::InvalidRequest(
                        "expected a single context:resource".into(),
                    ));
                }
                context = Some(QueryContext::Resource);
            }
            "in" => {
                let parsed = parse_entity(value.as_scalar()?)?;
                provider |= matches!(parsed, Entity::Cases | Entity::Recommendations);
                entity = Some(parsed);
            }
            "limit" => {
                let parsed = value
                    .as_scalar()?
                    .parse::<i64>()
                    .map_err(|_| ServiceError::InvalidRequest("invalid limit".into()))?;
                if parsed <= 0 {
                    return Err(ServiceError::InvalidRequest(
                        "limit must be a positive integer".into(),
                    ));
                }
                limit = Some(parsed);
            }
            "sort" | "order" => {
                let raw_order = value.as_scalar()?;
                unsupported_history |= has_order || !is_valid_timestamp_order(raw_order);
                has_order = true;
                order.extend(parse_order(raw_order));
            }
            "time" | "timeframe" => {
                // `parse_value` treats bracketed ranges like `[start,end]` as a list, but the SRQL
                // time parser supports bracketed absolute ranges as a scalar string.
                // Use the raw token value so both presets (`last_1h`) and absolute ranges work.
                time_filter = Some(parse_time_value(raw_value)?);
            }
            "bucket" | "downsample" => {
                downsample_bucket_seconds = Some(parse_bucket_seconds(value.as_scalar()?)?);
            }
            "agg" => {
                downsample_agg = parse_downsample_agg(value.as_scalar()?)?;
            }
            "series" => {
                downsample_series = normalize_optional_string(value.as_scalar()?);
            }
            "value_field" | "value-field" => {
                downsample_value_field = normalize_optional_string(value.as_scalar()?);
            }
            "stats" => {
                let mut expr = value.as_scalar()?.to_string();

                // Handle "as alias" part.
                if tokens
                    .peek()
                    .is_some_and(|next| next.as_str().eq_ignore_ascii_case("as"))
                {
                    let _ = tokens.next();
                    let alias_token = tokens.next().ok_or_else(|| {
                        ServiceError::InvalidRequest(
                            "stats aliases must be of the form 'stats:expr as alias'".into(),
                        )
                    })?;
                    if alias_token.contains(':') {
                        return Err(ServiceError::InvalidRequest(
                            "stats aliases must be of the form 'stats:expr as alias'".into(),
                        ));
                    }

                    let alias = unquote(&alias_token);
                    if alias.is_empty() {
                        return Err(ServiceError::InvalidRequest(
                            "stats aliases must be of the form 'stats:expr as alias'".into(),
                        ));
                    }

                    expr.push_str(" as ");
                    expr.push_str(&alias);
                }

                // Handle "by field" part for GROUP BY.
                if tokens
                    .peek()
                    .is_some_and(|next| next.as_str().eq_ignore_ascii_case("by"))
                {
                    let _ = tokens.next();
                    let field_token = tokens.next().ok_or_else(|| {
                        ServiceError::InvalidRequest(
                            "stats group by must be of the form 'stats:expr as alias by field'"
                                .into(),
                        )
                    })?;
                    // A colon here usually means the group-by field was omitted
                    // and the next clause was swallowed instead, as in
                    // `stats:count() as n by limit:10`. The one legitimate colon
                    // is the `time:<duration>` bucket dimension, so allow that
                    // and keep refusing everything else.
                    if !group_by_colons_are_time_dimensions(field_token.as_str()) {
                        return Err(ServiceError::InvalidRequest(
                            "stats group by must be of the form 'stats:expr as alias by field'; \
                             only the 'time' dimension takes a duration"
                                .into(),
                        ));
                    }

                    let field = unquote(&field_token);
                    if field.is_empty() {
                        return Err(ServiceError::InvalidRequest(
                            "stats group by field cannot be empty".into(),
                        ));
                    }

                    expr.push_str(" by ");
                    expr.push_str(&field);
                }

                if expr.trim().len() > MAX_STATS_EXPR_LEN {
                    return Err(ServiceError::InvalidRequest(format!(
                        "stats expression must be <= {MAX_STATS_EXPR_LEN} characters"
                    )));
                }
                stats = match stats {
                    None => Some(parse_stats_expr(&expr)),
                    Some(existing) => {
                        let merged = merge_stats_exprs(existing.as_raw(), &expr)?;
                        Some(parse_stats_expr(&merged))
                    }
                };
            }
            "rollup_stats" => {
                let stat_type = value.as_scalar()?.trim().to_lowercase();
                if stat_type.is_empty() {
                    return Err(ServiceError::InvalidRequest(
                        "rollup_stats requires a type (e.g., rollup_stats:severity)".into(),
                    ));
                }
                rollup_stats = Some(stat_type);
            }
            "other" => {
                other = parse_bool_flag(value.as_scalar()?, "other")?;
            }
            "window" | "bounded" | "mode" => {
                // Aggregations and streaming hints are ignored for now.
                continue;
            }
            _ => {
                if let FilterValue::List(ref items) = value {
                    if items.is_empty() {
                        return Err(ServiceError::InvalidRequest(
                            "list filters must contain at least one value".into(),
                        ));
                    }
                    if items.len() > MAX_FILTER_LIST_VALUES {
                        return Err(ServiceError::InvalidRequest(format!(
                            "list filters support at most {MAX_FILTER_LIST_VALUES} values"
                        )));
                    }
                }
                filters.push(build_filter(raw_key, value)?);
            }
        }
    }

    let entity = entity.ok_or_else(|| {
        ServiceError::InvalidRequest("queries must include an in:<entity> token".into())
    })?;

    if unsupported_history
        && entity == Entity::SnmpMetrics
        && filters
            .iter()
            .any(|f| matches!(f.field.as_str(), "base_oid" | "oid_index"))
    {
        return Err(ServiceError::InvalidRequest(
            "ambiguous or unsupported SNMP history clause".into(),
        ));
    }
    if provider && unsupported {
        return Err(ServiceError::InvalidRequest(
            "ambiguous or unsupported provider clause".into(),
        ));
    }
    if context.is_some()
        && (unsupported_context
            || !matches!(entity, Entity::Events | Entity::Alerts | Entity::Logs)
            || stats.is_some()
            || rollup_stats.is_some()
            || downsample_bucket_seconds.is_some())
    {
        return Err(ServiceError::InvalidRequest(
            "context:resource requires a logs, events or alerts row query".into(),
        ));
    }
    promote_entity_wildcards(&entity, &mut filters);

    let downsample = downsample_bucket_seconds.map(|bucket_seconds| DownsampleSpec {
        bucket_seconds,
        agg: downsample_agg,
        series: downsample_series,
        value_field: downsample_value_field,
    });

    Ok(QueryAst {
        entity,
        filters,
        order,
        limit,
        time_filter,
        stats,
        downsample,
        rollup_stats,
        other,
        context,
    })
}

fn parse_bool_flag(raw: &str, key: &str) -> Result<bool> {
    match raw.trim().to_lowercase().as_str() {
        "true" | "1" | "yes" => Ok(true),
        "false" | "0" | "no" => Ok(false),
        other => Err(ServiceError::InvalidRequest(format!(
            "{key} expects boolean true/false, got '{other}'"
        ))),
    }
}

/// Whether every colon in a stats `by` token belongs to a `time:<duration>`
/// dimension.
///
/// Entity stats builders validate the duration itself; this only decides whether
/// the token is a group-by clause at all, or a following clause that was
/// swallowed because the field was omitted.
fn group_by_colons_are_time_dimensions(token: &str) -> bool {
    token.split(',').all(|segment| {
        let segment = segment.trim();
        match segment.split_once(':') {
            None => true,
            Some((key, value)) => {
                key.trim().eq_ignore_ascii_case("time") && !value.trim().is_empty()
            }
        }
    })
}
