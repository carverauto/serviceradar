use super::{KeysetPlan, QueryDirection, QueryPlan, QueryRequest, max_time_range_days_for_ast};
use crate::{
    config::AppConfig,
    error::{Result, ServiceError},
    pagination::{CursorPosition, KEYSET_KEYS, KeysetDirection, decode_position},
    parser::{Entity, Filter, OrderClause, OrderDirection, QueryAst},
    time::TimeRange,
};
use chrono::{Duration as ChronoDuration, Utc};

pub(crate) fn build_query_plan(
    config: &AppConfig,
    request: &QueryRequest,
    ast: QueryAst,
) -> Result<QueryPlan> {
    // Only the scoped translator can consume a projection. Direct execution
    // must never satisfy it with an ordinary source page.
    if ast.context.is_some() {
        return Err(ServiceError::InvalidRequest(
            "resource context requires a scoped JSON executor".into(),
        ));
    }
    let requested_limit = request.limit.or(ast.limit);
    if ast.other {
        validate_other_rollup_request(&ast, requested_limit, request.cursor.as_deref())?;
    }

    let limit = if is_grouped_device_stats(&ast) {
        determine_grouped_device_limit(config, requested_limit)
    } else if matches!(ast.entity, Entity::OtelServices) {
        determine_otel_services_limit(config, requested_limit)
    } else {
        determine_limit(config, requested_limit)
    };
    let max_time_range_days = max_time_range_days_for_ast(&ast);
    let now = Utc::now();
    let time_range = ast
        .time_filter
        .map(|spec| spec.resolve_with_max_days(now, max_time_range_days))
        .transpose()?;
    let time_range = default_time_range_for_entity(&ast.entity, time_range, now, &ast.filters);

    let (filters, order, downsample) =
        normalize_device_aliases(&ast.entity, ast.filters, ast.order, ast.downsample);
    let (filters, include_deleted) = extract_include_deleted(filters)?;
    let (filters, exhaustive_window) = extract_window_scan(filters)?;
    let filters = normalize_telemetry_id_filters(&ast.entity, filters)?;
    let max_offset = if exhaustive_window || is_exhaustive_profile_stats(ast.stats.as_ref()) {
        i64::MAX
    } else {
        config.max_cursor_offset
    };
    let aggregated = ast.stats.is_some() || ast.rollup_stats.is_some() || downsample.is_some();
    let keyset = keyset_for(&ast.entity, &order, aggregated);
    let order = match &keyset {
        // Repeated identical sort keys collapse to the one key.
        Some(_) => order.into_iter().take(1).collect(),
        None => order,
    };
    let position = request
        .cursor
        .as_deref()
        .map(|cursor| decode_position(cursor, &config.cursor_secret, max_offset))
        .transpose()?;
    let (offset, keyset) = position_page(keyset, position, &request.direction)?;

    Ok(QueryPlan {
        entity: ast.entity,
        filters,
        order,
        limit,
        offset,
        time_range,
        stats: ast.stats,
        downsample,
        rollup_stats: ast.rollup_stats,
        other: ast.other,
        include_deleted,
        exhaustive_window,
        keyset,
    })
}

/// The keyset this query pages by, when its effective order is exactly one
/// declared keyset key of its entity (repeated identical sort keys count as
/// one). Aggregations and any other order keep offset paging.
fn keyset_for(entity: &Entity, order: &[OrderClause], aggregated: bool) -> Option<KeysetPlan> {
    if aggregated {
        return None;
    }
    let entity_name = match entity {
        Entity::Devices => "devices",
        Entity::Agents => "agents",
        Entity::CameraSources => "camera_sources",
        _ => return None,
    };
    let (_, column) = KEYSET_KEYS
        .iter()
        .find(|(declared, _)| *declared == entity_name)?;
    let direction = |clause: &OrderClause| match clause.direction {
        OrderDirection::Asc => KeysetDirection::Asc,
        OrderDirection::Desc => KeysetDirection::Desc,
    };
    let first = order.first()?;
    if !order
        .iter()
        .all(|clause| clause.field == *column && direction(clause) == direction(first))
    {
        return None;
    }
    Some(KeysetPlan {
        entity: entity_name,
        column,
        direction: direction(first),
        after: None,
    })
}

/// Resolves the cursor against the query's paging mode. A v2 offset is
/// honoured on any query, so a walk that straddles an upgrade completes; a
/// keyset position is honoured only on the keyset it was minted for, and only
/// forward.
fn position_page(
    keyset: Option<KeysetPlan>,
    position: Option<CursorPosition>,
    direction: &QueryDirection,
) -> Result<(i64, Option<KeysetPlan>)> {
    match (keyset, position) {
        (keyset, None) => Ok((0, keyset)),
        (keyset, Some(CursorPosition::Offset(offset))) => Ok((offset.max(0), keyset)),
        (None, Some(CursorPosition::Keyset(_))) => Err(ServiceError::InvalidRequest(
            "invalid cursor: keyset cursor does not match the query order".into(),
        )),
        (Some(keyset), Some(CursorPosition::Keyset(position))) => {
            if matches!(direction, QueryDirection::Prev) {
                return Err(ServiceError::InvalidRequest(
                    "keyset cursors are forward-only; direction prev is not supported".into(),
                ));
            }
            if position.entity != keyset.entity
                || position.column != keyset.column
                || position.direction != keyset.direction
            {
                return Err(ServiceError::InvalidRequest(
                    "invalid cursor: keyset cursor does not match the query order".into(),
                ));
            }
            Ok((
                0,
                Some(KeysetPlan {
                    after: Some(position.key),
                    ..keyset
                }),
            ))
        }
    }
}

/// Shared by cursor decoding, execution, and translation to avoid truncating
/// seasonal discovery or rejecting a continuation minted by another path.
/// The caller-visible contract lives in docs/docs/srql-language-reference.md
/// under Sorting and pagination.
pub(crate) fn is_exhaustive_profile_query(plan: &QueryPlan) -> bool {
    plan.exhaustive_window || is_exhaustive_profile_stats(plan.stats.as_ref())
}

fn is_exhaustive_profile_stats(stats: Option<&crate::parser::StatsSpec>) -> bool {
    stats
        .map(|stats| {
            let raw = stats.as_raw().trim_start().to_ascii_lowercase();
            raw.starts_with("profile_hour_of_week_full(")
                || raw.starts_with("profile_hour_of_week(")
        })
        .unwrap_or(false)
}

fn validate_other_rollup_request(
    ast: &QueryAst,
    requested_limit: Option<i64>,
    cursor: Option<&str>,
) -> Result<()> {
    if !matches!(
        ast.entity,
        Entity::Flows
            | Entity::AttributedFlows
            | Entity::TimeseriesMetrics
            | Entity::SnmpMetrics
            | Entity::GnmiMetrics
            | Entity::NetperfMetrics
    ) {
        return Err(ServiceError::InvalidRequest(
            "other:true is currently supported only for flow or timeseries stats".into(),
        ));
    }

    ast.stats.as_ref().ok_or_else(|| {
        ServiceError::InvalidRequest("other:true requires a grouped stats query".into())
    })?;

    if requested_limit.is_none() {
        return Err(ServiceError::InvalidRequest(
            "other:true requires an explicit limit".into(),
        ));
    }

    if ast.order.is_empty() {
        return Err(ServiceError::InvalidRequest(
            "other:true requires an explicit sort".into(),
        ));
    }

    if cursor.is_some() {
        return Err(ServiceError::InvalidRequest(
            "other:true does not support cursor pagination".into(),
        ));
    }

    Ok(())
}

fn default_time_range_for_entity(
    entity: &Entity,
    time_range: Option<TimeRange>,
    now: chrono::DateTime<Utc>,
    filters: &[Filter],
) -> Option<TimeRange> {
    match (entity, time_range) {
        (Entity::AnomalyEpisodes | Entity::AnomalyTransitions, None)
            if !filters.iter().any(|f| {
                f.field == "episode_uid"
                    && matches!(f.op, crate::parser::FilterOp::Eq)
                    && f.value.as_scalar().is_ok_and(|v| !v.contains('%'))
            }) =>
        {
            Some(TimeRange {
                start: now - ChronoDuration::days(7),
                end: now,
            })
        }
        (Entity::Logs | Entity::SecurityEvents, None) => Some(TimeRange {
            start: now - ChronoDuration::hours(24),
            end: now,
        }),
        (Entity::Flows | Entity::AttributedFlows, None) if has_threat_filter(filters) => {
            Some(TimeRange {
                start: now - ChronoDuration::hours(24),
                end: now,
            })
        }
        (_, range) => range,
    }
}

fn has_threat_filter(filters: &[Filter]) -> bool {
    filters.iter().any(|filter| {
        matches!(
            filter.field.as_str(),
            "threat_matched"
                | "threat_source"
                | "threat_indicator"
                | "threat_observed_ip"
                | "threat_severity"
        )
    })
}

fn determine_limit(config: &AppConfig, candidate: Option<i64>) -> i64 {
    let default = config.default_limit;
    let max = config.max_limit;
    let limit = candidate.unwrap_or(default).max(1);
    if max <= 0 { limit } else { limit.min(max) }
}

/// The service picker pages the catalog in small windows, so it has its own
/// default and ceiling; a configured `srql_max_limit` below that still wins.
fn determine_otel_services_limit(config: &AppConfig, candidate: Option<i64>) -> i64 {
    let limit = candidate
        .unwrap_or(super::otel_services::DEFAULT_LIMIT)
        .clamp(1, super::otel_services::MAX_LIMIT);
    if config.max_limit <= 0 {
        limit
    } else {
        limit.min(config.max_limit)
    }
}

fn is_grouped_device_stats(ast: &QueryAst) -> bool {
    matches!(ast.entity, Entity::Devices)
        && ast.stats.as_ref().is_some_and(|stats| {
            stats
                .as_raw()
                .split_whitespace()
                .nth(3)
                .is_some_and(|token| token.eq_ignore_ascii_case("by"))
        })
}

fn determine_grouped_device_limit(config: &AppConfig, candidate: Option<i64>) -> i64 {
    const DEFAULT_GROUP_LIMIT: i64 = 20;

    // An omitted limit stays a small default page. An explicit limit is the
    // limit that runs. A configured srql_max_limit still applies; the old hard
    // cap of 100 did not, and it dropped groups without saying so.
    let limit = candidate.unwrap_or(DEFAULT_GROUP_LIMIT).max(1);
    let max = config.max_limit;

    if max <= 0 { limit } else { limit.min(max) }
}

fn normalize_device_aliases(
    entity: &Entity,
    filters: Vec<crate::parser::Filter>,
    order: Vec<crate::parser::OrderClause>,
    downsample: Option<crate::parser::DownsampleSpec>,
) -> (
    Vec<crate::parser::Filter>,
    Vec<crate::parser::OrderClause>,
    Option<crate::parser::DownsampleSpec>,
) {
    let filters = filters
        .into_iter()
        .map(|mut filter| {
            if let Some(mapped) = normalize_device_field(entity, &filter.field) {
                filter.field = mapped;
            }
            filter
        })
        .collect();

    let order = order
        .into_iter()
        .map(|mut clause| {
            if let Some(mapped) = normalize_device_field(entity, &clause.field) {
                clause.field = mapped;
            }
            clause
        })
        .collect();

    let downsample = downsample.map(|mut spec| {
        if let Some(series) = spec.series.as_mut()
            && let Some(mapped) = normalize_device_field(entity, series)
        {
            *series = mapped;
        }
        spec
    });

    (filters, order, downsample)
}

fn extract_include_deleted(filters: Vec<Filter>) -> Result<(Vec<Filter>, bool)> {
    let mut include_deleted = false;
    let mut remaining = Vec::with_capacity(filters.len());

    for filter in filters {
        if filter.field.eq_ignore_ascii_case("include_deleted") {
            if !matches!(filter.op, crate::parser::FilterOp::Eq) {
                return Err(ServiceError::InvalidRequest(
                    "include_deleted only supports equality".into(),
                ));
            }

            let raw = filter.value.as_scalar()?;
            include_deleted = parse_bool_str(raw)?;
        } else {
            remaining.push(filter);
        }
    }

    Ok((remaining, include_deleted))
}

fn extract_window_scan(filters: Vec<Filter>) -> Result<(Vec<Filter>, bool)> {
    let mut exhaustive_window = false;
    let mut remaining = Vec::with_capacity(filters.len());

    for filter in filters {
        if filter.field.eq_ignore_ascii_case("window_scan") {
            if !matches!(filter.op, crate::parser::FilterOp::Eq) {
                return Err(ServiceError::InvalidRequest(
                    "window_scan only supports equality".into(),
                ));
            }

            let raw = filter.value.as_scalar()?;
            exhaustive_window = parse_bool_str(raw)?;
        } else {
            remaining.push(filter);
        }
    }

    Ok((remaining, exhaustive_window))
}

fn parse_bool_str(value: &str) -> Result<bool> {
    match value.to_lowercase().as_str() {
        "true" | "1" | "yes" | "y" => Ok(true),
        "false" | "0" | "no" | "n" => Ok(false),
        _ => Err(ServiceError::InvalidRequest(format!(
            "invalid boolean value '{value}'"
        ))),
    }
}

/// Observability entities whose trace/span identifier filters follow the
/// canonical OTel id contract (32-char lowercase hex trace ids, 16-char
/// lowercase hex span ids).
fn entity_uses_telemetry_ids(entity: &Entity) -> bool {
    matches!(
        entity,
        Entity::Traces
            | Entity::Logs
            | Entity::OtelMetrics
            | Entity::TraceSummaries
            | Entity::RumBeacons
    )
}

/// Returns `(canonical_field_name, expected_hex_length)` for telemetry id
/// filter fields on observability entities.
fn telemetry_id_spec(entity: &Entity, field: &str) -> Option<(&'static str, usize)> {
    if !entity_uses_telemetry_ids(entity) {
        return None;
    }
    match field {
        "trace_id" => Some(("trace_id", 32)),
        "span_id" => Some(("span_id", 16)),
        "parent_span_id" => Some(("parent_span_id", 16)),
        "root_span_id" => Some(("root_span_id", 16)),
        _ => None,
    }
}

/// Normalizes trace/span id filter values on observability entities before
/// SQL generation: case-folds hex input to lowercase and rejects values that
/// are not well-formed ids (32-char hex for trace ids, 16-char hex for span
/// ids). Empty values are rejected so a query errors loudly instead of
/// silently matching nothing. LIKE patterns are case-folded and restricted to
/// hex digits plus SQL wildcards.
fn normalize_telemetry_id_filters(entity: &Entity, filters: Vec<Filter>) -> Result<Vec<Filter>> {
    filters
        .into_iter()
        .map(|mut filter| {
            let Some((field, len)) = telemetry_id_spec(entity, filter.field.as_str()) else {
                return Ok(filter);
            };

            match filter.op {
                crate::parser::FilterOp::Eq
                | crate::parser::FilterOp::NotEq
                | crate::parser::FilterOp::In
                | crate::parser::FilterOp::NotIn => {
                    filter.value = match filter.value {
                        crate::parser::FilterValue::Scalar(value) => {
                            crate::parser::FilterValue::Scalar(normalize_telemetry_id_value(
                                field, len, &value,
                            )?)
                        }
                        crate::parser::FilterValue::List(values) => {
                            crate::parser::FilterValue::List(
                                values
                                    .iter()
                                    .map(|value| normalize_telemetry_id_value(field, len, value))
                                    .collect::<Result<Vec<_>>>()?,
                            )
                        }
                    };
                }
                crate::parser::FilterOp::Like | crate::parser::FilterOp::NotLike => {
                    if let crate::parser::FilterValue::Scalar(value) = &filter.value {
                        filter.value = crate::parser::FilterValue::Scalar(
                            normalize_telemetry_id_pattern(field, len, value)?,
                        );
                    }
                }
                // Other operators are rejected downstream by the per-entity
                // text-filter handling; leave the value untouched here.
                _ => {}
            }

            Ok(filter)
        })
        .collect()
}

fn normalize_telemetry_id_value(field: &str, len: usize, raw: &str) -> Result<String> {
    let value = raw.trim().to_ascii_lowercase();
    if value.is_empty() {
        return Err(ServiceError::InvalidRequest(format!(
            "{field} filter value must not be empty; expected a {len}-character hex string"
        )));
    }
    if value.len() != len || !value.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(ServiceError::InvalidRequest(format!(
            "invalid {field} '{raw}': expected a {len}-character hex string"
        )));
    }
    Ok(value)
}

fn normalize_telemetry_id_pattern(field: &str, len: usize, raw: &str) -> Result<String> {
    let pattern = raw.trim().to_ascii_lowercase();
    if pattern.is_empty() {
        return Err(ServiceError::InvalidRequest(format!(
            "{field} filter value must not be empty; expected a {len}-character hex string"
        )));
    }
    if !pattern
        .bytes()
        .all(|b| b.is_ascii_hexdigit() || b == b'%' || b == b'_')
    {
        return Err(ServiceError::InvalidRequest(format!(
            "invalid {field} pattern '{raw}': expected hex digits (optionally with % or _ wildcards); full ids are {len}-character hex strings"
        )));
    }
    Ok(pattern)
}

fn normalize_device_field(entity: &Entity, field: &str) -> Option<String> {
    // Agents have their own uid field, don't remap
    if matches!(entity, Entity::Agents) {
        return None;
    }
    if field.eq_ignore_ascii_case("uid") && !matches!(entity, Entity::Devices) {
        Some("device_id".to_string())
    } else if field.eq_ignore_ascii_case("device_id") && matches!(entity, Entity::Devices) {
        Some("uid".to_string())
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{pagination::encode_cursor, parser};

    fn plan_with_cursor(query: &str, offset: i64) -> Result<QueryPlan> {
        let config = AppConfig::embedded("postgres://srql-test".to_string());
        let request = QueryRequest {
            query: query.to_string(),
            limit: Some(50),
            cursor: Some(encode_cursor(offset, &config.cursor_secret).expect("encode cursor")),
            direction: Default::default(),
            mode: None,
            permitted_signals: None,
        };
        let ast = parser::parse(query).expect("parse query");
        build_query_plan(&config, &request, ast)
    }

    fn beyond_ceiling() -> i64 {
        AppConfig::embedded("postgres://srql-test".to_string()).max_cursor_offset + 50_000
    }

    #[test]
    fn window_scan_cursor_pages_past_max_cursor_offset() {
        let offset = beyond_ceiling();
        let plan = plan_with_cursor("in:devices window_scan:true", offset).expect("plan");
        assert_eq!(plan.offset, offset);
        assert!(plan.exhaustive_window);
        assert!(is_exhaustive_profile_query(&plan));
    }

    #[test]
    fn ordinary_cursor_still_errors_past_max_cursor_offset() {
        let err = plan_with_cursor("in:devices", beyond_ceiling()).expect_err("must reject");
        assert!(err.to_string().contains("cursor offset exceeds maximum"));
    }

    #[test]
    fn endpoint_keyset_scan_query_plans_an_absolute_window_and_lower_bound() {
        let query = r#"in:flows time:[2026-06-12T11:00:00Z,2026-06-12T12:00:00Z] window_scan:true stats:"sum(bytes_total) as total_bytes by src_endpoint_ip" src_endpoint_ip:">2001:db8::1" sort:src_endpoint_ip:asc limit:5000"#;
        let config = AppConfig::embedded("postgres://srql-test".to_string());
        let request = QueryRequest {
            query: query.to_string(),
            limit: None,
            cursor: None,
            direction: Default::default(),
            mode: None,
            permitted_signals: None,
        };
        let plan = build_query_plan(&config, &request, parser::parse(query).expect("parse"))
            .expect("plan");

        assert!(plan.exhaustive_window);
        assert_eq!(plan.limit, 5_000);
        let range = plan.time_range.expect("absolute window");
        assert_eq!(range.end - range.start, ChronoDuration::hours(1));
        assert_eq!(plan.filters.len(), 1);
        assert!(matches!(plan.filters[0].op, crate::parser::FilterOp::Gt));
        assert_eq!(
            plan.filters[0].value.as_scalar().expect("scalar"),
            "2001:db8::1"
        );
    }
}
