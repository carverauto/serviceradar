mod filters;
mod order;
mod stats;

use self::{
    filters::{
        apply_default_active_filter, apply_default_retired_filter, apply_filter,
        collect_filter_params, has_deleted_filter, should_apply_default_active_filter,
        should_apply_default_retired_filter,
    },
    order::apply_ordering,
    stats::{
        DeviceStatsPayload, bind_param_from_device_stats, build_grouped_stats_query,
        build_rollup_stats_query, build_stats_query, parse_stats_spec, rewrite_placeholders,
    },
};
use super::{BindParam, QueryPlan};
use crate::pagination::KeysetDirection;
use crate::{
    error::{Result, ServiceError},
    models::DeviceRow,
    parser::Entity,
    schema::ocsf_devices::dsl::{
        deleted_at as col_deleted_at, last_seen_time as col_last_seen_time, ocsf_devices,
        uid as col_uid,
    },
    time::TimeRange,
};
use diesel::pg::Pg;
use diesel::prelude::*;
use diesel::query_builder::{AsQuery, BoxedSelectStatement, FromClause};
use diesel::sql_types::BigInt;
use diesel_async::{AsyncPgConnection, RunQueryDsl};

type OcsfDevicesTable = crate::schema::ocsf_devices::table;
type DeviceFromClause = FromClause<OcsfDevicesTable>;
type DeviceQuery<'a> =
    BoxedSelectStatement<'a, <OcsfDevicesTable as AsQuery>::SqlType, DeviceFromClause, Pg>;
type DeviceStatsQuery<'a> = BoxedSelectStatement<'a, BigInt, DeviceFromClause, Pg>;

pub(super) async fn execute(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<serde_json::Value>> {
    ensure_entity(plan)?;

    if let Some(rollup_sql) = build_rollup_stats_query(plan)? {
        let rows: Vec<DeviceStatsPayload> = diesel::sql_query(&rollup_sql.sql)
            .load::<DeviceStatsPayload>(conn)
            .await
            .map_err(|err| ServiceError::Internal(err.into()))?;
        return Ok(rows
            .into_iter()
            .filter_map(|row| row.payload.map(serde_json::Value::from))
            .collect());
    }

    if let Some(spec) = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))? {
        // Check if this is a grouped stats query
        if !spec.group_fields.is_empty() {
            let grouped_sql = build_grouped_stats_query(plan, &spec)?;
            // The grouped-stats builder emits `?` placeholders; Postgres wants
            // `$n`. Diesel's .bind() supplies the values but never rewrites the
            // SQL text, so this has to happen here as well as in
            // to_sql_and_params -- otherwise every *filtered* grouped query is
            // a syntax error at execution while translation-only tests pass.
            let sql = rewrite_placeholders(&grouped_sql.sql);
            let mut query = diesel::sql_query(sql).into_boxed();
            for bind in grouped_sql.binds {
                query = bind.apply(query);
            }
            let rows: Vec<DeviceStatsPayload> = query
                .load::<DeviceStatsPayload>(conn)
                .await
                .map_err(|err| ServiceError::Internal(err.into()))?;
            return Ok(rows
                .into_iter()
                .filter_map(|row| row.payload.map(serde_json::Value::from))
                .collect());
        }

        // Simple count (ungrouped)
        let query = build_stats_query(plan, &spec)?;
        let values: Vec<i64> = query
            .load(conn)
            .await
            .map_err(|err| ServiceError::Internal(err.into()))?;
        let count = values.into_iter().next().unwrap_or(0);
        return Ok(vec![serde_json::json!({ spec.alias: count })]);
    }

    let query = page_window(build_query(plan)?, plan);
    let rows: Vec<DeviceRow> = query
        .select(DeviceRow::as_select())
        .load::<DeviceRow>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows.into_iter().map(DeviceRow::into_json).collect())
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    ensure_entity(plan)?;

    if let Some(rollup_sql) = build_rollup_stats_query(plan)? {
        return Ok((rollup_sql.sql, Vec::new()));
    }

    if let Some(spec) = parse_stats_spec(plan.stats.as_ref().map(|s| s.as_raw()))? {
        // Check if this is a grouped stats query
        if !spec.group_fields.is_empty() {
            let grouped_sql = build_grouped_stats_query(plan, &spec)?;
            let sql = rewrite_placeholders(&grouped_sql.sql);
            let params: Vec<BindParam> = grouped_sql
                .binds
                .into_iter()
                .map(bind_param_from_device_stats)
                .collect();
            return Ok((sql, params));
        }

        // Simple count (ungrouped)
        let query = build_stats_query(plan, &spec)?;
        let sql = super::diesel_sql(&query)?;

        let mut params = Vec::new();

        if let Some(TimeRange { start, end }) = &plan.time_range {
            params.push(BindParam::timestamptz(*start));
            params.push(BindParam::timestamptz(*end));
        }

        for filter in &plan.filters {
            collect_filter_params(&mut params, filter)?;
        }

        #[cfg(any(test, debug_assertions))]
        {
            let bind_count = super::diesel_bind_count(&query)?;
            if bind_count != params.len() {
                return Err(ServiceError::Internal(anyhow::anyhow!(
                    "bind count mismatch (diesel {bind_count} vs params {})",
                    params.len()
                )));
            }
        }

        return Ok((sql, params));
    }

    let query = page_window(build_query(plan)?, plan);
    let sql = super::diesel_sql(&query)?;

    let mut params = Vec::new();

    if let Some(TimeRange { start, end }) = &plan.time_range {
        params.push(BindParam::timestamptz(*start));
        params.push(BindParam::timestamptz(*end));
    }

    for filter in &plan.filters {
        collect_filter_params(&mut params, filter)?;
    }

    if let Some(key) = plan
        .keyset
        .as_ref()
        .and_then(|keyset| keyset.after.as_ref())
    {
        params.push(BindParam::Text(key.clone()));
    }

    super::reconcile_limit_offset_binds(&sql, &mut params, plan.limit, plan.offset)?;

    #[cfg(any(test, debug_assertions))]
    {
        let bind_count = super::diesel_bind_count(&query)?;
        if bind_count != params.len() {
            return Err(ServiceError::Internal(anyhow::anyhow!(
                "bind count mismatch (diesel {bind_count} vs params {})",
                params.len()
            )));
        }
    }

    Ok((sql, params))
}

fn ensure_entity(plan: &QueryPlan) -> Result<()> {
    match plan.entity {
        Entity::Devices => Ok(()),
        _ => Err(ServiceError::InvalidRequest(
            "entity not supported by devices query".into(),
        )),
    }
}

fn build_query(plan: &QueryPlan) -> Result<DeviceQuery<'static>> {
    let mut query = ocsf_devices.into_boxed::<Pg>();

    if !plan.include_deleted && !has_deleted_filter(&plan.filters) {
        query = query.filter(col_deleted_at.is_null());
    }

    if should_apply_default_active_filter(&plan.filters)? {
        query = apply_default_active_filter(query);
    }

    if should_apply_default_retired_filter(plan.include_deleted, &plan.filters)? {
        query = apply_default_retired_filter(query);
    }

    if let Some(TimeRange { start, end }) = &plan.time_range {
        query = query.filter(
            col_last_seen_time
                .ge(*start)
                .and(col_last_seen_time.le(*end)),
        );
    }

    for filter in &plan.filters {
        query = apply_filter(query, filter)?;
    }

    // Keyset position: the next page starts strictly after the previous
    // page's last uid, read through the unique uid index with no OFFSET.
    if let Some(keyset) = &plan.keyset
        && let Some(key) = &keyset.after
    {
        query = match keyset.direction {
            KeysetDirection::Asc => query.filter(col_uid.gt(key.clone())),
            KeysetDirection::Desc => query.filter(col_uid.lt(key.clone())),
        };
    }

    query = apply_ordering(query, &plan.order);
    Ok(query)
}

/// A keyset page has no OFFSET. A v2 offset cursor presented to a keyset
/// query still positions its page by offset, so a walk that straddles an
/// upgrade completes.
fn page_window<'a>(query: DeviceQuery<'a>, plan: &QueryPlan) -> DeviceQuery<'a> {
    let query = query.limit(plan.limit);
    if plan.keyset.is_some() && plan.offset == 0 {
        query
    } else {
        query.offset(plan.offset)
    }
}

#[cfg(test)]
mod passive_classification_tests {
    use super::*;
    use crate::jsonb::DbJson;
    use crate::parser::parse;
    use crate::query::QueryPlan;
    use chrono::Utc;

    fn sample_device(metadata: Option<DbJson>) -> DeviceRow {
        let now = Utc::now();
        DeviceRow {
            uid: "dev-synthetic-01".to_string(),
            type_id: 7,
            device_type: Some("IOT".to_string()),
            name: Some("plc-01".to_string()),
            hostname: Some("plc-01.example.com".to_string()),
            ip: Some("192.0.2.50".to_string()),
            mac: Some("00:00:5e:00:53:10".to_string()),
            uid_alt: None,
            vendor_name: Some("Acme Controls".to_string()),
            model: Some("PLC-100".to_string()),
            domain: None,
            zone: None,
            subnet_uid: None,
            vlan_uid: None,
            region: None,
            first_seen_time: Some(now),
            last_seen_time: Some(now),
            created_time: now,
            modified_time: now,
            risk_level_id: None,
            risk_level: None,
            risk_score: None,
            is_managed: Some(false),
            is_compliant: None,
            is_trusted: None,
            os: None,
            hw_info: None,
            network_interfaces: None,
            owner: None,
            org: None,
            groups: None,
            agent_list: None,
            gateway_id: None,
            agent_id: None,
            availability_source_agent_id: None,
            discovery_sources: Some(vec!["passive-netprobe".to_string()]),
            is_available: Some(true),
            availability_state: "available".to_string(),
            availability_decided_by: None,
            availability_changed_at: None,
            availability_conflict: false,
            availability_agents: None,
            is_active: Some(true),
            tags: None,
            metadata,
            deleted_at: None,
            deleted_by: None,
            deleted_reason: None,
            source_retired_at: None,
            partition: "default".to_string(),
            switch_port_attachment: None,
        }
    }

    #[test]
    fn projects_passive_classification_fields_and_empty_defaults() {
        let unclassified = sample_device(None).into_json();
        assert_eq!(unclassified["device_class"], serde_json::Value::Null);
        assert_eq!(unclassified["purdue_level"], serde_json::Value::Null);
        assert_eq!(unclassified["firmware_version"], serde_json::Value::Null);
        assert_eq!(unclassified["observed_protocols"], serde_json::json!([]));
        assert_eq!(
            unclassified["classification_confidence"],
            serde_json::Value::Null
        );
        assert_eq!(
            unclassified["classification_pack_version"],
            serde_json::Value::Null
        );
        assert_eq!(
            unclassified["classification_evidence"],
            serde_json::json!([])
        );

        let classified = sample_device(Some(DbJson(serde_json::json!({
            "device_class": "plc",
            "purdue_level": 1,
            "firmware_version": "4.2.1",
            "observed_protocols": ["ethernet_ip", "modbus_tcp"],
            "classification_confidence": 88,
            "classification_pack_version": "2026.12.1",
            "classification_evidence": [{"family": "ot_identity", "rule_id": "ot-plc"}]
        }))))
        .into_json();
        assert_eq!(classified["device_class"], serde_json::json!("plc"));
        assert_eq!(classified["purdue_level"], serde_json::json!(1));
        assert_eq!(classified["firmware_version"], serde_json::json!("4.2.1"));
        assert_eq!(
            classified["observed_protocols"],
            serde_json::json!(["ethernet_ip", "modbus_tcp"])
        );
        assert_eq!(
            classified["classification_confidence"],
            serde_json::json!(88)
        );
        assert_eq!(
            classified["classification_pack_version"],
            serde_json::json!("2026.12.1")
        );
        assert_eq!(
            classified["classification_evidence"]
                .as_array()
                .map(Vec::len),
            Some(1)
        );
    }

    #[test]
    fn translates_passive_classification_filters_with_matching_binds() {
        let ast = parse(
            "in:devices device_class:plc observed_protocols:modbus_tcp classification_confidence:>=70",
        )
        .expect("query parses");
        let plan = QueryPlan {
            entity: ast.entity,
            filters: ast.filters,
            order: ast.order,
            limit: 50,
            offset: 0,
            time_range: None,
            stats: None,
            downsample: None,
            rollup_stats: None,
            other: false,
            include_deleted: false,
            exhaustive_window: false,
            keyset: None,
        };
        let (sql, params) = to_sql_and_params(&plan).expect("sql translates");
        assert!(sql.contains("metadata->>'device_class'"));
        assert!(sql.contains("metadata->'observed_protocols'"));
        assert!(sql.contains("metadata->>'classification_confidence'"));
        assert!(params.len() >= 3);
    }
}
