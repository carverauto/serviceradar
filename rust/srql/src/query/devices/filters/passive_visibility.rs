//! First-class passive visibility filters on `ocsf_devices`
//! (`add-fleet-passive-visibility-inventory`).
//!
//! All three query paths -- row builder (`filters.rs`), bind collector
//! (`filters/params.rs`), and grouped stats (`stats/filters.rs`) -- consume the
//! same `PassivePredicate` returned by `passive_visibility_predicate`, so their
//! SQL and bind counts cannot drift.
//!
//! Key-existence checks use `jsonb_exists` / `jsonb_exists_any` rather than the
//! `?` / `?|` operators because grouped stats rewrite bare `?` placeholders to
//! `$n`.

use super::{super::DeviceQuery, jsonb::parse_bool};
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp, FilterValue},
    query::BindParam,
};
use diesel::{
    dsl::sql,
    prelude::*,
    sql_types::{Array, Bool, Text},
};

use super::super::stats::DeviceSqlBindValue;

pub(in crate::query::devices) const UNCLASSIFIED_PREDICATE: &str = "(COALESCE(type_id, 0) = 0 \
     OR type IS NULL \
     OR trim(type) = '' \
     OR lower(trim(type)) = 'unknown')";

const JA4_EXPR: &str = "COALESCE(\
    NULLIF(metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4', ''), \
    NULLIF(metadata ->> 'passive_fingerprint.tls.ja4', '')\
)";

const JA4S_EXPR: &str = "COALESCE(\
    NULLIF(metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4s', ''), \
    NULLIF(metadata ->> 'passive_fingerprint.tls.ja4s', '')\
)";

const CLASSIFICATION_SOURCE_EXPR: &str = "COALESCE(\
    NULLIF(metadata ->> 'classification_source', ''), \
    NULLIF(metadata -> 'passive_classification' ->> 'source', '')\
)";

const HASSH_CANDIDATES_ARRAY: &str = "ARRAY[\
    NULLIF(metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh', ''), \
    NULLIF(metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh_server', ''), \
    NULLIF(metadata ->> 'passive_fingerprint.ssh.hassh', '')\
]";

const PASSIVE_OS_CANDIDATES_ARRAY: &str = "ARRAY[\
    NULLIF(os -> 'passive_fingerprint' ->> 'family', ''), \
    NULLIF(os -> 'passive_fingerprint' ->> 'name', ''), \
    NULLIF(metadata -> 'passive_fingerprint' -> 'os' ->> 'family', ''), \
    NULLIF(metadata -> 'passive_fingerprint' -> 'os' ->> 'name', ''), \
    NULLIF(metadata -> 'passive_fingerprint' -> 'tcp' ->> 'os_family', ''), \
    NULLIF(metadata -> 'passive_fingerprint' -> 'tcp' ->> 'os_name', ''), \
    NULLIF(metadata ->> 'passive_fingerprint.os.family', ''), \
    NULLIF(metadata ->> 'passive_fingerprint.tcp.os_family', '')\
]";

pub(in crate::query::devices) enum PassiveBind {
    Text(String),
    TextArray(Vec<String>),
}

impl PassiveBind {
    fn into_bind_param(self) -> BindParam {
        match self {
            Self::Text(v) => BindParam::Text(v),
            Self::TextArray(v) => BindParam::TextArray(v),
        }
    }

    fn into_stats_bind(self) -> DeviceSqlBindValue {
        match self {
            Self::Text(v) => DeviceSqlBindValue::Text(v),
            Self::TextArray(v) => DeviceSqlBindValue::TextArray(v),
        }
    }
}

pub(in crate::query::devices) enum PassivePredicate {
    ZeroBinds(String),
    OneBind {
        prefix: String,
        bind: PassiveBind,
        suffix: String,
    },
    TwoBinds {
        part0: String,
        bind0: PassiveBind,
        part1: String,
        bind1: PassiveBind,
        part2: String,
    },
}

impl PassivePredicate {
    pub(in crate::query::devices) fn apply_to_query<'a>(
        self,
        query: DeviceQuery<'a>,
    ) -> DeviceQuery<'a> {
        match self {
            Self::ZeroBinds(clause) => query.filter(sql::<Bool>(&clause)),
            Self::OneBind {
                prefix,
                bind,
                suffix,
            } => match bind {
                PassiveBind::Text(v) => {
                    query.filter(sql::<Bool>(&prefix).bind::<Text, _>(v).sql(&suffix))
                }
                PassiveBind::TextArray(v) => {
                    query.filter(sql::<Bool>(&prefix).bind::<Array<Text>, _>(v).sql(&suffix))
                }
            },
            Self::TwoBinds {
                part0,
                bind0,
                part1,
                bind1,
                part2,
            } => {
                // Only dpi_protocol uses TwoBinds today, always binding TextArray twice.
                let (PassiveBind::TextArray(v0), PassiveBind::TextArray(v1)) = (bind0, bind1)
                else {
                    unreachable!("TwoBinds passive visibility predicates only bind text arrays");
                };
                let expr = sql::<Bool>(&part0)
                    .bind::<Array<Text>, _>(v0)
                    .sql(&part1)
                    .bind::<Array<Text>, _>(v1)
                    .sql(&part2);
                query.filter(expr)
            }
        }
    }

    pub(in crate::query::devices) fn push_bind_params(self, params: &mut Vec<BindParam>) {
        match self {
            Self::ZeroBinds(_) => {}
            Self::OneBind { bind, .. } => params.push(bind.into_bind_param()),
            Self::TwoBinds { bind0, bind1, .. } => {
                params.push(bind0.into_bind_param());
                params.push(bind1.into_bind_param());
            }
        }
    }

    pub(in crate::query::devices) fn into_grouped_clause(
        self,
    ) -> (String, Vec<DeviceSqlBindValue>) {
        match self {
            Self::ZeroBinds(clause) => (clause, Vec::new()),
            Self::OneBind {
                prefix,
                bind,
                suffix,
            } => (format!("{prefix}?{suffix}"), vec![bind.into_stats_bind()]),
            Self::TwoBinds {
                part0,
                bind0,
                part1,
                bind1,
                part2,
            } => (
                format!("{part0}?{part1}?{part2}"),
                vec![bind0.into_stats_bind(), bind1.into_stats_bind()],
            ),
        }
    }
}

/// Returns `Ok(Some(predicate))` for passive visibility filters, `Ok(None)` when
/// the filter is a no-op empty list, or an error for invalid ops/values.
pub(in crate::query::devices) fn build_passive_predicate(
    filter: &Filter,
) -> Result<Option<PassivePredicate>> {
    match filter.field.as_str() {
        "dpi_protocol" => build_dpi_protocol_predicate(filter),
        "ja4" => build_scalar_expr_predicate(JA4_EXPR, filter),
        "ja4s" => build_scalar_expr_predicate(JA4S_EXPR, filter),
        "classification_source" => build_scalar_expr_predicate(CLASSIFICATION_SOURCE_EXPR, filter),
        "hassh" => build_candidates_predicate(HASSH_CANDIDATES_ARRAY, filter),
        "passive_os" => build_candidates_predicate(PASSIVE_OS_CANDIDATES_ARRAY, filter),
        "unclassified" => build_unclassified_predicate(filter),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported passive visibility filter field '{other}'"
        ))),
    }
}

fn build_dpi_protocol_predicate(filter: &Filter) -> Result<Option<PassivePredicate>> {
    let (values, negated) = match (&filter.op, &filter.value) {
        (FilterOp::Eq, FilterValue::Scalar(v)) => (vec![v.as_str()], false),
        (FilterOp::NotEq, FilterValue::Scalar(v)) => (vec![v.as_str()], true),
        (FilterOp::In, FilterValue::List(list)) => {
            (list.iter().map(String::as_str).collect(), false)
        }
        (FilterOp::NotIn, FilterValue::List(list)) => {
            (list.iter().map(String::as_str).collect(), true)
        }
        _ => {
            return Err(ServiceError::InvalidRequest(
                "dpi_protocol filter only supports equality and list filters".into(),
            ));
        }
    };

    let normalized: Vec<String> = values
        .into_iter()
        .map(|v| v.trim().to_ascii_lowercase())
        .filter(|v| !v.is_empty())
        .collect();

    if normalized.is_empty() {
        if matches!(filter.op, FilterOp::Eq | FilterOp::NotEq) {
            return Err(ServiceError::InvalidRequest(
                "dpi_protocol value must not be empty".into(),
            ));
        }
        return Ok(None);
    }

    for proto in &normalized {
        if !is_valid_dpi_protocol(proto) {
            return Err(ServiceError::InvalidRequest(format!(
                "invalid dpi_protocol '{proto}': wildcards are not supported; expected [a-z0-9_.-]{{1,48}}"
            )));
        }
    }

    let prefix = if negated {
        "NOT (jsonb_exists_any(CASE WHEN jsonb_typeof(metadata -> 'dpi') = 'object' \
         THEN metadata -> 'dpi' ELSE '{}'::jsonb END, "
    } else {
        "(jsonb_exists_any(CASE WHEN jsonb_typeof(metadata -> 'dpi') = 'object' \
         THEN metadata -> 'dpi' ELSE '{}'::jsonb END, "
    };

    Ok(Some(PassivePredicate::TwoBinds {
        part0: prefix.to_string(),
        bind0: PassiveBind::TextArray(normalized.clone()),
        part1: ") OR EXISTS (SELECT 1 FROM unnest(".to_string(),
        bind1: PassiveBind::TextArray(normalized),
        part2: "::text[]) AS p(proto) WHERE \
                jsonb_exists(COALESCE(metadata, '{}'::jsonb), 'dpi.' || p.proto || '.last_observed_at') \
                OR jsonb_exists(COALESCE(metadata, '{}'::jsonb), 'dpi.' || p.proto || '.count')))"
            .to_string(),
    }))
}

fn is_valid_dpi_protocol(proto: &str) -> bool {
    !proto.is_empty()
        && proto.len() <= 48
        && proto.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'.' | b'-')
        })
}

fn build_scalar_expr_predicate(
    expr: &'static str,
    filter: &Filter,
) -> Result<Option<PassivePredicate>> {
    let field = &filter.field;
    match filter.op {
        FilterOp::Eq => Ok(Some(PassivePredicate::OneBind {
            prefix: format!("({expr} IS NOT NULL AND lower({expr}) = lower("),
            bind: PassiveBind::Text(filter.value.as_scalar()?.to_string()),
            suffix: "))".to_string(),
        })),
        FilterOp::NotEq => Ok(Some(PassivePredicate::OneBind {
            prefix: format!("({expr} IS NULL OR lower({expr}) <> lower("),
            bind: PassiveBind::Text(filter.value.as_scalar()?.to_string()),
            suffix: "))".to_string(),
        })),
        FilterOp::Like => Ok(Some(PassivePredicate::OneBind {
            prefix: format!("({expr} IS NOT NULL AND {expr} ILIKE "),
            bind: PassiveBind::Text(filter.value.as_scalar()?.to_string()),
            suffix: ")".to_string(),
        })),
        FilterOp::NotLike => Ok(Some(PassivePredicate::OneBind {
            prefix: format!("({expr} IS NULL OR {expr} NOT ILIKE "),
            bind: PassiveBind::Text(filter.value.as_scalar()?.to_string()),
            suffix: ")".to_string(),
        })),
        FilterOp::In | FilterOp::NotIn => {
            let values: Vec<String> = filter
                .value
                .as_list()?
                .iter()
                .map(|v| v.to_ascii_lowercase())
                .collect();
            if values.is_empty() {
                return Ok(None);
            }
            if matches!(filter.op, FilterOp::NotIn) {
                Ok(Some(PassivePredicate::OneBind {
                    prefix: format!("({expr} IS NULL OR NOT (lower({expr}) = ANY("),
                    bind: PassiveBind::TextArray(values),
                    suffix: ")))".to_string(),
                }))
            } else {
                Ok(Some(PassivePredicate::OneBind {
                    prefix: format!("({expr} IS NOT NULL AND lower({expr}) = ANY("),
                    bind: PassiveBind::TextArray(values),
                    suffix: "))".to_string(),
                }))
            }
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "{field} filter only supports equality, LIKE, and list filters"
        ))),
    }
}

fn build_candidates_predicate(
    array_sql: &'static str,
    filter: &Filter,
) -> Result<Option<PassivePredicate>> {
    let field = &filter.field;
    match filter.op {
        FilterOp::Eq => Ok(Some(PassivePredicate::OneBind {
            prefix: format!(
                "EXISTS (SELECT 1 FROM unnest({array_sql}) AS v(val) \
                 WHERE v.val IS NOT NULL AND lower(v.val) = lower("
            ),
            bind: PassiveBind::Text(filter.value.as_scalar()?.to_string()),
            suffix: "))".to_string(),
        })),
        FilterOp::NotEq => Ok(Some(PassivePredicate::OneBind {
            prefix: format!(
                "NOT EXISTS (SELECT 1 FROM unnest({array_sql}) AS v(val) \
                 WHERE v.val IS NOT NULL AND lower(v.val) = lower("
            ),
            bind: PassiveBind::Text(filter.value.as_scalar()?.to_string()),
            suffix: "))".to_string(),
        })),
        FilterOp::Like => Ok(Some(PassivePredicate::OneBind {
            prefix: format!(
                "EXISTS (SELECT 1 FROM unnest({array_sql}) AS v(val) \
                 WHERE v.val IS NOT NULL AND v.val ILIKE "
            ),
            bind: PassiveBind::Text(filter.value.as_scalar()?.to_string()),
            suffix: ")".to_string(),
        })),
        FilterOp::NotLike => Ok(Some(PassivePredicate::OneBind {
            prefix: format!(
                "NOT EXISTS (SELECT 1 FROM unnest({array_sql}) AS v(val) \
                 WHERE v.val IS NOT NULL AND v.val ILIKE "
            ),
            bind: PassiveBind::Text(filter.value.as_scalar()?.to_string()),
            suffix: ")".to_string(),
        })),
        FilterOp::In | FilterOp::NotIn => {
            let values: Vec<String> = filter
                .value
                .as_list()?
                .iter()
                .map(|v| v.to_ascii_lowercase())
                .collect();
            if values.is_empty() {
                return Ok(None);
            }
            let exists_kw = if matches!(filter.op, FilterOp::NotIn) {
                "NOT EXISTS"
            } else {
                "EXISTS"
            };
            Ok(Some(PassivePredicate::OneBind {
                prefix: format!(
                    "{exists_kw} (SELECT 1 FROM unnest({array_sql}) AS v(val) \
                     WHERE v.val IS NOT NULL AND lower(v.val) = ANY("
                ),
                bind: PassiveBind::TextArray(values),
                suffix: "))".to_string(),
            }))
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "{field} filter only supports equality, LIKE, and list filters"
        ))),
    }
}

fn build_unclassified_predicate(filter: &Filter) -> Result<Option<PassivePredicate>> {
    let val = parse_bool(filter.value.as_scalar()?)?;
    let want_unclassified = match filter.op {
        FilterOp::Eq => val,
        FilterOp::NotEq => !val,
        _ => {
            return Err(ServiceError::InvalidRequest(
                "unclassified only supports equality".into(),
            ));
        }
    };

    let sql = if want_unclassified {
        UNCLASSIFIED_PREDICATE.to_string()
    } else {
        format!("NOT {UNCLASSIFIED_PREDICATE}")
    };

    Ok(Some(PassivePredicate::ZeroBinds(sql)))
}
