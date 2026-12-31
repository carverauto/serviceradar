use super::{bind::DeviceSqlBindValue, clauses};
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp, FilterValue},
    query::is_negated_membership_op,
};

pub(super) fn build_grouped_stats_filter_clause(
    filter: &Filter,
) -> Result<Option<(String, Vec<DeviceSqlBindValue>)>> {
    let mut binds = Vec::new();
    let clause = match filter.field.as_str() {
        "uid" => clauses::build_grouped_text_clause("uid", filter, &mut binds)?,
        "hostname" => clauses::build_grouped_text_clause("hostname", filter, &mut binds)?,
        "name" => clauses::build_grouped_text_clause("name", filter, &mut binds)?,
        "partition" => clauses::build_grouped_text_clause("partition", filter, &mut binds)?,
        "ip" => build_grouped_ip_clause(filter, &mut binds)?,
        "mac" => clauses::build_grouped_mac_clause(filter, &mut binds)?,
        "gateway_id" => clauses::build_grouped_text_clause("gateway_id", filter, &mut binds)?,
        "agent_id" => clauses::build_grouped_text_clause("agent_id", filter, &mut binds)?,
        "availability_source_agent_id"
        | "availability_source_agent"
        | "primary_availability_source"
        | "primary_availability_source_agent_id" => {
            clauses::build_grouped_text_clause("availability_source_agent_id", filter, &mut binds)?
        }
        "available_from_agent" => {
            clauses::build_grouped_agent_availability_clause(filter, true, &mut binds)?
        }
        "unavailable_from_agent" => {
            clauses::build_grouped_agent_availability_clause(filter, false, &mut binds)?
        }
        "availability_source_fresh_within" => {
            clauses::build_grouped_availability_source_freshness_clause(filter, true, &mut binds)?
        }
        "availability_source_stale_after" => {
            clauses::build_grouped_availability_source_freshness_clause(filter, false, &mut binds)?
        }
        "type" | "device_type" => clauses::build_grouped_device_type_clause(filter, &mut binds)?,
        "type_id" => build_type_id_clause(filter, &mut binds)?,
        "vendor_name" | "vendor" => {
            if let Some(predicate) = super::super::filters::missing_vendor_predicate(filter) {
                predicate.to_string()
            } else {
                clauses::build_grouped_text_clause("vendor_name", filter, &mut binds)?
            }
        }
        "model" => clauses::build_grouped_text_clause("model", filter, &mut binds)?,
        "near" => {
            let (point, negated) = super::super::filters::parse_near_filter(filter)?;
            binds.push(DeviceSqlBindValue::Float(point.lng));
            binds.push(DeviceSqlBindValue::Float(point.lat));
            binds.push(DeviceSqlBindValue::Float(point.radius_m));
            if negated {
                format!("NOT ({})", super::super::filters::NEAR_SQL_PREDICATE)
            } else {
                super::super::filters::NEAR_SQL_PREDICATE.to_string()
            }
        }
        "has_location" => super::super::filters::has_location_predicate(filter)?.to_string(),
        "location_pinned" => super::super::filters::location_pinned_predicate(filter)?.to_string(),
        "location_source" => clauses::build_grouped_jsonb_text_clause(
            "metadata",
            "location_source",
            filter,
            &mut binds,
        )?,
        "site_code" => {
            clauses::build_grouped_jsonb_text_clause("metadata", "site_code", filter, &mut binds)?
        }
        "site_name" => {
            clauses::build_grouped_jsonb_text_clause("metadata", "site_name", filter, &mut binds)?
        }
        "risk_level" => clauses::build_grouped_text_clause("risk_level", filter, &mut binds)?,
        "cve" | "cve_id" => build_match_cve_clause(filter, &mut binds)?,
        "kev" => build_match_kev_clause(filter, &mut binds)?,
        "availability" | "availability_source" | "availability_class" => {
            match super::super::filters::merged_availability_bound_filter(filter)? {
                Some(bound) => {
                    let clause = bound.placeholder_sql();
                    binds.push(DeviceSqlBindValue::TextArray(bound.values));
                    clause
                }
                None => return Ok(None),
            }
        }
        "agent_reachability" | "availability_policy" => {
            match super::super::filters::merged_availability_summary_predicate(filter)? {
                Some(predicate) => predicate,
                None => return Ok(None),
            }
        }
        "is_available" => build_bool_clause("is_available", filter, &mut binds)?,
        "is_managed" => build_bool_clause("is_managed", filter, &mut binds)?,
        "is_compliant" => build_bool_clause("is_compliant", filter, &mut binds)?,
        "is_trusted" => build_bool_clause("is_trusted", filter, &mut binds)?,
        "first_seen" | "first_seen_time" => build_first_seen_clause(filter, &mut binds)?,
        "last_seen" | "last_seen_time" => super::super::filters::build_grouped_timestamp_clause(
            "last_seen_time",
            filter,
            false,
            &mut binds,
        )?,
        "availability_changed_at" => super::super::filters::build_grouped_timestamp_clause(
            "availability_changed_at",
            filter,
            true,
            &mut binds,
        )?,
        "is_active" => build_active_clause(filter, &mut binds)?,
        "include_inactive" => {
            let _ = super::super::filters::parse_bool(filter.value.as_scalar()?)?;
            return Ok(None);
        }
        "include_retired" => {
            let _ = super::super::filters::parse_include_retired(filter)?;
            return Ok(None);
        }
        "source_retired" => {
            if super::super::filters::retired_filter_matches_marked(filter)? {
                "source_retired_at IS NOT NULL".to_string()
            } else {
                "source_retired_at IS NULL".to_string()
            }
        }
        "deleted" => build_deleted_clause(filter)?,
        "awx_managed" => build_awx_managed_clause(filter)?,
        "discovery_sources" => build_discovery_sources_clause(filter, &mut binds)?,
        "dpi_protocol"
        | "ja4"
        | "ja4s"
        | "hassh"
        | "passive_os"
        | "classification_source"
        | "unclassified" => match super::super::filters::build_passive_predicate(filter)? {
            Some(predicate) => {
                let (clause, mut predicate_binds) = predicate.into_grouped_clause();
                binds.append(&mut predicate_binds);
                clause
            }
            None => return Ok(None),
        },
        "tags" => clauses::build_grouped_tags_clause(filter, &mut binds)?,
        "vlan_uid" => clauses::build_grouped_text_clause("vlan_uid", filter, &mut binds)?,
        "switch_port_attachment.switch_hostname" => clauses::build_grouped_jsonb_text_clause(
            "switch_port_attachment",
            "switch_hostname",
            filter,
            &mut binds,
        )?,
        "switch_port_attachment.port" => clauses::build_grouped_jsonb_text_clause(
            "switch_port_attachment",
            "port",
            filter,
            &mut binds,
        )?,
        "switch_port_attachment.source" => clauses::build_grouped_jsonb_text_clause(
            "switch_port_attachment",
            "source",
            filter,
            &mut binds,
        )?,
        "os.name" => clauses::build_grouped_jsonb_text_clause("os", "name", filter, &mut binds)?,
        "os.version" => {
            clauses::build_grouped_jsonb_text_clause("os", "version", filter, &mut binds)?
        }
        "os.type" => clauses::build_grouped_jsonb_text_clause("os", "type", filter, &mut binds)?,
        "hw_info.serial_number" => clauses::build_grouped_jsonb_text_clause(
            "hw_info",
            "serial_number",
            filter,
            &mut binds,
        )?,
        "hw_info.cpu_type" => {
            clauses::build_grouped_jsonb_text_clause("hw_info", "cpu_type", filter, &mut binds)?
        }
        "hw_info.cpu_architecture" => clauses::build_grouped_jsonb_text_clause(
            "hw_info",
            "cpu_architecture",
            filter,
            &mut binds,
        )?,
        field if field.starts_with("metadata.") => {
            let key = field.strip_prefix("metadata.").unwrap();
            if !super::super::filters::is_valid_jsonb_key(key) {
                return Err(ServiceError::InvalidRequest(format!(
                    "invalid metadata key '{key}'"
                )));
            }
            clauses::build_grouped_jsonb_text_clause("metadata", key, filter, &mut binds)?
        }
        field if field.starts_with("tags.") => {
            let key = field.strip_prefix("tags.").unwrap();
            if !super::super::filters::is_valid_jsonb_key(key) {
                return Err(ServiceError::InvalidRequest(format!(
                    "invalid tags key '{key}'"
                )));
            }
            clauses::build_grouped_jsonb_text_clause("tags", key, filter, &mut binds)?
        }
        other => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported filter field for device stats: '{other}'"
            )));
        }
    };

    Ok(Some((clause, binds)))
}

fn build_grouped_ip_clause(filter: &Filter, binds: &mut Vec<DeviceSqlBindValue>) -> Result<String> {
    if matches!(filter.op, FilterOp::Eq | FilterOp::NotEq) {
        let value = filter.value.as_scalar()?;
        if let Some(cidr) = super::super::filters::parse_cidr(value)? {
            let ip_expr = super::super::filters::safe_device_ip_inet_sql();
            binds.push(DeviceSqlBindValue::Text(cidr));
            return Ok(if matches!(filter.op, FilterOp::NotEq) {
                format!("({ip_expr} IS NOT NULL AND NOT ({ip_expr} <<= ?::text::cidr))")
            } else {
                format!("({ip_expr} IS NOT NULL AND {ip_expr} <<= ?::text::cidr)")
            });
        }
        if let Some((start, end)) = super::super::filters::parse_ip_range(value)? {
            let ip_expr = super::super::filters::safe_device_ip_inet_sql();
            binds.push(DeviceSqlBindValue::Text(start));
            binds.push(DeviceSqlBindValue::Text(end));
            return Ok(if matches!(filter.op, FilterOp::NotEq) {
                format!(
                    "({ip_expr} IS NOT NULL AND NOT ({ip_expr} >= ?::text::inet AND {ip_expr} <= ?::text::inet))"
                )
            } else {
                format!(
                    "({ip_expr} IS NOT NULL AND {ip_expr} >= ?::text::inet AND {ip_expr} <= ?::text::inet)"
                )
            });
        }
    }
    if matches!(filter.op, FilterOp::In | FilterOp::NotIn) {
        return Err(ServiceError::InvalidRequest(
            "ip filter does not support lists".into(),
        ));
    }
    clauses::build_grouped_text_clause("ip", filter, binds)
}

fn build_match_cve_clause(filter: &Filter, binds: &mut Vec<DeviceSqlBindValue>) -> Result<String> {
    let prefix = "EXISTS (SELECT 1 FROM endpoint_vulnerability_assessments a \
         WHERE a.device_uid = ocsf_devices.uid AND a.status = 'active' \
         AND a.assessment = 'confirmed' AND a.disposition = 'affected' AND ";
    match filter.op {
        FilterOp::Eq | FilterOp::NotEq | FilterOp::In | FilterOp::NotIn => {
            let values = crate::query::advisory::cve_eq_values(filter)?;
            if values.is_empty() {
                return Ok("TRUE".into());
            }
            binds.push(DeviceSqlBindValue::TextArray(values));
            let clause = format!("{prefix}a.cve_id = ANY(?))");
            Ok(if matches!(filter.op, FilterOp::NotEq | FilterOp::NotIn) {
                format!("NOT {clause}")
            } else {
                clause
            })
        }
        FilterOp::Like => {
            binds.push(DeviceSqlBindValue::Text(
                filter.value.as_scalar()?.to_string(),
            ));
            Ok(format!("{prefix}a.cve_id ILIKE ?)"))
        }
        FilterOp::NotLike => {
            binds.push(DeviceSqlBindValue::Text(
                filter.value.as_scalar()?.to_string(),
            ));
            Ok(format!("NOT {prefix}a.cve_id ILIKE ?)"))
        }
        _ => Err(ServiceError::InvalidRequest(
            "cve filter only supports equality, membership, and % wildcards".into(),
        )),
    }
}

fn build_match_kev_clause(filter: &Filter, binds: &mut Vec<DeviceSqlBindValue>) -> Result<String> {
    if !matches!(filter.op, FilterOp::Eq | FilterOp::NotEq) {
        return Err(ServiceError::InvalidRequest(
            "kev filter only supports equality".into(),
        ));
    }
    let want = super::super::filters::parse_bool(filter.value.as_scalar()?)?;
    let want = if matches!(filter.op, FilterOp::NotEq) {
        !want
    } else {
        want
    };
    binds.push(DeviceSqlBindValue::Bool(true));
    let clause = "EXISTS (SELECT 1 FROM endpoint_vulnerability_assessments a \
         WHERE a.device_uid = ocsf_devices.uid AND a.status = 'active' \
         AND a.assessment = 'confirmed' AND a.disposition = 'affected' AND a.kev = ?)";
    Ok(if want {
        clause.to_string()
    } else {
        format!("NOT {clause}")
    })
}

fn build_first_seen_clause(filter: &Filter, binds: &mut Vec<DeviceSqlBindValue>) -> Result<String> {
    let range = super::super::filters::first_seen_range(filter)?;
    binds.push(DeviceSqlBindValue::Timestamp(range.start));
    binds.push(DeviceSqlBindValue::Timestamp(range.end));

    match filter.op {
        FilterOp::Eq => Ok("first_seen_time >= ? AND first_seen_time <= ?".to_string()),
        FilterOp::NotEq => Ok(
            "(first_seen_time IS NULL OR first_seen_time < ? OR first_seen_time > ?)".to_string(),
        ),
        _ => Err(ServiceError::InvalidRequest(
            "first_seen filter only supports equality (for example first_seen:last_7d)".into(),
        )),
    }
}

fn build_type_id_clause(filter: &Filter, binds: &mut Vec<DeviceSqlBindValue>) -> Result<String> {
    let type_id: i64 = filter
        .value
        .as_scalar()?
        .parse()
        .map_err(|_| ServiceError::InvalidRequest("type_id must be an integer".into()))?;
    binds.push(DeviceSqlBindValue::Int(type_id));

    match filter.op {
        FilterOp::Eq => Ok("type_id = ?".to_string()),
        FilterOp::NotEq => Ok("(type_id IS NULL OR type_id <> ?)".to_string()),
        _ => Err(ServiceError::InvalidRequest(
            "type_id filter only supports equality".into(),
        )),
    }
}

fn build_bool_clause(
    column: &str,
    filter: &Filter,
    binds: &mut Vec<DeviceSqlBindValue>,
) -> Result<String> {
    let value = super::super::filters::parse_bool(filter.value.as_scalar()?)?;
    binds.push(DeviceSqlBindValue::Bool(value));

    match filter.op {
        FilterOp::Eq => Ok(format!("{column} = ?")),
        FilterOp::NotEq => Ok(format!("({column} IS NULL OR {column} <> ?)")),
        _ => Err(ServiceError::InvalidRequest(format!(
            "{column} filter only supports equality"
        ))),
    }
}

fn build_active_clause(filter: &Filter, binds: &mut Vec<DeviceSqlBindValue>) -> Result<String> {
    let value = super::super::filters::parse_bool(filter.value.as_scalar()?)?;
    binds.push(DeviceSqlBindValue::Bool(value));

    match filter.op {
        FilterOp::Eq => Ok("COALESCE(is_active, true) = ?".to_string()),
        FilterOp::NotEq => Ok("COALESCE(is_active, true) <> ?".to_string()),
        _ => Err(ServiceError::InvalidRequest(
            "is_active filter only supports equality".into(),
        )),
    }
}

fn build_deleted_clause(filter: &Filter) -> Result<String> {
    let value = super::super::filters::parse_bool(filter.value.as_scalar()?)?;
    match filter.op {
        FilterOp::Eq => Ok(if value {
            "deleted_at IS NOT NULL".to_string()
        } else {
            "deleted_at IS NULL".to_string()
        }),
        FilterOp::NotEq => Ok(if value {
            "deleted_at IS NULL".to_string()
        } else {
            "deleted_at IS NOT NULL".to_string()
        }),
        _ => Err(ServiceError::InvalidRequest(
            "deleted filter only supports equality".into(),
        )),
    }
}

fn build_awx_managed_clause(filter: &Filter) -> Result<String> {
    let managed = super::super::filters::parse_bool(filter.value.as_scalar()?)?;
    let want_managed = match filter.op {
        FilterOp::Eq => managed,
        FilterOp::NotEq => !managed,
        _ => {
            return Err(ServiceError::InvalidRequest(
                "awx_managed filter only supports equality".into(),
            ));
        }
    };
    let predicate = super::super::filters::AWX_MANAGED_PREDICATE;
    Ok(if want_managed {
        predicate.to_string()
    } else {
        format!("NOT {predicate}")
    })
}

fn build_discovery_sources_clause(
    filter: &Filter,
    binds: &mut Vec<DeviceSqlBindValue>,
) -> Result<String> {
    let values = match &filter.value {
        FilterValue::Scalar(v) => vec![v.to_string()],
        FilterValue::List(list) => list.clone(),
    };
    if values.is_empty() {
        return Ok("1=1".to_string());
    }

    binds.push(DeviceSqlBindValue::TextArray(values));
    match &filter.op {
        FilterOp::In | FilterOp::Eq => {
            Ok("coalesce(discovery_sources, ARRAY[]::text[]) && ?".to_string())
        }
        op if is_negated_membership_op(op) => {
            Ok("NOT (coalesce(discovery_sources, ARRAY[]::text[]) && ?)".to_string())
        }
        _ => Err(ServiceError::InvalidRequest(
            "discovery_sources filter only supports equality and list filters".into(),
        )),
    }
}
