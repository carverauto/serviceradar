//! `in:device_hardware_entities`.

use super::{BindParam, QueryPlan};
use crate::{
    error::{Result, ServiceError},
    models::DeviceHardwareEntityRow,
    parser::{Entity, Filter, FilterOp, OrderClause, OrderDirection},
    schema::device_hardware_entities::dsl::{
        device_hardware_entities, device_uid as col_device_uid, entity_class as col_entity_class,
        entity_index as col_entity_index, is_fru as col_is_fru, model_name as col_model_name,
        name as col_name, serial_number as col_serial_number, status as col_status,
        vendor as col_vendor,
    },
};
use diesel::PgTextExpressionMethods;
use diesel::pg::Pg;
use diesel::prelude::*;
use diesel::query_builder::{AsQuery, BoxedSelectStatement, FromClause};
use diesel_async::{AsyncPgConnection, RunQueryDsl};

const ENTITY: &str = "device_hardware_entities";

type EntitiesTable = crate::schema::device_hardware_entities::table;
type EntitiesQuery<'a> =
    BoxedSelectStatement<'a, <EntitiesTable as AsQuery>::SqlType, FromClause<EntitiesTable>, Pg>;

pub(super) async fn execute(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<serde_json::Value>> {
    ensure_entity(plan)?;
    super::reject_stats(plan, ENTITY)?;
    let rows: Vec<DeviceHardwareEntityRow> = build_query(plan)?
        .select(DeviceHardwareEntityRow::as_select())
        .limit(plan.limit)
        .offset(plan.offset)
        .load::<DeviceHardwareEntityRow>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;
    Ok(rows
        .into_iter()
        .map(DeviceHardwareEntityRow::into_json)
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
        Entity::DeviceHardwareEntities => Ok(()),
        _ => Err(ServiceError::InvalidRequest(format!(
            "entity not supported by {ENTITY} query"
        ))),
    }
}

fn build_query(plan: &QueryPlan) -> Result<EntitiesQuery<'static>> {
    let mut query = device_hardware_entities.into_boxed::<Pg>();
    for filter in &plan.filters {
        query = match filter.field.as_str() {
            "device_uid" | "device_id" => apply_text_filter!(query, filter, col_device_uid)?,
            "entity_index" => apply_text_filter!(query, filter, col_entity_index)?,
            "name" => apply_text_filter!(query, filter, col_name)?,
            "entity_class" => apply_text_filter!(query, filter, col_entity_class)?,
            "vendor" => apply_text_filter!(query, filter, col_vendor)?,
            "model_name" => apply_text_filter!(query, filter, col_model_name)?,
            "serial_number" => apply_text_filter!(query, filter, col_serial_number)?,
            "status" => apply_text_filter!(query, filter, col_status)?,
            "is_fru" => {
                let v = super::mtr_traces::parse_bool(filter.value.as_scalar()?)?;
                match filter.op {
                    FilterOp::Eq => query.filter(col_is_fru.eq(v)),
                    FilterOp::NotEq => query.filter(col_is_fru.ne(v)),
                    _ => {
                        return Err(ServiceError::InvalidRequest(
                            "is_fru only supports equality comparisons".into(),
                        ));
                    }
                }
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
        "device_uid" | "device_id" | "entity_index" | "name" | "entity_class" | "vendor"
        | "model_name" | "serial_number" | "status" => match filter.op {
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
        "is_fru" => {
            params.push(BindParam::Bool(super::mtr_traces::parse_bool(
                filter.value.as_scalar()?,
            )?));
            Ok(())
        }
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for {ENTITY}: '{other}'"
        ))),
    }
}

fn apply_ordering<'a>(
    mut query: EntitiesQuery<'a>,
    order: &[OrderClause],
) -> EntitiesQuery<'a> {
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
            "entity_class" => by!(col_entity_class),
            "name" => by!(col_name),
            "serial_number" => by_nullable!(col_serial_number),
            "status" => by!(col_status),
            _ => continue,
        };
        applied = true;
    }
    if !applied {
        query = query
            .order(col_entity_class.asc())
            .then_order_by(col_name.asc());
    }
    query
}
