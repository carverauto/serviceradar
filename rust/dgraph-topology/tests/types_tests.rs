use dgraph_topology::{
    CanonicalEdge, DeviceWrite, EdgeKind, EdgeWrite, PrefixWrite, TopologyError, link_key,
};

#[test]
fn link_key_joins_kind_endpoints_and_interfaces() {
    let key = link_key(
        EdgeKind::CanonicalTopology.as_str(),
        "sr:host01.example.com",
        "sr:host02.example.com",
        "GigabitEthernet0/1",
        "GigabitEthernet0/2",
    );
    assert_eq!(
        key,
        "CANONICAL_TOPOLOGY|sr:host01.example.com|sr:host02.example.com|GigabitEthernet0/1|GigabitEthernet0/2"
    );
}

#[test]
fn edges_of_different_kinds_between_one_pair_do_not_share_a_key() {
    let canonical = EdgeWrite::canonical(
        "sr:host01.example.com",
        "sr:host02.example.com",
        "lldp",
        "direct-physical",
    );
    let mtr = EdgeWrite::mtr_path(
        "sr:host01.example.com",
        "sr:host02.example.com",
        "agent-lab-1",
    );
    assert_eq!(canonical.if_name_ab(), mtr.if_name_ab());
    assert_eq!(canonical.if_name_ba(), mtr.if_name_ba());
    assert_ne!(
        canonical.link_key(),
        mtr.link_key(),
        "a CANONICAL_TOPOLOGY upsert must not overwrite the MTR_PATH node"
    );
}

#[test]
fn canonical_edge_matches_god_view_shape() {
    let edge = CanonicalEdge::new(
        "sr:host01.example.com".to_string(),
        "sr:host02.example.com".to_string(),
        7,
        4,
        700,
        400,
        1_000_000_000,
        true,
        "snmp-l2".to_string(),
        "direct".to_string(),
        "high".to_string(),
        1,
        "eth1".to_string(),
        2,
        "eth2".to_string(),
        "k".to_string(),
        "mut-1".to_string(),
    );
    assert_eq!(edge.source(), "sr:host01.example.com");
    assert_eq!(edge.target(), "sr:host02.example.com");
    assert_eq!(edge.flow_pps(), 11);
    assert_eq!(edge.flow_bps(), 1100);
    assert_eq!(edge.flow_pps_ab(), 7);
    assert_eq!(edge.flow_pps_ba(), 4);
    assert_eq!(edge.flow_bps_ab(), 700);
    assert_eq!(edge.flow_bps_ba(), 400);
    assert_eq!(edge.capacity_bps(), 1_000_000_000);
    assert!(edge.telemetry_eligible());
    assert_eq!(edge.protocol(), "snmp-l2");
    assert_eq!(edge.evidence_class(), "direct");
    assert_eq!(edge.confidence_tier(), "high");
    assert_eq!(edge.local_if_index_ab(), 1);
    assert_eq!(edge.local_if_name_ab(), "eth1");
    assert_eq!(edge.local_if_index_ba(), 2);
    assert_eq!(edge.local_if_name_ba(), "eth2");
    assert_eq!(edge.link_key(), "k");
    assert_eq!(edge.mutation_id(), "mut-1");
}

#[test]
fn neighbourhood_edge_carries_kind_and_god_view_shape() {
    let edge = CanonicalEdge::new(
        "sr:host01.example.com".to_string(),
        "sr:host02.example.com".to_string(),
        0,
        0,
        0,
        0,
        0,
        false,
        "mtr".to_string(),
        "path".to_string(),
        "low".to_string(),
        0,
        String::new(),
        0,
        String::new(),
        "k".to_string(),
        String::new(),
    );
    let neighbourhood = dgraph_topology::NeighbourhoodEdge::new("MTR_PATH", edge.clone());
    assert_eq!(neighbourhood.kind(), "MTR_PATH");
    assert_eq!(neighbourhood.edge(), &edge);
}

#[test]
fn device_write_does_not_carry_a_config_body() {
    let device = DeviceWrite::new("sr:host01.example.com")
        .with_hostname("host01.example.com")
        .with_ip("192.0.2.10")
        .with_config_revision_id("rev-1");
    assert_eq!(device.id(), "sr:host01.example.com");
    assert_eq!(device.hostname(), Some("host01.example.com"));
    assert_eq!(device.ip(), Some("192.0.2.10"));
    assert_eq!(device.config_revision_id(), Some("rev-1"));
}

#[test]
fn prefix_write_is_keyed_by_documentation_cidr() {
    let prefix = PrefixWrite::new("192.0.2.0/24", "ipv4");
    assert_eq!(prefix.cidr(), "192.0.2.0/24");
    assert_eq!(prefix.family(), "ipv4");
}

#[test]
fn edge_kinds_match_age_relationship_names() {
    assert_eq!(EdgeKind::ConnectsTo.as_str(), "CONNECTS_TO");
    assert_eq!(EdgeKind::CanonicalTopology.as_str(), "CANONICAL_TOPOLOGY");
    assert_eq!(EdgeKind::MtrPath.as_str(), "MTR_PATH");
    assert_eq!(EdgeKind::AttachedTo.as_str(), "ATTACHED_TO");
    assert_eq!(
        EdgeKind::ObservedTo.as_str(),
        "OBSERVED_TO",
        "this plane is labelled OBSERVED_TO and must not be relabelled"
    );
    assert_eq!(EdgeKind::Contains.as_str(), "CONTAINS");
}

#[test]
fn config_declared_edge_uses_config_ingestor() {
    let edge = EdgeWrite::config_declared("sr:host01.example.com", "sr:host02.example.com");
    assert_eq!(edge.kind(), EdgeKind::ConfigDeclared);
    assert_eq!(edge.protocol(), "config");
    assert_eq!(edge.evidence_class(), "config-declared");
    assert_eq!(edge.ingestor(), "network_config_v1");
}

#[test]
fn canonical_edge_write_sets_mapper_ingestor() {
    let edge = EdgeWrite::canonical(
        "sr:host01.example.com",
        "sr:host02.example.com",
        "lldp",
        "direct-physical",
    )
    .with_interfaces("Gi0/1", 1, "Gi0/2", 2)
    .with_flow(7, 4, 700, 400, 1_000_000_000, true)
    .with_mutation_id("mut-1");
    assert_eq!(edge.kind(), EdgeKind::CanonicalTopology);
    assert_eq!(edge.ingestor(), "mapper_topology_v1");
    assert_eq!(
        edge.link_key(),
        "CANONICAL_TOPOLOGY|sr:host01.example.com|sr:host02.example.com|Gi0/1|Gi0/2"
    );
    assert!(edge.telemetry_eligible());
}

/// This error reaches the application log on every failed write, so the
/// guarantee has to hold for the variant itself, not for one call site.
#[test]
fn a_connect_error_never_renders_the_acl_password() {
    let err = TopologyError::Connect(
        "dgraph://groot:s3cr3t@alpha.example.com:9080?sslmode=require".to_string(),
        "transport error".to_string(),
    );
    let rendered = err.to_string();

    assert!(
        !rendered.contains("s3cr3t"),
        "connect error leaked the ACL password: {rendered}"
    );
    assert!(
        rendered.contains("alpha.example.com:9080"),
        "connect error must still name the endpoint: {rendered}"
    );
}

#[test]
fn only_learned_reports_are_keyed_by_port_index() {
    let key = |kind, protocol: &str, class: &str, name: &str, index| {
        EdgeWrite::mapper_evidence("sr:a", "sr:b", kind, protocol, class)
            .with_interfaces(name, index, "02:00:00:00:00:0b", 0)
            .link_key()
    };
    for kind in [EdgeKind::AttachedTo, EdgeKind::InferredTo] {
        let learned = |name, index| key(kind, "SNMP-L2", "inferred-segment", name, index);
        assert_ne!(learned("", 31), learned("", 32));
        assert_eq!(
            learned("", 31),
            format!("{}|sr:a|sr:b|ifindex:31|02:00:00:00:00:0b", kind.as_str())
        );
        assert_ne!(learned("lan1", 31), learned("lan1", 32));
        assert_ne!(learned("lan1", 31), learned("lan2", 31));
        assert_ne!(learned("lan1", 31), learned("", 31));
        assert_eq!(
            learned("lan1", 0),
            format!("{}|sr:a|sr:b|lan1|02:00:00:00:00:0b", kind.as_str())
        );
        assert_eq!(
            key(kind, "lldp", "direct-physical", "lan1", 31),
            key(kind, "lldp", "direct-physical", "lan1", 32)
        );
        assert_eq!(
            learned("", 0),
            format!("{}|sr:a|sr:b||02:00:00:00:00:0b", kind.as_str())
        );
        assert_eq!(
            key(kind, "lldp", "direct-physical", "", 31),
            key(kind, "lldp", "direct-physical", "", 32)
        );
    }
    assert_eq!(
        key(
            EdgeKind::CanonicalTopology,
            "SNMP-L2",
            "inferred-segment",
            "",
            31
        ),
        "CANONICAL_TOPOLOGY|sr:a|sr:b||02:00:00:00:00:0b"
    );
}
