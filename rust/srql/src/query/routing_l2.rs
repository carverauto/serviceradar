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
//! - `in:subnets` -> `platform.network_config_interface_facts` (configured prefixes)

use super::{
    BindParam, QueryPlan,
    advisory::{bool_condition, integer_condition, reject_downsample_and_rollup, text_condition},
    bind_sql_param,
    identity::JsonPayload,
    rewrite_placeholders,
};
use crate::{
    error::{Result, ServiceError},
    parser::{Entity, Filter, OrderClause, OrderDirection},
};
use diesel::{pg::Pg, sql_query};
use diesel_async::{AsyncPgConnection, RunQueryDsl};
use serde_json::Value;

struct EntitySpec {
    name: &'static str,
    table: &'static str,
    select_columns: &'static str,
    default_order: &'static str,
    text_fields: &'static [&'static str],
    int_fields: &'static [&'static str],
    bool_fields: &'static [&'static str],
    mac_fields: &'static [&'static str],
    sort_fields: &'static [&'static str],
    extra_where: Option<&'static str>,
}

fn spec_for(entity: &Entity) -> Result<EntitySpec> {
    match entity {
        Entity::BgpPeers => Ok(EntitySpec {
            name: "bgp_peers",
            table: "platform.routing_bgp_peers",
            select_columns: "id, device_uid, vrf, peer_ip, local_ip, local_asn, remote_asn, \
                remote_bgp_id, state, admin_status, source, address_families, \
                prefixes_received, prefixes_accepted, prefixes_advertised, \
                updates_in, updates_out, uptime_seconds, last_error, \
                last_transition_at AT TIME ZONE 'UTC' AS last_transition_at, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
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
            extra_where: None,
        }),
        Entity::IgpAdjacencies => Ok(EntitySpec {
            name: "igp_adjacencies",
            table: "platform.routing_igp_adjacencies",
            select_columns: "id, device_uid, protocol, level_or_area, interface_name, \
                neighbor_id, neighbor_ip, neighbor_system_name, state, uptime_seconds, \
                metric, source, last_transition_at AT TIME ZONE 'UTC' AS last_transition_at, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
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
            extra_where: None,
        }),
        Entity::BfdSessions => Ok(EntitySpec {
            name: "bfd_sessions",
            table: "platform.routing_bfd_sessions",
            select_columns: "id, device_uid, vrf, local_ip, remote_ip, interface_name, \
                local_disc, remote_disc, state, diagnostic, min_tx_ms, min_rx_ms, \
                detect_multiplier, flaps_1h, flaps_24h, is_flapping, source, \
                last_transition_at AT TIME ZONE 'UTC' AS last_transition_at, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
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
            extra_where: None,
        }),
        Entity::L2vpnServices => Ok(EntitySpec {
            name: "l2vpn_services",
            table: "platform.routing_l2vpn_services",
            select_columns: "id, device_uid, service_type, service_name, service_id, vrf_rd, \
                oper_state, admin_state, pe_count, attachment_circuits, mac_fdb_count, \
                mac_fdb_limit, source, observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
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
            bool_fields: &[],
            mac_fields: &[],
            sort_fields: &[
                "device_uid",
                "service_type",
                "service_name",
                "oper_state",
                "pe_count",
                "mac_fdb_count",
                "observed_at",
            ],
            extra_where: None,
        }),
        Entity::Vlans => Ok(EntitySpec {
            name: "vlans",
            table: "platform.device_vlans",
            select_columns: "id, device_uid, vlan_id, name, status, tagged_ports, untagged_ports, \
                unique_mac_count, last_seen_generation, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            default_order: "vlan_id ASC, device_uid ASC",
            text_fields: &["device_uid", "name", "status"],
            int_fields: &["vlan_id", "unique_mac_count", "last_seen_generation"],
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
            extra_where: None,
        }),
        Entity::StpPorts => Ok(EntitySpec {
            name: "stp_ports",
            table: "platform.device_stp_ports",
            select_columns: "id, device_uid, instance_id, if_index, if_name, bridge_port, \
                port_role, port_state, path_cost, priority, designated_root, designated_bridge, \
                is_root_bridge, last_seen_generation, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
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
            extra_where: None,
        }),
        Entity::ArpEntries => Ok(EntitySpec {
            name: "arp_entries",
            table: "platform.device_arp_entries",
            select_columns: "id, device_uid, vrf, ip_address, ip_version, mac_address, if_index, \
                if_name, vlan_id, entry_type, last_seen_generation, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            default_order: "device_uid ASC, ip_address ASC",
            text_fields: &["device_uid", "vrf", "ip_address", "if_name", "entry_type"],
            int_fields: &["ip_version", "if_index", "vlan_id"],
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
            extra_where: None,
        }),
        Entity::FdbEntries => Ok(EntitySpec {
            name: "fdb_entries",
            table: "platform.device_fdb_entries",
            select_columns: "id, device_uid, vlan_id, mac_address, if_index, if_name, bridge_port, \
                entry_status, last_seen_generation, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            default_order: "device_uid ASC, vlan_id ASC, if_name ASC, mac_address ASC",
            text_fields: &["device_uid", "if_name", "entry_status"],
            int_fields: &["vlan_id", "if_index", "bridge_port"],
            bool_fields: &[],
            mac_fields: &["mac_address"],
            sort_fields: &[
                "device_uid",
                "vlan_id",
                "mac_address",
                "if_name",
                "observed_at",
            ],
            extra_where: None,
        }),
        Entity::Subnets => Ok(EntitySpec {
            name: "subnets",
            table: "platform.network_config_interface_facts",
            select_columns: "id, device_uid, if_name, ipv4_prefix, ipv6_prefix, vlan, vrf, \
                description, shutdown, updated_at AT TIME ZONE 'UTC' AS updated_at",
            default_order: "device_uid ASC, if_name ASC",
            text_fields: &["device_uid", "if_name", "ipv4_prefix", "ipv6_prefix", "vrf"],
            int_fields: &["vlan"],
            bool_fields: &["shutdown"],
            mac_fields: &[],
            sort_fields: &["device_uid", "if_name", "vlan", "vrf", "updated_at"],
            extra_where: Some("(ipv4_prefix IS NOT NULL OR ipv6_prefix IS NOT NULL)"),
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

    if let Some(extra) = spec.extra_where {
        conditions.push(extra.to_string());
    }

    for filter in &plan.filters {
        conditions.push(filter_condition(&spec, filter, &mut binds)?);
    }

    let where_sql = if conditions.is_empty() {
        String::new()
    } else {
        format!(" WHERE {}", conditions.join(" AND "))
    };

    let order_sql = order_clause(&spec, &plan.order)?;
    binds.push(BindParam::Int(plan.limit.max(1)));
    binds.push(BindParam::Int(plan.offset.max(0)));
    let sql = format!(
        "SELECT to_jsonb(r) AS payload FROM \
         (SELECT {} FROM {}{}{order_sql} LIMIT ? OFFSET ?) r",
        spec.select_columns, spec.table, where_sql
    );
    Ok((rewrite_placeholders(&sql), binds))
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
        let mac = filter.value.as_scalar()?.trim().to_ascii_lowercase();
        binds.push(BindParam::Text(mac));
        return Ok(format!("lower({field}) = ?"));
    }

    if spec.text_fields.contains(&field) {
        return text_condition(field, filter, binds, false);
    }

    if spec.int_fields.contains(&field) {
        return integer_condition(field, filter, binds);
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
    fn fdb_entries_filters_by_mac_and_returns_switchport_columns() {
        let plan = plan_for_query("in:fdb_entries mac:02:00:5e:cd:20:f3");
        let (sql, binds) = to_sql_and_params(&plan).expect("sql");
        assert!(sql.contains("FROM platform.device_fdb_entries"), "{sql}");
        assert!(sql.contains("device_uid"), "{sql}");
        assert!(sql.contains("if_name"), "{sql}");
        assert!(sql.contains("vlan_id"), "{sql}");
        assert!(sql.contains("observed_at"), "{sql}");
        assert!(!binds.is_empty());
    }

    #[test]
    fn routing_entities_target_canonical_platform_tables() {
        for (query, expected_table) in [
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
                "platform.network_config_interface_facts",
            ),
        ] {
            let plan = plan_for_query(query);
            let (sql, _) = to_sql_and_params(&plan).expect("sql");
            assert!(sql.contains(expected_table), "{query} -> {sql}");
        }
    }
}
