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
use super::{BindParam, QueryPlan};
use crate::{
    error::{Result, ServiceError},
    parser::{Entity, Filter},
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
    reject_downsample_and_rollup(plan, "network_config_revisions")?;
    let mut where_parts = Vec::new();
    let mut binds = Vec::new();

    if let Some(range) = &plan.time_range {
        where_parts.push(time_clause("c.captured_at", range, &mut binds));
    }
    for f in &plan.filters {
        where_parts.push(revision_filter(f, &mut binds)?);
    }
    let where_sql = join_where(&where_parts);
    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

    let sql = format!(
        "SELECT jsonb_build_object(\
            'id', r.id::text, \
            'capture_id', c.id::text, \
            'device_uid', r.device_uid, \
            'config_kind', r.config_kind, \
            'source', c.source, \
            'vendor_syntax', r.vendor_syntax, \
            'parser_version', r.parser_version, \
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
         {where_sql} \
         ORDER BY c.captured_at DESC, c.id ASC \
         LIMIT ? OFFSET ?"
    );
    Ok(BuiltSql { sql, binds })
}

fn build_stanzas_sql(plan: &QueryPlan) -> Result<BuiltSql> {
    reject_downsample_and_rollup(plan, "network_config_stanzas")?;
    let mut where_parts = Vec::new();
    let mut binds = Vec::new();

    if let Some(range) = &plan.time_range {
        where_parts.push(time_clause("d.captured_at", range, &mut binds));
    }
    for f in &plan.filters {
        where_parts.push(stanza_filter(f, &mut binds)?);
    }
    let where_sql = join_where(&where_parts);
    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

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
                COALESCE(curr.body, prev.body, '') AS body, \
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
            'facts', d.facts, \
            'captured_at', d.captured_at\
        ) AS payload \
        FROM drift d\
        {where_sql} \
        ORDER BY d.captured_at DESC, d.capture_id ASC, d.device_uid ASC, d.stanza_kind ASC, COALESCE(d.parent_stanza_key, '') ASC, d.stanza_key ASC \
        LIMIT ? OFFSET ?"
    );
    Ok(BuiltSql { sql, binds })
}

fn build_compliance_sql(plan: &QueryPlan) -> Result<BuiltSql> {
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
         {where_sql} \
         ORDER BY r.evaluated_at DESC, r.id ASC \
         LIMIT ? OFFSET ?"
    );
    Ok(BuiltSql { sql, binds })
}

fn build_executions_sql(plan: &QueryPlan) -> Result<BuiltSql> {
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
         {where_sql} \
         ORDER BY e.inserted_at DESC, e.id ASC \
         LIMIT ? OFFSET ?"
    );
    Ok(BuiltSql { sql, binds })
}

fn revision_filter(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.field.as_str() {
        "device_uid" => text_condition("r.device_uid", filter, binds, false),
        "config_kind" => text_condition("r.config_kind", filter, binds, false),
        "source" => text_condition("c.source", filter, binds, false),
        "vendor_syntax" => text_condition("r.vendor_syntax", filter, binds, false),
        "content_hash" => text_condition("r.content_hash", filter, binds, false),
        "changed" => bool_condition("c.changed", filter, binds),
        "text" => text_condition("r.body", filter, binds, false),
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
        "body_hash" => text_condition("d.body_hash", filter, binds, false),
        "change_type" => text_condition("d.change_type", filter, binds, false),
        "changed" => bool_condition("d.changed", filter, binds),
        "text" => text_condition("d.body", filter, binds, false),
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

fn join_where(parts: &[String]) -> String {
    if parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", parts.join(" AND "))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parser::parse;
    use crate::query::advisory::plan_for_query;

    #[test]
    fn builds_payload_column_sql_for_all_canonical_ncm_entities() {
        for (query, expected_table) in [
            (
                "in:network_config_revisions device_uid:sr:edge-1 changed:true",
                "network_config_captures c",
            ),
            (
                "in:network_config_stanzas stanza_kind:router_bgp changed:true",
                "network_config_stanzas",
            ),
            (
                "in:network_config_compliance status:non_compliant",
                "network_config_compliance_results r",
            ),
            (
                "in:ncm_executions kind:script state:running",
                "ncm_executions e",
            ),
        ] {
            let (sql, _binds) = to_sql_and_params(&plan_for_query(query)).expect("sql");
            assert!(
                sql.contains(") AS payload "),
                "query {query} must alias JSONB output as `payload` for advisory::JsonPayload: {sql}"
            );
            assert!(
                !sql.contains("row_json"),
                "query {query} must not use legacy row_json alias: {sql}"
            );
            assert!(
                sql.contains(expected_table),
                "missing {expected_table} in {sql}"
            );
        }
    }

    #[test]
    fn stanzas_sql_orders_deterministically_with_parent_key_and_capture_id() {
        let (sql, _binds) = to_sql_and_params(&plan_for_query(
            "in:network_config_stanzas stanza_kind:interface",
        ))
        .expect("sql");
        let expected_order_by = "ORDER BY d.captured_at DESC, d.capture_id ASC, d.device_uid ASC, d.stanza_kind ASC, COALESCE(d.parent_stanza_key, '') ASC, d.stanza_key ASC";
        assert!(
            sql.contains(expected_order_by),
            "expected deterministic ORDER BY `{expected_order_by}` in: {sql}"
        );
    }

    #[test]
    fn rejects_removed_entity_and_filter_aliases() {
        for removed_entity in [
            "in:config_revisions",
            "in:ncm_revisions",
            "in:config_stanzas",
            "in:ncm_stanzas",
            "in:config_compliance",
            "in:ncm_compliance",
            "in:ncm_execution",
            "in:config_executions",
        ] {
            assert!(
                parse(removed_entity).is_err(),
                "expected removed alias {removed_entity} to be rejected"
            );
        }

        for removed_filter in [
            "in:network_config_revisions device_id:sr:edge-1",
            "in:network_config_revisions body:hostname",
            "in:network_config_stanzas device_id:sr:edge-1",
            "in:network_config_stanzas body:bgp",
            "in:network_config_compliance device_id:sr:edge-1",
            "in:ncm_executions status:running",
        ] {
            assert!(
                to_sql_and_params(&plan_for_query(removed_filter)).is_err(),
                "expected removed filter {removed_filter} to be rejected"
            );
        }
    }
}
