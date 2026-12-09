use dgraph_topology::{
    ExternalEdgeKind, ExternalEdgeWrite, ExternalNodeKind, ExternalNodeWrite,
    ExternalSnapshotWrite, clamp_max_hops, clamp_query_limit,
};

fn sample_node(id: &str, kind: ExternalNodeKind) -> ExternalNodeWrite {
    ExternalNodeWrite {
        id: id.to_string(),
        kind,
        asn: Some(64_512),
        label: Some(format!("node-{id}")),
        region: Some("us-east".to_string()),
        ip: None,
        rpki_state: Some("valid".to_string()),
        rtbh_active: Some(false),
        max_length: None,
        irr_status: None,
        metro: None,
        iata: None,
        country_code: Some("US".to_string()),
        outage_state: Some("up".to_string()),
        port_speed_mbps: None,
        ingestor: None,
        last_seen: "2026-11-25T00:00:00Z".to_string(),
        expires_at: Some("2026-11-25T00:15:00Z".to_string()),
    }
}

fn sample_edge(src: &str, dst: &str, kind: ExternalEdgeKind, avg_rtt_us: i64) -> ExternalEdgeWrite {
    ExternalEdgeWrite {
        src_id: src.to_string(),
        dst_id: dst.to_string(),
        kind,
        border_asn: Some(64_513),
        as_boundary_confidence: Some(0.95),
        avg_rtt_us: Some(avg_rtt_us),
        loss_pct: Some(0.0),
        port_speed_mbps: None,
        if_name: None,
        if_index: None,
        egress_source: None,
        egress_primary: None,
        ingestor: None,
        last_seen: "2026-11-25T00:00:00Z".to_string(),
        ttl_secs: Some(900),
        expires_at: Some("2026-11-25T00:15:00Z".to_string()),
    }
}

#[test]
fn external_node_kinds_parse_and_format_canonically() {
    for (raw, expected) in [
        ("Vantage", "Vantage"),
        ("transit_router", "TransitRouter"),
        ("IXP", "IXP"),
        ("facility", "Facility"),
        ("ASN", "ASN"),
        ("prefix", "Prefix"),
        ("anycast_pop", "AnycastPop"),
        ("saas_target", "SaasTarget"),
    ] {
        let parsed = ExternalNodeKind::parse(raw).expect("valid kind");
        assert_eq!(parsed.as_str(), expected);
    }
    assert!(ExternalNodeKind::parse("unknown_kind").is_none());
}

#[test]
fn external_edge_kinds_never_use_canonical_topology() {
    for (raw, expected) in [
        ("traceroute_hop", "TRACEROUTE_HOP"),
        ("border_handoff", "BORDER_HANDOFF"),
        ("as_rel_provider", "AS_REL_PROVIDER"),
        ("as_rel_peer", "AS_REL_PEER"),
        ("ixp_member", "IXP_MEMBER"),
        ("anycast_serves", "ANYCAST_SERVES"),
        ("egresses_to", "EGRESSES_TO"),
    ] {
        let parsed = ExternalEdgeKind::parse(raw).expect("valid edge kind");
        assert_eq!(parsed.as_str(), expected);
        assert_ne!(parsed.as_str(), "CANONICAL_TOPOLOGY");
    }
    assert!(ExternalEdgeKind::parse("canonical_topology").is_none());
}

#[test]
fn external_edge_link_key_collapses_across_rounds() {
    let e1 = sample_edge(
        "transit:192.0.2.1",
        "transit:198.51.100.1",
        ExternalEdgeKind::TracerouteHop,
        12_000,
    );
    let e2 = sample_edge(
        "transit:192.0.2.1",
        "transit:198.51.100.1",
        ExternalEdgeKind::TracerouteHop,
        18_500,
    );
    assert_eq!(e1.link_key(), e2.link_key());
    assert_eq!(
        e1.link_key(),
        "TRACEROUTE_HOP|transit:192.0.2.1|transit:198.51.100.1||"
    );
}

#[test]
fn egress_edge_link_key_distinguishes_interfaces_to_same_upstream_asn() {
    let mut e1 = sample_edge("sr:rtr-01", "asn:64512", ExternalEdgeKind::EgressesTo, 0);
    e1.if_name = Some("et-0/0/0".to_string());
    let mut e2 = sample_edge("sr:rtr-01", "asn:64512", ExternalEdgeKind::EgressesTo, 0);
    e2.if_name = Some("et-0/0/1".to_string());
    let e3 = sample_edge("sr:rtr-01", "asn:64512", ExternalEdgeKind::EgressesTo, 0);

    assert_eq!(e1.link_key(), "EGRESSES_TO|sr:rtr-01|asn:64512|et-0/0/0|");
    assert_eq!(e2.link_key(), "EGRESSES_TO|sr:rtr-01|asn:64512|et-0/0/1|");
    assert_eq!(e3.link_key(), "EGRESSES_TO|sr:rtr-01|asn:64512||");
    assert_ne!(e1.link_key(), e2.link_key());
}

#[test]
fn snapshot_deduped_collapses_duplicate_nodes_and_edges() {
    let snap = ExternalSnapshotWrite {
        generated_at: "2026-11-25T00:00:00Z".to_string(),
        ttl_secs: 900,
        discard_when_expired: false,
        nodes: vec![
            sample_node("asn:64512", ExternalNodeKind::Asn),
            sample_node("asn:64512", ExternalNodeKind::Asn),
            sample_node("203.0.113.0/24", ExternalNodeKind::Prefix),
            sample_node("2001:db8:1::/48", ExternalNodeKind::Prefix),
        ],
        edges: vec![
            sample_edge(
                "asn:64512",
                "asn:64513",
                ExternalEdgeKind::AsRelProvider,
                1_000,
            ),
            sample_edge(
                "asn:64512",
                "asn:64513",
                ExternalEdgeKind::AsRelProvider,
                2_000,
            ),
        ],
    };

    let deduped = snap.deduped();
    assert_eq!(deduped.nodes.len(), 3);
    assert_eq!(deduped.edges.len(), 1);
    assert_eq!(deduped.edges[0].avg_rtt_us, Some(2_000));
}

#[test]
fn snapshot_deduped_keeps_latest_observation_and_lease_in_either_order() {
    let mut later_node = sample_node("asn:64512", ExternalNodeKind::Asn);
    later_node.last_seen = "2026-11-25T00:10:00Z".to_string();
    later_node.expires_at = Some("2026-11-25T00:25:00Z".to_string());
    let earlier_node = sample_node("asn:64512", ExternalNodeKind::Asn);
    let mut later_edge = sample_edge("asn:64512", "asn:64513", ExternalEdgeKind::AsRelPeer, 1_000);
    later_edge.last_seen = "2026-11-25T00:10:00Z".to_string();
    later_edge.expires_at = Some("2026-11-25T00:25:00Z".to_string());
    let earlier_edge = sample_edge("asn:64512", "asn:64513", ExternalEdgeKind::AsRelPeer, 2_000);

    for (nodes, edges) in [
        (
            vec![later_node.clone(), earlier_node.clone()],
            vec![later_edge.clone(), earlier_edge.clone()],
        ),
        (
            vec![earlier_node.clone(), later_node.clone()],
            vec![earlier_edge.clone(), later_edge.clone()],
        ),
    ] {
        let deduped = ExternalSnapshotWrite {
            generated_at: "2026-11-25T00:00:00Z".to_string(),
            ttl_secs: 900,
            discard_when_expired: false,
            nodes,
            edges,
        }
        .deduped();
        for (last_seen, expires_at) in [
            (&deduped.nodes[0].last_seen, &deduped.nodes[0].expires_at),
            (&deduped.edges[0].last_seen, &deduped.edges[0].expires_at),
        ] {
            assert_eq!(last_seen, "2026-11-25T00:10:00Z");
            assert_eq!(expires_at.as_deref(), Some("2026-11-25T00:25:00Z"));
        }
    }
}

#[test]
fn snapshot_deduped_preserves_max_positive_port_speed_mbps() {
    let mut ixp_fast = sample_node("ixp:501", ExternalNodeKind::Ixp);
    ixp_fast.port_speed_mbps = Some(100_000);
    let mut ixp_slow = sample_node("ixp:501", ExternalNodeKind::Ixp);
    ixp_slow.port_speed_mbps = Some(10_000);
    let mut ixp_none = sample_node("ixp:502", ExternalNodeKind::Ixp);
    ixp_none.port_speed_mbps = Some(40_000);
    let mut ixp_zero = sample_node("ixp:502", ExternalNodeKind::Ixp);
    ixp_zero.port_speed_mbps = Some(0);
    let mut ixp_neg = sample_node("ixp:503", ExternalNodeKind::Ixp);
    ixp_neg.port_speed_mbps = Some(-5);

    let mut edge_fast = sample_edge("asn:64512", "ixp:501", ExternalEdgeKind::IxpMember, 1_000);
    edge_fast.port_speed_mbps = Some(100_000);
    let mut edge_slow = sample_edge("asn:64512", "ixp:501", ExternalEdgeKind::IxpMember, 2_000);
    edge_slow.port_speed_mbps = Some(10_000);

    let mut edge_none_first =
        sample_edge("asn:64512", "ixp:502", ExternalEdgeKind::IxpMember, 1_000);
    edge_none_first.port_speed_mbps = None;
    let mut edge_pos_second =
        sample_edge("asn:64512", "ixp:502", ExternalEdgeKind::IxpMember, 1_500);
    edge_pos_second.port_speed_mbps = Some(40_000);

    let mut edge_pos_first = sample_edge(
        "asn:64512",
        "ixp:503",
        ExternalEdgeKind::BorderHandoff,
        1_000,
    );
    edge_pos_first.port_speed_mbps = Some(25_000);
    let mut edge_none_second = sample_edge(
        "asn:64512",
        "ixp:503",
        ExternalEdgeKind::BorderHandoff,
        1_200,
    );
    edge_none_second.port_speed_mbps = None;

    let snap = ExternalSnapshotWrite {
        generated_at: "2026-11-27T00:00:00Z".to_string(),
        ttl_secs: 900,
        discard_when_expired: false,
        nodes: vec![ixp_fast, ixp_slow, ixp_none, ixp_zero, ixp_neg],
        edges: vec![
            edge_fast,
            edge_slow,
            edge_none_first,
            edge_pos_second,
            edge_pos_first,
            edge_none_second,
        ],
    };

    let deduped = snap.deduped();
    let n501 = deduped.nodes.iter().find(|n| n.id == "ixp:501").unwrap();
    let n502 = deduped.nodes.iter().find(|n| n.id == "ixp:502").unwrap();
    let n503 = deduped.nodes.iter().find(|n| n.id == "ixp:503").unwrap();
    assert_eq!(n501.port_speed_mbps, Some(100_000));
    assert_eq!(n502.port_speed_mbps, Some(40_000));
    assert_eq!(n503.port_speed_mbps, None);

    let e501 = deduped
        .edges
        .iter()
        .find(|e| e.dst_id == "ixp:501")
        .unwrap();
    let e502 = deduped
        .edges
        .iter()
        .find(|e| e.dst_id == "ixp:502")
        .unwrap();
    let e503 = deduped
        .edges
        .iter()
        .find(|e| e.dst_id == "ixp:503")
        .unwrap();
    assert_eq!(e501.port_speed_mbps, Some(100_000));
    assert_eq!(e501.avg_rtt_us, Some(2_000));
    assert_eq!(e502.port_speed_mbps, Some(40_000));
    assert_eq!(e503.port_speed_mbps, Some(25_000));
}

#[test]
fn query_bounds_are_strictly_clamped() {
    assert_eq!(clamp_max_hops(0), 4);
    assert_eq!(clamp_max_hops(3), 3);
    assert_eq!(clamp_max_hops(99), 8);

    assert_eq!(clamp_query_limit(0), 50);
    assert_eq!(clamp_query_limit(25), 25);
    assert_eq!(clamp_query_limit(10_000), 200);
}
