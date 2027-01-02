//! Table and field specifications for control-plane routing and L2 inventory SRQL entities.

use crate::{
    error::{Result, ServiceError},
    parser::Entity,
};

pub(super) struct EntitySpec {
    pub(super) name: &'static str,
    pub(super) from_sql: &'static str,
    pub(super) select_columns: &'static str,
    pub(super) time_column: &'static str,
    pub(super) default_order: &'static str,
    pub(super) tie_breaker: &'static str,
    pub(super) text_fields: &'static [&'static str],
    pub(super) int_fields: &'static [&'static str],
    pub(super) float_fields: &'static [&'static str],
    pub(super) bool_fields: &'static [&'static str],
    pub(super) mac_fields: &'static [&'static str],
    pub(super) sort_fields: &'static [&'static str],
}

const BFD_SESSIONS_FROM_SQL: &str = "(SELECT s.id, s.device_uid, s.vrf, s.local_ip, \
    s.remote_ip, s.interface_name, s.local_disc, s.remote_disc, s.state, s.diagnostic, \
    s.min_tx_ms, s.min_rx_ms, s.detect_multiplier, \
    eff.flaps_1h, eff.flaps_24h, (eff.flaps_1h >= 3) AS is_flapping, \
    s.source, s.last_transition_at, s.observed_at, s.metadata \
    FROM platform.routing_bfd_sessions s \
    CROSS JOIN LATERAL ( \
        SELECT \
            CASE \
                WHEN jsonb_typeof(s.metadata->'transition_timestamps') = 'array' THEN \
                    (SELECT COUNT(*)::integer \
                     FROM jsonb_array_elements_text(s.metadata->'transition_timestamps') AS t(ts) \
                     WHERE t.ts::timestamptz >= now() - interval '1 hour' \
                       AND t.ts::timestamptz <= now()) \
                WHEN s.last_transition_at IS NOT NULL AND s.last_transition_at < now() - interval '1 hour' THEN 0 \
                ELSE COALESCE(s.flaps_1h, 0) \
            END AS flaps_1h, \
            CASE \
                WHEN jsonb_typeof(s.metadata->'transition_timestamps') = 'array' THEN \
                    (SELECT COUNT(*)::integer \
                     FROM jsonb_array_elements_text(s.metadata->'transition_timestamps') AS t(ts) \
                     WHERE t.ts::timestamptz >= now() - interval '24 hours' \
                       AND t.ts::timestamptz <= now()) \
                WHEN s.last_transition_at IS NOT NULL AND s.last_transition_at < now() - interval '24 hours' THEN 0 \
                ELSE COALESCE(s.flaps_24h, 0) \
            END AS flaps_24h \
    ) eff) bfd_sessions";

const L2VPN_SERVICES_FROM_SQL: &str = "(SELECT id, device_uid, service_type, service_name, \
    service_id, vrf_rd, oper_state, admin_state, pe_count, attachment_circuits, mac_fdb_count, \
    mac_fdb_limit, \
    CASE WHEN mac_fdb_limit IS NULL OR mac_fdb_limit <= 0 THEN NULL \
         ELSE ROUND(LEAST((mac_fdb_count::numeric / mac_fdb_limit::numeric) * 100.0, 100.0), 1)::double precision \
    END AS mac_fdb_utilization_pct, \
    source, observed_at, metadata \
    FROM platform.routing_l2vpn_services) l2vpn_services";

const CURRENT_SUBNETS_FROM_SQL: &str = "(SELECT f.id, f.device_uid, f.if_name, \
    p.cidr, \
    f.ipv4_prefix, f.ipv6_prefix, f.vlan, f.vrf, f.description, f.shutdown, f.updated_at \
    FROM platform.network_config_interface_facts f \
    JOIN (SELECT DISTINCT ON (device_uid) id \
          FROM platform.network_config_revisions \
          ORDER BY device_uid, retrieved_at DESC NULLS LAST, inserted_at DESC) latest \
      ON latest.id = f.revision_id \
    CROSS JOIN LATERAL ( \
        SELECT DISTINCT v.cidr \
        FROM (VALUES (NULLIF(f.ipv4_prefix, '')), (NULLIF(f.ipv6_prefix, ''))) AS v(cidr) \
        WHERE v.cidr IS NOT NULL \
    ) p) current_subnets";

pub(super) fn spec_for(entity: &Entity) -> Result<EntitySpec> {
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
            tie_breaker: "id ASC",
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
            tie_breaker: "id ASC",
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
            from_sql: BFD_SESSIONS_FROM_SQL,
            select_columns: "id, device_uid, vrf, local_ip, remote_ip, interface_name, \
                local_disc, remote_disc, state, diagnostic, min_tx_ms, min_rx_ms, \
                detect_multiplier, flaps_1h, flaps_24h, is_flapping, source, \
                last_transition_at AT TIME ZONE 'UTC' AS last_transition_at, \
                observed_at AT TIME ZONE 'UTC' AS observed_at, metadata",
            time_column: "observed_at",
            default_order: "is_flapping DESC, flaps_1h DESC, device_uid ASC, local_ip ASC, remote_ip ASC",
            tie_breaker: "id ASC",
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
                "local_ip",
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
            tie_breaker: "id ASC",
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
            tie_breaker: "id ASC",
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
            tie_breaker: "id ASC",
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
            tie_breaker: "id ASC",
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
            tie_breaker: "id ASC",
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
            tie_breaker: "id ASC, cidr ASC",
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
