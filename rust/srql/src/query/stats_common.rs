//! Shared parser and SQL fragments for `count()` / `count(distinct ...)` stats specs.

use crate::{
    error::{Result, ServiceError},
    parser::{OrderClause, OrderDirection, split_stats_group_by, split_top_level_commas},
};

#[derive(Debug, Clone)]
pub(super) struct CountAggSpec {
    pub(super) alias: String,
    /// SQL aggregate expression, e.g. `COUNT(*)` or `COUNT(DISTINCT device_uid)`.
    pub(super) sql_expr: String,
}

#[derive(Debug, Clone)]
pub(super) struct GroupedCountSpec {
    pub(super) aggs: Vec<CountAggSpec>,
    /// `(response_key, sql_expr)` pairs in requested `by` order.
    pub(super) groups: Vec<(&'static str, &'static str)>,
}

pub(super) fn parse_grouped_count_spec(
    raw: &str,
    entity: &str,
    require_alias: bool,
    resolve_distinct: impl Fn(&str) -> Option<&'static str>,
    resolve_group: impl Fn(&str) -> Option<(&'static str, &'static str)>,
) -> Result<GroupedCountSpec> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(ServiceError::InvalidRequest(format!(
            "{entity} stats requires at least one aggregation"
        )));
    }

    let (agg_part, group_part) = split_stats_group_by(trimmed);
    let mut aggs = Vec::new();
    for segment in split_top_level_commas(&agg_part) {
        let segment = segment.trim();
        if segment.is_empty() {
            continue;
        }
        aggs.push(parse_agg_segment(
            segment,
            entity,
            require_alias,
            &resolve_distinct,
        )?);
    }
    if aggs.is_empty() {
        return Err(ServiceError::InvalidRequest(format!(
            "{entity} stats requires at least one aggregation"
        )));
    }

    let mut groups = Vec::new();
    if let Some(group_raw) = group_part {
        for candidate in group_raw.split(',') {
            let field = candidate
                .trim()
                .trim_matches('"')
                .trim_matches('\'')
                .to_ascii_lowercase();
            if field.is_empty() {
                continue;
            }
            let entry = resolve_group(&field).ok_or_else(|| {
                ServiceError::InvalidRequest(format!(
                    "unsupported {entity} stats group field '{field}'"
                ))
            })?;
            if !groups.iter().any(|(key, _)| *key == entry.0) {
                groups.push(entry);
            }
        }
        if groups.is_empty() {
            return Err(ServiceError::InvalidRequest(format!(
                "{entity} stats requires at least one group field after 'by'"
            )));
        }
    }

    let mut keys: Vec<&str> = groups.iter().map(|(key, _)| *key).collect();
    keys.extend(aggs.iter().map(|agg| agg.alias.as_str()));
    ensure_unique_stats_keys(entity, keys)?;

    Ok(GroupedCountSpec { aggs, groups })
}

pub(super) fn ensure_unique_stats_keys<'a>(
    entity: &str,
    keys: impl IntoIterator<Item = &'a str>,
) -> Result<()> {
    let mut seen: Vec<&str> = Vec::new();
    for key in keys {
        if seen
            .iter()
            .any(|existing| existing.eq_ignore_ascii_case(key))
        {
            return Err(ServiceError::InvalidRequest(format!(
                "duplicate {entity} stats column '{key}'"
            )));
        }
        seen.push(key);
    }
    Ok(())
}

fn parse_agg_segment(
    segment: &str,
    entity: &str,
    require_alias: bool,
    resolve_distinct: &impl Fn(&str) -> Option<&'static str>,
) -> Result<CountAggSpec> {
    let lower = segment.to_ascii_lowercase();
    let (func_part, alias_raw) = match lower.rfind(" as ") {
        Some(idx) => (segment[..idx].trim(), segment[idx + 4..].trim()),
        None if !require_alias => (segment, "count"),
        None => {
            return Err(ServiceError::InvalidRequest(format!(
                "{entity} stats expressions must include an alias (e.g. count() as total)"
            )));
        }
    };

    let alias = sanitize_stats_alias(alias_raw, entity)?;
    let compact = func_part
        .chars()
        .filter(|ch| !ch.is_whitespace())
        .collect::<String>()
        .to_ascii_lowercase();

    if compact == "count()" || compact == "count(*)" {
        return Ok(CountAggSpec {
            alias,
            sql_expr: "COUNT(*)".to_string(),
        });
    }

    let distinct_target = compact
        .strip_prefix("count(distinct")
        .and_then(|rest| rest.strip_suffix(')'))
        .or_else(|| {
            compact
                .strip_prefix("count_distinct(")
                .and_then(|rest| rest.strip_suffix(')'))
        });

    if let Some(target) = distinct_target {
        let expr = resolve_distinct(target).ok_or_else(|| {
            ServiceError::InvalidRequest(format!("unsupported {entity} aggregation '{func_part}'"))
        })?;
        return Ok(CountAggSpec {
            alias,
            sql_expr: format!("COUNT(DISTINCT {expr})"),
        });
    }

    Err(ServiceError::InvalidRequest(format!(
        "unsupported {entity} aggregation '{func_part}'"
    )))
}

pub(super) fn sanitize_stats_alias(raw: &str, entity: &str) -> Result<String> {
    let alias = raw
        .trim()
        .trim_matches('"')
        .trim_matches('\'')
        .to_ascii_lowercase();
    if alias.is_empty()
        || alias.len() > 64
        || !alias
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
    {
        return Err(ServiceError::InvalidRequest(format!(
            "invalid {entity} stats alias '{raw}'"
        )));
    }
    Ok(alias)
}

pub(super) fn jsonb_payload_expr(spec: &GroupedCountSpec) -> String {
    let mut pairs = Vec::with_capacity(spec.groups.len() + spec.aggs.len());
    for (key, expr) in &spec.groups {
        pairs.push(format!("'{key}', {expr}"));
    }
    for agg in &spec.aggs {
        pairs.push(format!("'{}', {}::bigint", agg.alias, agg.sql_expr));
    }
    format!("jsonb_build_object({}) AS payload", pairs.join(", "))
}

pub(super) fn group_by_clause(groups: &[(&str, &str)]) -> String {
    if groups.is_empty() {
        String::new()
    } else {
        format!(
            " GROUP BY {}",
            groups
                .iter()
                .map(|(_, expr)| *expr)
                .collect::<Vec<_>>()
                .join(", ")
        )
    }
}

pub(super) fn grouped_order_clause(order: &[OrderClause], spec: &GroupedCountSpec) -> String {
    if spec.groups.is_empty() {
        return String::new();
    }
    let mut parts = Vec::new();
    let mut ordered_groups: Vec<&str> = Vec::new();
    for clause in order {
        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        if let Some(agg) = spec
            .aggs
            .iter()
            .find(|agg| agg.alias.eq_ignore_ascii_case(&clause.field))
        {
            parts.push(format!("{} {dir}", agg.sql_expr));
        } else if let Some((_, expr)) = spec
            .groups
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(&clause.field))
        {
            ordered_groups.push(*expr);
            parts.push(format!("{expr} {dir} NULLS LAST"));
        }
    }
    if parts.is_empty() {
        return default_order_clause(spec);
    }
    for (_, expr) in &spec.groups {
        if !ordered_groups.contains(expr) {
            parts.push(format!("{expr} ASC NULLS LAST"));
        }
    }
    format!(" ORDER BY {}", parts.join(", "))
}

fn default_order_clause(spec: &GroupedCountSpec) -> String {
    if spec.groups.is_empty() {
        return String::new();
    }
    let primary = spec
        .aggs
        .first()
        .map_or("COUNT(*)", |agg| agg.sql_expr.as_str());
    let ties = spec
        .groups
        .iter()
        .map(|(_, expr)| format!("{expr} ASC NULLS LAST"))
        .collect::<Vec<_>>()
        .join(", ");
    format!(" ORDER BY {primary} DESC, {ties}")
}
