use super::{
    filters::{build_filter_clause, extract_latest_filter, filters_need_interface_settings},
    sql::{SqlBuildResult, interface_settings_join},
};
use crate::{
    error::{Result, ServiceError},
    parser::{OrderDirection, split_stats_group_by},
    query::{
        BindParam, QueryPlan,
        stats_common::{ensure_unique_stats_keys, sanitize_stats_alias},
    },
    time::TimeRange,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum InterfaceGroupField {
    DeviceId,
    IfOperStatus,
    IfAdminStatus,
    TagsSite,
}

impl InterfaceGroupField {
    fn from_str(raw: &str) -> Option<Self> {
        match raw
            .trim()
            .trim_matches(['"', '\''])
            .to_ascii_lowercase()
            .as_str()
        {
            "device_id" => Some(Self::DeviceId),
            "if_oper_status" | "oper_status" | "status" => Some(Self::IfOperStatus),
            "if_admin_status" | "admin_status" => Some(Self::IfAdminStatus),
            "tags.site" => Some(Self::TagsSite),
            _ => None,
        }
    }

    fn response_key(self) -> &'static str {
        match self {
            Self::DeviceId => "device_id",
            Self::IfOperStatus => "if_oper_status",
            Self::IfAdminStatus => "if_admin_status",
            Self::TagsSite => "tags.site",
        }
    }

    fn inner_alias(self) -> &'static str {
        match self {
            Self::DeviceId => "device_id",
            Self::IfOperStatus => "if_oper_status",
            Self::IfAdminStatus => "if_admin_status",
            Self::TagsSite => "tags_site",
        }
    }

    fn raw_expr(self) -> &'static str {
        match self {
            Self::DeviceId => "di.device_id",
            Self::IfOperStatus => "di.if_oper_status",
            Self::IfAdminStatus => "di.if_admin_status",
            Self::TagsSite => "COALESCE(d.tags->>'site', 'Unknown')",
        }
    }

    fn matches_order_field(self, field: &str) -> bool {
        self.response_key().eq_ignore_ascii_case(field)
            || match self {
                Self::IfOperStatus => {
                    field.eq_ignore_ascii_case("oper_status")
                        || field.eq_ignore_ascii_case("status")
                }
                Self::IfAdminStatus => field.eq_ignore_ascii_case("admin_status"),
                _ => false,
            }
    }
}

pub(super) fn build_stats_sql(plan: &QueryPlan, spec: &CountStatsSpec) -> Result<SqlBuildResult> {
    let (latest_only, filters) = extract_latest_filter(&plan.filters)?;
    let mut binds = Vec::new();
    let mut clauses = Vec::new();
    let mut bind_idx = 1;

    if let Some(TimeRange { start, end }) = &plan.time_range {
        clauses.push(format!(
            "di.timestamp >= ${} AND di.timestamp <= ${}",
            bind_idx,
            bind_idx + 1
        ));
        binds.push(BindParam::timestamptz(*start));
        binds.push(BindParam::timestamptz(*end));
        bind_idx += 2;
    }

    for filter in &filters {
        if let Some(clause) = build_filter_clause(filter, &mut binds, &mut bind_idx)? {
            clauses.push(clause);
        }
    }

    let needs_device_join = spec.group_fields.contains(&InterfaceGroupField::TagsSite);
    let mut from_and_where = String::from("FROM discovered_interfaces di");
    if filters_need_interface_settings(&filters) {
        from_and_where.push_str(&interface_settings_join("di"));
    }
    if needs_device_join {
        from_and_where.push_str(" LEFT JOIN platform.ocsf_devices d ON d.uid = di.device_id");
    }
    if !clauses.is_empty() {
        from_and_where.push_str(" WHERE ");
        from_and_where.push_str(&clauses.join(" AND "));
    }

    if spec.group_fields.is_empty() {
        let sql = if latest_only {
            format!(
                "SELECT jsonb_build_object('{}', COALESCE(COUNT(*), 0)::bigint) AS payload \
                 FROM (SELECT DISTINCT ON (di.device_id, di.interface_uid) di.device_id, di.interface_uid \
                 {from_and_where} \
                 ORDER BY di.device_id, di.interface_uid, di.timestamp DESC, di.created_at DESC) AS latest",
                spec.alias
            )
        } else {
            format!(
                "SELECT jsonb_build_object('{}', COALESCE(COUNT(*), 0)::bigint) AS payload {from_and_where}",
                spec.alias
            )
        };
        return Ok(SqlBuildResult { sql, binds });
    }

    let sql = if latest_only {
        let mut extra_cols = Vec::new();
        for field in &spec.group_fields {
            if *field != InterfaceGroupField::DeviceId {
                extra_cols.push(format!("{} AS {}", field.raw_expr(), field.inner_alias()));
            }
        }
        let extra_select = if extra_cols.is_empty() {
            String::new()
        } else {
            format!(", {}", extra_cols.join(", "))
        };
        let outer_exprs: Vec<String> = spec
            .group_fields
            .iter()
            .map(|field| format!("latest.{}", field.inner_alias()))
            .collect();
        let pairs = spec
            .group_fields
            .iter()
            .zip(outer_exprs.iter())
            .map(|(field, expr)| format!("'{}', {expr}", field.response_key()))
            .collect::<Vec<_>>()
            .join(", ");
        let order_sql = build_grouped_order(plan, spec, &outer_exprs);
        format!(
            "SELECT jsonb_build_object({pairs}, '{}', COALESCE(COUNT(*), 0)::bigint) AS payload \
             FROM (SELECT DISTINCT ON (di.device_id, di.interface_uid) di.device_id, di.interface_uid{extra_select} \
             {from_and_where} \
             ORDER BY di.device_id, di.interface_uid, di.timestamp DESC, di.created_at DESC) AS latest \
             GROUP BY {} \
             {order_sql} LIMIT ${bind_idx} OFFSET ${}",
            spec.alias,
            outer_exprs.join(", "),
            bind_idx + 1
        )
    } else {
        let outer_exprs: Vec<String> = spec
            .group_fields
            .iter()
            .map(|field| field.raw_expr().to_string())
            .collect();
        let pairs = spec
            .group_fields
            .iter()
            .zip(outer_exprs.iter())
            .map(|(field, expr)| format!("'{}', {expr}", field.response_key()))
            .collect::<Vec<_>>()
            .join(", ");
        let order_sql = build_grouped_order(plan, spec, &outer_exprs);
        format!(
            "SELECT jsonb_build_object({pairs}, '{}', COALESCE(COUNT(*), 0)::bigint) AS payload \
             {from_and_where} \
             GROUP BY {} \
             {order_sql} LIMIT ${bind_idx} OFFSET ${}",
            spec.alias,
            outer_exprs.join(", "),
            bind_idx + 1
        )
    };

    binds.push(BindParam::Int(plan.limit.max(1)));
    binds.push(BindParam::Int(plan.offset.max(0)));

    Ok(SqlBuildResult { sql, binds })
}

fn build_grouped_order(plan: &QueryPlan, spec: &CountStatsSpec, outer_exprs: &[String]) -> String {
    let mut parts = Vec::new();
    for clause in &plan.order {
        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        if clause.field.eq_ignore_ascii_case(&spec.alias) || clause.field == "count" {
            parts.push(format!("COUNT(*) {dir}"));
        } else if let Some(idx) = spec
            .group_fields
            .iter()
            .position(|field| field.matches_order_field(&clause.field))
        {
            parts.push(format!("{} {dir} NULLS LAST", outer_exprs[idx]));
        }
    }
    if parts.is_empty() {
        parts.push("COUNT(*) DESC".to_string());
    }
    for expr in outer_exprs {
        if !parts.iter().any(|part| part.starts_with(expr)) {
            parts.push(format!("{expr} ASC NULLS LAST"));
        }
    }
    format!("ORDER BY {}", parts.join(", "))
}

#[derive(Debug, Clone)]
pub(super) struct CountStatsSpec {
    pub(super) alias: String,
    pub(super) group_fields: Vec<InterfaceGroupField>,
}

pub(super) fn parse_stats_spec(raw: Option<&str>) -> Result<Option<CountStatsSpec>> {
    let value = match raw {
        Some(value) if !value.trim().is_empty() => value.trim(),
        _ => return Ok(None),
    };

    let (agg_part, group_part) = split_stats_group_by(value);
    let lower = agg_part.to_ascii_lowercase();
    let alias_pos = lower.rfind(" as ").ok_or_else(|| {
        ServiceError::InvalidRequest("stats expressions must include an alias".into())
    })?;
    let alias = sanitize_stats_alias(&agg_part[alias_pos + 4..], "interfaces")?;

    let expr = agg_part[..alias_pos].trim().replace(' ', "").to_lowercase();
    if expr != "count()" && expr != "count(*)" {
        return Err(ServiceError::InvalidRequest(
            "interfaces stats queries only support count()".into(),
        ));
    }

    let mut group_fields = Vec::new();
    if let Some(group_raw) = group_part {
        for candidate in group_raw.split(',') {
            let trimmed = candidate.trim();
            if trimmed.is_empty() {
                continue;
            }
            let field = InterfaceGroupField::from_str(trimmed).ok_or_else(|| {
                ServiceError::InvalidRequest(format!(
                    "unsupported interfaces stats group field '{trimmed}'"
                ))
            })?;
            if !group_fields.contains(&field) {
                group_fields.push(field);
            }
        }
        if group_fields.is_empty() {
            return Err(ServiceError::InvalidRequest(
                "interfaces stats requires at least one group field after 'by'".into(),
            ));
        }
    }

    let mut keys: Vec<&str> = group_fields
        .iter()
        .map(|field| field.response_key())
        .collect();
    keys.push(alias.as_str());
    ensure_unique_stats_keys("interfaces", keys)?;

    Ok(Some(CountStatsSpec {
        alias,
        group_fields,
    }))
}
