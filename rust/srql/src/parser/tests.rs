use super::*;
use crate::error::ServiceError;

#[test]
fn parses_basic_query() {
    let ast = parse("in:devices hostname:%cam% limit:50 sort:last_seen:desc").unwrap();
    assert_eq!(ast.limit, Some(50));
    assert_eq!(ast.order.len(), 1);
    assert_eq!(ast.filters.len(), 1);
    assert!(matches!(ast.entity, Entity::Devices));
    assert!(matches!(ast.filters[0].op, FilterOp::Like));
}

#[test]
fn parses_canonical_mtr_traces_query() {
    let ast = parse("in:mtr_traces time:last_1h sort:time:desc limit:1")
        .expect("mtr_traces is a catalog-advertised SRQL entity");

    assert_eq!(
        serde_json::to_value(&ast.entity).unwrap(),
        serde_json::json!("mtr_traces")
    );
    assert!(ast.time_filter.is_some());
    assert_eq!(ast.order.len(), 1);
    assert_eq!(ast.order[0].field, "time");
    assert!(matches!(ast.order[0].direction, OrderDirection::Desc));
    assert_eq!(ast.limit, Some(1));
}

#[test]
fn parses_mtr_handshake_and_reply_type_comparisons() {
    let ast = parse("in:mtr_traces tcp_syn_drop_pct:>=12.5 !tcp_syn_unanswered:0").unwrap();
    assert_eq!(ast.filters.len(), 2);
    assert_eq!(ast.filters[0].field, "tcp_syn_drop_pct");
    assert!(matches!(ast.filters[0].op, FilterOp::Gte));
    assert_eq!(ast.filters[0].value.as_scalar().unwrap(), "12.5");
    assert_eq!(ast.filters[1].field, "tcp_syn_unanswered");
    assert!(matches!(ast.filters[1].op, FilterOp::NotEq));

    let ast = parse("in:mtr_hops reply_rst:>0").unwrap();
    assert!(matches!(ast.entity, Entity::MtrHops));
    assert_eq!(ast.filters[0].field, "reply_rst");
    assert!(matches!(ast.filters[0].op, FilterOp::Gt));
    assert_eq!(ast.filters[0].value.as_scalar().unwrap(), "0");
}

#[test]
fn parses_lists() {
    let ast = parse("in:devices discovery_sources:(sweep,armis)").unwrap();
    assert_eq!(ast.filters.len(), 1);
    assert!(matches!(ast.filters[0].value, FilterValue::List(_)));
}

#[test]
fn parses_bracket_lists() {
    let ast = parse("in:devices if_index:[1,2]").unwrap();
    assert_eq!(ast.filters.len(), 1);
    assert!(matches!(ast.filters[0].value, FilterValue::List(_)));
    assert!(matches!(ast.filters[0].op, FilterOp::In));
}

#[test]
fn rejects_empty_list_filters() {
    let err = parse("in:logs service:()").unwrap_err();
    assert!(matches!(err, ServiceError::InvalidRequest(_)));

    let err = parse("in:logs service:[]").unwrap_err();
    assert!(matches!(err, ServiceError::InvalidRequest(_)));
}

#[test]
fn implicitly_promotes_wildcard_text_filters_to_like() {
    let ast = parse("in:devices hostname:%cam%").unwrap();

    assert_eq!(ast.filters.len(), 1);
    assert!(matches!(ast.filters[0].op, FilterOp::Like));
}

#[test]
fn log_cookbook_body_wildcards_use_like() {
    for (field, negated, op) in [
        ("body", "", FilterOp::Like),
        ("body", "!", FilterOp::NotLike),
        ("message", "", FilterOp::Like),
    ] {
        let ast = parse(&format!("in:logs {negated}{field}:%gateway% time:last_24h")).unwrap();
        assert!(matches!(
            (&ast.filters[0].op, &op),
            (FilterOp::Like, FilterOp::Like) | (FilterOp::NotLike, FilterOp::NotLike)
        ));
        assert_eq!(ast.filters[0].value.as_scalar().unwrap(), "%gateway%");
    }
    let ast = parse(r#"in:logs body:"synthetic timeout""#).unwrap();
    assert!(matches!(ast.filters[0].op, FilterOp::Eq));
}

fn assert_implicit_wildcard_filter_is_like(field: &str) {
    // Filter parsing is entity-independent. Use an existing entity here so a
    // missing mtr_traces registration cannot mask a missing text-field rule.
    let query = format!("in:devices {field}:%needle%");
    let ast = parse(&query).unwrap();

    assert_eq!(ast.filters.len(), 1, "{query}");
    assert_eq!(ast.filters[0].field, field, "{query}");
    assert!(matches!(ast.filters[0].op, FilterOp::Like), "{query}");
    assert_eq!(ast.filters[0].value.as_scalar().unwrap(), "%needle%");
}

#[test]
fn implicitly_promotes_mtr_target_ip_wildcards_to_like() {
    assert_implicit_wildcard_filter_is_like("target_ip");
}

#[test]
fn implicitly_promotes_mtr_check_name_wildcards_to_like() {
    assert_implicit_wildcard_filter_is_like("check_name");
}

#[test]
fn implicitly_promotes_mtr_error_wildcards_to_like() {
    assert_implicit_wildcard_filter_is_like("error");
}

// `vendor` was on the implicit-LIKE allowlist but `vendor_name` (the OCSF
// device field the UI and docs use) was not, so `vendor_name:%aruba%` stayed an
// equality match on the literal `%aruba%` and found nothing.
#[test]
fn implicitly_promotes_device_vendor_name_wildcards_to_like() {
    assert_implicit_wildcard_filter_is_like("vendor_name");
}

#[test]
fn implicitly_promotes_device_model_wildcards_to_like() {
    assert_implicit_wildcard_filter_is_like("model");
}

#[test]
fn promotes_camera_display_name_and_region_wildcards_only_for_camera_sources() {
    for field in ["display_name", "region"] {
        let query = format!("in:camera_sources {field}:%needle%");
        let ast = parse(&query).unwrap();
        assert_eq!(ast.filters.len(), 1, "{query}");
        assert_eq!(ast.filters[0].field, field, "{query}");
        assert!(matches!(ast.filters[0].op, FilterOp::Like), "{query}");
        assert_eq!(ast.filters[0].value.as_scalar().unwrap(), "%needle%");

        let negated_query = format!("in:camera_sources !{field}:%needle%");
        let negated_ast = parse(&negated_query).unwrap();
        assert_eq!(negated_ast.filters.len(), 1, "{negated_query}");
        assert!(
            matches!(negated_ast.filters[0].op, FilterOp::NotLike),
            "{negated_query}"
        );

        let exact_query = format!("in:camera_sources {field}:needle");
        let exact_ast = parse(&exact_query).unwrap();
        assert_eq!(exact_ast.filters.len(), 1, "{exact_query}");
        assert!(
            matches!(exact_ast.filters[0].op, FilterOp::Eq),
            "{exact_query}"
        );
    }

    for query in [
        "in:devices display_name:%needle%",
        "in:devices region:%needle%",
    ] {
        let ast = parse(query).unwrap();
        assert_eq!(ast.filters.len(), 1, "{query}");
        assert!(
            matches!(ast.filters[0].op, FilterOp::Eq),
            "non-camera query '{query}' must not promote % wildcard to Like"
        );
    }

    for query in [
        "in:devices !display_name:%needle%",
        "in:devices !region:%needle%",
    ] {
        let ast = parse(query).unwrap();
        assert_eq!(ast.filters.len(), 1, "{query}");
        assert!(
            matches!(ast.filters[0].op, FilterOp::NotEq),
            "non-camera query '{query}' must not promote negated % wildcard to NotLike"
        );
    }
}

#[test]
fn negated_region_wildcard_selects_cameras_without_a_region() {
    let ast = parse("in:camera_sources !region:%_%").unwrap();

    assert_eq!(ast.filters.len(), 1);
    assert_eq!(ast.filters[0].field, "region");
    assert!(matches!(ast.filters[0].op, FilterOp::NotLike));
    assert_eq!(ast.filters[0].value.as_scalar().unwrap(), "%_%");
}

#[test]
fn implicitly_promotes_device_type_wildcards_to_like() {
    for query in ["in:devices type:%kiosk%", "in:devices device_type:%kiosk%"] {
        let ast = parse(query).unwrap();

        assert_eq!(ast.filters.len(), 1, "{query}");
        assert!(matches!(ast.filters[0].op, FilterOp::Like), "{query}");
        assert_eq!(
            ast.filters[0].value.as_scalar().unwrap(),
            "%kiosk%",
            "{query}"
        );
    }
}

#[test]
fn implicitly_promotes_supported_device_jsonb_wildcards_to_like() {
    for query in [
        "in:devices os.name:%OS%",
        "in:devices os.version:%17%",
        "in:devices os.type:%network%",
        "in:devices hw_info.serial_number:%ABC%",
        "in:devices hw_info.cpu_type:%arm%",
        "in:devices hw_info.cpu_architecture:%x86%",
        "in:devices switch_port_attachment.switch_hostname:%asw%",
        "in:devices vlan_uid:%56%",
    ] {
        let ast = parse(query).unwrap();

        assert_eq!(ast.filters.len(), 1, "{query}");
        assert!(matches!(ast.filters[0].op, FilterOp::Like), "{query}");
    }
}

#[test]
fn implicitly_promotes_dynamic_jsonb_wildcards_to_like() {
    let ast = parse("in:devices tags.Role:%edge% !metadata.Zone:%legacy%").unwrap();

    assert_eq!(ast.filters.len(), 2);
    assert_eq!(ast.filters[0].field, "tags.Role");
    assert!(matches!(ast.filters[0].op, FilterOp::Like));
    assert_eq!(ast.filters[1].field, "metadata.Zone");
    assert!(matches!(ast.filters[1].op, FilterOp::NotLike));
}

#[test]
fn parses_threat_intel_matches_entity() {
    let ast =
        parse("in:threat_intel_matches source:alienvault_otx sort:evaluated_at:desc limit:100")
            .unwrap();
    assert!(matches!(
        ast.entity,
        crate::parser::Entity::ThreatIntelMatches
    ));
    assert_eq!(ast.filters[0].field, "source");
    assert_eq!(ast.order[0].field, "evaluated_at");
}

#[test]
fn parses_ioc_matches_alias() {
    let ast = parse("in:ioc_matches ip:198.51.100.10").unwrap();
    assert!(matches!(
        ast.entity,
        crate::parser::Entity::ThreatIntelMatches
    ));
}

#[test]
fn parses_source_fact_disagreement_entity() {
    let ast = parse(
        "in:source_fact_disagreements fact_key:switch_port_attachment status:open sort:last_detected_at:desc",
    )
    .unwrap();
    assert!(matches!(
        ast.entity,
        crate::parser::Entity::SourceFactDisagreements
    ));
    assert_eq!(ast.filters[0].field, "fact_key");
    assert_eq!(ast.filters[1].field, "status");
}

#[test]
fn parses_every_identity_diagnostic_entity_alias() {
    use crate::parser::Entity;

    // Every alias here must ALSO appear in the web-ng SRQL EntityAccess map.
    // `permission_for_query/1` returns :passthrough for entities it does not
    // know, so an alias the parser accepts but the map omits is an ungated
    // entity on the HTTP and MCP paths, failing open and silently.
    let cases: &[(&str, Entity)] = &[
        ("merge_audit", Entity::MergeAudit),
        ("device_merges", Entity::MergeAudit),
        ("merges", Entity::MergeAudit),
        ("device_revival_audit", Entity::DeviceRevivalAudit),
        ("device_revivals", Entity::DeviceRevivalAudit),
        ("revivals", Entity::DeviceRevivalAudit),
        ("device_identifiers", Entity::DeviceIdentifiers),
        ("identifiers", Entity::DeviceIdentifiers),
        ("device_identity", Entity::DeviceIdentifiers),
        (
            "identity_reconciliation_runs",
            Entity::IdentityReconciliationRuns,
        ),
        ("reconciliation_runs", Entity::IdentityReconciliationRuns),
        ("dire_runs", Entity::IdentityReconciliationRuns),
        ("identity_evidence_edges", Entity::IdentityEvidenceEdges),
        ("identity_evidence", Entity::IdentityEvidenceEdges),
        ("evidence_edges", Entity::IdentityEvidenceEdges),
        ("identity_decisions", Entity::IdentityDecisions),
        ("identity_decision", Entity::IdentityDecisions),
        ("dire_decisions", Entity::IdentityDecisions),
        ("deduplication_tasks", Entity::DeduplicationTasks),
        ("deduplication_task", Entity::DeduplicationTasks),
        ("dedup_tasks", Entity::DeduplicationTasks),
        ("identity_deduplication_tasks", Entity::DeduplicationTasks),
    ];

    for (alias, expected) in cases {
        let ast = parse(&format!("in:{alias} limit:5"))
            .unwrap_or_else(|err| panic!("alias {alias} failed to parse: {err:?}"));
        assert_eq!(
            std::mem::discriminant(&ast.entity),
            std::mem::discriminant(expected),
            "alias {alias} resolved to the wrong entity"
        );
    }
}

#[test]
fn parses_assessment_entity_aliases() {
    let cases = [
        (
            "endpoint_vulnerability_assessments",
            Entity::EndpointVulnerabilityAssessments,
        ),
        (
            "endpoint_vulnerability_assessment",
            Entity::EndpointVulnerabilityAssessments,
        ),
        (
            "package_vulnerabilities",
            Entity::EndpointVulnerabilityAssessments,
        ),
        (
            "vulnerability_matches",
            Entity::EndpointVulnerabilityAssessments,
        ),
        ("cve_matches", Entity::EndpointVulnerabilityAssessments),
        ("advisory_matches", Entity::EndpointVulnerabilityAssessments),
    ];
    for (raw, expected) in cases {
        let ast = parse(&format!("in:{raw} limit:1")).unwrap();
        assert_eq!(ast.entity, expected, "entity alias {raw}");
    }
}

#[test]
fn identity_entities_reject_unknown_aliases() {
    // `identity_merges` and `device_evidence` look plausible and are not real.
    for alias in ["identity_merges", "device_evidence", "revival_audit"] {
        assert!(
            parse(&format!("in:{alias} limit:5")).is_err(),
            "{alias} must not parse"
        );
    }
}

#[test]
fn parses_merge_audit_chain_and_evidence_seed_tokens() {
    let ast = parse("in:merge_audit chain:sr:aaa depth:8").unwrap();
    assert!(matches!(ast.entity, crate::parser::Entity::MergeAudit));
    assert_eq!(ast.filters[0].field, "chain");
    assert_eq!(ast.filters[1].field, "depth");

    let ast = parse("in:identity_evidence_edges device:sr:bbb").unwrap();
    assert!(matches!(
        ast.entity,
        crate::parser::Entity::IdentityEvidenceEdges
    ));
    assert_eq!(ast.filters[0].field, "device");
}

#[test]
fn promotes_vulnerability_assessment_text_wildcards_to_like() {
    for field in [
        "device_uid",
        "device_id",
        "agent_id",
        "cve",
        "cve_id",
        "advisory_id",
        "provider",
        "feed_key",
        "status",
        "assessment",
        "disposition",
        "authority",
        "applicability_reason",
        "freshness",
        "source_scope",
        "package_identity_key",
        "package_type",
        "package_manager",
        "ecosystem",
        "package_namespace",
        "namespace",
        "package_release",
        "release",
        "distro",
        "package_name",
        "name",
        "package_version",
        "installed_version",
        "version",
        "package_purl",
        "purl",
        "purl_canonical",
        "source_package",
        "source_version",
        "binary_package",
        "architecture",
        "version_scheme",
        "fixed_version",
        "severity",
        "coordinate_type",
        "coordinate_value",
        "cpe",
        "cpes",
        "confidence",
        "due_date",
        "ransomware_use",
    ] {
        let query = format!("in:endpoint_vulnerability_assessments {field}:%needle%");
        let ast = parse(&query).unwrap();

        assert!(
            matches!(ast.filters[0].op, FilterOp::Like),
            "{field} must preserve contains/wildcard semantics: {query}"
        );
    }

    let ast = parse("in:endpoint_vulnerability_assessments !package_name:%needle%").unwrap();
    assert!(matches!(ast.filters[0].op, FilterOp::NotLike));
}

#[test]
fn promotes_horizon_bgp_text_wildcards_to_like() {
    for field in [
        "caida_leak_inference",
        "client_label",
        "event_id",
        "kind",
        "level",
        "pathsense_band",
        "pathsense_model_date",
        "prefix",
        "rpki_status",
        "watchlist_id",
    ] {
        let query = format!("in:horizon_bgp {field}:%needle%");
        let ast = parse(&query).unwrap();
        assert!(
            matches!(ast.filters[0].op, FilterOp::Like),
            "{field} must promote % wildcard to Like: {query}"
        );

        let negated_query = format!("in:horizon_bgp !{field}:%needle%");
        let negated_ast = parse(&negated_query).unwrap();
        assert!(
            matches!(negated_ast.filters[0].op, FilterOp::NotLike),
            "{field} must promote negated % wildcard to NotLike: {negated_query}"
        );
    }

    let exact = parse("in:horizon_bgp pathsense_band:unusual").unwrap();
    assert!(matches!(exact.filters[0].op, FilterOp::Eq));

    for query in [
        "in:logs level:%warn%",
        "in:events kind:%bgp%",
        "in:horizon_zombies prefix:%198.51%",
        "in:events event_id:%evt%",
        "in:events rpki_status:%invalid%",
        "in:events watchlist_id:%wl%",
    ] {
        let ast = parse(query).unwrap();
        assert!(
            matches!(ast.filters[0].op, FilterOp::Eq),
            "non-BGP query '{query}' must not promote % wildcard to Like"
        );
    }
}

#[test]
fn rejects_cpes_as_an_advisory_entity_alias() {
    let err = parse("in:cpes limit:1").unwrap_err();
    assert!(
        matches!(err, ServiceError::InvalidRequest(ref message) if message.contains("unsupported entity")),
        "in:cpes must not alias advisory coordinates, got {err:?}"
    );
}

#[test]
fn preserves_dynamic_jsonb_key_casing_in_sort_fields() {
    let ast = parse("in:devices stats:count() as total by tags.Gate,tags.gate sort:tags.gate:asc")
        .unwrap();

    assert_eq!(ast.order.len(), 1);
    assert_eq!(ast.order[0].field, "tags.gate");

    let ast = parse("in:devices stats:count() as total by tags.Gate,tags.gate sort:tags.Gate:asc")
        .unwrap();
    assert_eq!(ast.order[0].field, "tags.Gate");
}

#[test]
fn implicitly_promotes_flow_ip_wildcards_to_like() {
    for query in [
        "in:flows src_ip:%34.98.126.%",
        "in:flows src_endpoint_ip:%34.98.126.%",
        "in:flows dst_ip:%34.98.126.%",
        "in:flows dst_endpoint_ip:%34.98.126.%",
    ] {
        let ast = parse(query).unwrap();

        assert_eq!(ast.filters.len(), 1, "{query}");
        assert!(matches!(ast.filters[0].op, FilterOp::Like), "{query}");
    }

    for query in [
        "in:flows !src_ip:%34.98.126.%",
        "in:flows !dst_ip:%34.98.126.%",
    ] {
        let ast = parse(query).unwrap();

        assert_eq!(ast.filters.len(), 1, "{query}");
        assert!(matches!(ast.filters[0].op, FilterOp::NotLike), "{query}");
    }
}

// A wildcard-free IP must stay an equality match so it keeps hitting the
// `ocsf_network_activity` src/dst indexes instead of degrading to an ILIKE scan.
#[test]
fn keeps_wildcard_free_flow_ip_filters_as_equality() {
    for query in [
        "in:flows src_ip:34.98.126.170",
        "in:flows dst_endpoint_ip:34.98.126.170",
    ] {
        let ast = parse(query).unwrap();

        assert_eq!(ast.filters.len(), 1, "{query}");
        assert!(matches!(ast.filters[0].op, FilterOp::Eq), "{query}");
    }
}

#[test]
fn does_not_implicitly_promote_exact_filters_to_like() {
    let ast = parse("in:interfaces if_index:%1%").unwrap();

    assert_eq!(ast.filters.len(), 1);
    assert!(matches!(ast.filters[0].op, FilterOp::Eq));

    let ast = parse("in:interfaces !if_index:%1%").unwrap();
    assert_eq!(ast.filters.len(), 1);
    assert!(matches!(ast.filters[0].op, FilterOp::NotEq));
}

#[test]
fn parses_time() {
    let ast = parse("in:devices time:last_7d").unwrap();
    assert!(ast.time_filter.is_some());
}

#[test]
fn rejects_multibyte_bucket_suffix_without_panic() {
    let err = parse("in:timeseries_metrics time:last_1h bucket:5µ agg:avg").unwrap_err();
    assert!(matches!(err, ServiceError::InvalidRequest(_)));
}

#[test]
fn parses_device_graph_entity() {
    let ast = parse("in:device_graph device_id:sr:device-1").unwrap();
    assert!(matches!(ast.entity, Entity::DeviceGraph));
}

#[test]
fn parses_graph_dql_aliases_and_quoted_dql() {
    let cases = ["graph", "graph_dql"];
    for raw in cases {
        let ast = parse(&format!(
            r#"in:{raw} dql:'{{ q(func: eq(device.id, "sr:host01.example.com")) {{ device.id }} }}'"#
        ))
        .unwrap();
        assert!(matches!(ast.entity, Entity::GraphDql), "entity alias {raw}");
        assert_eq!(ast.filters[0].field, "dql");
        assert!(
            ast.filters[0]
                .value
                .as_scalar()
                .unwrap()
                .contains(r#"eq(device.id, "sr:host01.example.com")"#),
            "inner DQL quotes must survive SRQL quoting for {raw}"
        );
    }

    for rejected in ["graphdql", "dql"] {
        assert!(
            parse(&format!(
                "in:{rejected} dql:'{{ q(func: uid(0x1)) {{ uid }} }}'"
            ))
            .is_err(),
            "{rejected} is not a spelling the SRQL spec names"
        );
    }

    for retired in ["graph_cypher", "graphcypher", "cypher"] {
        let err = parse(&format!("in:{retired} cypher:\"MATCH (n) RETURN n\""))
            .expect_err("Cypher was retired with Apache AGE");
        assert!(
            err.to_string().contains("in:graph dql:"),
            "{retired}: {err}"
        );
    }
}

#[test]
fn parses_wifi_map_entities() {
    let cases = [
        ("wifi_sites", Entity::WifiSites),
        ("wifi_site_map", Entity::WifiSites),
        ("wifi_site_snapshots", Entity::WifiSiteSnapshots),
        ("wifi_aps", Entity::WifiAccessPoints),
        ("wifi_access_points", Entity::WifiAccessPoints),
        ("wifi_wlcs", Entity::WifiControllers),
        ("wifi_controllers", Entity::WifiControllers),
        ("wifi_radius_groups", Entity::WifiRadiusGroups),
        ("wifi_fleet_history", Entity::WifiFleetHistory),
        ("wifi_site_references", Entity::WifiSiteReferences),
        ("wifi_airport_references", Entity::WifiSiteReferences),
    ];

    for (raw, expected) in cases {
        let ast = parse(&format!("in:{raw} limit:1")).unwrap();
        assert_eq!(ast.entity, expected, "entity alias {raw}");
    }
}

#[test]
fn parses_virtualization_entities() {
    let cases = [
        ("virtualization_clusters", Entity::VirtualizationClusters),
        ("hypervisors", Entity::VirtualizationHosts),
        ("virtualization_guests", Entity::VirtualizationGuests),
        ("vms", Entity::VirtualizationGuests),
        (
            "virtualization_datastores",
            Entity::VirtualizationDatastores,
        ),
        ("virtualization_disks", Entity::VirtualizationHostDisks),
        (
            "virtualization_nics",
            Entity::VirtualizationNetworkInterfaces,
        ),
        (
            "virtualization_storage_systems",
            Entity::VirtualizationStorageSystems,
        ),
        ("ceph", Entity::VirtualizationStorageSystems),
    ];

    for (raw, expected) in cases {
        let ast = parse(&format!("in:{raw} provider:proxmox limit:1")).unwrap();
        assert_eq!(ast.entity, expected, "entity alias {raw}");
    }
}

#[test]
fn parses_dashboard_entity_aliases() {
    for raw in ["dashboards", "dashboard", "authored_dashboards"] {
        let ast = parse(&format!("in:{raw} status:active limit:10")).unwrap();
        assert_eq!(ast.entity, Entity::Dashboards, "entity alias {raw}");
    }
}

#[test]
fn parses_endpoint_inventory_scan_entity_aliases() {
    for raw in [
        "endpoint_inventory_scans",
        "endpoint_inventory_status",
        "endpoint_inventory_freshness",
    ] {
        let ast = parse(&format!("in:{raw} freshness:fresh limit:10")).unwrap();
        assert_eq!(
            ast.entity,
            Entity::EndpointInventoryScans,
            "entity alias {raw}"
        );
    }
}

#[test]
fn parses_sweep_groups_aliases() {
    for alias in ["sweep_groups", "sweep_group", "sweeps"] {
        let ast = parse(&format!("in:{alias} limit:1")).unwrap();
        assert!(
            matches!(ast.entity, Entity::SweepGroups),
            "alias {alias} failed"
        );
    }
}

#[test]
fn parses_sweep_profiles_aliases() {
    for alias in [
        "sweep_profiles",
        "sweep_profile",
        "scanner_profiles",
        "scanner_profile",
    ] {
        let ast = parse(&format!("in:{alias} limit:1")).unwrap();
        assert!(
            matches!(ast.entity, Entity::SweepProfiles),
            "alias {alias} failed"
        );
    }
}

#[test]
fn parses_sweep_executions_aliases() {
    for alias in [
        "sweep_executions",
        "sweep_execution",
        "sweep_group_executions",
    ] {
        let ast = parse(&format!("in:{alias} limit:1")).unwrap();
        assert!(
            matches!(ast.entity, Entity::SweepExecutions),
            "alias {alias} failed"
        );
    }
}

#[test]
fn parses_sweep_results_aliases() {
    for alias in ["sweep_results", "sweep_result", "sweep_host_results"] {
        let ast = parse(&format!("in:{alias} limit:1")).unwrap();
        assert!(
            matches!(ast.entity, Entity::SweepResults),
            "alias {alias} failed"
        );
    }
}

#[test]
fn parses_sweep_coverage_aliases() {
    for alias in ["sweep_coverage", "sweep_coverage_daily"] {
        let ast = parse(&format!("in:{alias} limit:1")).unwrap();
        assert!(
            matches!(ast.entity, Entity::SweepCoverage),
            "alias {alias} failed"
        );
    }
}

#[test]
fn parses_device_sweep_overlap_aliases() {
    for alias in ["device_sweep_overlap", "sweep_overlap"] {
        let ast = parse(&format!("in:{alias} limit:1")).unwrap();
        assert!(
            matches!(ast.entity, Entity::DeviceSweepOverlap),
            "alias {alias} failed"
        );
    }
}

#[test]
fn parses_security_signal_entity_aliases() {
    for raw in [
        "security_findings",
        "security_finding",
        "findings",
        "finding",
    ] {
        let ast = parse(&format!("in:{raw} severity:High limit:10")).unwrap();
        assert_eq!(ast.entity, Entity::SecurityFindings, "entity alias {raw}");
    }

    for raw in [
        "scan_activity",
        "scan_activities",
        "security_scans",
        "scanner_activity",
    ] {
        let ast = parse(&format!("in:{raw} status:Success limit:10")).unwrap();
        assert_eq!(ast.entity, Entity::ScanActivity, "entity alias {raw}");
    }

    for raw in [
        "dns_activity",
        "dns_activities",
        "dns_security_activity",
        "powerdns",
        "pdns",
    ] {
        let ast = parse(&format!("in:{raw} status:Success limit:10")).unwrap();
        assert_eq!(ast.entity, Entity::DnsActivity, "entity alias {raw}");
    }
}

#[test]
fn parses_capacity_forecast_entity_aliases() {
    for raw in [
        "capacity_forecasts",
        "capacity_forecast",
        "forecasts",
        "forecast",
    ] {
        let ast = parse(&format!("in:{raw} status:projected limit:10")).unwrap();
        assert_eq!(ast.entity, Entity::CapacityForecasts, "entity alias {raw}");
    }
}

#[test]
fn parses_composite_results_entity_aliases() {
    for raw in [
        "composite_results",
        "composite_check_results",
        "composite_verdicts",
    ] {
        let ast = parse(&format!("in:{raw} check:pci-isolation limit:10")).unwrap();
        assert_eq!(ast.entity, Entity::CompositeResults, "entity alias {raw}");
    }
}

#[test]
fn parses_declarative_check_results_entity_aliases() {
    for raw in [
        "declarative_check_results",
        "declarative_results",
        "declarative_verdicts",
    ] {
        let ast = parse(&format!("in:{raw} check_slug:checkout-api-health limit:10")).unwrap();
        assert_eq!(
            ast.entity,
            Entity::DeclarativeCheckResults,
            "entity alias {raw}"
        );
    }
}

#[test]
fn parses_dashboard_service_view_entities() {
    let cases = [
        ("service_availability", Entity::ServiceAvailability),
        ("monitored_services", Entity::MonitoredServices),
        ("service_inventory", Entity::MonitoredServices),
        ("slo_evaluations", Entity::SloEvaluations),
        ("service_slos", Entity::SloEvaluations),
    ];

    for (raw, expected) in cases {
        let ast = parse(&format!("in:{raw} status:ok limit:10")).unwrap();
        assert_eq!(ast.entity, expected, "entity alias {raw}");
    }
}

#[test]
fn parses_list_values() {
    let ast = parse("in:devices discovery_sources:(sweep,armis)").unwrap();
    assert_eq!(ast.filters.len(), 1);
    match &ast.filters[0].value {
        FilterValue::List(items) => {
            assert_eq!(items.len(), 2);
            assert_eq!(items[0], "sweep");
            assert_eq!(items[1], "armis");
        }
        _ => panic!("expected list value"),
    }
}

#[test]
fn parses_stats_expression() {
    let ast = parse("in:logs stats:\"count() as total\" time:last_24h").unwrap();
    let stats = ast.stats.as_ref().unwrap();
    assert_eq!(stats.raw, "count() as total");
    assert_eq!(stats.aggregations.len(), 1);
    assert!(matches!(
        stats.aggregations[0].agg_type,
        StatsAggType::Count
    ));
    assert_eq!(stats.aggregations[0].alias, "total");
}

#[test]
fn parses_unquoted_stats_alias() {
    let ast = parse("in:devices stats:count() as total").unwrap();
    let stats = ast.stats.as_ref().unwrap();
    assert_eq!(stats.raw, "count() as total");
    assert_eq!(stats.aggregations.len(), 1);
    assert!(matches!(
        stats.aggregations[0].agg_type,
        StatsAggType::Count
    ));
}

#[test]
fn parses_unquoted_stats_alias_with_following_tokens() {
    let ast = parse("in:devices stats:count() as total time:last_7d").unwrap();
    let stats = ast.stats.as_ref().unwrap();
    assert_eq!(stats.raw, "count() as total");
    assert!(ast.time_filter.is_some());
}

#[test]
fn parses_stats_with_field() {
    let ast = parse("in:devices stats:\"sum(value) as total_value\"").unwrap();
    let stats = ast.stats.as_ref().unwrap();
    assert_eq!(stats.aggregations.len(), 1);
    assert!(matches!(stats.aggregations[0].agg_type, StatsAggType::Sum));
    assert_eq!(stats.aggregations[0].field.as_deref(), Some("value"));
    assert_eq!(stats.aggregations[0].alias, "total_value");
}

#[test]
fn parses_multiple_stats() {
    let ast = parse("in:devices stats:\"count() as total, sum(value) as sum_val\"").unwrap();
    let stats = ast.stats.as_ref().unwrap();
    assert_eq!(stats.aggregations.len(), 2);
    assert!(matches!(
        stats.aggregations[0].agg_type,
        StatsAggType::Count
    ));
    assert!(matches!(stats.aggregations[1].agg_type, StatsAggType::Sum));
}

#[test]
fn parses_two_argument_aggregations_into_both_fields() {
    let ast = parse("in:mtr_hops stats:\"loss_ratio(sent, received) as loss by addr\"").unwrap();
    let stats = ast.stats.as_ref().unwrap();

    assert_eq!(stats.aggregations.len(), 1);
    assert!(matches!(
        stats.aggregations[0].agg_type,
        StatsAggType::LossRatio
    ));
    assert_eq!(stats.aggregations[0].field.as_deref(), Some("sent"));
    assert_eq!(stats.aggregations[0].field2.as_deref(), Some("received"));
    assert_eq!(stats.aggregations[0].alias, "loss");
}

#[test]
fn parses_wavg_without_colliding_with_avg() {
    // `strip_prefix` is anchored, so "wavg(" must not be read as "avg(".
    let ast = parse("in:mtr_hops stats:\"wavg(avg_us, received) as latency by addr\"").unwrap();
    let stats = ast.stats.as_ref().unwrap();

    assert_eq!(stats.aggregations.len(), 1);
    assert!(matches!(stats.aggregations[0].agg_type, StatsAggType::Wavg));
    assert_eq!(stats.aggregations[0].field.as_deref(), Some("avg_us"));
    assert_eq!(stats.aggregations[0].field2.as_deref(), Some("received"));
}

#[test]
fn single_argument_aggregations_carry_no_second_field() {
    let ast = parse("in:devices stats:\"sum(value) as total_value\"").unwrap();
    let stats = ast.stats.as_ref().unwrap();
    assert!(stats.aggregations[0].field2.is_none());
}

#[test]
fn parses_time_bucket_group_dimension_unquoted() {
    let ast =
        parse("in:mtr_hops stats:loss_ratio(sent, received) as loss by addr,time:1h").unwrap();
    let stats = ast.stats.as_ref().unwrap();
    assert!(
        stats.raw.contains("by addr,time:1h"),
        "group dimensions should survive tokenizing: {}",
        stats.raw
    );
}

#[test]
fn stats_group_by_rejects_a_swallowed_following_clause() {
    // Relaxing the colon guard for `time:` must not let an omitted group field
    // through: here `limit:10` would silently become the grouping field.
    assert!(parse("in:devices stats:count() as n by limit:10").is_err());
}

#[test]
fn parses_repeated_stats_tokens_by_merging_aggregations() {
    let ast = parse(
        "in:flows stats:sum(bytes_total) as bytes_total stats:sum(packets_total) as packets_total by src_endpoint_ip",
    )
    .unwrap();

    let stats = ast.stats.as_ref().unwrap();
    assert_eq!(
        stats.raw,
        "sum(bytes_total) as bytes_total, sum(packets_total) as packets_total by src_endpoint_ip"
    );
    assert_eq!(stats.aggregations.len(), 2);
    assert_eq!(stats.aggregations[0].alias, "bytes_total");
    assert_eq!(stats.aggregations[1].alias, "packets_total");
}

#[test]
fn parses_other_rollup_flag() {
    let ast = parse(
        "in:flows stats:sum(bytes_total) as bytes_total by src_endpoint_ip sort:bytes_total:desc limit:10 other:true",
    )
    .unwrap();

    assert!(ast.other);
}

#[test]
fn rejects_invalid_other_rollup_flag() {
    let err = parse("in:flows stats:count() as total by src_endpoint_ip other:maybe").unwrap_err();

    assert!(matches!(err, ServiceError::InvalidRequest(_)));
}

#[test]
fn rejects_repeated_stats_tokens_with_conflicting_group_by() {
    let err = parse(
        "in:flows stats:sum(bytes_total) as bytes_total by src_endpoint_ip stats:sum(packets_total) as packets_total by dst_endpoint_ip",
    )
    .unwrap_err();
    assert!(matches!(err, ServiceError::InvalidRequest(_)));
}

#[test]
fn rejects_stats_alias_missing_identifier() {
    let err = parse("in:devices stats:count() as").unwrap_err();
    assert!(matches!(err, ServiceError::InvalidRequest(_)));
}

#[test]
fn parses_interfaces_entity() {
    let ast = parse("in:interfaces time:last_24h").unwrap();
    assert!(matches!(ast.entity, Entity::Interfaces));
}

#[test]
fn parses_bmp_events_entity() {
    let ast = parse("in:bmp_events router_ip:10.42.68.85 time:last_24h").unwrap();
    assert!(matches!(ast.entity, Entity::BmpEvents));
    assert_eq!(ast.filters.len(), 1);
    assert_eq!(ast.filters[0].field, "router_ip");
}

#[test]
fn parses_every_device_availability_history_spelling() {
    // web-ng routes and authorizes the entity by exactly these spellings.
    for spelling in [
        "device_availability_history",
        "device_availability_transitions",
        "availability_history",
    ] {
        let ast = parse(&format!(
            r#"in:{spelling} uid:"sr:00000000-0000-4000-8000-000000000001" time:last_24h"#
        ))
        .unwrap();
        assert!(
            matches!(ast.entity, Entity::DeviceAvailabilityHistory),
            "{spelling}"
        );
        assert_eq!(ast.filters.len(), 1, "{spelling}");
        assert_eq!(ast.filters[0].field, "uid");
        assert_eq!(
            ast.filters[0].value.as_scalar().unwrap(),
            "sr:00000000-0000-4000-8000-000000000001"
        );
    }
}

#[test]
fn rejects_overly_long_stats_expression() {
    let query = format!(
        "in:logs stats:{}",
        "x".repeat(super::stats::MAX_STATS_EXPR_LEN + 1)
    );
    let err = parse(&query).unwrap_err();
    assert!(matches!(err, ServiceError::InvalidRequest(_)));
}

#[test]
fn rejects_list_filters_over_limit() {
    let values = (0..=super::filters::MAX_FILTER_LIST_VALUES)
        .map(|i| format!("value{i}"))
        .collect::<Vec<_>>()
        .join(",");
    let query = format!("in:logs service:({values})");
    let err = parse(&query).unwrap_err();
    assert!(matches!(err, ServiceError::InvalidRequest(_)));
}

#[test]
fn parses_rollup_stats_keyword() {
    let ast = parse("in:logs time:last_24h rollup_stats:severity").unwrap();
    assert!(matches!(ast.entity, Entity::Logs));
    assert_eq!(ast.rollup_stats.as_deref(), Some("severity"));
    assert!(ast.time_filter.is_some());
}

#[test]
fn parses_rollup_stats_with_filters() {
    let ast = parse("in:logs service_name:core time:last_24h rollup_stats:severity").unwrap();
    assert_eq!(ast.rollup_stats.as_deref(), Some("severity"));
    assert_eq!(ast.filters.len(), 1);
    assert_eq!(ast.filters[0].field, "service_name");
}

#[test]
fn rejects_empty_rollup_stats() {
    let err = parse("in:logs rollup_stats:").unwrap_err();
    assert!(matches!(err, ServiceError::InvalidRequest(_)));
}

// -- quoting and escapes (#4798) ----------------------------------------------
//
// A backslash inside a quoted span escapes the next character, and that escape
// is applied exactly once whether the value is a scalar or a list item. Only
// one matching outer quote pair is removed.

/// The one filter of `in:logs <token>`.
fn only_filter(token: &str) -> Filter {
    let ast = parse(&format!("in:logs {token}")).unwrap();
    assert_eq!(ast.filters.len(), 1, "{token}");
    ast.filters.into_iter().next().unwrap()
}

fn scalar_of(token: &str) -> String {
    only_filter(token).value.as_scalar().unwrap().to_string()
}

fn list_of(token: &str) -> Vec<String> {
    only_filter(token).value.as_list().unwrap().to_vec()
}

/// Encode `value` as the inside of a double-quoted SRQL string: one escape pass.
fn escape_once(value: &str) -> String {
    value.replace('\\', "\\\\").replace('"', "\\\"")
}

#[test]
fn escaped_double_quote_is_unescaped_once_in_scalars_and_lists() {
    assert_eq!(scalar_of(r#"service_name:"a\"b""#), r#"a"b"#);
    assert_eq!(list_of(r#"service_name:("a\"b")"#), vec![r#"a"b"#]);
    assert_eq!(list_of(r#"service_name:["a\"b"]"#), vec![r#"a"b"#]);
}

#[test]
fn escaped_single_quote_is_unescaped_once_in_scalars_and_lists() {
    assert_eq!(scalar_of(r"service_name:'it\'s'"), "it's");
    assert_eq!(list_of(r"service_name:('it\'s','x')"), vec!["it's", "x"]);
}

#[test]
fn escaped_backslash_is_unescaped_once_in_scalars_and_lists() {
    assert_eq!(scalar_of(r#"service_name:"back\\slash""#), r"back\slash");
    assert_eq!(
        list_of(r#"service_name:("back\\slash")"#),
        vec![r"back\slash"]
    );
    assert_eq!(scalar_of(r#"service_name:"trailing\\""#), r"trailing\");
    assert_eq!(
        list_of(r#"service_name:("trailing\\","x")"#),
        vec![r"trailing\", "x"]
    );
}

#[test]
fn commas_parens_and_escaped_quotes_stay_inside_quoted_list_items() {
    assert_eq!(
        list_of(r#"service_name:("a,b","(c)","d)e","f]g")"#),
        vec!["a,b", "(c)", "d)e", "f]g"]
    );
    assert_eq!(
        list_of(r#"service_name:("x\",y","z")"#),
        vec![r#"x",y"#, "z"]
    );
    assert_eq!(
        list_of(r#"service_name:("p \"(q, r)\" s",t)"#),
        vec![r#"p "(q, r)" s"#, "t"]
    );
}

#[test]
fn a_value_beginning_or_ending_in_a_quote_keeps_it() {
    assert_eq!(scalar_of(r#"service_name:"ends\"""#), r#"ends""#);
    assert_eq!(scalar_of(r#"service_name:"\"starts""#), r#""starts"#);
    assert_eq!(scalar_of(r#"service_name:"\"both\"""#), r#""both""#);
    assert_eq!(scalar_of(r#"service_name:"it'""#), "it'");
    assert_eq!(scalar_of(r#"service_name:'say "hi"'"#), r#"say "hi""#);
    assert_eq!(
        list_of(r#"service_name:("ends\"","\"starts","it'")"#),
        vec![r#"ends""#, r#""starts"#, "it'"]
    );
}

#[test]
fn scalar_and_list_decode_the_same_encoding_to_the_same_value() {
    for value in [
        "plain",
        "with space",
        r#"quote"inside"#,
        r"back\slash",
        r#"a"b\c"#,
        r#""leading"#,
        r#"trailing""#,
        r"trailing\",
        "comma,inside",
        "(parens)",
        "it's",
    ] {
        let encoded = escape_once(value);
        assert_eq!(
            scalar_of(&format!(r#"service_name:"{encoded}""#)),
            value,
            "scalar {encoded}"
        );
        assert_eq!(
            list_of(&format!(r#"service_name:("{encoded}")"#)),
            vec![value],
            "list {encoded}"
        );
        assert_eq!(
            list_of(&format!(r#"service_name:("{encoded}","{encoded}")"#)),
            vec![value, value],
            "two-item list {encoded}"
        );
    }
}

#[test]
fn a_percent_makes_a_scalar_a_like_but_a_list_item_stays_exact() {
    let scalar = only_filter(r#"service_name:"pay\"%""#);
    assert!(matches!(scalar.op, FilterOp::Like));
    assert_eq!(scalar.value.as_scalar().unwrap(), r#"pay"%"#);

    let negated = only_filter(r#"!service_name:"pay\"%""#);
    assert!(matches!(negated.op, FilterOp::NotLike));

    let list = only_filter(r#"service_name:("pay\"%")"#);
    assert!(matches!(list.op, FilterOp::In));
    assert_eq!(list.value.as_list().unwrap(), [r#"pay"%"#]);

    let negated_list = only_filter(r#"!service_name:("a\"b","c")"#);
    assert!(matches!(negated_list.op, FilterOp::NotIn));
    assert_eq!(negated_list.value.as_list().unwrap(), [r#"a"b"#, "c"]);
}

#[test]
fn a_leading_comparison_makes_a_scalar_a_range_but_a_list_item_stays_exact() {
    let scalar = only_filter(r#"service_name:"<unknown>""#);
    assert!(matches!(scalar.op, FilterOp::Lt));
    assert_eq!(scalar.value.as_scalar().unwrap(), "unknown>");

    let list = only_filter(r#"service_name:("<unknown>",">=5")"#);
    assert!(matches!(list.op, FilterOp::In));
    assert_eq!(list.value.as_list().unwrap(), ["<unknown>", ">=5"]);
}

#[test]
fn unquoted_values_keep_backslashes_and_backtick_values_keep_their_backticks() {
    assert_eq!(scalar_of(r"service_name:a\b"), r"a\b");
    assert_eq!(list_of(r"service_name:(a\b,c)"), vec![r"a\b", "c"]);
    assert_eq!(scalar_of("service_name:`a b`"), "`a b`");
    assert_eq!(list_of("service_name:(`a,b`,c)"), vec!["`a,b`", "c"]);
}

#[test]
fn an_escaped_quote_does_not_end_the_token() {
    let ast = parse(r#"in:logs service_name:"a\" severity_text:b" limit:5"#).unwrap();
    assert_eq!(ast.filters.len(), 1);
    assert_eq!(
        ast.filters[0].value.as_scalar().unwrap(),
        r#"a" severity_text:b"#
    );
    assert_eq!(ast.limit, Some(5));
}

#[test]
fn rejects_negated_range_comparisons() {
    for query in [
        "in:horizon_bgp !pathsense_score:>0.5",
        "in:horizon_bgp !pathsense_score:>=0.5",
        "in:horizon_bgp !pathsense_score:<0.5",
        "in:horizon_bgp !pathsense_score:<=0.5",
        "in:logs !severity_number:>10",
    ] {
        let err = parse(query).unwrap_err();
        assert!(
            matches!(err, ServiceError::InvalidRequest(_)),
            "expected InvalidRequest for '{query}', got {err:?}"
        );
    }
}

#[test]
fn implicitly_promotes_metric_name_wildcards_to_like() {
    let like_ast = parse(
        r#"in:timeseries_metrics metric_name:"gnmi.collector.%" time:last_15m sort:timestamp:desc"#,
    )
    .unwrap();
    assert_eq!(like_ast.filters.len(), 1);
    assert_eq!(like_ast.filters[0].field, "metric_name");
    assert!(matches!(like_ast.filters[0].op, FilterOp::Like));
    assert_eq!(
        like_ast.filters[0].value.as_scalar().unwrap(),
        "gnmi.collector.%"
    );

    let not_like_ast =
        parse(r#"in:timeseries_metrics !metric_name:"gnmi.collector.%" time:last_15m sort:timestamp:desc"#)
            .unwrap();
    assert_eq!(not_like_ast.filters.len(), 1);
    assert_eq!(not_like_ast.filters[0].field, "metric_name");
    assert!(matches!(not_like_ast.filters[0].op, FilterOp::NotLike));
    assert_eq!(
        not_like_ast.filters[0].value.as_scalar().unwrap(),
        "gnmi.collector.%"
    );

    let exact_ast = parse(
        r#"in:timeseries_metrics metric_name:"gnmi.collector.puback_latency_ns" time:last_15m"#,
    )
    .unwrap();
    assert_eq!(exact_ast.filters.len(), 1);
    assert!(matches!(exact_ast.filters[0].op, FilterOp::Eq));
}

#[test]
fn implicitly_promotes_timeseries_text_field_wildcards_to_like() {
    for field in [
        "metric_type",
        "partition",
        "target_device_ip",
        "series_key",
        "mount_point",
        "device_name",
        "span_name",
    ] {
        assert_implicit_wildcard_filter_is_like(field);
    }
}
