use super::*;
use crate::query::advisory::plan_for_query;

#[test]
fn fdb_entries_canonicalizes_mac_and_supports_negation() {
    for raw in ["02:00:5e:cd:20:f3", "02-00-5E-CD-20-F3", "02005ECD20F3"] {
        let plan = plan_for_query(&format!("in:fdb_entries mac_address:{raw}"));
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

    // Non-canonical aliases must be rejected for both filters and stats grouping.
    for rejected in [
        "in:fdb_entries mac:02:00:5e:cd:20:f3",
        "in:bfd_sessions flapping:true",
        r#"in:fdb_entries stats:"count() as n by mac""#,
        r#"in:bfd_sessions stats:"count() as n by flapping""#,
    ] {
        let plan = plan_for_query(rejected);
        assert!(
            to_sql_and_params(&plan).is_err(),
            "expected alias query to fail: {rejected}"
        );
    }
}

#[test]
fn routing_entities_support_time_range_and_stats() {
    let stats_plan = plan_for_query(r#"in:bgp_peers stats:"count() as peers by state""#);
    let (stats_sql, _) = to_sql_and_params(&stats_plan).expect("stats sql");
    assert!(
        stats_sql.contains("FROM platform.routing_bgp_peers"),
        "{stats_sql}"
    );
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
            "in:bfd_sessions is_flapping:true",
            "transition_timestamps",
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

#[test]
fn subnets_expands_dual_stack_prefixes_and_uses_stable_cidr_tie_breaker() {
    let default_plan = plan_for_query("in:subnets cidr:2001:db8::/64");
    let (default_sql, _) = to_sql_and_params(&default_plan).expect("subnets default sql");
    assert!(
        default_sql.contains("CROSS JOIN LATERAL"),
        "expected dual-stack lateral expansion: {default_sql}"
    );
    assert!(
        default_sql.contains("NULLIF(f.ipv4_prefix, '')")
            && default_sql.contains("NULLIF(f.ipv6_prefix, '')"),
        "{default_sql}"
    );
    assert!(
        default_sql.contains("ORDER BY device_uid ASC, if_name ASC, id ASC, cidr ASC"),
        "{default_sql}"
    );

    let sorted_plan = plan_for_query("in:subnets sort:device_uid:desc");
    let (sorted_sql, _) = to_sql_and_params(&sorted_plan).expect("subnets sorted sql");
    assert!(
        sorted_sql.contains("ORDER BY device_uid DESC NULLS LAST, id ASC, cidr ASC"),
        "{sorted_sql}"
    );
}
