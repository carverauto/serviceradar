//! Closed read plans for scoped host execution. No SQL, backend selection
//! or cursor signing here. The host checks capabilities and current scope.
use super::{PaginationMeta, QueryDirection, QueryRequest, TranslateResponse};
use crate::{
    config::AppConfig,
    error::{Result, ServiceError},
    parser::{Entity, Filter, FilterOp, QueryAst, StatsSpec, split_stats_group_by},
    time::TimeFilterSpec,
};
use chrono::Utc;
use serde_json::{Value, json};
use std::collections::BTreeSet;

fn invalid() -> ServiceError {
    ServiceError::InvalidRequest("invalid scoped provider read".into())
}

fn predicate(f: &Filter, recommendations: bool) -> Result<Value> {
    let raw = f.value.as_scalar()?;
    if raw.is_empty() || raw.len() > 256 || raw.chars().any(char::is_control) {
        return Err(invalid());
    }
    let value = match f.field.as_str() {
        "confidence"
            if recommendations
                && matches!(
                    f.op,
                    FilterOp::Eq | FilterOp::Gt | FilterOp::Gte | FilterOp::Lt | FilterOp::Lte
                ) =>
        {
            let number = raw.parse::<f64>().map_err(|_| invalid())?;
            if !(0.0..=1.0).contains(&number) {
                return Err(invalid());
            }
            json!(number)
        }
        _ if !matches!(f.op, FilterOp::Eq) => return Err(invalid()),
        "revision" => json!(
            raw.parse::<u64>()
                .ok()
                .filter(|n| *n > 0)
                .ok_or_else(invalid)?
        ),
        "id" | "case_id" | "source_id" | "device_uid"
            if raw.bytes().all(|b| b.is_ascii_graphic()) =>
        {
            json!(raw)
        }
        "source_kind" | "status" | "priority" => json!(raw),
        "action" if recommendations => json!(raw),
        _ => return Err(invalid()),
    };
    Ok(json!({"field":f.field,"op":f.op,"value":value}))
}

fn count(stats: &StatsSpec, recommendations: bool) -> Result<Value> {
    let (expr, group) = split_stats_group_by(stats.as_raw());
    let group = group.ok_or_else(invalid)?;
    let parts = expr.split_whitespace().collect::<Vec<_>>();
    let [function, keyword, alias] = parts.as_slice() else {
        return Err(invalid());
    };
    if !function.eq_ignore_ascii_case("count()")
        || !keyword.eq_ignore_ascii_case("as")
        || !(group == "status" || (recommendations && group == "action"))
        || alias.len() > 64
        || !alias.as_bytes()[0].is_ascii_alphabetic()
        || !alias
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
        || alias.eq_ignore_ascii_case(&group)
    {
        return Err(invalid());
    }
    Ok(json!({"function":"count","group_by":group,"alias":alias}))
}

pub(super) fn translate(
    config: &AppConfig,
    request: &QueryRequest,
    ast: QueryAst,
) -> Result<TranslateResponse> {
    let recommendations = ast.entity == Entity::Recommendations;
    // Embedded SRQL uses zero for an unbounded global limit.
    let max = match config.max_limit {
        1..=99 => config.max_limit,
        _ => 100,
    };
    let limit = request.limit.or(ast.limit).unwrap_or(20.min(max));
    if !(1..=max).contains(&limit)
        || ast.limit.is_some_and(|n| n > max)
        || matches!(request.direction, QueryDirection::Prev)
        || ast.downsample.is_some()
        || ast.rollup_stats.is_some()
        || !ast.order.is_empty()
    {
        return Err(invalid());
    }
    let mut fields = BTreeSet::new();
    let mut predicates = Vec::new();
    let mut history = false;
    for f in &ast.filters {
        if !fields.insert(f.field.as_str()) {
            return Err(invalid());
        }
        if f.field == "history" {
            if !matches!(f.op, FilterOp::Eq) || f.value.as_scalar()? != "true" {
                return Err(invalid());
            }
            history = true;
        } else {
            predicates.push(predicate(f, recommendations)?);
        }
    }
    if (history && (!fields.contains("case_id") || ast.stats.is_some()))
        || (!history && fields.contains("revision"))
    {
        return Err(invalid());
    }
    let aggregate = ast
        .stats
        .as_ref()
        .map(|s| count(s, recommendations))
        .transpose()?;
    let exact = !history && (fields.contains("id") || fields.contains("case_id"));
    let time = ast
        .time_filter
        .or_else(|| (!exact).then_some(TimeFilterSpec::RelativeHours(24)));
    let range = time
        .as_ref()
        .map(|spec| spec.resolve_with_max_days(Utc::now(), 30))
        .transpose()?;
    let plan = json!({
        "kind":"provider","version":1,"entity":ast.entity,
        "history":history,"filters":predicates,"aggregate":aggregate,
        "time_spec":time,"time_range":range,"limit":limit,
        "order":["updated_at:desc","id:desc","revision:desc"],
        "cursor":request.cursor,
    });
    Ok(TranslateResponse {
        sql: String::new(),
        params: Vec::new(),
        read_model: Some(plan),
        viz: None,
        pagination: PaginationMeta {
            limit: Some(limit),
            ..Default::default()
        },
    })
}
