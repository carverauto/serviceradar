//! SRQL for camera inventory (`platform.camera_sources` + `platform.camera_stream_profiles`).
//!
//! Dashboards discover cameras here before opening a relay viewer session through
//! the host camera API. Each row carries the camera's owning device, availability
//! and relay-eligible stream profiles, even for explicitly requested retired sources.
//!
//! Source URLs, per-profile URL overrides and free-form metadata are never
//! selected: RTSP URLs routinely embed device credentials, and the relay opens
//! the upstream stream on the agent, so a viewer never needs them.
//!
//! The caller's camera scope is part of the WHERE clause, so rows, counts, stats
//! and pages all cover only the cameras the caller may see.

mod device;
#[cfg(test)]
mod sensor_kind_tests;
mod stats;

use super::{BindParam, QueryPlan, bind_sql_param, rewrite_placeholders};
use crate::{
    config::CameraScope,
    error::{Result, ServiceError},
    jsonb::DbJson,
    pagination::KeysetDirection,
    parser::{Entity, Filter, FilterOp, FilterValue, OrderClause, OrderDirection},
    time::TimeRange,
};
use diesel::deserialize::QueryableByName;
use diesel::pg::Pg;
use diesel::query_builder::{BoxedSqlQuery, SqlQuery};
use diesel::sql_query;
use diesel::sql_types::Jsonb;
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

#[derive(Debug, QueryableByName)]
#[diesel(check_for_backend(diesel::pg::Pg))]
struct JsonPayload {
    #[diesel(sql_type = Jsonb)]
    payload: DbJson,
}

pub(super) async fn execute(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
    scope: Option<&CameraScope>,
) -> Result<Vec<Value>> {
    // Execute exactly the SQL `to_sql_and_params` returns; see public_endpoints.rs
    // for why a second `?`-form build must never reach Diesel.
    let query = execution_query(plan, scope)?;

    let rows: Vec<JsonPayload> = query
        .load::<JsonPayload>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows
        .into_iter()
        .map(|row| serde_json::Value::from(row.payload))
        .collect())
}

pub(super) fn execution_query(
    plan: &QueryPlan,
    scope: Option<&CameraScope>,
) -> Result<BoxedSqlQuery<'static, Pg, SqlQuery>> {
    let (sql, binds) = to_sql_and_params(plan, scope)?;
    let mut query = sql_query(sql).into_boxed::<Pg>();

    for bind in binds {
        query = bind_sql_param(query, bind)?;
    }

    Ok(query)
}

pub(super) fn to_sql_and_params(
    plan: &QueryPlan,
    scope: Option<&CameraScope>,
) -> Result<(String, Vec<BindParam>)> {
    ensure_entity(plan)?;
    let built = build_sql(plan, scope)?;
    Ok((rewrite_placeholders(&built.sql), built.binds))
}

struct BuiltSql {
    sql: String,
    binds: Vec<BindParam>,
}

fn ensure_entity(plan: &QueryPlan) -> Result<()> {
    if !matches!(plan.entity, Entity::CameraSources) {
        return Err(ServiceError::InvalidRequest(
            "entity not supported by camera_sources query".into(),
        ));
    }
    if plan.downsample.is_some() || plan.rollup_stats.is_some() {
        return Err(ServiceError::InvalidRequest(
            "camera_sources does not support downsampling or rollup_stats".into(),
        ));
    }
    Ok(())
}

/// Derived camera lifecycle: `retired` wins over `missing`, otherwise `active`.
macro_rules! lifecycle_state_sql {
    () => {
        "CASE WHEN cs.retired_at IS NOT NULL THEN 'retired' \
         WHEN cs.missing_since IS NOT NULL THEN 'missing' ELSE 'active' END"
    };
}

/// Availability as readers report it: a missing camera is `missing`, never its
/// stored status, so it is not counted or matched as available.
macro_rules! availability_status_sql {
    () => {
        "(CASE WHEN cs.missing_since IS NOT NULL THEN 'missing' ELSE cs.availability_status END)"
    };
}

macro_rules! sensor_kind_sql {
    () => {
        "COALESCE(cs.sensor_kind, 'camera')"
    };
}

const LIFECYCLE_STATE_SQL: &str = lifecycle_state_sql!();
const AVAILABILITY_STATUS_SQL: &str = availability_status_sql!();
/// What the source senses with. A source without a reported kind is a camera.
const SENSOR_KIND_SQL: &str = sensor_kind_sql!();
const LIFECYCLE_STATES: [&str; 3] = ["active", "missing", "retired"];

const PAYLOAD_SQL: &str = concat!(
    "jsonb_build_object(\
     'id', cs.id, \
     'device_uid', cs.device_uid, \
     'vendor', cs.vendor, \
     'vendor_camera_id', cs.vendor_camera_id, \
     'display_name', cs.display_name, \
     'sensor_kind', ",
    sensor_kind_sql!(),
    ", \
     'assigned_agent_id', cs.assigned_agent_id, \
     'assigned_gateway_id', cs.assigned_gateway_id, \
     'availability_status', ",
    availability_status_sql!(),
    ", \
     'availability_reason', cs.availability_reason, \
     'ptz_capabilities', cs.ptz_capabilities, \
     'last_activity_at', cs.last_activity_at, \
     'last_event_at', cs.last_event_at, \
     'last_event_type', cs.last_event_type, \
     'inserted_at', cs.inserted_at, \
     'updated_at', cs.updated_at, \
     'missing_since', cs.missing_since, \
     'retired_at', cs.retired_at, \
     'retired_reason', cs.retired_reason, \
     'lifecycle_state', ",
    lifecycle_state_sql!(),
    ", \
     'stream_profiles', COALESCE((\
         SELECT jsonb_agg(jsonb_build_object(\
             'id', sp.id, \
             'profile_name', sp.profile_name, \
             'vendor_profile_id', sp.vendor_profile_id, \
             'codec_hint', sp.codec_hint, \
             'container_hint', sp.container_hint, \
             'rtsp_transport', sp.rtsp_transport, \
             'last_seen_at', sp.last_seen_at\
         ) ORDER BY sp.profile_name) \
         FROM platform.camera_stream_profiles AS sp \
         WHERE sp.camera_source_id = cs.id AND sp.relay_eligible\
     ), '[]'::jsonb)\
 )"
);

fn build_sql(plan: &QueryPlan, scope: Option<&CameraScope>) -> Result<BuiltSql> {
    let mut binds = Vec::new();
    // Access first: without a scope nothing else about the query is evaluated.
    let mut where_parts: Vec<String> = device::scope_condition(scope, &mut binds)?
        .into_iter()
        .collect();

    if let Some(TimeRange { start, end }) = &plan.time_range {
        where_parts.push("cs.updated_at >= ? AND cs.updated_at <= ?".to_string());
        binds.push(BindParam::timestamptz(*start));
        binds.push(BindParam::timestamptz(*end));
    }

    if !shows_retired(plan)? {
        where_parts.push("cs.retired_at IS NULL".to_string());
    }

    for filter in &plan.filters {
        if let Some(condition) = filter_condition(filter, &mut binds)? {
            where_parts.push(condition);
        }
    }

    if let Some(condition) = keyset_condition(plan, &mut binds)? {
        where_parts.push(condition);
    }

    let where_sql = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };
    binds.push(BindParam::Int(plan.limit));
    // A key page has no OFFSET. An offset cursor on such a query still does.
    let offset_sql = if plan.keyset.is_some() && plan.offset == 0 {
        ""
    } else {
        binds.push(BindParam::Int(plan.offset));
        " OFFSET ?"
    };

    let sql = match plan.stats.as_ref().map(|stats| stats.as_raw().trim()) {
        Some(raw) if !raw.is_empty() => {
            stats::StatsSpec::parse(raw)?.sql(&where_sql, &plan.order)?
        }
        _ => format!(
            "SELECT {PAYLOAD_SQL} AS payload \
             FROM platform.camera_sources AS cs\
             {where_sql}{} LIMIT ?{offset_sql}",
            order_sql(&plan.order)?
        ),
    };
    Ok(BuiltSql { sql, binds })
}

/// The cameras after the last one of the previous page, for a query paged by `id`.
fn keyset_condition(plan: &QueryPlan, binds: &mut Vec<BindParam>) -> Result<Option<String>> {
    let Some(keyset) = &plan.keyset else {
        return Ok(None);
    };
    let Some(after) = &keyset.after else {
        return Ok(None);
    };
    let id = uuid::Uuid::parse_str(after)
        .map_err(|_| ServiceError::InvalidRequest("invalid cursor".into()))?;
    binds.push(BindParam::Uuid(id));
    Ok(Some(match keyset.direction {
        KeysetDirection::Asc => "cs.id > ?".to_string(),
        KeysetDirection::Desc => "cs.id < ?".to_string(),
    }))
}

/// Whether the query asked for retired cameras: `include_retired:true`,
/// `include_deleted:true`, or an explicit lifecycle or retire-reason filter.
fn shows_retired(plan: &QueryPlan) -> Result<bool> {
    let mut shows = plan.include_deleted;
    for filter in &plan.filters {
        match filter.field.as_str() {
            "include_retired" => {
                if !matches!(filter.op, FilterOp::Eq) {
                    return Err(ServiceError::InvalidRequest(
                        "include_retired only supports equality".into(),
                    ));
                }
                shows |= parse_bool_filter(filter)?;
            }
            "lifecycle_state" | "lifecycle" | "retired_reason" => shows = true,
            _ => {}
        }
    }
    Ok(shows)
}

fn filter_condition(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<Option<String>> {
    match filter.field.as_str() {
        // Control token, consumed by `shows_retired`.
        "include_retired" => return Ok(None),
        "relay_eligible" | "viewable" | "has_viewable_profile" => {
            return viewable_condition(filter).map(Some);
        }
        "lifecycle_state" | "lifecycle" => return lifecycle_condition(filter, binds).map(Some),
        "group" => return device::group_condition(filter, binds).map(Some),
        _ => {}
    }
    if let Some(key) = filter.field.strip_prefix("tags.") {
        device::bind_tag_key(key, binds)?;
        return text_condition(device::TAG_SQL, filter, binds).map(Some);
    }

    let field_sql = field_column(filter.field.as_str()).ok_or_else(|| {
        ServiceError::InvalidRequest(format!(
            "unsupported filter field for camera_sources: '{}'",
            filter.field
        ))
    })?;

    text_condition(field_sql, filter, binds).map(Some)
}

fn field_column(field: &str) -> Option<&'static str> {
    match field {
        "id" | "camera_source_id" => Some("cs.id::text"),
        "device_uid" | "device_id" | "uid" => Some("cs.device_uid"),
        "vendor" => Some("cs.vendor"),
        "vendor_camera_id" | "camera_id" => Some("cs.vendor_camera_id"),
        "display_name" | "name" => Some("cs.display_name"),
        "sensor_kind" => Some(SENSOR_KIND_SQL),
        "availability_status" | "availability" | "status" => Some(AVAILABILITY_STATUS_SQL),
        "assigned_agent_id" | "agent_id" => Some("cs.assigned_agent_id"),
        "assigned_gateway_id" | "gateway_id" => Some("cs.assigned_gateway_id"),
        "last_event_type" => Some("cs.last_event_type"),
        "retired_reason" => Some("cs.retired_reason"),
        "region" => Some(device::REGION_SQL),
        "model" => Some(device::MODEL_SQL),
        _ => None,
    }
}

/// `lifecycle_state:missing`, `!lifecycle_state:retired`,
/// `lifecycle_state:(active,missing)`; values are `active`, `missing`, `retired`.
fn lifecycle_condition(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    let values = match &filter.value {
        FilterValue::Scalar(value) => vec![value.clone()],
        FilterValue::List(values) => values.clone(),
    };
    let values = values
        .into_iter()
        .map(|value| {
            let value = value.to_ascii_lowercase();
            if LIFECYCLE_STATES.contains(&value.as_str()) {
                Ok(value)
            } else {
                Err(ServiceError::InvalidRequest(format!(
                    "camera_sources '{}' expects active, missing or retired, got '{value}'",
                    filter.field
                )))
            }
        })
        .collect::<Result<Vec<_>>>()?;

    let negate = match filter.op {
        FilterOp::Eq | FilterOp::In => false,
        FilterOp::NotEq | FilterOp::NotIn => true,
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for camera_sources '{}' filter: {:?}",
                filter.field, filter.op
            )));
        }
    };
    binds.push(BindParam::TextArray(values));
    Ok(if negate {
        format!("NOT (({LIFECYCLE_STATE_SQL}) = ANY(?))")
    } else {
        format!("({LIFECYCLE_STATE_SQL}) = ANY(?)")
    })
}

fn parse_bool_filter(filter: &Filter) -> Result<bool> {
    match filter.value.as_scalar()?.to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" => Ok(true),
        "false" | "0" | "no" => Ok(false),
        other => Err(ServiceError::InvalidRequest(format!(
            "camera_sources '{}' expects true or false, got '{other}'",
            filter.field
        ))),
    }
}

/// `viewable:true` keeps cameras with at least one relay-eligible profile;
/// `viewable:false` keeps cameras with none.
fn viewable_condition(filter: &Filter) -> Result<String> {
    let exists = "EXISTS (SELECT 1 FROM platform.camera_stream_profiles AS vp \
                  WHERE vp.camera_source_id = cs.id AND vp.relay_eligible)";
    let wanted = parse_bool_filter(filter)?;
    let wanted = match filter.op {
        FilterOp::Eq => wanted,
        FilterOp::NotEq => !wanted,
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for camera_sources '{}' filter: {:?}",
                filter.field, filter.op
            )));
        }
    };
    Ok(if wanted {
        exists.to_string()
    } else {
        format!("NOT {exists}")
    })
}

fn text_condition(field_sql: &str, filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.op {
        FilterOp::Eq => {
            binds.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
            Ok(format!("{field_sql} = ?"))
        }
        FilterOp::NotEq => {
            binds.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
            Ok(format!("{field_sql} IS DISTINCT FROM ?"))
        }
        FilterOp::Like => {
            binds.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
            Ok(format!("{field_sql} ILIKE ?"))
        }
        FilterOp::NotLike => {
            binds.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
            Ok(format!("COALESCE({field_sql}, '') NOT ILIKE ?"))
        }
        FilterOp::In | FilterOp::NotIn => {
            let values = filter.value.as_list()?.to_vec();
            if values.is_empty() {
                return Err(ServiceError::InvalidRequest(format!(
                    "camera_sources '{}' filter needs at least one value",
                    filter.field
                )));
            }
            binds.push(BindParam::TextArray(values));
            Ok(if matches!(filter.op, FilterOp::In) {
                format!("{field_sql} = ANY(?)")
            } else {
                format!("NOT (COALESCE({field_sql}, '') = ANY(?))")
            })
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported operator for camera_sources text filter: {:?}",
            filter.op
        ))),
    }
}

fn order_sql(order: &[OrderClause]) -> Result<String> {
    if order.is_empty() {
        return Ok(" ORDER BY cs.display_name ASC NULLS LAST, cs.id ASC".into());
    }
    let clauses = order
        .iter()
        .map(|clause| {
            let column = order_column(clause.field.as_str()).ok_or_else(|| {
                ServiceError::InvalidRequest(format!(
                    "unsupported sort field for camera_sources: '{}'",
                    clause.field
                ))
            })?;
            let dir = match clause.direction {
                OrderDirection::Asc => "ASC",
                OrderDirection::Desc => "DESC",
            };
            Ok(format!("{column} {dir}"))
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(format!(" ORDER BY {}", clauses.join(", ")))
}

fn order_column(field: &str) -> Option<&'static str> {
    match field {
        "id" => Some("cs.id"),
        "display_name" | "name" => Some("cs.display_name"),
        "vendor" => Some("cs.vendor"),
        "device_uid" => Some("cs.device_uid"),
        "availability_status" | "availability" | "status" => Some(AVAILABILITY_STATUS_SQL),
        "last_activity_at" => Some("cs.last_activity_at"),
        "last_event_at" => Some("cs.last_event_at"),
        "updated_at" | "time" => Some("cs.updated_at"),
        "inserted_at" => Some("cs.inserted_at"),
        "missing_since" => Some("cs.missing_since"),
        "retired_at" => Some("cs.retired_at"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        config::AppConfig,
        parser,
        query::{QueryRequest, build_query_plan},
    };

    fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
        super::to_sql_and_params(plan, Some(&CameraScope::All))
    }

    fn plan(query: &str) -> QueryPlan {
        let request = QueryRequest {
            query: query.to_string(),
            limit: Some(25),
            cursor: None,
            direction: Default::default(),
            mode: None,
            permitted_signals: None,
        };
        let ast = parser::parse(query).expect("parse camera_sources query");
        build_query_plan(
            &AppConfig::embedded("postgres://srql-test".to_string()),
            &request,
            ast,
        )
        .expect("build camera_sources plan")
    }

    #[test]
    fn never_selects_source_urls_or_metadata() {
        let (sql, _) = to_sql_and_params(&plan("in:camera_sources limit:10")).expect("sql");
        assert!(sql.contains("platform.camera_sources"));
        assert!(!sql.contains("source_url"), "{sql}");
        assert!(!sql.contains("metadata"), "{sql}");
        assert!(!sql.contains("to_jsonb(cs)"), "{sql}");
    }

    #[test]
    fn an_id_ordered_walk_continues_after_the_last_camera() {
        for (direction, op) in [("asc", ">"), ("desc", "<")] {
            let query = format!("in:cameras vendor:axis sort:id:{direction}");
            let mut plan = plan(&query);

            let (first, _) = to_sql_and_params(&plan).expect("first page");
            assert!(first.contains(&format!("ORDER BY cs.id {}", direction.to_uppercase())));
            assert!(!first.contains("OFFSET"), "{first}");
            assert!(!first.contains(&format!("cs.id {op}")), "{first}");

            let id = uuid::Uuid::from_u128(42);
            plan.keyset.as_mut().expect("keyset").after = Some(id.to_string());
            let (next, binds) = to_sql_and_params(&plan).expect("next page");
            assert!(next.contains(&format!("cs.id {op} $2")), "{next}");
            assert!(next.contains("LIMIT $3"), "{next}");
            assert!(!next.contains("OFFSET"), "{next}");
            assert!(matches!(&binds[1], BindParam::Uuid(value) if *value == id));
            assert_eq!(binds.len(), 3);
        }
    }

    #[test]
    fn lists_only_relay_eligible_profiles() {
        let (sql, _) = to_sql_and_params(&plan("in:camera_sources limit:10")).expect("sql");
        assert!(
            sql.contains("sp.camera_source_id = cs.id AND sp.relay_eligible"),
            "{sql}"
        );
    }

    #[test]
    fn filters_bind_positionally() {
        let (sql, binds) = to_sql_and_params(&plan(
            "in:camera_sources vendor:ubiquiti availability:available device_uid:(dev-a,dev-b) limit:5",
        ))
        .expect("sql");
        assert!(sql.contains("cs.vendor = $1"), "{sql}");
        assert!(
            sql.contains(&format!("{AVAILABILITY_STATUS_SQL} = $2")),
            "{sql}"
        );
        assert!(sql.contains("cs.device_uid = ANY($3)"), "{sql}");
        assert!(sql.contains("LIMIT $4 OFFSET $5"), "{sql}");
        assert!(!sql.contains('?'), "{sql}");
        assert_eq!(binds.len(), 5);
    }

    #[test]
    fn viewable_filter_uses_relay_eligible_profiles() {
        let (sql, _) =
            to_sql_and_params(&plan("in:camera_sources viewable:true limit:5")).expect("sql");
        assert!(sql.contains("EXISTS (SELECT 1"), "{sql}");
        let (sql, _) =
            to_sql_and_params(&plan("in:camera_sources viewable:false limit:5")).expect("sql");
        assert!(sql.contains("NOT EXISTS (SELECT 1"), "{sql}");
    }

    const HIDES_RETIRED: &str = "cs.retired_at IS NULL";

    #[test]
    fn hides_retired_cameras_unless_the_query_asks_for_them() {
        let (sql, _) = to_sql_and_params(&plan("in:cameras limit:5")).expect("sql");
        assert!(sql.contains(HIDES_RETIRED), "{sql}");
        let (sql, _) =
            to_sql_and_params(&plan("in:cameras include_retired:false limit:5")).expect("sql");
        assert!(sql.contains(HIDES_RETIRED), "{sql}");

        for query in [
            "in:cameras include_retired:true limit:5",
            "in:cameras include_deleted:true limit:5",
            "in:cameras lifecycle_state:retired limit:5",
            "in:cameras lifecycle_state:(active,retired) limit:5",
            "in:cameras retired_reason:device_deleted limit:5",
        ] {
            let (sql, binds) = to_sql_and_params(&plan(query)).expect("sql");
            assert!(!sql.contains(HIDES_RETIRED), "{query}: {sql}");
            assert!(
                binds.iter().all(|bind| !matches!(bind, BindParam::Bool(_))),
                "{query} binds no control token: {binds:?}"
            );
        }
    }

    #[test]
    fn payload_reports_lifecycle_and_missing_availability() {
        let (sql, _) = to_sql_and_params(&plan("in:cameras limit:5")).expect("sql");
        for key in [
            "'availability_status', (CASE WHEN cs.missing_since IS NOT NULL THEN 'missing'",
            "'missing_since', cs.missing_since",
            "'retired_at', cs.retired_at",
            "'retired_reason', cs.retired_reason",
            "'lifecycle_state', CASE WHEN cs.retired_at IS NOT NULL THEN 'retired'",
        ] {
            assert!(sql.contains(key), "missing {key}: {sql}");
        }
    }

    #[test]
    fn payload_includes_ptz_capabilities() {
        let (sql, _) = to_sql_and_params(&plan("in:cameras limit:5")).expect("sql");
        assert!(
            sql.contains("'ptz_capabilities', cs.ptz_capabilities"),
            "{sql}"
        );
    }

    #[test]
    fn lifecycle_filter_binds_known_states_only() {
        let (sql, binds) =
            to_sql_and_params(&plan("in:cameras lifecycle_state:Missing limit:5")).expect("sql");
        assert!(sql.contains("END) = ANY($1)"), "{sql}");
        assert!(
            matches!(&binds[0], BindParam::TextArray(values) if values == &["missing"]),
            "{binds:?}"
        );

        let (sql, _) =
            to_sql_and_params(&plan("in:cameras !lifecycle_state:missing limit:5")).expect("sql");
        assert!(sql.contains("NOT ((CASE"), "{sql}");

        assert!(to_sql_and_params(&plan("in:cameras lifecycle_state:gone limit:5")).is_err());
        assert!(to_sql_and_params(&plan("in:cameras include_retired:maybe limit:5")).is_err());
    }

    #[test]
    fn rejects_unknown_fields() {
        assert!(to_sql_and_params(&plan("in:camera_sources source_url:x limit:5")).is_err());
        assert!(to_sql_and_params(&plan("in:camera_sources metadata:x limit:5")).is_err());
    }

    #[test]
    fn refuses_a_query_without_a_camera_scope() {
        for query in [
            "in:cameras limit:5",
            "in:cameras stats:\"count() as total\"",
            "in:cameras lifecycle_state:gone",
        ] {
            let result = super::to_sql_and_params(&plan(query), None);
            assert!(
                matches!(result, Err(ServiceError::Forbidden(_))),
                "{query}: {result:?}"
            );
        }
    }

    #[test]
    fn device_group_scope_restricts_rows_and_counts_alike() {
        let group = "00000000-0000-4000-8000-000000000001".to_string();
        let scope = CameraScope::DeviceGroups(vec![group.clone()]);
        let restriction = "WHERE EXISTS (SELECT 1 FROM platform.device_group_memberships AS granted \
             WHERE granted.device_uid = cs.device_uid \
             AND granted.device_group_id = ANY($1::text[]::uuid[])) AND ";

        for query in [
            "in:cameras vendor:acme sort:vendor:desc limit:5",
            "in:cameras include_retired:true vendor:acme limit:5",
            "in:cameras vendor:acme stats:\"count() as total\"",
            "in:cameras vendor:acme stats:\"count() as total by region\"",
        ] {
            let (sql, binds) = super::to_sql_and_params(&plan(query), Some(&scope)).expect("sql");
            assert!(sql.contains(restriction), "{query}: {sql}");
            assert!(
                matches!(&binds[0], BindParam::TextArray(ids) if ids == std::slice::from_ref(&group)),
                "{query}: {binds:?}"
            );
            assert!(sql.contains("cs.vendor = $2"), "{query}: {sql}");
        }

        let (sql, _) = to_sql_and_params(&plan("in:cameras limit:5")).expect("sql");
        assert!(!sql.contains("device_group_memberships"), "{sql}");
    }

    #[test]
    fn device_filters_bind_in_query_order() {
        let (sql, binds) = to_sql_and_params(&plan(
            "in:cameras tags.Gate:B12 region:west model:(m1,m2) group:\"Gate B12\" limit:5",
        ))
        .expect("sql");
        for fragment in [
            "(SELECT d.tags ->> $1::text FROM platform.ocsf_devices AS d WHERE d.uid = cs.device_uid) = $2",
            "(SELECT d.region FROM platform.ocsf_devices AS d WHERE d.uid = cs.device_uid) = $3",
            "(SELECT d.model FROM platform.ocsf_devices AS d WHERE d.uid = cs.device_uid) = ANY($4)",
            "ARRAY[g.id::text, g.name::text] && $5::text[]",
            "JOIN subtree ON child.parent_id = subtree.id",
            "LIMIT $6 OFFSET $7",
        ] {
            assert!(sql.contains(fragment), "missing {fragment}: {sql}");
        }
        assert!(
            matches!(&binds[0], BindParam::Text(key) if key == "Gate"),
            "tag keys keep their case: {binds:?}"
        );
        assert_eq!(binds.len(), 7);

        let (sql, _) = to_sql_and_params(&plan("in:cameras !group:west limit:5")).expect("sql");
        assert!(sql.contains("NOT (cs.device_uid IN ("), "{sql}");
        assert!(to_sql_and_params(&plan("in:cameras group:>west limit:5")).is_err());
    }

    #[test]
    fn stats_group_by_supported_fields_only() {
        let (sql, binds) = to_sql_and_params(&plan(
            "in:cameras stats:\"count() as total by lifecycle_state, model\" limit:5",
        ))
        .expect("sql");
        assert!(
            sql.contains("jsonb_build_object('lifecycle_state', g0, 'model', g1, 'total', n)"),
            "{sql}"
        );
        assert!(sql.contains(HIDES_RETIRED), "{sql}");
        assert!(sql.contains("GROUP BY 1, 2"), "{sql}");
        assert!(
            sql.ends_with("ORDER BY n DESC, g0, g1 LIMIT $1 OFFSET $2"),
            "{sql}"
        );
        assert_eq!(binds.len(), 2);

        for stats in [
            "count() as total by source_url",
            "count() as total by",
            "sum(id) as total",
            "count() as to'tal",
            "count() as vendor by vendor",
            "count() as availability_status by status",
            "count() as total by region, region",
            "count() as total by agent_id, assigned_agent_id",
        ] {
            let query = format!("in:cameras stats:\"{stats}\"");
            assert!(to_sql_and_params(&plan(&query)).is_err(), "{stats}");
        }
    }

    #[test]
    fn stats_follow_an_explicit_sort_on_a_group_field_or_the_count() {
        let stats_sql = |query: &str| to_sql_and_params(&plan(query)).map(|(sql, _)| sql);

        let sql = stats_sql(
            "in:cameras stats:\"count() as total by vendor, region\" sort:region:asc limit:1",
        )
        .expect("sql");
        assert!(
            sql.ends_with("ORDER BY g1 ASC, g0, g1 LIMIT $1 OFFSET $2"),
            "{sql}"
        );

        let sql = stats_sql("in:cameras stats:\"count() as total by vendor\" sort:total:asc")
            .expect("sql");
        assert!(
            sql.ends_with("ORDER BY n ASC, g0 LIMIT $1 OFFSET $2"),
            "{sql}"
        );

        let sql = stats_sql("in:cameras stats:\"count() as total\" sort:total:desc").expect("sql");
        assert!(sql.ends_with("ORDER BY n DESC LIMIT $1 OFFSET $2"), "{sql}");

        for query in [
            "in:cameras stats:\"count() as total by vendor\" sort:display_name:asc",
            "in:cameras stats:\"count() as total by vendor\" sort:region:asc",
            "in:cameras stats:\"count() as total\" sort:vendor:asc",
        ] {
            assert!(
                matches!(stats_sql(query), Err(ServiceError::InvalidRequest(_))),
                "{query}"
            );
        }
    }
}
