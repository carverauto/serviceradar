//! `in:transceivers`:
//! Optical transceiver DOM inventory, mutually exclusive `health` states
//! (`ok`, `warning`, `alert`, `no_readings`), directional `rx_margin_db` /
//! `tx_margin_db` comparisons, and independent `<3 dB` directional margin flags.

use super::{BindParam, QueryPlan};
use crate::{
    error::{Result, ServiceError},
    models::TransceiverRow,
    parser::{Entity, Filter, FilterOp, OrderClause, OrderDirection},
    schema::device_transceivers::dsl::{
        bias_ma as col_bias_ma, device_transceivers, device_uid as col_device_uid,
        form_factor as col_form_factor, health as col_health, if_index as col_if_index,
        if_name as col_if_name, last_observed_at as col_last_observed_at,
        part_number as col_part_number, rx_high_margin as col_rx_high_margin,
        rx_low_margin as col_rx_low_margin, rx_margin_db as col_rx_margin_db,
        rx_power_dbm as col_rx_power_dbm, serial_number as col_serial_number,
        source as col_source, temp_c as col_temp_c, tx_high_margin as col_tx_high_margin,
        tx_low_margin as col_tx_low_margin, tx_margin_db as col_tx_margin_db,
        tx_power_dbm as col_tx_power_dbm, vendor as col_vendor, voltage_v as col_voltage_v,
    },
};
use diesel::PgTextExpressionMethods;
use diesel::pg::Pg;
use diesel::prelude::*;
use diesel::query_builder::{AsQuery, BoxedSelectStatement, FromClause};
use diesel_async::{AsyncPgConnection, RunQueryDsl};

const ENTITY: &str = "transceivers";

type TransceiversTable = crate::schema::device_transceivers::table;
type TransceiversQuery<'a> =
    BoxedSelectStatement<'a, <TransceiversTable as AsQuery>::SqlType, FromClause<TransceiversTable>, Pg>;

pub(super) async fn execute(
    conn: &mut AsyncPgConnection,
    plan: &QueryPlan,
) -> Result<Vec<serde_json::Value>> {
    ensure_entity(plan)?;
    super::reject_stats(plan, ENTITY)?;
    let query = build_query(plan)?;
    let rows: Vec<TransceiverRow> = query
        .select(TransceiverRow::as_select())
        .limit(plan.limit)
        .offset(plan.offset)
        .load::<TransceiverRow>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;
    Ok(rows.into_iter().map(TransceiverRow::into_json).collect())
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
        Entity::Transceivers => Ok(()),
        _ => Err(ServiceError::InvalidRequest(format!(
            "entity not supported by {ENTITY} query"
        ))),
    }
}

fn build_query(plan: &QueryPlan) -> Result<TransceiversQuery<'static>> {
    let mut query = device_transceivers.into_boxed::<Pg>();
    for filter in &plan.filters {
        query = apply_filter(query, filter)?;
    }
    Ok(apply_ordering(query, &plan.order))
}

fn parse_f64(filter: &Filter) -> Result<f64> {
    let raw = filter.value.as_scalar()?;
    raw.parse::<f64>().map_err(|_| {
        ServiceError::InvalidRequest(format!(
            "expected numeric value for {}, got '{raw}'",
            filter.field
        ))
    })
}

fn parse_i32(filter: &Filter) -> Result<i32> {
    let raw = filter.value.as_scalar()?;
    raw.parse::<i32>().map_err(|_| {
        ServiceError::InvalidRequest(format!(
            "expected integer value for {}, got '{raw}'",
            filter.field
        ))
    })
}

fn parse_bool(filter: &Filter) -> Result<bool> {
    super::mtr_traces::parse_bool(filter.value.as_scalar()?)
}

fn apply_filter<'a>(
    mut query: TransceiversQuery<'a>,
    filter: &Filter,
) -> Result<TransceiversQuery<'a>> {
    macro_rules! bool_filter {
        ($col:expr) => {{
            let v = parse_bool(filter)?;
            match filter.op {
                FilterOp::Eq => query.filter($col.eq(v)),
                FilterOp::NotEq => query.filter($col.ne(v)),
                _ => {
                    return Err(ServiceError::InvalidRequest(format!(
                        "{} only supports equality comparisons",
                        filter.field
                    )));
                }
            }
        }};
    }
    match filter.field.as_str() {
        "device_uid" | "device_id" => {
            query = apply_text_filter!(query, filter, col_device_uid)?;
        }
        "if_name" => query = apply_text_filter!(query, filter, col_if_name)?,
        "form_factor" => query = apply_text_filter!(query, filter, col_form_factor)?,
        "vendor" => query = apply_text_filter!(query, filter, col_vendor)?,
        "part_number" => query = apply_text_filter!(query, filter, col_part_number)?,
        "serial_number" => query = apply_text_filter!(query, filter, col_serial_number)?,
        "health" => query = apply_text_filter!(query, filter, col_health)?,
        "source" => query = apply_text_filter!(query, filter, col_source)?,
        "if_index" => {
            let v = parse_i32(filter)?;
            query = apply_ordered_filter!(query, filter, col_if_index, v)?;
        }
        "rx_margin_db" => {
            let v = parse_f64(filter)?;
            query = apply_ordered_filter!(query, filter, col_rx_margin_db, v)?;
        }
        "tx_margin_db" => {
            let v = parse_f64(filter)?;
            query = apply_ordered_filter!(query, filter, col_tx_margin_db, v)?;
        }
        "rx_power_dbm" => {
            let v = parse_f64(filter)?;
            query = apply_ordered_filter!(query, filter, col_rx_power_dbm, v)?;
        }
        "tx_power_dbm" => {
            let v = parse_f64(filter)?;
            query = apply_ordered_filter!(query, filter, col_tx_power_dbm, v)?;
        }
        "temp_c" => {
            let v = parse_f64(filter)?;
            query = apply_ordered_filter!(query, filter, col_temp_c, v)?;
        }
        "bias_ma" => {
            let v = parse_f64(filter)?;
            query = apply_ordered_filter!(query, filter, col_bias_ma, v)?;
        }
        "voltage_v" => {
            let v = parse_f64(filter)?;
            query = apply_ordered_filter!(query, filter, col_voltage_v, v)?;
        }
        "rx_low_margin" => query = bool_filter!(col_rx_low_margin),
        "rx_high_margin" => query = bool_filter!(col_rx_high_margin),
        "tx_low_margin" => query = bool_filter!(col_tx_low_margin),
        "tx_high_margin" => query = bool_filter!(col_tx_high_margin),
        other => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported filter field for {ENTITY}: '{other}'"
            )));
        }
    }
    Ok(query)
}

fn collect_filter_params(params: &mut Vec<BindParam>, filter: &Filter) -> Result<()> {
    match filter.field.as_str() {
        "device_uid" | "device_id" | "if_name" | "form_factor" | "vendor" | "part_number"
        | "serial_number" | "health" | "source" => match filter.op {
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
        "if_index" => {
            params.push(BindParam::Int(i64::from(parse_i32(filter)?)));
            Ok(())
        }
        "rx_margin_db" | "tx_margin_db" | "rx_power_dbm" | "tx_power_dbm" | "temp_c"
        | "bias_ma" | "voltage_v" => {
            params.push(BindParam::Float(parse_f64(filter)?));
            Ok(())
        }
        "rx_low_margin" | "rx_high_margin" | "tx_low_margin" | "tx_high_margin" => {
            params.push(BindParam::Bool(parse_bool(filter)?));
            Ok(())
        }
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported filter field for {ENTITY}: '{other}'"
        ))),
    }
}

fn apply_ordering<'a>(
    mut query: TransceiversQuery<'a>,
    order: &[OrderClause],
) -> TransceiversQuery<'a> {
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
            "rx_margin_db" => by_nullable!(col_rx_margin_db),
            "tx_margin_db" => by_nullable!(col_tx_margin_db),
            "rx_power_dbm" => by_nullable!(col_rx_power_dbm),
            "tx_power_dbm" => by_nullable!(col_tx_power_dbm),
            "temp_c" => by_nullable!(col_temp_c),
            "bias_ma" => by_nullable!(col_bias_ma),
            "health" => by!(col_health),
            "if_name" => by!(col_if_name),
            "device_uid" | "device_id" => by!(col_device_uid),
            "last_observed_at" => by_nullable!(col_last_observed_at),
            _ => continue,
        };
        applied = true;
    }

    if !applied {
        query = query
            .order(col_rx_margin_db.asc().nulls_last())
            .then_order_by(col_tx_margin_db.asc().nulls_last())
            .then_order_by(col_if_name.asc());
    }
    query
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{parser::parse, query::build_query_plan};

    #[test]
    fn rx_margin_db_filter_and_sort_compiles() {
        let config = crate::config::AppConfig::embedded("postgres://localhost/sr".into());
        let query = "in:transceivers rx_margin_db:<=3 sort:rx_margin_db:asc limit:50";
        let req = crate::query::QueryRequest {
            query: query.into(),
            limit: None,
            cursor: None,
            direction: crate::query::QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };
        let plan = build_query_plan(&config, &req, parse(query).unwrap()).unwrap();
        let (sql, params) = to_sql_and_params(&plan).unwrap();
        assert!(sql.contains(r#"FROM "device_transceivers""#), "{sql}");
        assert!(sql.contains(r#""rx_margin_db" <= $1"#), "{sql}");
        assert!(sql.contains(r#"ORDER BY "device_transceivers"."rx_margin_db" ASC"#), "{sql}");
        assert!(matches!(params[0], BindParam::Float(v) if (v - 3.0).abs() < 1e-6));
    }

    #[test]
    fn explicit_desc_numeric_sorts_place_nulls_last() {
        let config = crate::config::AppConfig::embedded("postgres://localhost/sr".into());
        for field in [
            "rx_margin_db",
            "tx_margin_db",
            "rx_power_dbm",
            "tx_power_dbm",
            "temp_c",
            "bias_ma",
        ] {
            let query = format!("in:transceivers sort:{field}:desc limit:10");
            let req = crate::query::QueryRequest {
                query: query.clone(),
                limit: None,
                cursor: None,
                direction: crate::query::QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            };
            let plan = build_query_plan(&config, &req, parse(&query).unwrap()).unwrap();
            let (sql, _) = to_sql_and_params(&plan).unwrap();
            assert!(
                sql.contains(&format!(
                    r#"ORDER BY "device_transceivers"."{field}" DESC NULLS LAST"#
                )),
                "{sql}"
            );
        }
    }
}
