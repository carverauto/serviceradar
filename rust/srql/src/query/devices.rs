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
    let sql = append_geo_projections(super::diesel_sql(&query)?)?;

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

const DEVICE_GEO_PROJECTION_SQL: &str = ", \
    CASE WHEN \"ocsf_devices\".\"location\" IS NOT NULL \
         THEN jsonb_build_object('type', 'Point', 'coordinates', jsonb_build_array(ST_X(CAST(\"ocsf_devices\".\"location\" AS geometry)), ST_Y(CAST(\"ocsf_devices\".\"location\" AS geometry)))) \
         ELSE NULL END AS \"location\", \
    CASE WHEN \"ocsf_devices\".\"location\" IS NOT NULL \
         THEN ST_Y(CAST(\"ocsf_devices\".\"location\" AS geometry)) \
         ELSE NULL END AS \"latitude\", \
    CASE WHEN \"ocsf_devices\".\"location\" IS NOT NULL \
         THEN ST_X(CAST(\"ocsf_devices\".\"location\" AS geometry)) \
         ELSE NULL END AS \"longitude\", \
    NULLIF(BTRIM(\"ocsf_devices\".\"metadata\"->>'site_code'), '') AS \"site_code\", \
    NULLIF(BTRIM(\"ocsf_devices\".\"metadata\"->>'site_name'), '') AS \"site_name\", \
    NULLIF(BTRIM(\"ocsf_devices\".\"metadata\"->>'location_source'), '') AS \"location_source\", \
    (LOWER(BTRIM(COALESCE(\"ocsf_devices\".\"metadata\"->>'location_pinned', 'false'))) = 'true') AS \"location_pinned\", \
    (\"ocsf_devices\".\"location\" IS NOT NULL) AS \"has_location\"";

fn append_geo_projections(sql: String) -> Result<String> {
    const FROM_MARKER: &str = " FROM \"ocsf_devices\"";
    let Some(idx) = sql.find(FROM_MARKER) else {
        return Err(ServiceError::Internal(anyhow::anyhow!(
            "unexpected devices SQL without FROM \"ocsf_devices\""
        )));
    };
    let mut projected = String::with_capacity(sql.len() + DEVICE_GEO_PROJECTION_SQL.len());
    projected.push_str(&sql[..idx]);
    projected.push_str(DEVICE_GEO_PROJECTION_SQL);
    projected.push_str(&sql[idx..]);
    Ok(projected)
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
            uptime_seconds: None,
            last_reboot_at: None,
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

#[cfg(test)]
mod geo_location_tests {
    use super::*;
    use crate::jsonb::DbJson;
    use crate::parser::parse;
    use crate::query::QueryPlan;
    use chrono::Utc;

    fn sample_device(metadata: Option<DbJson>) -> DeviceRow {
        let now = Utc::now();
        DeviceRow {
            uid: "sr:router-example-01".to_string(),
            type_id: 12,
            device_type: Some("Router".to_string()),
            name: Some("router-01".to_string()),
            hostname: Some("router-01.example.net".to_string()),
            ip: Some("192.0.2.10".to_string()),
            mac: Some("00:00:5e:00:53:20".to_string()),
            uid_alt: None,
            vendor_name: Some("Example Net".to_string()),
            model: Some("R-100".to_string()),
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
            is_managed: Some(true),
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
            discovery_sources: Some(vec!["manual".to_string()]),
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
            uptime_seconds: None,
            last_reboot_at: None,
        }
    }

    fn plan_for(raw: &str) -> QueryPlan {
        let ast = parse(raw).expect("query parses");
        QueryPlan {
            entity: ast.entity,
            filters: ast.filters,
            order: ast.order,
            limit: 50,
            offset: 0,
            time_range: None,
            stats: ast.stats,
            downsample: None,
            rollup_stats: None,
            other: false,
            include_deleted: false,
            exhaustive_window: false,
            keyset: None,
        }
    }

    #[test]
    fn projects_geo_fields_for_valid_axis_and_null_island_coordinates() {
        let empty = sample_device(None).into_json();
        assert_eq!(empty["location"], serde_json::Value::Null);
        assert_eq!(empty["latitude"], serde_json::Value::Null);
        assert_eq!(empty["longitude"], serde_json::Value::Null);
        assert_eq!(empty["site_code"], serde_json::Value::Null);
        assert_eq!(empty["site_name"], serde_json::Value::Null);
        assert_eq!(empty["location_source"], serde_json::Value::Null);
        assert_eq!(empty["location_pinned"], serde_json::json!(false));
        assert_eq!(empty["has_location"], serde_json::json!(false));

        let regular = sample_device(Some(DbJson(serde_json::json!({
            "latitude": 37.7749,
            "longitude": -122.4194,
            "site_code": "POP-A",
            "site_name": "Example POP A",
            "location_source": "manual",
            "location_pinned": true
        }))))
        .into_json();
        assert_eq!(
            regular["location"],
            serde_json::json!({"type": "Point", "coordinates": [-122.4194, 37.7749]})
        );
        assert_eq!(regular["latitude"], serde_json::json!(37.7749));
        assert_eq!(regular["longitude"], serde_json::json!(-122.4194));
        assert_eq!(regular["site_code"], serde_json::json!("POP-A"));
        assert_eq!(regular["site_name"], serde_json::json!("Example POP A"));
        assert_eq!(regular["location_source"], serde_json::json!("manual"));
        assert_eq!(regular["location_pinned"], serde_json::json!(true));
        assert_eq!(regular["has_location"], serde_json::json!(true));

        let equator = sample_device(Some(DbJson(serde_json::json!({
            "latitude": "0.0",
            "longitude": "30.0",
            "location_source": "netbox",
            "location_pinned": " true "
        }))))
        .into_json();
        assert_eq!(
            equator["location"],
            serde_json::json!({"type": "Point", "coordinates": [30.0, 0.0]})
        );
        assert_eq!(equator["latitude"], serde_json::json!(0.0));
        assert_eq!(equator["longitude"], serde_json::json!(30.0));
        assert_eq!(equator["location_source"], serde_json::json!("netbox"));
        assert_eq!(equator["location_pinned"], serde_json::json!(true));
        assert_eq!(equator["has_location"], serde_json::json!(true));

        for non_true in ["yes", "1", "false", ""] {
            let unpinned = sample_device(Some(DbJson(serde_json::json!({
                "latitude": 51.5,
                "longitude": 0.0,
                "location_pinned": non_true
            }))))
            .into_json();
            assert_eq!(
                unpinned["location_pinned"],
                serde_json::json!(false),
                "expected location_pinned={non_true:?} to project false"
            );
        }

        let prime_meridian = sample_device(Some(DbJson(serde_json::json!({
            "latitude": 51.5,
            "longitude": 0.0
        }))))
        .into_json();
        assert_eq!(
            prime_meridian["location"],
            serde_json::json!({"type": "Point", "coordinates": [0.0, 51.5]})
        );
        assert_eq!(prime_meridian["latitude"], serde_json::json!(51.5));
        assert_eq!(prime_meridian["longitude"], serde_json::json!(0.0));
        assert_eq!(prime_meridian["location_pinned"], serde_json::json!(false));
        assert_eq!(prime_meridian["has_location"], serde_json::json!(true));

        let null_island = sample_device(Some(DbJson(serde_json::json!({
            "latitude": 0.0,
            "longitude": 0.0,
            "site_code": "  ",
            "location_source": "netbox"
        }))))
        .into_json();
        assert_eq!(null_island["location"], serde_json::Value::Null);
        assert_eq!(null_island["latitude"], serde_json::Value::Null);
        assert_eq!(null_island["longitude"], serde_json::Value::Null);
        assert_eq!(null_island["site_code"], serde_json::Value::Null);
        assert_eq!(null_island["location_source"], serde_json::json!("netbox"));
        assert_eq!(null_island["location_pinned"], serde_json::json!(false));
        assert_eq!(null_island["has_location"], serde_json::json!(false));
    }

    #[test]
    fn translates_near_and_geo_filters_with_matching_binds() {
        let cases = [
            (
                "in:devices near:37.77,-122.42,50km",
                -122.42,
                37.77,
                50_000.0,
            ),
            ("in:devices near:0.0,30.0,10km", 30.0, 0.0, 10_000.0),
            ("in:devices near:51.5,0.0,10km", 0.0, 51.5, 10_000.0),
            ("in:devices near:37.77,-122.42,500m", -122.42, 37.77, 500.0),
            (
                "in:devices near:37.77,-122.42,2mi",
                -122.42,
                37.77,
                3_218.688,
            ),
            ("in:devices near:37.77,-122.42,25", -122.42, 37.77, 25_000.0),
        ];

        for (raw, expected_lng, expected_lat, expected_radius) in cases {
            let (sql, params) = to_sql_and_params(&plan_for(raw)).expect("sql translates");
            assert!(
                sql.contains(
                    "ST_DWithin(location, ST_SetSRID(ST_MakePoint($1, $2), 4326)::geography, $3)"
                ),
                "unexpected SQL for {raw}: {sql}"
            );
            assert_eq!(
                params.len(),
                5,
                "expected 3 geo binds + limit + offset: {params:?}"
            );
            assert!(matches!(params[0], BindParam::Float(v) if (v - expected_lng).abs() < 1e-9));
            assert!(matches!(params[1], BindParam::Float(v) if (v - expected_lat).abs() < 1e-9));
            assert!(matches!(params[2], BindParam::Float(v) if (v - expected_radius).abs() < 1e-6));
        }

        let (neg_sql, neg_params) =
            to_sql_and_params(&plan_for("in:devices !near:37.77,-122.42,50km"))
                .expect("negated near translates");
        assert!(neg_sql.contains("NOT ((location IS NOT NULL AND ST_DWithin("));
        assert_eq!(neg_params.len(), 5);

        let (combined_sql, combined_params) = to_sql_and_params(&plan_for(
            r#"in:devices has_location:true location_pinned:true location_source:manual site_code:POP-A site_name:"Example POP A""#,
        ))
        .expect("geo metadata filters translate");
        assert!(combined_sql.contains("location IS NOT NULL"));
        assert!(
            combined_sql
                .contains("LOWER(BTRIM(COALESCE(metadata->>'location_pinned', 'false'))) = 'true'")
        );
        assert!(combined_sql.contains("metadata->>'location_source'"));
        assert!(combined_sql.contains("metadata->>'site_code'"));
        assert!(combined_sql.contains("metadata->>'site_name'"));
        assert_eq!(combined_params.len(), 5);

        let (false_sql, false_params) = to_sql_and_params(&plan_for(
            "in:devices has_location:false location_pinned:false",
        ))
        .expect("false geo bool filters translate");
        assert!(false_sql.contains("location IS NULL"));
        assert!(
            false_sql.contains(
                "LOWER(BTRIM(COALESCE(metadata->>'location_pinned', 'false'))) <> 'true'"
            )
        );
        assert_eq!(false_params.len(), 2);
    }

    #[test]
    fn translates_grouped_stats_with_geo_filters() {
        let raw = r#"in:devices near:37.77,-122.42,50km has_location:true location_pinned:true location_source:manual site_code:POP-A site_name:Example stats:"count() as count by type""#;
        let (sql, params) = to_sql_and_params(&plan_for(raw)).expect("grouped stats translate");
        assert!(sql.contains(
            "ST_DWithin(location, ST_SetSRID(ST_MakePoint($1, $2), 4326)::geography, $3)"
        ));
        assert!(sql.contains("location IS NOT NULL"));
        assert!(sql.contains("LOWER(BTRIM(COALESCE(metadata->>'location_pinned', 'false'))) = 'true'"));
        assert!(sql.contains("metadata->>'location_source' = $4"));
        assert!(sql.contains("metadata->>'site_code' = $5"));
        assert!(sql.contains("metadata->>'site_name' = $6"));
        assert_eq!(params.len(), 6);
    }

    #[test]
    fn rejects_invalid_near_inputs() {
        let invalid_queries = [
            "in:devices near:0.0,0.0,10km",
            "in:devices near:91.0,-122.42,10km",
            "in:devices near:-91.0,-122.42,10km",
            "in:devices near:37.77,181.0,10km",
            "in:devices near:37.77,-181.0,10km",
            "in:devices near:37.77,-122.42,0km",
            "in:devices near:37.77,-122.42,-5km",
            "in:devices near:37.77,-122.42,abc",
            "in:devices near:37.77,-122.42",
            "in:devices near:37.77,-122.42,25000km",
            "in:devices near:37.77,-122.42,3nm",
            "in:devices near:>=37.77,-122.42,10km",
        ];

        for raw in invalid_queries {
            let Err(err) = to_sql_and_params(&plan_for(raw)) else {
                panic!("expected error for {raw}");
            };
            assert!(
                matches!(err, ServiceError::InvalidRequest(_)),
                "expected InvalidRequest for {raw}, got {err:?}"
            );
        }
    }

    #[test]
    fn translated_device_sql_projects_all_geo_fields_without_extra_binds() {
        let (sql, params) =
            to_sql_and_params(&plan_for("in:devices has_location:true limit:500"))
                .expect("devices query translates");
        let from_idx = sql
            .find(" FROM \"ocsf_devices\"")
            .expect("query selects from ocsf_devices");
        let select_clause = &sql[..from_idx];

        for expected_alias in [
            "AS \"location\"",
            "AS \"latitude\"",
            "AS \"longitude\"",
            "AS \"site_code\"",
            "AS \"site_name\"",
            "AS \"location_source\"",
            "AS \"location_pinned\"",
            "AS \"has_location\"",
        ] {
            assert!(
                select_clause.contains(expected_alias),
                "missing translated projection {expected_alias} in: {select_clause}"
            );
        }
        assert!(select_clause.contains("jsonb_build_object('type', 'Point'"));
        assert!(select_clause.contains("ST_Y(CAST(\"ocsf_devices\".\"location\" AS geometry))"));
        assert!(select_clause.contains("ST_X(CAST(\"ocsf_devices\".\"location\" AS geometry))"));
        assert!(select_clause.contains(
            "LOWER(BTRIM(COALESCE(\"ocsf_devices\".\"metadata\"->>'location_pinned', 'false'))) = 'true'"
        ));
        assert_eq!(params.len(), 2, "expected only limit and offset binds");

        let (stats_sql, _) = to_sql_and_params(&plan_for(
            r#"in:devices has_location:true stats:"count() as total""#,
        ))
        .expect("stats query translates");
        assert!(
            !stats_sql.contains("AS \"has_location\""),
            "stats queries must not include row geo projections: {stats_sql}"
        );
    }
}
