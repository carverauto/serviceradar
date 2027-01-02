//! SRQL queries for Network Configuration Management (NCM) entities:
//! `network_config_revisions`, `network_config_stanzas` (with capture-scoped
//! stanza drift over `(stanza_kind, parent_stanza_key, stanza_key)`),
//! `network_config_compliance`, and `ncm_executions`.
//!
//! Access to these entities is gated by explicit RBAC permissions
//! (`ncm.configs.view`) in `ServiceRadarWebNG.SRQL.EntityAccess`.

use super::advisory::{
    BuiltSql, bool_condition, execute_json, reject_downsample_and_rollup, text_condition,
    time_clause, to_sql_and_params as finish_sql,
};
use super::{BindParam, QueryPlan, reject_stats};
use crate::{
    error::{Result, ServiceError},
    parser::{Entity, Filter, FilterOp, FilterValue, OrderClause, OrderDirection},
};
use diesel_async::AsyncPgConnection;
use serde_json::Value;

pub(super) async fn execute(conn: &mut AsyncPgConnection, plan: &QueryPlan) -> Result<Vec<Value>> {
    execute_json(conn, build_sql(plan)?).await
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    Ok(finish_sql(build_sql(plan)?))
}

fn build_sql(plan: &QueryPlan) -> Result<BuiltSql> {
    match plan.entity {
        Entity::NetworkConfigRevisions => build_revisions_sql(plan),
        Entity::NetworkConfigStanzas => build_stanzas_sql(plan),
        Entity::NetworkConfigCompliance => build_compliance_sql(plan),
        Entity::NcmExecutions => build_executions_sql(plan),
        _ => Err(ServiceError::InvalidRequest(
            "entity not supported by ncm query".into(),
        )),
    }
}

fn build_revisions_sql(plan: &QueryPlan) -> Result<BuiltSql> {
    reject_stats(plan, "network_config_revisions")?;
    reject_downsample_and_rollup(plan, "network_config_revisions")?;
    let (mut where_parts, mut binds) = (Vec::new(), Vec::new());
    if let Some(range) = &plan.time_range {
        where_parts.push(time_clause("c.captured_at", range, &mut binds));
    }
    for f in &plan.filters {
        where_parts.push(revision_filter(f, &mut binds)?);
    }
    let where_sql = join_where(&where_parts);
    let order_sql = ncm_order_sql(
        &plan.order,
        "c.captured_at DESC, c.id ASC",
        "c.id ASC",
        revision_order_column,
        "network_config_revisions",
    )?;
    binds.extend([BindParam::Int(plan.limit), BindParam::Int(plan.offset)]);

    let sql = format!(
        "SELECT jsonb_build_object(\
            'id', r.id::text, \
            'capture_id', c.id::text, \
            'device_uid', r.device_uid, \
            'config_kind', r.config_kind, \
            'source', c.source, \
            'vendor_syntax', r.vendor_syntax, \
            'parser_version', r.parser_version, \
            'config_format', r.config_format, \
            'transport_used', COALESCE(c.transport_used, r.transport_used), \
            'capture_transport_used', c.transport_used, \
            'revision_transport_used', r.transport_used, \
            'secrets_masked', c.secrets_masked, \
            'revision_secrets_masked', r.secrets_masked, \
            'external_revision_id', c.external_revision_id, \
            'yang_models', r.yang_models, \
            'scope_paths', r.scope_paths, \
            'content_hash', r.content_hash, \
            'stanza_count', r.stanza_count, \
            'previous_revision_id', c.previous_revision_id::text, \
            'changed', c.changed, \
            'lines_added', c.lines_added, \
            'lines_removed', c.lines_removed, \
            'captured_at', c.captured_at, \
            'retrieved_at', r.retrieved_at, \
            'last_verified_at', r.last_verified_at\
         ) AS payload \
         FROM network_config_captures c \
         INNER JOIN network_config_revisions r ON r.id = c.revision_id\
         {where_sql}\
         {order_sql} \
         LIMIT ? OFFSET ?"
    );
    Ok(BuiltSql { sql, binds })
}

fn build_stanzas_sql(plan: &QueryPlan) -> Result<BuiltSql> {
    reject_stats(plan, "network_config_stanzas")?;
    reject_downsample_and_rollup(plan, "network_config_stanzas")?;
    let (mut where_parts, mut binds) = (Vec::new(), Vec::new());
    if let Some(range) = &plan.time_range {
        where_parts.push(time_clause("d.captured_at", range, &mut binds));
    }
    for f in &plan.filters {
        where_parts.push(stanza_filter(f, &mut binds)?);
    }
    let where_sql = join_where(&where_parts);
    let order_sql = ncm_order_sql(
        &plan.order,
        "d.captured_at DESC, d.capture_id ASC, d.device_uid ASC, d.stanza_kind ASC, COALESCE(d.parent_stanza_key, '') ASC, d.stanza_key ASC",
        "d.capture_id ASC, d.device_uid ASC, d.stanza_kind ASC, COALESCE(d.parent_stanza_key, '') ASC, d.stanza_key ASC",
        stanza_order_column,
        "network_config_stanzas",
    )?;
    binds.extend([BindParam::Int(plan.limit), BindParam::Int(plan.offset)]);

    // Union stanza identities across capture.revision_id and capture.previous_revision_id
    // keyed by (stanza_kind, COALESCE(parent_stanza_key, ''), stanza_key).
    let sql = format!(
        "WITH drift AS ( \
            SELECT \
                c.id AS capture_id, \
                c.device_uid, \
                c.config_kind, \
                c.revision_id, \
                c.previous_revision_id, \
                c.captured_at, \
                COALESCE(curr.stanza_kind, prev.stanza_kind) AS stanza_kind, \
                COALESCE(curr.parent_stanza_key, prev.parent_stanza_key) AS parent_stanza_key, \
                COALESCE(curr.stanza_key, prev.stanza_key) AS stanza_key, \
                curr.body_hash AS body_hash, \
                prev.body_hash AS previous_body_hash, \
                curr.line_start AS line_start, \
                curr.line_end AS line_end, \
                COALESCE(curr.facts, prev.facts, '{{}}'::jsonb) AS facts, \
                COALESCE(curr.body_searchable, prev.body_searchable, '') AS body_searchable, \
                COALESCE(curr.config_format, prev.config_format) AS config_format, \
                COALESCE(curr.yang_path, prev.yang_path) AS yang_path, \
                CASE \
                    WHEN prev.id IS NULL THEN 'added' \
                    WHEN curr.id IS NULL THEN 'removed' \
                    WHEN curr.body_hash IS DISTINCT FROM prev.body_hash THEN 'modified' \
                    ELSE 'unchanged' \
                END AS change_type, \
                (prev.id IS NULL OR curr.id IS NULL OR curr.body_hash IS DISTINCT FROM prev.body_hash) AS changed \
            FROM network_config_captures c \
            CROSS JOIN LATERAL ( \
                SELECT stanza_kind, parent_stanza_key, stanza_key \
                FROM network_config_stanzas \
                WHERE revision_id = c.revision_id \
                UNION \
                SELECT stanza_kind, parent_stanza_key, stanza_key \
                FROM network_config_stanzas \
                WHERE c.previous_revision_id IS NOT NULL \
                  AND revision_id = c.previous_revision_id \
            ) keys \
            LEFT JOIN network_config_stanzas curr \
              ON curr.revision_id = c.revision_id \
             AND curr.stanza_kind = keys.stanza_kind \
             AND COALESCE(curr.parent_stanza_key, '') = COALESCE(keys.parent_stanza_key, '') \
             AND curr.stanza_key = keys.stanza_key \
            LEFT JOIN network_config_stanzas prev \
              ON c.previous_revision_id IS NOT NULL \
             AND prev.revision_id = c.previous_revision_id \
             AND prev.stanza_kind = keys.stanza_kind \
             AND COALESCE(prev.parent_stanza_key, '') = COALESCE(keys.parent_stanza_key, '') \
             AND prev.stanza_key = keys.stanza_key \
        ) \
        SELECT jsonb_build_object(\
            'capture_id', d.capture_id::text, \
            'device_uid', d.device_uid, \
            'config_kind', d.config_kind, \
            'revision_id', d.revision_id::text, \
            'previous_revision_id', d.previous_revision_id::text, \
            'stanza_kind', d.stanza_kind, \
            'parent_stanza_key', d.parent_stanza_key, \
            'stanza_key', d.stanza_key, \
            'body_hash', d.body_hash, \
            'previous_body_hash', d.previous_body_hash, \
            'change_type', d.change_type, \
            'changed', d.changed, \
            'line_start', d.line_start, \
            'line_end', d.line_end, \
            'config_format', d.config_format, \
            'yang_path', d.yang_path, \
            'facts', d.facts, \
            'captured_at', d.captured_at\
        ) AS payload \
        FROM drift d\
        {where_sql}\
        {order_sql} \
        LIMIT ? OFFSET ?"
    );
    Ok(BuiltSql { sql, binds })
}

fn build_compliance_sql(plan: &QueryPlan) -> Result<BuiltSql> {
    reject_stats(plan, "network_config_compliance")?;
    reject_downsample_and_rollup(plan, "network_config_compliance")?;
    let mut where_parts = Vec::new();
    let mut binds = Vec::new();

    if let Some(range) = &plan.time_range {
        where_parts.push(time_clause("r.evaluated_at", range, &mut binds));
    }
    for f in &plan.filters {
        where_parts.push(compliance_filter(f, &mut binds)?);
    }
    let where_sql = join_where(&where_parts);
    let order_sql = ncm_order_sql(
        &plan.order,
        "r.evaluated_at DESC, r.id ASC",
        "r.id ASC",
        compliance_order_column,
        "network_config_compliance",
    )?;
    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

    let sql = format!(
        "SELECT jsonb_build_object(\
            'id', r.id::text, \
            'pack_id', r.pack_id::text, \
            'pack_name', r.pack_name, \
            'device_uid', r.device_uid, \
            'revision_id', r.revision_id::text, \
            'status', r.status, \
            'passed_count', r.passed_count, \
            'failed_count', r.failed_count, \
            'findings', r.findings, \
            'evaluated_at', r.evaluated_at\
         ) AS payload \
         FROM network_config_compliance_results r\
         {where_sql}\
         {order_sql} \
         LIMIT ? OFFSET ?"
    );
    Ok(BuiltSql { sql, binds })
}

fn build_executions_sql(plan: &QueryPlan) -> Result<BuiltSql> {
    reject_stats(plan, "ncm_executions")?;
    reject_downsample_and_rollup(plan, "ncm_executions")?;
    let mut where_parts = Vec::new();
    let mut binds = Vec::new();

    if let Some(range) = &plan.time_range {
        where_parts.push(time_clause("e.inserted_at", range, &mut binds));
    }
    for f in &plan.filters {
        where_parts.push(execution_filter(f, &mut binds)?);
    }
    let where_sql = join_where(&where_parts);
    let order_sql = ncm_order_sql(
        &plan.order,
        "e.inserted_at DESC, e.id ASC",
        "e.id ASC",
        execution_order_column,
        "ncm_executions",
    )?;
    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

    let sql = format!(
        "SELECT jsonb_build_object(\
            'id', e.id::text, \
            'kind', e.kind, \
            'state', e.state, \
            'target_query', e.target_query, \
            'vendor_syntax', e.vendor_syntax, \
            'canary_count', e.canary_count, \
            'max_concurrency', e.max_concurrency, \
            'rollback_on_failure', e.rollback_on_failure, \
            'started_at', e.started_at, \
            'completed_at', e.completed_at, \
            'error_summary', e.error_summary, \
            'inserted_at', e.inserted_at\
         ) AS payload \
         FROM ncm_executions e\
         {where_sql}\
         {order_sql} \
         LIMIT ? OFFSET ?"
    );
    Ok(BuiltSql { sql, binds })
}

fn revision_filter(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.field.as_str() {
        "device_uid" => text_condition("r.device_uid", filter, binds, false),
        "config_kind" => text_condition("r.config_kind", filter, binds, false),
        "source" => source_condition("c.source", filter, binds),
        "vendor_syntax" => text_condition("r.vendor_syntax", filter, binds, false),
        "config_format" => text_condition("r.config_format", filter, binds, false),
        "transport_used" => transport_used_condition(
            "COALESCE(c.transport_used, r.transport_used)",
            filter,
            binds,
        ),
        "secrets_masked" => bool_condition("c.secrets_masked", filter, binds),
        "external_revision_id" => text_condition("c.external_revision_id", filter, binds, false),
        "yang_models" => yang_models_condition("r.yang_models", filter, binds),
        "scope_paths" => scope_paths_condition("r.scope_paths", filter, binds),
        "content_hash" => text_condition("r.content_hash", filter, binds, false),
        "changed" => bool_condition("c.changed", filter, binds),
        "text" => text_condition("r.body_searchable", filter, binds, false),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for network_config_revisions: '{other}'"
        ))),
    }
}

fn stanza_filter(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.field.as_str() {
        "device_uid" => text_condition("d.device_uid", filter, binds, false),
        "config_kind" => text_condition("d.config_kind", filter, binds, false),
        "stanza_kind" => text_condition("d.stanza_kind", filter, binds, false),
        "parent_stanza_key" => text_condition("d.parent_stanza_key", filter, binds, false),
        "stanza_key" => text_condition("d.stanza_key", filter, binds, false),
        "config_format" => text_condition("d.config_format", filter, binds, false),
        "yang_path" => text_condition("d.yang_path", filter, binds, false),
        "body_hash" => text_condition("d.body_hash", filter, binds, false),
        "change_type" => text_condition("d.change_type", filter, binds, false),
        "changed" => bool_condition("d.changed", filter, binds),
        "text" => text_condition("d.body_searchable", filter, binds, false),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for network_config_stanzas: '{other}'"
        ))),
    }
}

fn compliance_filter(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.field.as_str() {
        "device_uid" => text_condition("r.device_uid", filter, binds, false),
        "status" => text_condition("r.status", filter, binds, false),
        "pack_name" => text_condition("r.pack_name", filter, binds, false),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for network_config_compliance: '{other}'"
        ))),
    }
}

fn execution_filter(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.field.as_str() {
        "kind" => text_condition("e.kind", filter, binds, false),
        "state" => text_condition("e.state", filter, binds, false),
        "vendor_syntax" => text_condition("e.vendor_syntax", filter, binds, false),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for ncm_executions: '{other}'"
        ))),
    }
}

fn ncm_order_sql(
    order: &[OrderClause],
    default_sql: &str,
    tie_breaker_sql: &str,
    resolve: impl Fn(&str) -> Option<&'static str>,
    entity: &str,
) -> Result<String> {
    if order.is_empty() {
        return Ok(format!(" ORDER BY {default_sql}"));
    }
    let mut clauses = order
        .iter()
        .map(|clause| {
            let column = resolve(clause.field.as_str()).ok_or_else(|| {
                ServiceError::InvalidRequest(format!(
                    "unsupported sort field for {entity}: '{}'",
                    clause.field
                ))
            })?;
            let dir = match clause.direction {
                OrderDirection::Asc => "ASC",
                OrderDirection::Desc => "DESC",
            };
            Ok(format!("{column} {dir} NULLS LAST"))
        })
        .collect::<Result<Vec<_>>>()?;
    clauses.push(tie_breaker_sql.to_string());
    Ok(format!(" ORDER BY {}", clauses.join(", ")))
}

fn revision_order_column(field: &str) -> Option<&'static str> {
    match field {
        "captured_at" => Some("c.captured_at"),
        "retrieved_at" => Some("r.retrieved_at"),
        "last_verified_at" => Some("r.last_verified_at"),
        "device_uid" => Some("r.device_uid"),
        "config_kind" => Some("r.config_kind"),
        "vendor_syntax" => Some("r.vendor_syntax"),
        "config_format" => Some("r.config_format"),
        "transport_used" => Some("COALESCE(c.transport_used, r.transport_used)"),
        "secrets_masked" => Some("c.secrets_masked"),
        "external_revision_id" => Some("c.external_revision_id"),
        "yang_models" => Some("COALESCE(r.yang_models->0->>'name', '')"),
        "scope_paths" => Some("COALESCE(r.scope_paths->0->>'path', '')"),
        "stanza_count" => Some("r.stanza_count"),
        "changed" => Some("c.changed"),
        "id" => Some("r.id"),
        "capture_id" => Some("c.id"),
        _ => None,
    }
}

fn stanza_order_column(field: &str) -> Option<&'static str> {
    match field {
        "captured_at" => Some("d.captured_at"),
        "device_uid" => Some("d.device_uid"),
        "config_kind" => Some("d.config_kind"),
        "stanza_kind" => Some("d.stanza_kind"),
        "parent_stanza_key" => Some("COALESCE(d.parent_stanza_key, '')"),
        "stanza_key" => Some("d.stanza_key"),
        "config_format" => Some("d.config_format"),
        "yang_path" => Some("d.yang_path"),
        "change_type" => Some("d.change_type"),
        "changed" => Some("d.changed"),
        "line_start" => Some("d.line_start"),
        _ => None,
    }
}

fn compliance_order_column(field: &str) -> Option<&'static str> {
    match field {
        "evaluated_at" => Some("r.evaluated_at"),
        "device_uid" => Some("r.device_uid"),
        "pack_name" => Some("r.pack_name"),
        "status" => Some("r.status"),
        "passed_count" => Some("r.passed_count"),
        "failed_count" => Some("r.failed_count"),
        "id" => Some("r.id"),
        _ => None,
    }
}

fn execution_order_column(field: &str) -> Option<&'static str> {
    match field {
        "inserted_at" => Some("e.inserted_at"),
        "started_at" => Some("e.started_at"),
        "completed_at" => Some("e.completed_at"),
        "kind" => Some("e.kind"),
        "state" => Some("e.state"),
        "vendor_syntax" => Some("e.vendor_syntax"),
        "id" => Some("e.id"),
        _ => None,
    }
}

fn source_condition(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<String> {
    match (&filter.op, &filter.value) {
        (FilterOp::Eq, FilterValue::Scalar(raw)) if raw == "opentext-nom" => {
            binds.push(BindParam::TextArray(vec![
                "opentext-nom".to_string(),
                "wasm:opentext-nom".to_string(),
            ]));
            Ok(format!("{column} = ANY(?)"))
        }
        (FilterOp::NotEq, FilterValue::Scalar(raw)) if raw == "opentext-nom" => {
            binds.push(BindParam::TextArray(vec![
                "opentext-nom".to_string(),
                "wasm:opentext-nom".to_string(),
            ]));
            Ok(format!("NOT ({column} = ANY(?))"))
        }
        (FilterOp::In | FilterOp::NotIn, FilterValue::List(values))
            if values.iter().any(|v| v == "opentext-nom") =>
        {
            let mut expanded = values.clone();
            if !expanded.iter().any(|v| v == "wasm:opentext-nom") {
                expanded.push("wasm:opentext-nom".to_string());
            }
            binds.push(BindParam::TextArray(expanded));
            if matches!(filter.op, FilterOp::NotIn) {
                Ok(format!("NOT ({column} = ANY(?))"))
            } else {
                Ok(format!("{column} = ANY(?)"))
            }
        }
        _ => text_condition(column, filter, binds, false),
    }
}

fn transport_used_condition(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<String> {
    if let FilterValue::Scalar(raw) = &filter.value
        && raw.eq_ignore_ascii_case("unknown")
    {
        return match filter.op {
            FilterOp::Eq => Ok(format!("{column} IS NULL")),
            FilterOp::NotEq => Ok(format!("{column} IS NOT NULL")),
            _ => Err(ServiceError::InvalidRequest(
                "unsupported operator for transport_used:unknown".into(),
            )),
        };
    }
    text_condition(column, filter, binds, false)
}

fn yang_models_condition(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<String> {
    match (&filter.op, &filter.value) {
        (
            FilterOp::Eq | FilterOp::Like | FilterOp::NotEq | FilterOp::NotLike,
            FilterValue::Scalar(val),
        ) => {
            let neg = if matches!(filter.op, FilterOp::NotEq | FilterOp::NotLike) {
                "NOT "
            } else {
                ""
            };
            let cmp =
                if matches!(filter.op, FilterOp::Like | FilterOp::NotLike) || val.contains('%') {
                    "ILIKE"
                } else {
                    "="
                };
            binds.push(BindParam::Text(val.clone()));
            Ok(format!(
                "{neg}EXISTS (SELECT 1 FROM jsonb_array_elements({column}) AS m WHERE m->>'name' {cmp} ?)"
            ))
        }
        (FilterOp::In | FilterOp::NotIn, FilterValue::List(values)) if !values.is_empty() => {
            let neg = if matches!(filter.op, FilterOp::NotIn) {
                "NOT "
            } else {
                ""
            };
            binds.push(BindParam::TextArray(values.clone()));
            Ok(format!(
                "{neg}EXISTS (SELECT 1 FROM jsonb_array_elements({column}) AS m WHERE m->>'name' = ANY(?))"
            ))
        }
        _ => Err(ServiceError::InvalidRequest(
            "unsupported filter operator or value for yang_models".into(),
        )),
    }
}

fn scope_paths_condition(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<String> {
    match (&filter.op, &filter.value) {
        (
            FilterOp::Eq | FilterOp::Like | FilterOp::NotEq | FilterOp::NotLike,
            FilterValue::Scalar(val),
        ) => {
            let neg = if matches!(filter.op, FilterOp::NotEq | FilterOp::NotLike) {
                "NOT "
            } else {
                ""
            };
            let cmp =
                if matches!(filter.op, FilterOp::Like | FilterOp::NotLike) || val.contains('%') {
                    "ILIKE"
                } else {
                    "="
                };
            let expr = if val.contains(":/") {
                "CASE WHEN COALESCE(s->>'origin', '') <> '' THEN s->>'origin' || ':' || COALESCE(s->>'path', '') ELSE COALESCE(s->>'path', s #>> '{}') END"
            } else {
                "COALESCE(s->>'path', s #>> '{}')"
            };
            binds.push(BindParam::Text(val.clone()));
            Ok(format!(
                "{neg}EXISTS (SELECT 1 FROM jsonb_array_elements({column}) AS s WHERE {expr} {cmp} ?)"
            ))
        }
        (FilterOp::In | FilterOp::NotIn, FilterValue::List(values)) if !values.is_empty() => {
            let neg = if matches!(filter.op, FilterOp::NotIn) {
                "NOT "
            } else {
                ""
            };
            binds.push(BindParam::TextArray(values.clone()));
            binds.push(BindParam::TextArray(values.clone()));
            Ok(format!(
                "{neg}EXISTS (SELECT 1 FROM jsonb_array_elements({column}) AS s WHERE COALESCE(s->>'path', s #>> '{{}}') = ANY(?) OR (COALESCE(s->>'origin', '') <> '' AND (s->>'origin' || ':' || COALESCE(s->>'path', '')) = ANY(?)))"
            ))
        }
        _ => Err(ServiceError::InvalidRequest(
            "unsupported filter operator or value for scope_paths".into(),
        )),
    }
}

fn join_where(parts: &[String]) -> String {
    if parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", parts.join(" AND "))
    }
}

#[cfg(test)]
#[path = "ncm_tests.rs"]
mod tests;
