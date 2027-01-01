//! SRQL queries for control-plane routing observability and persisted L2
//! switching inventory entities:
//!
//! - `in:bgp_peers` -> `platform.routing_bgp_peers`
//! - `in:igp_adjacencies` -> `platform.routing_igp_adjacencies`
//! - `in:bfd_sessions` -> `platform.routing_bfd_sessions`
//! - `in:l2vpn_services` -> `platform.routing_l2vpn_services`
//! - `in:vlans` -> `platform.device_vlans`
//! - `in:stp_ports` -> `platform.device_stp_ports`
//! - `in:arp_entries` -> `platform.device_arp_entries`
//! - `in:fdb_entries` -> `platform.device_fdb_entries`
//! - `in:subnets` -> current-revision configured prefixes (`platform.network_config_interface_facts`
//!   joined to latest `platform.network_config_revisions` per device)

use super::{
    BindParam, QueryPlan,
    advisory::{
        bool_condition, integer_condition, numeric_condition, reject_downsample_and_rollup,
        text_condition,
    },
    bind_sql_param,
    identity::JsonPayload,
    rewrite_placeholders,
    stats_common::{
        group_by_clause, grouped_order_clause, jsonb_payload_expr, parse_grouped_count_spec,
    },
};
use crate::{
    error::{Result, ServiceError},
    parser::{Entity, Filter, FilterOp, FilterValue, OrderClause, OrderDirection},
};
use diesel::{pg::Pg, sql_query};
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

struct EntitySpec {
    name: &'static str,
    from_sql: &'static str,
    select_columns: &'static str,
    time_column: &'static str,
    default_order: &'static str,
    text_fields: &'static [&'static str],
    int_fields: &'static [&'static str],
    float_fields: &'static [&'static str],
    bool_fields: &'static [&'static str],
    mac_fields: &'static [&'static str],
    sort_fields: &'static [&'static str],
}

const L2VPN_SERVICES_FROM_SQL: &str = "(SELECT id, device_uid, service_type, service_name, \
    service_id, vrf_rd, oper_state, admin_state, pe_count, attachment_circuits, mac_fdb_count, \
    mac_fdb_limit, \
    CASE WHEN mac_fdb_limit IS NULL OR mac_fdb_limit <= 0 THEN NULL \
         ELSE ROUND(LEAST((mac_fdb_count::numeric / mac_fdb_limit::numeric) * 100.0, 100.0), 1)::double precision \
    END AS mac_fdb_utilization_pct, \
    source, observed_at, metadata \
    FROM platform.routing_l2vpn_services) l2vpn_services";

const CURRENT_SUBNETS_FROM_SQL: &str = "(SELECT f.id, f.device_uid, f.if_name, \
    COALESCE(NULLIF(f.ipv4_prefix, ''), f.ipv6_prefix) AS cidr, \
    f.ipv4_prefix, f.ipv6_prefix, f.vlan, f.vrf, f.description, f.shutdown, f.updated_at \
    FROM platform.network_config_interface_facts f \
    JOIN (SELECT DISTINCT ON (device_uid) id \
          FROM platform.network_config_revisions \
          ORDER BY device_uid, retrieved_at DESC NULLS LAST, inserted_at DESC) latest \
      ON latest.id = f.revision_id \
    WHERE (f.ipv4_prefix IS NOT NULL OR f.ipv6_prefix IS NOT NULL)) current_subnets";

fn spec_for(entity: &Entity) -> Result<EntitySpec> {
    match entity {
        Entity::BgpPeers => Ok(EntitySpec {
            name: "bgp_peers",
            from_sql: "platform.routing_bgp_peers",
            select_columns: "id, device_uid, vrf, peer_ip, local_ip, local_asn, remote_asn, \
                remote_bgp_id, state, admin_status, source, address_families, \
                prefixes_received, prefixes_accepted, prefixes_advertised, \
                updates_in, updates_out, uptime_seconds, last_error, \
                last_transition_at AT TIME ZONE 'UTC' AS last_transition_at, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "device_uid ASC, vrf ASC, peer_ip ASC",
            text_fields: &[
                "device_uid",
                "vrf",
                "peer_ip",
                "local_ip",
                "remote_bgp_id",
                "state",
                "admin_status",
                "source",
            ],
            int_fields: &[
                "local_asn",
                "remote_asn",
                "prefixes_received",
                "prefixes_accepted",
                "prefixes_advertised",
                "updates_in",
                "updates_out",
                "uptime_seconds",
            ],
            float_fields: &[],
            bool_fields: &[],
            mac_fields: &[],
            sort_fields: &[
                "device_uid",
                "vrf",
                "peer_ip",
                "remote_asn",
                "state",
                "source",
                "prefixes_received",
                "uptime_seconds",
                "observed_at",
            ],
        }),
        Entity::IgpAdjacencies => Ok(EntitySpec {
            name: "igp_adjacencies",
            from_sql: "platform.routing_igp_adjacencies",
            select_columns: "id, device_uid, protocol, level_or_area, interface_name, \
                neighbor_id, neighbor_ip, neighbor_system_name, state, uptime_seconds, \
                metric, source, last_transition_at AT TIME ZONE 'UTC' AS last_transition_at, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "device_uid ASC, protocol ASC, interface_name ASC, neighbor_id ASC",
            text_fields: &[
                "device_uid",
                "protocol",
                "level_or_area",
                "interface_name",
                "neighbor_id",
                "neighbor_ip",
                "neighbor_system_name",
                "state",
                "source",
            ],
            int_fields: &["uptime_seconds", "metric"],
            float_fields: &[],
            bool_fields: &[],
            mac_fields: &[],
            sort_fields: &[
                "device_uid",
                "protocol",
                "level_or_area",
                "interface_name",
                "neighbor_id",
                "state",
                "uptime_seconds",
                "observed_at",
            ],
        }),
        Entity::BfdSessions => Ok(EntitySpec {
            name: "bfd_sessions",
            from_sql: "platform.routing_bfd_sessions",
            select_columns: "id, device_uid, vrf, local_ip, remote_ip, interface_name, \
                local_disc, remote_disc, state, diagnostic, min_tx_ms, min_rx_ms, \
                detect_multiplier, flaps_1h, flaps_24h, is_flapping, source, \
                last_transition_at AT TIME ZONE 'UTC' AS last_transition_at, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "is_flapping DESC, flaps_1h DESC, device_uid ASC, remote_ip ASC",
            text_fields: &[
                "device_uid",
                "vrf",
                "local_ip",
                "remote_ip",
                "interface_name",
                "state",
                "diagnostic",
                "source",
            ],
            int_fields: &[
                "local_disc",
                "remote_disc",
                "min_tx_ms",
                "min_rx_ms",
                "detect_multiplier",
                "flaps_1h",
                "flaps_24h",
            ],
            float_fields: &[],
            bool_fields: &["is_flapping"],
            mac_fields: &[],
            sort_fields: &[
                "device_uid",
                "remote_ip",
                "state",
                "flaps_1h",
                "flaps_24h",
                "is_flapping",
                "observed_at",
            ],
        }),
        Entity::L2vpnServices => Ok(EntitySpec {
            name: "l2vpn_services",
            from_sql: L2VPN_SERVICES_FROM_SQL,
            select_columns: "id, device_uid, service_type, service_name, service_id, vrf_rd, \
                oper_state, admin_state, pe_count, attachment_circuits, mac_fdb_count, \
                mac_fdb_limit, mac_fdb_utilization_pct, source, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "device_uid ASC, service_type ASC, service_name ASC",
            text_fields: &[
                "device_uid",
                "service_type",
                "service_name",
                "service_id",
                "vrf_rd",
                "oper_state",
                "admin_state",
                "source",
            ],
            int_fields: &["pe_count", "mac_fdb_count", "mac_fdb_limit"],
            float_fields: &["mac_fdb_utilization_pct"],
            bool_fields: &[],
            mac_fields: &[],
            sort_fields: &[
                "device_uid",
                "service_type",
                "service_name",
                "oper_state",
                "pe_count",
                "mac_fdb_count",
                "mac_fdb_utilization_pct",
                "observed_at",
            ],
        }),
        Entity::Vlans => Ok(EntitySpec {
            name: "vlans",
            from_sql: "platform.device_vlans",
            select_columns: "id, device_uid, vlan_id, name, status, tagged_ports, untagged_ports, \
                unique_mac_count, last_seen_generation, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "vlan_id ASC, device_uid ASC",
            text_fields: &["device_uid", "name", "status"],
            int_fields: &["vlan_id", "unique_mac_count", "last_seen_generation"],
            float_fields: &[],
            bool_fields: &[],
            mac_fields: &[],
            sort_fields: &[
                "device_uid",
                "vlan_id",
                "name",
                "status",
                "unique_mac_count",
                "observed_at",
            ],
        }),
        Entity::StpPorts => Ok(EntitySpec {
            name: "stp_ports",
            from_sql: "platform.device_stp_ports",
            select_columns: "id, device_uid, instance_id, if_index, if_name, bridge_port, \
                port_role, port_state, path_cost, priority, designated_root, designated_bridge, \
                is_root_bridge, last_seen_generation, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "device_uid ASC, instance_id ASC, if_name ASC",
            text_fields: &[
                "device_uid",
                "if_name",
                "port_role",
                "port_state",
                "designated_root",
                "designated_bridge",
            ],
            int_fields: &[
                "instance_id",
                "if_index",
                "bridge_port",
                "path_cost",
                "priority",
            ],
            float_fields: &[],
            bool_fields: &["is_root_bridge"],
            mac_fields: &[],
            sort_fields: &[
                "device_uid",
                "instance_id",
                "if_name",
                "port_role",
                "port_state",
                "path_cost",
                "observed_at",
            ],
        }),
        Entity::ArpEntries => Ok(EntitySpec {
            name: "arp_entries",
            from_sql: "platform.device_arp_entries",
            select_columns: "id, device_uid, vrf, ip_address, ip_version, mac_address, if_index, \
                if_name, vlan_id, entry_type, last_seen_generation, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "device_uid ASC, ip_address ASC",
            text_fields: &["device_uid", "vrf", "ip_address", "if_name", "entry_type"],
            int_fields: &["ip_version", "if_index", "vlan_id"],
            float_fields: &[],
            bool_fields: &[],
            mac_fields: &["mac_address"],
            sort_fields: &[
                "device_uid",
                "vrf",
                "ip_address",
                "mac_address",
                "vlan_id",
                "observed_at",
            ],
        }),
        Entity::FdbEntries => Ok(EntitySpec {
            name: "fdb_entries",
            from_sql: "platform.device_fdb_entries",
            select_columns: "id, device_uid, vlan_id, mac_address, if_index, if_name, bridge_port, \
                entry_status, last_seen_generation, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "device_uid ASC, vlan_id ASC, if_name ASC, mac_address ASC",
            text_fields: &["device_uid", "if_name", "entry_status"],
            int_fields: &["vlan_id", "if_index", "bridge_port"],
            float_fields: &[],
            bool_fields: &[],
            mac_fields: &["mac_address"],
            sort_fields: &[
                "device_uid",
                "vlan_id",
                "mac_address",
                "if_name",
                "observed_at",
            ],
        }),
        Entity::Subnets => Ok(EntitySpec {
            name: "subnets",
            from_sql: CURRENT_SUBNETS_FROM_SQL,
            select_columns: "id, device_uid, if_name, cidr, ipv4_prefix, ipv6_prefix, vlan, vrf, \
                description, shutdown, updated_at AT TIME ZONE 'UTC' AS updated_at",
            time_column: "updated_at",
            default_order: "device_uid ASC, if_name ASC",
            text_fields: &[
                "device_uid",
                "if_name",
                "cidr",
                "ipv4_prefix",
                "ipv6_prefix",
                "vrf",
            ],
            int_fields: &["vlan"],
            float_fields: &[],
            bool_fields: &["shutdown"],
            mac_fields: &[],
            sort_fields: &["device_uid", "if_name", "cidr", "vlan", "vrf", "updated_at"],
        }),
        _ => Err(ServiceError::InvalidRequest(
            "entity not supported by routing_l2 query".into(),
        )),
    }
}

pub(super) async fn execute(conn: &mut AsyncPgConnection, plan: &QueryPlan) -> Result<Vec<Value>> {
    let (sql, binds) = to_sql_and_params(plan)?;
    let mut query = sql_query(&sql).into_boxed::<Pg>();
    for bind in binds {
        query = bind_sql_param(query, bind)?;
    }
    let rows: Vec<JsonPayload> = query
        .load(conn)
        .await
        .map_err(|err| ServiceError::Internal(err.into()))?;
    Ok(rows
        .into_iter()
        .map(|row| Value::from(row.payload))
        .collect())
}

pub(super) fn to_sql_and_params(plan: &QueryPlan) -> Result<(String, Vec<BindParam>)> {
    let spec = spec_for(&plan.entity)?;
    reject_downsample_and_rollup(plan, spec.name)?;

    let mut binds = Vec::new();
    let mut conditions = Vec::new();

    if let Some(range) = &plan.time_range {
        conditions.push(format!(
            "{col} >= (?::timestamptz AT TIME ZONE 'UTC') \
             AND {col} <= (?::timestamptz AT TIME ZONE 'UTC')",
            col = spec.time_column
        ));
        binds.push(BindParam::timestamptz(range.start));
        binds.push(BindParam::timestamptz(range.end));
    }

    for filter in &plan.filters {
        conditions.push(filter_condition(&spec, filter, &mut binds)?);
    }

    let where_sql = if conditions.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", conditions.join(" AND "))
    };

    if let Some(raw_stats) = plan
        .stats
        .as_ref()
        .map(|s| s.as_raw().trim())
        .filter(|s| !s.is_empty())
    {
        let stats_spec = parse_grouped_count_spec(
            raw_stats,
            spec.name,
            true,
            |field| resolve_stats_column(&spec, field),
            |field| resolve_stats_column(&spec, field).map(|col| (col, col)),
        )?;
        let payload = jsonb_payload_expr(&stats_spec);
        let group_sql = group_by_clause(&stats_spec.groups);
        if stats_spec.groups.is_empty() {
            let sql = format!("SELECT {payload} FROM {}{where_sql}", spec.from_sql);
            return Ok((rewrite_placeholders(&sql), binds));
        }
        let order_sql = grouped_order_clause(&plan.order, &stats_spec);
        binds.push(BindParam::Int(plan.limit.max(1)));
        binds.push(BindParam::Int(plan.offset.max(0)));
        let sql = format!(
            "SELECT {payload} FROM {}{where_sql}{group_sql}{order_sql} LIMIT ? OFFSET ?",
            spec.from_sql
        );
        return Ok((rewrite_placeholders(&sql), binds));
    }

    let order_sql = order_clause(&spec, &plan.order)?;
    binds.push(BindParam::Int(plan.limit.max(1)));
    binds.push(BindParam::Int(plan.offset.max(0)));
    let sql = format!(
        "SELECT to_jsonb(r) AS payload FROM \
         (SELECT {} FROM {}{}{order_sql} LIMIT ? OFFSET ?) r",
        spec.select_columns, spec.from_sql, where_sql
    );
    Ok((rewrite_placeholders(&sql), binds))
}

fn resolve_stats_column(spec: &EntitySpec, raw: &str) -> Option<&'static str> {
    let normalized = match raw {
        "mac" if spec.mac_fields.contains(&"mac_address") => "mac_address",
        "flapping" if spec.bool_fields.contains(&"is_flapping") => "is_flapping",
        other => other,
    };

    for list in [
        spec.text_fields,
        spec.int_fields,
        spec.float_fields,
        spec.bool_fields,
        spec.mac_fields,
    ] {
        if let Some(&col) = list.iter().find(|&&c| c == normalized) {
            return Some(col);
        }
    }
    None
}

fn canonicalize_mac(raw: &str) -> String {
    let trimmed = raw.trim();
    let hex: String = trimmed
        .chars()
        .filter(|c| !matches!(c, ':' | '-' | '.' | ' ' | '\t'))
        .map(|c| c.to_ascii_lowercase())
        .collect();

    if hex.len() == 12 && hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        format!(
            "{}:{}:{}:{}:{}:{}",
            &hex[0..2],
            &hex[2..4],
            &hex[4..6],
            &hex[6..8],
            &hex[8..10],
            &hex[10..12]
        )
    } else {
        trimmed.to_ascii_lowercase()
    }
}

fn mac_condition(field: &str, filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    match filter.op {
        FilterOp::Eq => {
            let mac = canonicalize_mac(filter.value.as_scalar()?);
            binds.push(BindParam::Text(mac));
            Ok(format!("lower({field}) = ?"))
        }
        FilterOp::NotEq => {
            let mac = canonicalize_mac(filter.value.as_scalar()?);
            binds.push(BindParam::Text(mac));
            Ok(format!("lower({field}) <> ?"))
        }
        FilterOp::Like => {
            let pat = filter.value.as_scalar()?.trim().to_ascii_lowercase();
            binds.push(BindParam::Text(pat));
            Ok(format!("lower({field}) LIKE ?"))
        }
        FilterOp::NotLike => {
            let pat = filter.value.as_scalar()?.trim().to_ascii_lowercase();
            binds.push(BindParam::Text(pat));
            Ok(format!("lower({field}) NOT LIKE ?"))
        }
        FilterOp::In | FilterOp::NotIn => {
            let values: Vec<String> = match &filter.value {
                FilterValue::List(items) => items.iter().map(|s| canonicalize_mac(s)).collect(),
                FilterValue::Scalar(s) => vec![canonicalize_mac(s)],
            };
            if values.is_empty() {
                return Err(ServiceError::InvalidRequest(format!(
                    "empty list for filter '{field}'"
                )));
            }
            binds.push(BindParam::TextArray(values));
            if matches!(filter.op, FilterOp::In) {
                Ok(format!("lower({field}) = ANY(?)"))
            } else {
                Ok(format!("NOT (lower({field}) = ANY(?))"))
            }
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "unsupported operator for MAC filter '{field}'"
        ))),
    }
}

fn filter_condition(
    spec: &EntitySpec,
    filter: &Filter,
    binds: &mut Vec<BindParam>,
) -> Result<String> {
    let raw_field = filter.field.as_str();
    let field = match raw_field {
        "mac" if spec.mac_fields.contains(&"mac_address") => "mac_address",
        "flapping" if spec.bool_fields.contains(&"is_flapping") => "is_flapping",
        other => other,
    };

    if spec.mac_fields.contains(&field) {
        return mac_condition(field, filter, binds);
    }

    if spec.text_fields.contains(&field) {
        return text_condition(field, filter, binds, false);
    }

    if spec.int_fields.contains(&field) {
        return integer_condition(field, filter, binds);
    }

    if spec.float_fields.contains(&field) {
        return numeric_condition(field, filter, binds);
    }

    if spec.bool_fields.contains(&field) {
        return bool_condition(field, filter, binds);
    }

    Err(ServiceError::InvalidRequest(format!(
        "unsupported filter field for {}: '{raw_field}'",
        spec.name
    )))
}

fn order_clause(spec: &EntitySpec, order: &[OrderClause]) -> Result<String> {
    if order.is_empty() {
        return Ok(format!(" ORDER BY {}, id ASC", spec.default_order));
    }
    let mut parts = Vec::with_capacity(order.len() + 1);
    for clause in order {
        let field = clause.field.as_str();
        if !spec.sort_fields.contains(&field) {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported sort field for {}: '{field}'",
                spec.name
            )));
        }
        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        parts.push(format!("{field} {dir} NULLS LAST"));
    }
    parts.push("id ASC".to_string());
    Ok(format!(" ORDER BY {}", parts.join(", ")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::query::advisory::plan_for_query;

    #[test]
    fn fdb_entries_canonicalizes_mac_and_supports_negation() {
        for raw in ["02:00:5e:cd:20:f3", "02-00-5E-CD-20-F3", "02005ECD20F3"] {
            let plan = plan_for_query(&format!("in:fdb_entries mac:{raw}"));
            let (sql, binds) = to_sql_and_params(&plan).expect("sql");
            assert!(sql.contains("FROM platform.device_fdb_entries"), "{sql}");
            assert!(sql.contains("lower(mac_address) = $1"), "{sql}");
            assert!(matches!(
                binds.first(),
                Some(BindParam::Text(val)) if val == "02:00:5e:cd:20:f3"
            ));
        }

        let neg_plan = plan_for_query("in:fdb_entries !mac_address:02:00:5e:cd:20:f3");
        let (neg_sql, neg_binds) = to_sql_and_params(&neg_plan).expect("neg sql");
        assert!(neg_sql.contains("lower(mac_address) <> $1"), "{neg_sql}");
        assert!(matches!(
            neg_binds.first(),
            Some(BindParam::Text(val)) if val == "02:00:5e:cd:20:f3"
        ));
    }

    #[test]
    fn routing_entities_support_time_range_and_stats() {
        let stats_plan = plan_for_query(r#"in:bgp_peers stats:"count() as peers by state""#);
        let (stats_sql, _) = to_sql_and_params(&stats_plan).expect("stats sql");
        assert!(stats_sql.contains("FROM platform.routing_bgp_peers"), "{stats_sql}");
        assert!(stats_sql.contains("COUNT(*)::bigint"), "{stats_sql}");
        assert!(stats_sql.contains("GROUP BY state"), "{stats_sql}");

        let time_plan = plan_for_query("in:bgp_peers time:last_24h");
        let (time_sql, time_binds) = to_sql_and_params(&time_plan).expect("time sql");
        assert!(
            time_sql.contains("observed_at >= ($1::timestamptz AT TIME ZONE 'UTC')"),
            "{time_sql}"
        );
        assert!(
            time_sql.contains("observed_at <= ($2::timestamptz AT TIME ZONE 'UTC')"),
            "{time_sql}"
        );
        assert!(time_binds.len() >= 4);
    }

    #[test]
    fn routing_entities_target_canonical_platform_tables_and_current_subnets() {
        for (query, expected_fragment) in [
            (
                "in:bgp_peers state:established",
                "platform.routing_bgp_peers",
            ),
            (
                "in:igp_adjacencies protocol:isis",
                "platform.routing_igp_adjacencies",
            ),
            (
                "in:bfd_sessions flapping:true",
                "platform.routing_bfd_sessions",
            ),
            (
                "in:l2vpn_services service_type:vpls",
                "platform.routing_l2vpn_services",
            ),
            ("in:vlans vlan_id:100", "platform.device_vlans"),
            (
                "in:stp_ports port_state:forwarding",
                "platform.device_stp_ports",
            ),
            (
                "in:arp_entries ip_address:192.0.2.10",
                "platform.device_arp_entries",
            ),
            (
                "in:subnets vrf:default",
                "platform.network_config_revisions",
            ),
        ] {
            let plan = plan_for_query(query);
            let (sql, _) = to_sql_and_params(&plan).expect("sql");
            assert!(sql.contains(expected_fragment), "{query} -> {sql}");
        }
    }

    #[test]
    fn l2vpn_services_projects_and_filters_mac_fdb_utilization_pct() {
        let plan = plan_for_query(
            "in:l2vpn_services mac_fdb_utilization_pct:>=80 sort:mac_fdb_utilization_pct:desc",
        );
        let (sql, binds) = to_sql_and_params(&plan).expect("l2vpn util sql");
        assert!(sql.contains("mac_fdb_utilization_pct"), "{sql}");
        assert!(
            sql.contains("CASE WHEN mac_fdb_limit IS NULL OR mac_fdb_limit <= 0 THEN NULL"),
            "{sql}"
        );
        assert!(sql.contains("mac_fdb_utilization_pct >= $1"), "{sql}");
        assert!(
            sql.contains("ORDER BY mac_fdb_utilization_pct DESC NULLS LAST"),
            "{sql}"
        );
        assert!(matches!(
            binds.first(),
            Some(BindParam::Float(v)) if (*v - 80.0).abs() < f64::EPSILON
        ));
    }
}
