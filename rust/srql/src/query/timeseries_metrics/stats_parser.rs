//! Parse metric aggregations, grouping keys and hour-of-week profile expressions.

use super::{
    TimeseriesAggFunc, TimeseriesAggregationSpec, TimeseriesGroupSpec, TimeseriesStatsSpec,
    filters::tag_key,
};
use crate::error::{Result, ServiceError};

pub(super) fn parse_stats_spec(raw: Option<&str>) -> Result<Option<TimeseriesStatsSpec>> {
    let stats_raw = match raw {
        Some(value) if !value.trim().is_empty() => value.trim(),
        _ => return Ok(None),
    };

    if let Some(field) = parse_profile_hour_of_week(stats_raw)? {
        return Ok(Some(TimeseriesStatsSpec {
            aggregations: Vec::new(),
            group_by: Vec::new(),
            profile_hour_of_week: Some(field),
            profile_hour_of_week_full: None,
            profile_hour_of_week_peak: None,
        }));
    }

    if let Some(field) = parse_profile_hour_of_week_full(stats_raw)? {
        return Ok(Some(TimeseriesStatsSpec {
            aggregations: Vec::new(),
            group_by: Vec::new(),
            profile_hour_of_week: None,
            profile_hour_of_week_full: Some(field),
            profile_hour_of_week_peak: None,
        }));
    }

    if let Some(field) = parse_profile_hour_of_week_peak(stats_raw)? {
        return Ok(Some(TimeseriesStatsSpec {
            aggregations: Vec::new(),
            group_by: Vec::new(),
            profile_hour_of_week: None,
            profile_hour_of_week_full: None,
            profile_hour_of_week_peak: Some(field),
        }));
    }

    let (expr_segment, group_segment) = split_group_clause(stats_raw).ok_or_else(|| {
        ServiceError::InvalidRequest(
            "timeseries metrics stats expression must include a by clause".into(),
        )
    })?;

    let mut aggregations = Vec::new();
    for segment in expr_segment
        .split(',')
        .map(str::trim)
        .filter(|segment| !segment.is_empty())
    {
        aggregations.push(parse_timeseries_stats_aggregation(segment)?);
    }

    if aggregations.is_empty() {
        return Err(ServiceError::InvalidRequest(
            "timeseries metrics stats expression must include at least one aggregation".into(),
        ));
    }

    let mut group_by = Vec::new();
    for token in group_segment
        .split(',')
        .map(str::trim)
        .filter(|token| !token.is_empty())
    {
        group_by.push(parse_timeseries_group(token)?);
    }

    if group_by.is_empty() {
        return Err(ServiceError::InvalidRequest(
            "timeseries metrics stats expression must include at least one group key".into(),
        ));
    }

    Ok(Some(TimeseriesStatsSpec {
        aggregations,
        group_by,
        profile_hour_of_week: None,
        profile_hour_of_week_full: None,
        profile_hour_of_week_peak: None,
    }))
}

fn parse_profile_hour_of_week(raw: &str) -> Result<Option<String>> {
    let normalized = raw.trim().to_lowercase();
    let Some(inner) = normalized
        .strip_prefix("profile_hour_of_week(")
        .and_then(|value| value.strip_suffix(')'))
    else {
        return Ok(None);
    };

    let field = inner.trim();
    if field != "value" {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week only supports value".into(),
        ));
    }

    Ok(Some(field.to_string()))
}

fn parse_profile_hour_of_week_full(raw: &str) -> Result<Option<String>> {
    let normalized = raw.trim().to_lowercase();
    let Some(inner) = normalized
        .strip_prefix("profile_hour_of_week_full(")
        .and_then(|value| value.strip_suffix(')'))
    else {
        return Ok(None);
    };

    let field = inner.trim();
    if field != "value" {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week_full only supports value".into(),
        ));
    }

    Ok(Some(field.to_string()))
}

fn parse_profile_hour_of_week_peak(raw: &str) -> Result<Option<String>> {
    let normalized = raw.trim().to_lowercase();
    let Some(inner) = normalized
        .strip_prefix("profile_hour_of_week_peak(")
        .and_then(|value| value.strip_suffix(')'))
    else {
        return Ok(None);
    };

    let field = inner.trim();
    if field != "value" {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week_peak only supports value".into(),
        ));
    }

    Ok(Some(field.to_string()))
}

fn split_group_clause(raw: &str) -> Option<(String, String)> {
    let lower = raw.to_lowercase();
    if let Some(idx) = lower.rfind(" by ") {
        let left = raw[..idx].trim().to_string();
        let right = raw[idx + 4..]
            .trim()
            .trim_matches('"')
            .trim_matches('\'')
            .to_string();
        if left.is_empty() || right.is_empty() {
            None
        } else {
            Some((left, right))
        }
    } else {
        None
    }
}

fn split_alias(segment: &str) -> Result<(String, String)> {
    let lower = segment.to_lowercase();
    if let Some(idx) = lower.rfind(" as ") {
        let expr = segment[..idx].trim().to_string();
        let alias = segment[idx + 4..]
            .trim()
            .trim_matches('"')
            .trim_matches('\'')
            .to_string();
        if expr.is_empty() || alias.is_empty() {
            return Err(ServiceError::InvalidRequest(
                "stats expression must include an alias".into(),
            ));
        }
        Ok((expr, alias))
    } else {
        Err(ServiceError::InvalidRequest(
            "stats expression must include an alias".into(),
        ))
    }
}

fn parse_timeseries_stats_aggregation(segment: &str) -> Result<TimeseriesAggregationSpec> {
    let (expr, alias_raw) = split_alias(segment)?;
    let alias = sanitize_alias(alias_raw)?;
    let expr = expr.trim();
    let open = expr.find('(').ok_or_else(|| {
        ServiceError::InvalidRequest("invalid timeseries stats aggregation expression".into())
    })?;
    let close = expr.rfind(')').ok_or_else(|| {
        ServiceError::InvalidRequest("invalid timeseries stats aggregation expression".into())
    })?;
    if close <= open {
        return Err(ServiceError::InvalidRequest(
            "invalid timeseries stats aggregation expression".into(),
        ));
    }

    let func_raw = expr[..open].trim().to_lowercase();
    let field_raw = expr[open + 1..close].trim().to_lowercase();
    let func = match func_raw.as_str() {
        "avg" => TimeseriesAggFunc::Avg,
        "sum" => TimeseriesAggFunc::Sum,
        "count" => TimeseriesAggFunc::Count,
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported timeseries aggregation function '{func_raw}'"
            )));
        }
    };

    let field = match func {
        TimeseriesAggFunc::Count if field_raw == "*" => None,
        TimeseriesAggFunc::Count => {
            return Err(ServiceError::InvalidRequest(
                "timeseries count aggregation only supports count(*)".into(),
            ));
        }
        TimeseriesAggFunc::Avg | TimeseriesAggFunc::Sum => {
            if field_raw != "value" {
                return Err(ServiceError::InvalidRequest(
                    "timeseries avg/sum aggregations only support value".into(),
                ));
            }
            Some("value".to_string())
        }
    };

    Ok(TimeseriesAggregationSpec { func, field, alias })
}

pub(super) fn parse_timeseries_group(raw: &str) -> Result<TimeseriesGroupSpec> {
    let field = raw
        .trim()
        .trim_matches('"')
        .trim_matches('\'')
        .to_lowercase();
    match field.as_str() {
        "gateway_id" | "agent_id" | "series_key" | "metric_name" | "metric_type" | "device_id"
        | "unit" | "partition" | "target_device_ip" | "if_index" | "interface" | "collector_id" => {
            Ok(TimeseriesGroupSpec { field })
        }
        // `tags.<key>` groups on a single-level JSONB extraction. tag_key
        // validates before the key can reach the interpolated group expression.
        candidate if candidate.starts_with("tags.") => {
            tag_key(candidate)?;
            Ok(TimeseriesGroupSpec { field })
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported timeseries stats group field '{field}'"
        ))),
    }
}

fn sanitize_alias(raw: String) -> Result<String> {
    let alias = raw.trim().to_lowercase();
    if alias.is_empty()
        || alias
            .chars()
            .any(|ch| !ch.is_ascii_alphanumeric() && ch != '_')
    {
        return Err(ServiceError::InvalidRequest(
            "stats alias must be alphanumeric".into(),
        ));
    }
    Ok(alias)
}
