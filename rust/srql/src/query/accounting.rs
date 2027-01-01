//! SRQL execution for traffic accounting and datacenter power entities:
//! `billing_accounts`, `billing_periods`, `power_topology`,
//! `power_billing_accounts`, and `power_metrics`.
//!
//! Uses a single SQL builder (`to_sql_and_params`) shared by `translate` and
//! `execute` with typed JSONB payload projection so joined fields such as
//! `billing_periods.account_name` are first-class columns.

use super::{BindParam, QueryPlan, bind_sql_param, rewrite_placeholders};
use crate::{
    error::{Result, ServiceError},
    jsonb::DbJson,
    parser::{Entity, Filter, FilterOp, OrderClause, OrderDirection},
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

#[derive(Clone, Copy)]
enum FieldKind {
    Text,
    Int,
    Float,
    Bool,
    Uuid,
    Timestamp,
}

struct EntitySpec {
    from_sql: &'static str,
    payload_sql: &'static str,
    default_order: &'static str,
    time_column: Option<&'static str>,
    fields: &'static [(&'static str, &'static str, FieldKind)],
}

const BILLING_ACCOUNTS_SPEC: EntitySpec = EntitySpec {
    from_sql: "platform.billing_accounts ba",
    payload_sql: "jsonb_build_object(\
        'id', ba.id, \
        'name', ba.name, \
        'customer_name', ba.customer_name, \
        'account_type', ba.account_type, \
        'calculation_method', ba.calculation_method, \
        'commitment_bps', ba.commitment_bps, \
        'currency', ba.currency, \
        'rate_per_mbps', ba.rate_per_mbps, \
        'billing_day', ba.billing_day, \
        'status', ba.status, \
        'auto_email_on_close', ba.auto_email_on_close, \
        'inserted_at', ba.inserted_at, \
        'updated_at', ba.updated_at\
    )",
    default_order: "ba.name ASC",
    time_column: Some("ba.updated_at"),
    fields: &[
        ("id", "ba.id", FieldKind::Uuid),
        ("name", "ba.name", FieldKind::Text),
        ("customer_name", "ba.customer_name", FieldKind::Text),
        ("account_type", "ba.account_type", FieldKind::Text),
        (
            "calculation_method",
            "ba.calculation_method",
            FieldKind::Text,
        ),
        ("commitment_bps", "ba.commitment_bps", FieldKind::Int),
        ("currency", "ba.currency", FieldKind::Text),
        ("billing_day", "ba.billing_day", FieldKind::Int),
        ("status", "ba.status", FieldKind::Text),
        (
            "auto_email_on_close",
            "ba.auto_email_on_close",
            FieldKind::Bool,
        ),
        ("inserted_at", "ba.inserted_at", FieldKind::Timestamp),
        ("updated_at", "ba.updated_at", FieldKind::Timestamp),
    ],
};

const BILLING_PERIODS_SPEC: EntitySpec = EntitySpec {
    from_sql: "platform.billing_periods bp JOIN platform.billing_accounts ba ON ba.id = bp.billing_account_id",
    payload_sql: "jsonb_build_object(\
        'id', bp.id, \
        'billing_account_id', bp.billing_account_id, \
        'account_name', ba.name, \
        'customer_name', ba.customer_name, \
        'period_start', bp.period_start, \
        'period_end', bp.period_end, \
        'status', bp.status, \
        'calculation_method', bp.calculation_method, \
        'commitment_bps', bp.commitment_bps, \
        'p95_in_bps', bp.p95_in_bps, \
        'p95_out_bps', bp.p95_out_bps, \
        'p95_billable_bps', bp.p95_billable_bps, \
        'avg_in_bps', bp.avg_in_bps, \
        'avg_out_bps', bp.avg_out_bps, \
        'max_in_bps', bp.max_in_bps, \
        'max_out_bps', bp.max_out_bps, \
        'total_in_bytes', bp.total_in_bytes, \
        'total_out_bytes', bp.total_out_bytes, \
        'overage_bps', bp.overage_bps, \
        'headroom_bps', bp.headroom_bps, \
        'estimated_amount', bp.estimated_amount, \
        'observed_bucket_count', bp.observed_bucket_count, \
        'expected_bucket_count', bp.expected_bucket_count, \
        'incomplete_bucket_count', bp.incomplete_bucket_count, \
        'statement_artifact_ref', bp.statement_artifact_ref, \
        'statement_sha256', bp.statement_sha256, \
        'closed_at', bp.closed_at, \
        'email_dispatched_at', bp.email_dispatched_at, \
        'auto_email_dispatched_at', bp.auto_email_dispatched_at\
    )",
    default_order: "bp.period_start DESC, bp.overage_bps DESC",
    time_column: Some("bp.period_start"),
    fields: &[
        ("id", "bp.id", FieldKind::Uuid),
        (
            "billing_account_id",
            "bp.billing_account_id",
            FieldKind::Uuid,
        ),
        ("account_name", "ba.name", FieldKind::Text),
        ("customer_name", "ba.customer_name", FieldKind::Text),
        ("status", "bp.status", FieldKind::Text),
        (
            "calculation_method",
            "bp.calculation_method",
            FieldKind::Text,
        ),
        ("commitment_bps", "bp.commitment_bps", FieldKind::Int),
        ("p95_in_bps", "bp.p95_in_bps", FieldKind::Int),
        ("p95_out_bps", "bp.p95_out_bps", FieldKind::Int),
        ("p95_billable_bps", "bp.p95_billable_bps", FieldKind::Int),
        ("overage_bps", "bp.overage_bps", FieldKind::Int),
        ("headroom_bps", "bp.headroom_bps", FieldKind::Int),
        ("total_in_bytes", "bp.total_in_bytes", FieldKind::Int),
        ("total_out_bytes", "bp.total_out_bytes", FieldKind::Int),
        (
            "observed_bucket_count",
            "bp.observed_bucket_count",
            FieldKind::Int,
        ),
        (
            "expected_bucket_count",
            "bp.expected_bucket_count",
            FieldKind::Int,
        ),
        (
            "incomplete_bucket_count",
            "bp.incomplete_bucket_count",
            FieldKind::Int,
        ),
        ("period_start", "bp.period_start", FieldKind::Timestamp),
        ("period_end", "bp.period_end", FieldKind::Timestamp),
        ("closed_at", "bp.closed_at", FieldKind::Timestamp),
    ],
};

const POWER_TOPOLOGY_SPEC: EntitySpec = EntitySpec {
    from_sql: "platform.power_topology_edges pt",
    payload_sql: "jsonb_build_object(\
        'id', pt.id, \
        'source_uid', pt.source_uid, \
        'source_kind', pt.source_kind, \
        'source_label', pt.source_label, \
        'target_uid', pt.target_uid, \
        'target_kind', pt.target_kind, \
        'target_label', pt.target_label, \
        'phase', pt.phase, \
        'feed', pt.feed, \
        'rated_kw', pt.rated_kw, \
        'rated_amps', pt.rated_amps, \
        'inserted_at', pt.inserted_at, \
        'updated_at', pt.updated_at\
    )",
    default_order: "pt.source_kind ASC, pt.source_uid ASC, pt.target_uid ASC",
    time_column: Some("pt.updated_at"),
    fields: &[
        ("id", "pt.id", FieldKind::Uuid),
        ("source_uid", "pt.source_uid", FieldKind::Text),
        ("source_kind", "pt.source_kind", FieldKind::Text),
        ("source_label", "pt.source_label", FieldKind::Text),
        ("target_uid", "pt.target_uid", FieldKind::Text),
        ("target_kind", "pt.target_kind", FieldKind::Text),
        ("target_label", "pt.target_label", FieldKind::Text),
        ("phase", "pt.phase", FieldKind::Text),
        ("feed", "pt.feed", FieldKind::Text),
        ("rated_kw", "pt.rated_kw", FieldKind::Float),
        ("rated_amps", "pt.rated_amps", FieldKind::Float),
        ("inserted_at", "pt.inserted_at", FieldKind::Timestamp),
        ("updated_at", "pt.updated_at", FieldKind::Timestamp),
    ],
};

const POWER_BILLING_ACCOUNTS_SPEC: EntitySpec = EntitySpec {
    from_sql: "platform.power_billing_accounts pba",
    payload_sql: "jsonb_build_object(\
        'id', pba.id, \
        'name', pba.name, \
        'customer_name', pba.customer_name, \
        'scope_kind', pba.scope_kind, \
        'scope_ref', pba.scope_ref, \
        'target_device_uids', pba.target_device_uids, \
        'commitment_kw', pba.commitment_kw, \
        'kwh_rate', pba.kwh_rate, \
        'demand_kw_rate', pba.demand_kw_rate, \
        'currency', pba.currency, \
        'billing_day', pba.billing_day, \
        'auto_email_on_close', pba.auto_email_on_close, \
        'status', pba.status, \
        'inserted_at', pba.inserted_at, \
        'updated_at', pba.updated_at\
    )",
    default_order: "pba.name ASC",
    time_column: Some("pba.updated_at"),
    fields: &[
        ("id", "pba.id", FieldKind::Uuid),
        ("name", "pba.name", FieldKind::Text),
        ("customer_name", "pba.customer_name", FieldKind::Text),
        ("scope_kind", "pba.scope_kind", FieldKind::Text),
        ("scope_ref", "pba.scope_ref", FieldKind::Text),
        ("commitment_kw", "pba.commitment_kw", FieldKind::Float),
        ("currency", "pba.currency", FieldKind::Text),
        ("billing_day", "pba.billing_day", FieldKind::Int),
        ("status", "pba.status", FieldKind::Text),
        (
            "auto_email_on_close",
            "pba.auto_email_on_close",
            FieldKind::Bool,
        ),
        ("inserted_at", "pba.inserted_at", FieldKind::Timestamp),
        ("updated_at", "pba.updated_at", FieldKind::Timestamp),
    ],
};

const POWER_METRICS_SPEC: EntitySpec = EntitySpec {
    from_sql: "platform.timeseries_metrics tm",
    payload_sql: "jsonb_build_object(\
        'timestamp', tm.timestamp, \
        'device_id', tm.device_id, \
        'gateway_id', tm.gateway_id, \
        'agent_id', tm.agent_id, \
        'metric_name', tm.metric_name, \
        'metric_type', tm.metric_type, \
        'value', tm.value, \
        'unit', tm.unit, \
        'metadata', tm.metadata\
    )",
    default_order: "tm.timestamp DESC",
    time_column: Some("tm.timestamp"),
    fields: &[
        ("timestamp", "tm.timestamp", FieldKind::Timestamp),
        ("device_id", "tm.device_id", FieldKind::Text),
        ("gateway_id", "tm.gateway_id", FieldKind::Text),
        ("agent_id", "tm.agent_id", FieldKind::Text),
        ("metric_name", "tm.metric_name", FieldKind::Text),
        ("metric_type", "tm.metric_type", FieldKind::Text),
        ("unit", "tm.unit", FieldKind::Text),
        ("value", "tm.value", FieldKind::Float),
    ],
};

pub(super) async fn execute(conn: &mut AsyncPgConnection, plan: &QueryPlan) -> Result<Vec<Value>> {
    let query = execution_query(plan)?;
    let rows: Vec<JsonPayload> = query
        .load::<JsonPayload>(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;

    Ok(rows
        .into_iter()
        .map(|row| serde_json::Value::from(row.payload))
        .collect())
}

pub(super) fn execution_query(plan: &QueryPlan) -> Result<BoxedSqlQuery<'static, Pg, SqlQuery>> {
    let (sql, binds) = to_sql_and_params(plan)?;
    let mut query = sql_query(sql).into_boxed::<Pg>();
    for bind in binds {
        query = bind_sql_param(query, bind)?;
    }
    Ok(query)
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    let (spec, base_where) = spec_for(&plan.entity)?;
    super::reject_stats(plan, entity_name(&plan.entity))?;

    let mut where_parts = Vec::new();
    let mut binds = Vec::new();

    if let Some(clause) = base_where {
        where_parts.push(clause.to_string());
    }

    if let (Some(col), Some(range)) = (spec.time_column, &plan.time_range) {
        where_parts.push(format!("{col} >= ? AND {col} < ?"));
        binds.push(BindParam::timestamptz(range.start));
        binds.push(BindParam::timestamptz(range.end));
    }

    for filter in &plan.filters {
        apply_filter(spec, filter, &mut where_parts, &mut binds)?;
    }

    let where_sql = if where_parts.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", where_parts.join(" AND "))
    };

    let order_sql = build_order_sql(spec, &plan.order)?;

    binds.push(BindParam::Int(plan.limit));
    binds.push(BindParam::Int(plan.offset));

    let sql = format!(
        "SELECT {} AS payload FROM {}{} ORDER BY {} LIMIT ? OFFSET ?",
        spec.payload_sql, spec.from_sql, where_sql, order_sql
    );

    Ok((rewrite_placeholders(&sql), binds))
}

fn spec_for(entity: &Entity) -> Result<(&'static EntitySpec, Option<&'static str>)> {
    match entity {
        Entity::BillingAccounts => Ok((&BILLING_ACCOUNTS_SPEC, None)),
        Entity::BillingPeriods => Ok((&BILLING_PERIODS_SPEC, None)),
        Entity::PowerTopology => Ok((&POWER_TOPOLOGY_SPEC, None)),
        Entity::PowerBillingAccounts => Ok((&POWER_BILLING_ACCOUNTS_SPEC, None)),
        Entity::PowerMetrics => Ok((
            &POWER_METRICS_SPEC,
            Some("tm.metric_type = 'snmp' AND tm.metadata->>'telemetry_class' = 'power'"),
        )),
        _ => Err(ServiceError::InvalidRequest(
            "entity not supported by accounting query".into(),
        )),
    }
}

fn entity_name(entity: &Entity) -> &'static str {
    match entity {
        Entity::BillingAccounts => "billing_accounts",
        Entity::BillingPeriods => "billing_periods",
        Entity::PowerTopology => "power_topology",
        Entity::PowerBillingAccounts => "power_billing_accounts",
        Entity::PowerMetrics => "power_metrics",
        _ => "accounting",
    }
}

fn lookup_field(spec: &EntitySpec, raw: &str) -> Result<(&'static str, FieldKind)> {
    let key = raw.to_lowercase();
    spec.fields
        .iter()
        .find(|(name, _, _)| *name == key)
        .map(|(_, col, kind)| (*col, *kind))
        .ok_or_else(|| ServiceError::InvalidRequest(format!("unsupported filter field '{raw}'")))
}

fn apply_filter(
    spec: &EntitySpec,
    filter: &Filter,
    where_parts: &mut Vec<String>,
    binds: &mut Vec<BindParam>,
) -> Result<()> {
    let (col, kind) = lookup_field(spec, &filter.field)?;
    let raw = filter.value.as_scalar()?;

    let op_sql = match filter.op {
        FilterOp::Eq => "=",
        FilterOp::NotEq => "<>",
        FilterOp::Gt => ">",
        FilterOp::Gte => ">=",
        FilterOp::Lt => "<",
        FilterOp::Lte => "<=",
        FilterOp::Like => "ILIKE",
        FilterOp::NotLike => "NOT ILIKE",
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for field '{}'",
                filter.field
            )));
        }
    };

    let param = match kind {
        FieldKind::Text => BindParam::Text(raw.to_string()),
        FieldKind::Uuid => BindParam::Text(raw.to_string()),
        FieldKind::Int => BindParam::Int(raw.parse::<i64>().map_err(|_| {
            ServiceError::InvalidRequest(format!("invalid integer for '{}'", filter.field))
        })?),
        FieldKind::Float => BindParam::Float(raw.parse::<f64>().map_err(|_| {
            ServiceError::InvalidRequest(format!("invalid number for '{}'", filter.field))
        })?),
        FieldKind::Bool => BindParam::Bool(match raw.to_lowercase().as_str() {
            "true" | "1" | "yes" => true,
            "false" | "0" | "no" => false,
            _ => {
                return Err(ServiceError::InvalidRequest(format!(
                    "invalid boolean for '{}'",
                    filter.field
                )));
            }
        }),
        FieldKind::Timestamp => {
            let dt = chrono::DateTime::parse_from_rfc3339(raw)
                .map_err(|_| {
                    ServiceError::InvalidRequest(format!(
                        "invalid RFC3339 timestamp for '{}'",
                        filter.field
                    ))
                })?
                .with_timezone(&chrono::Utc);
            BindParam::timestamptz(dt)
        }
    };

    let rhs = if matches!(kind, FieldKind::Uuid) {
        "?::uuid"
    } else {
        "?"
    };
    where_parts.push(format!("{col} {op_sql} {rhs}"));
    binds.push(param);
    Ok(())
}

fn build_order_sql(spec: &EntitySpec, order: &[OrderClause]) -> Result<String> {
    if order.is_empty() {
        return Ok(spec.default_order.to_string());
    }

    let mut clauses = Vec::with_capacity(order.len());
    for clause in order {
        let (col, _) = lookup_field(spec, &clause.field)?;
        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        clauses.push(format!("{col} {dir}"));
    }

    Ok(clauses.join(", "))
}

#[cfg(test)]
mod tests {
    use crate::{
        config::AppConfig,
        query::{QueryRequest, translate::translate_request},
    };

    fn test_config() -> AppConfig {
        AppConfig::embedded("postgres://srql-test".to_string())
    }

    #[test]
    fn billing_periods_translates_filters_sort_and_binds_via_translate_request() {
        let cfg = test_config();
        let req = QueryRequest {
            query: "in:billing_periods overage_bps:>0 sort:overage_bps:desc limit:50".into(),
            limit: None,
            cursor: None,
            direction: crate::query::QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };

        let resp = translate_request(&cfg, req).expect("billing_periods translates");
        assert!(resp.sql.contains("JOIN platform.billing_accounts ba"));
        assert!(resp.sql.contains("bp.overage_bps > $1"));
        assert!(resp.sql.contains("ORDER BY bp.overage_bps DESC"));
        assert_eq!(resp.params.len(), 3);
    }

    #[test]
    fn power_metrics_translates_timestamp_sort_and_downsample_on_both_cnpg_and_starrocks() {
        let cfg = test_config();

        for mode in [None, Some("starrocks".to_string())] {
            let list_req = QueryRequest {
                query: "in:power_metrics time:last_24h sort:timestamp:desc limit:20".into(),
                limit: None,
                cursor: None,
                direction: crate::query::QueryDirection::Next,
                mode: mode.clone(),
                permitted_signals: None,
            };

            let list_resp = translate_request(&cfg, list_req)
                .unwrap_or_else(|e| panic!("power_metrics list failed for mode {mode:?}: {e}"));
            assert!(list_resp.sql.contains("timeseries_metrics"));
            assert!(list_resp.sql.contains("telemetry_class"));
            assert!(!list_resp.sql.contains("LIKE 'ups%'"));
            assert!(list_resp.sql.to_uppercase().contains("ORDER BY"));
            if mode.is_none() {
                assert!(list_resp.sql.contains("tm.timestamp >= $1 AND tm.timestamp < $2"));
            } else {
                assert!(!list_resp.sql.contains("<= '"));
            }

            let ds_req = QueryRequest {
                query: "in:power_metrics time:last_1h bucket:5m agg:avg sort:timestamp:desc limit:20"
                    .into(),
                limit: None,
                cursor: None,
                direction: crate::query::QueryDirection::Next,
                mode: mode.clone(),
                permitted_signals: None,
            };

            let ds_resp = translate_request(&cfg, ds_req)
                .unwrap_or_else(|e| panic!("power_metrics downsample failed for mode {mode:?}: {e}"));
            assert!(ds_resp.sql.contains("timeseries_metrics"));
            assert!(ds_resp.sql.contains("telemetry_class"));
            assert!(!ds_resp.sql.contains("LIKE 'ups%'"));
        }
    }

    #[test]
    fn removed_accounting_and_power_aliases_are_rejected() {
        let cfg = test_config();

        for alias in [
            "billing_account",
            "billing_period",
            "power_topology_edges",
            "power_billing_account",
            "power_metric",
            "ups_metrics",
            "pdu_metrics",
        ] {
            let req = QueryRequest {
                query: format!("in:{alias} limit:5"),
                limit: None,
                cursor: None,
                direction: crate::query::QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            };
            assert!(
                translate_request(&cfg, req).is_err(),
                "expected removed alias {alias} to fail parsing"
            );
        }
    }
}
