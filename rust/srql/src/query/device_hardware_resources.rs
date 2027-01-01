//! `in:device_hardware_resources`.

use super::{BindParam, QueryPlan};
use crate::{
    error::{Result, ServiceError},
    models::DeviceHardwareResourceRow,
    parser::{Entity, Filter, FilterOp, OrderClause, OrderDirection},
    schema::device_hardware_resources::dsl::{
        category as col_category, device_hardware_resources, device_uid as col_device_uid,
        name as col_name, resource_key as col_resource_key, source as col_source,
        status as col_status, utilization_pct as col_utilization_pct,
    },
};
use diesel::PgTextExpressionMethods;
use diesel::pg::Pg;
use diesel::prelude::*;
use diesel::query_builder::{AsQuery, BoxedSelectStatement, FromClause};
use diesel_async::{AsyncPgConnection, RunQueryDsl};

const ENTITY: &str = "device_hardware_resources";

type ResourcesTable = crate::schema::device_hardware_resources::table;
type ResourcesQuery<'a> =
    BoxedSelectStatement<'a, <ResourcesTable as AsQuery>::SqlType, FromClause<ResourcesTable>, Pg>;

pub(super) async fn execute(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<serde_json::Value>> {
    ensure_entity(plan)?;
    super::reject_stats(plan, ENTITY)?;
    let rows: Vec<DeviceHardwareResourceRow> = build_query(plan)?
        .select(DeviceHardwareResourceRow::as_select())
        .limit(plan.limit)
        .offset(plan.offset)
        .load::<DeviceHardwareResourceRow>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;
    Ok(rows
        .into_iter()
        .map(DeviceHardwareResourceRow::into_json)
        .collect())
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    ensure_entity(plan)?;
    super::reject_stats(plan, ENTITY)?;
    let query = build_query(plan)?.limit(plan.limit).offset(plan.offset);
    let sql = super::diesel_sql(&query)?;
    let mut params = Vec::new();
    for filter in &plan.filters {
        collect_filter_params(&mut params, filter)?;
    }
    super::reconcile_limit_offset_binds(&sql, &mut params, plan.limit, plan.offset)?;
    Ok((sql, params))
}

fn ensure_entity(plan: &QueryPlan) -> Result<()> {
    match plan.entity {
        Entity::DeviceHardwareResources => Ok(()),
        _ => Err(ServiceError::InvalidRequest(format!(
            "entity not supported by {ENTITY} query"
        ))),
    }
}

fn build_query(plan: &QueryPlan) -> Result<ResourcesQuery<'static>> {
    let mut query = device_hardware_resources.into_boxed::<Pg>();
    for filter in &plan.filters {
        query = match filter.field.as_str() {
            "device_uid" | "device_id" => apply_text_filter!(query, filter, col_device_uid)?,
            "resource_key" => apply_text_filter!(query, filter, col_resource_key)?,
            "name" => apply_text_filter!(query, filter, col_name)?,
            "category" => apply_text_filter!(query, filter, col_category)?,
            "status" => apply_text_filter!(query, filter, col_status)?,
            "source" => apply_text_filter!(query, filter, col_source)?,
            "utilization_pct" => {
                let v = filter.value.as_scalar()?.parse::<f64>().map_err(|_| {
                    ServiceError::InvalidRequest("expected numeric value for utilization_pct".into())
                })?;
                apply_ordered_filter!(query, filter, col_utilization_pct, v)?
            }
            other => {
                return Err(ServiceError::InvalidRequest(format!(
                    "unsupported filter field for {ENTITY}: '{other}'"
                )));
            }
        };
    }
    Ok(apply_ordering(query, &plan.order))
}

fn collect_filter_params(params: &mut Vec<BindParam>, filter: &Filter) -> Result<()> {
    match filter.field.as_str() {
        "device_uid" | "device_id" | "resource_key" | "name" | "category" | "status"
        | "source" => match filter.op {
            FilterOp::Eq | FilterOp::NotEq | FilterOp::Like | FilterOp::NotLike => {
                params.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
                Ok(())
            }
            FilterOp::In | FilterOp::NotIn => {
                let values = filter.value.as_list()?.to_vec();
                if !values.is_empty() {
                    params.push(BindParam::TextArray(values));
                }
                Ok(())
            }
            _ => Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for text filter: {:?}",
                filter.op
            ))),
        },
        "utilization_pct" => {
            let v = filter.value.as_scalar()?.parse::<f64>().map_err(|_| {
                ServiceError::InvalidRequest("expected numeric value for utilization_pct".into())
            })?;
            params.push(BindParam::Float(v));
            Ok(())
        }
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for {ENTITY}: '{other}'"
        ))),
    }
}

fn apply_ordering<'a>(
    mut query: ResourcesQuery<'a>,
    order: &[OrderClause],
) -> ResourcesQuery<'a> {
    let mut applied = false;
    for clause in order {
        macro_rules! by {
            ($col:expr) => {
                match (clause.direction, applied) {
                    (OrderDirection::Asc, false) => query.order($col.asc()),
                    (OrderDirection::Desc, false) => query.order($col.desc()),
                    (OrderDirection::Asc, true) => query.then_order_by($col.asc()),
                    (OrderDirection::Desc, true) => query.then_order_by($col.desc()),
                }
            };
        }
        macro_rules! by_nullable {
            ($col:expr) => {
                match (clause.direction, applied) {
                    (OrderDirection::Asc, false) => query.order($col.asc().nulls_last()),
                    (OrderDirection::Desc, false) => query.order($col.desc().nulls_last()),
                    (OrderDirection::Asc, true) => query.then_order_by($col.asc().nulls_last()),
                    (OrderDirection::Desc, true) => query.then_order_by($col.desc().nulls_last()),
                }
            };
        }
        query = match clause.field.as_str() {
            "utilization_pct" => by_nullable!(col_utilization_pct),
            "category" => by!(col_category),
            "name" => by!(col_name),
            "status" => by!(col_status),
            _ => continue,
        };
        applied = true;
    }
    if !applied {
        query = query
            .order(col_utilization_pct.desc().nulls_last())
            .then_order_by(col_name.asc());
    }
    query
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{parser::parse, query::build_query_plan};

    #[test]
    fn explicit_desc_utilization_sort_places_nulls_last() {
        let config = crate::config::AppConfig::embedded("postgres://localhost/sr".into());
        let query = "in:device_hardware_resources sort:utilization_pct:desc limit:10";
        let req = crate::query::QueryRequest {
            query: query.into(),
            limit: None,
            cursor: None,
            direction: crate::query::QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };
        let plan = build_query_plan(&config, &req, parse(query).unwrap()).unwrap();
        let (sql, _) = to_sql_and_params(&plan).unwrap();
        assert!(
            sql.contains(
                r#"ORDER BY "device_hardware_resources"."utilization_pct" DESC NULLS LAST"#
            ),
            "{sql}"
        );
    }
}
