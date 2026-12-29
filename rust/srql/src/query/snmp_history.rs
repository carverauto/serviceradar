//! Exact SNMP history is identified by device, column and the complete index.
//! Only raw samples carry OID metadata. Neither the series key nor an interface
//! number identifies an arbitrary WALK row or distinguishes it from a GET.
use super::{BindParam, QueryPlan, bind_sql_param, starrocks};
use crate::{
    error::{Result, ServiceError},
    jsonb::DbJson,
    parser::{Entity, FilterOp, OrderDirection},
};
use chrono::{Duration, Utc};
use diesel::{pg::Pg, sql_query, sql_types::Jsonb};
use diesel_async::{AsyncPgConnection, RunQueryDsl};

const SELECTOR: &str = "SNMP history requires one exact device_id, base_oid and oid_index";

fn exact<'a>(plan: &'a QueryPlan, field: &str) -> Result<&'a str> {
    plan.filters
        .iter()
        .find(|f| f.field == field && matches!(f.op, FilterOp::Eq))
        .ok_or_else(|| ServiceError::InvalidRequest(SELECTOR.into()))?
        .value
        .as_scalar()
}

fn valid_oid(oid: &str) -> bool {
    let mut arcs = oid.split('.');
    let root = arcs.next();
    let second = arcs.next().and_then(|arc| arc.parse::<u32>().ok());
    let valid_root = matches!(
        (root, second),
        (Some("0" | "1"), Some(0..=39)) | (Some("2"), Some(_))
    );
    valid_root
        && oid.split('.').count() <= 128
        && oid
            .split('.')
            .all(|arc| arc.bytes().all(|b| b.is_ascii_digit()) && arc.parse::<u32>().is_ok())
}

pub(super) struct History {
    pub sql: String,
    pub params: Vec<BindParam>,
}

pub(super) fn compile(plan: &QueryPlan, database: Option<&str>) -> Result<Option<History>> {
    if plan.entity != Entity::SnmpMetrics
        || !plan
            .filters
            .iter()
            .any(|f| matches!(f.field.as_str(), "base_oid" | "oid_index"))
    {
        return Ok(None);
    }
    if plan.stats.is_some() || plan.downsample.is_some() || plan.rollup_stats.is_some() {
        return Err(ServiceError::InvalidRequest(
            "exact SNMP history supports raw samples only".into(),
        ));
    }
    if plan.filters.len() != 3 {
        return Err(ServiceError::InvalidRequest(SELECTOR.into()));
    }
    let device = exact(plan, "device_id")?;
    let base = exact(plan, "base_oid")?;
    let base = base.strip_prefix('.').unwrap_or(base);
    let index = exact(plan, "oid_index")?;
    // An exact GET already names the full instance, including a positive
    // last arc if a profile targets a specific row without walking a table.
    let instance = if index.is_empty() {
        base.to_owned()
    } else {
        format!("{base}.{index}")
    };
    if device.trim().is_empty()
        || device.contains(['%', '*'])
        || device.chars().any(char::is_control)
        || !valid_oid(base)
        || !valid_oid(&instance)
    {
        return Err(ServiceError::InvalidRequest(
            "invalid SNMP device, base OID or index".into(),
        ));
    }
    let direction = match plan.order.as_slice() {
        [] => "DESC",
        [clause] if clause.field == "timestamp" => match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        },
        _ => {
            return Err(ServiceError::InvalidRequest(
                "exact SNMP history can only sort by timestamp".into(),
            ));
        }
    };

    // Match the warehouse's one-hour default on both stores. A half-open
    // interval prevents duplicate boundary samples in adjacent windows.
    let (start, end) = match &plan.time_range {
        Some(range) => (range.start, range.end),
        None => {
            let end = Utc::now();
            (end - Duration::hours(1), end)
        }
    };
    let mut params = vec![BindParam::timestamptz(start), BindParam::timestamptz(end)];
    let (table, time, lower, upper) = match database {
        Some(db) => {
            starrocks::validate_identifier(db)?;
            (
                format!("{db}.timeseries_metrics"),
                "`timestamp`",
                format!("'{}'", start.format("%Y-%m-%d %H:%M:%S%.6f")),
                format!("'{}'", end.format("%Y-%m-%d %H:%M:%S%.6f")),
            )
        }
        None => (
            "timeseries_metrics".to_owned(),
            "timestamp",
            "$1".into(),
            "$2".into(),
        ),
    };
    let metadata = |key: &str| match database {
        Some(_) => format!("get_json_string(metadata, '$.{key}')"),
        None => format!("(metadata ->> '{key}')"),
    };
    let mut text = |value: &str| match database {
        Some(_) => starrocks::sql_literal(value),
        None => {
            params.push(BindParam::Text(value.to_owned()));
            format!("${}::text", params.len())
        }
    };
    let oid = metadata("oid");
    // The agent omits empty GET indexes from protobuf metadata.
    let row = format!("COALESCE({}, '')", metadata("oid_index"));
    let sql = format!(
        "SELECT {time}, gateway_id, agent_id, series_key, metric_type, metric_name, device_id, \
         value, unit, scale, is_delta, counter_width, {oid} AS oid, {} AS base_oid, \
         {row} AS oid_index, {} AS data_type, {} AS snmp_profile_id \
         FROM {table} WHERE {time} >= {lower} AND {time} < {upper} \
         AND metric_type = 'snmp' AND device_id = {} \
         AND {oid} IN ({}, {}) AND {row} = {} \
         ORDER BY {time} {direction}, gateway_id ASC, series_key ASC LIMIT {} OFFSET {}",
        text(base),
        metadata("data_type"),
        metadata("snmp_profile_id"),
        text(device),
        text(&instance),
        text(&format!(".{instance}")),
        text(index),
        plan.limit,
        plan.offset
    );
    Ok(Some(History { sql, params }))
}

#[derive(diesel::QueryableByName)]
struct Sample {
    #[diesel(sql_type = Jsonb)]
    payload: DbJson,
}

impl History {
    pub async fn execute(self, conn: &mut AsyncPgConnection) -> Result<Vec<serde_json::Value>> {
        let mut query = sql_query(format!(
            "SELECT to_jsonb(sample) AS payload FROM ({}) sample",
            self.sql
        ))
        .into_boxed::<Pg>();
        for param in self.params {
            query = bind_sql_param(query, param)?;
        }
        let rows = query
            .load::<Sample>(conn)
            .await
            .map_err(|err| ServiceError::Internal(err.into()))?;
        Ok(rows.into_iter().map(|row| row.payload.into()).collect())
    }
}
