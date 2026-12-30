use crate::{
    AgentAttributionEntry, AxisEventRule, AxisMqttSnapshot, ConfirmedAddressEntry,
    DEFAULT_MANIFEST_BUCKET, DeviceAttributionSnapshot, EdgeGrantsSnapshot, FlowAppRulesSnapshot,
    GeoEntry, GeoPrefixEntry, InterfaceMetadataEntry, MqttDeviceAttribution, NetworkTriesSnapshot,
    OuiTableSnapshot, PluginAssignmentEntry, PrefixTagEntry, ProviderPrefixEntry,
    RawAxisMqttSnapshot, RawDeviceAttributionSnapshot, RawEdgeGrantsSnapshot, RawFlowAppRule,
    RawFlowAppRulesSnapshot, RawNetworkTriesSnapshot, RawOuiTableSnapshot, RevokedInterval,
    SnapshotError, SnapshotManifest, SnapshotName, SnapshotRegistry, SnapshotSlot, SnapshotStorage,
    TelemetryWriterSettingsSnapshot, sha256_hex,
};
use chrono::{DateTime, TimeZone, Utc};
use std::collections::BTreeMap;
use std::net::IpAddr;

fn manifest_for(name: SnapshotName, version: u64, payload: &[u8]) -> SnapshotManifest {
    SnapshotManifest {
        name: name.as_str().to_string(),
        version,
        sha256: sha256_hex(payload),
        published_at_ns: Utc
            .with_ymd_and_hms(2026, 12, 26, 0, 0, 0)
            .unwrap()
            .timestamp_nanos_opt()
            .unwrap(),
        storage: SnapshotStorage::Kv {
            bucket: DEFAULT_MANIFEST_BUCKET.to_string(),
            key: name.manifest_key().to_string(),
        },
    }
}

#[test]
fn valid_load_and_atomic_swap_preserves_old_reader_arc() {
    let slot: SnapshotSlot<TelemetryWriterSettingsSnapshot> =
        SnapshotSlot::new(SnapshotName::Settings.as_str());
    assert!(!slot.is_ready());
    assert_eq!(slot.version(), None);

    let v1_bytes = br#"{"flush_rows":{"logs":1000},"max_ack_pending":5000}"#;
    let v1_manifest = manifest_for(SnapshotName::Settings, 1, v1_bytes);
    slot.apply_json(&v1_manifest, v1_bytes, Ok::<_, SnapshotError>)
        .expect("v1 loads");

    let reader_v1 = slot.load().expect("v1 present");
    assert_eq!(reader_v1.version, 1);
    assert_eq!(reader_v1.value.flush_rows_for("logs", 100), 1000);

    let v2_bytes = br#"{"flush_rows":{"logs":4000},"max_ack_pending":8000}"#;
    let mut v2_manifest = manifest_for(SnapshotName::Settings, 2, v2_bytes);
    v2_manifest.sha256 = format!("sha256:{}", v2_manifest.sha256.to_ascii_uppercase());
    slot.apply_json(&v2_manifest, v2_bytes, Ok::<_, SnapshotError>)
        .expect("v2 loads");

    let reader_v2 = slot.load().expect("v2 present");
    assert_eq!(reader_v2.version, 2);
    assert_eq!(reader_v2.value.flush_rows_for("logs", 100), 4000);
    // Existing reader handle remains immutable on v1.
    assert_eq!(reader_v1.version, 1);
    assert_eq!(reader_v1.value.flush_rows_for("logs", 100), 1000);

    let health = slot.health_at(
        DateTime::from_timestamp_nanos(v2_manifest.published_at_ns)
            + chrono::Duration::milliseconds(250),
    );
    assert!(health.ready);
    assert_eq!(health.version, Some(2));
    assert_eq!(health.age_ms, Some(250));
    assert_eq!(health.rejected_version, None);
    assert_eq!(health.rejected_reason, None);
}

#[test]
fn corrupt_digest_and_decode_failures_preserve_previous_version_and_report_health() {
    let slot: SnapshotSlot<TelemetryWriterSettingsSnapshot> =
        SnapshotSlot::new(SnapshotName::Settings.as_str());

    let v1_bytes = br#"{"flush_rows":{"logs":2000}}"#;
    let v1_manifest = manifest_for(SnapshotName::Settings, 1, v1_bytes);
    slot.apply_json(&v1_manifest, v1_bytes, Ok::<_, SnapshotError>)
        .expect("v1 loads");

    let bad_bytes = br#"{"flush_rows":{"logs":9999}}"#;
    let mut bad_manifest = manifest_for(SnapshotName::Settings, 2, v1_bytes);
    bad_manifest.version = 2;
    let err = slot
        .apply_json(&bad_manifest, bad_bytes, Ok::<_, SnapshotError>)
        .expect_err("digest mismatch must fail");
    assert!(matches!(
        err,
        SnapshotError::DigestMismatch { version: 2, .. }
    ));

    assert_eq!(slot.version(), Some(1));
    let health = slot.health();
    assert!(health.ready);
    assert_eq!(health.version, Some(1));
    assert_eq!(health.rejected_version, Some(2));
    assert!(
        health
            .rejected_reason
            .as_deref()
            .unwrap_or_default()
            .contains("digest mismatch")
    );

    // Valid digest but corrupt JSON payload must also keep v1 and report v3 rejected.
    let corrupt_json = b"{not-json";
    let v3_manifest = manifest_for(SnapshotName::Settings, 3, corrupt_json);
    let err = slot
        .apply_json(&v3_manifest, corrupt_json, Ok::<_, SnapshotError>)
        .expect_err("decode failure must fail");
    assert!(matches!(err, SnapshotError::Decode { version: 3, .. }));
    assert_eq!(slot.version(), Some(1));
    assert_eq!(slot.health().rejected_version, Some(3));

    // Once v4 loads cleanly, rejection state clears.
    let v4_bytes = br#"{"flush_rows":{"logs":3000}}"#;
    let v4_manifest = manifest_for(SnapshotName::Settings, 4, v4_bytes);
    slot.apply_json(&v4_manifest, v4_bytes, Ok::<_, SnapshotError>)
        .expect("v4 loads");
    assert_eq!(slot.version(), Some(4));
    assert_eq!(slot.health().rejected_version, None);
    assert_eq!(slot.health().rejected_reason, None);

    // Stale v3 must be rejected without downgrading v4.
    let stale_manifest = manifest_for(SnapshotName::Settings, 3, v4_bytes);
    let err = slot
        .apply_json(&stale_manifest, v4_bytes, Ok::<_, SnapshotError>)
        .expect_err("stale version rejected");
    assert!(matches!(
        err,
        SnapshotError::StaleVersion {
            current: 4,
            received: 3,
            ..
        }
    ));
    assert_eq!(slot.version(), Some(4));
}

#[test]
fn device_attribution_uses_confirmed_unique_addresses_only() {
    let raw = RawDeviceAttributionSnapshot {
        addresses: vec![
            ConfirmedAddressEntry {
                partition: "default".into(),
                ip: "192.0.2.10".into(),
                device_uid: "sr:dev-a".into(),
                confirmed: true,
            },
            // Same device repeated is still unique.
            ConfirmedAddressEntry {
                partition: "default".into(),
                ip: "192.0.2.10".into(),
                device_uid: "sr:dev-a".into(),
                confirmed: true,
            },
            // Same IP in a different partition stays distinct.
            ConfirmedAddressEntry {
                partition: "edge-b".into(),
                ip: "192.0.2.10".into(),
                device_uid: "sr:dev-b".into(),
                confirmed: true,
            },
            // Ambiguous IP shared by two distinct confirmed devices.
            ConfirmedAddressEntry {
                partition: "default".into(),
                ip: "198.51.100.5".into(),
                device_uid: "sr:dev-1".into(),
                confirmed: true,
            },
            ConfirmedAddressEntry {
                partition: "default".into(),
                ip: "198.51.100.5".into(),
                device_uid: "sr:dev-2".into(),
                confirmed: true,
            },
            // Unconfirmed entry must never resolve.
            ConfirmedAddressEntry {
                partition: "default".into(),
                ip: "203.0.113.9".into(),
                device_uid: "sr:dev-unconfirmed".into(),
                confirmed: false,
            },
        ],
        agents: vec![AgentAttributionEntry {
            agent_id: "agent-01".into(),
            device_uid: "sr:dev-a".into(),
        }],
        interfaces: vec![InterfaceMetadataEntry {
            device_uid: "sr:dev-a".into(),
            if_index: 7,
            recent: true,
            if_name: Some("eth0".into()),
            if_descr: None,
            if_alias: None,
            speed_bps: Some(10_000_000_000),
            mac: Some("00:00:5E:00:53:01".into()),
        }],
        identifiers: Default::default(),
        plugin_assignments: vec![PluginAssignmentEntry {
            assignment_id: "asgn-1".into(),
            agent_id: "agent-01".into(),
            device_uid: Some("sr:dev-a".into()),
            plugin_name: "synthetic-check".into(),
            partition: "default".into(),
            sources: vec![],
        }],
    };

    let snapshot = DeviceAttributionSnapshot::from_raw(raw).expect("builds");
    assert_eq!(
        snapshot.device_by_confirmed_ip_str("default", "192.0.2.10"),
        Some("sr:dev-a")
    );
    assert_eq!(
        snapshot.device_by_confirmed_ip_str("edge-b", "192.0.2.10"),
        Some("sr:dev-b")
    );
    assert_eq!(
        snapshot.device_by_confirmed_ip_str("default", "198.51.100.5"),
        None
    );
    assert_eq!(
        snapshot.device_by_confirmed_ip_str("default", "203.0.113.9"),
        None
    );
    assert_eq!(snapshot.device_by_agent_id("agent-01"), Some("sr:dev-a"));
    assert_eq!(
        snapshot
            .interface_metadata("sr:dev-a", 7)
            .and_then(|iface| iface.if_name.as_deref()),
        Some("eth0")
    );
    assert_eq!(
        snapshot
            .plugin_assignment("asgn-1")
            .map(|p| p.plugin_name.as_str()),
        Some("synthetic-check")
    );
    assert_eq!(snapshot.recent_interface("sr:dev-a", "eth0"), Some(7));
}

#[test]
fn oui_lookup_handles_common_formats() {
    let mut entries = BTreeMap::new();
    entries.insert("00:00:5E".into(), "Example Vendor A".into());
    entries.insert("01-00-5E".into(), "Example Vendor B".into());
    entries.insert("3333ff".into(), "Example Vendor C".into());

    let table = OuiTableSnapshot::from_raw(RawOuiTableSnapshot { entries }).expect("builds");
    assert_eq!(table.len(), 3);
    assert_eq!(
        table.vendor_for_mac("00:00:5e:00:53:aa"),
        Some("Example Vendor A")
    );
    assert_eq!(
        table.vendor_for_mac("01-00-5E-90-10-33"),
        Some("Example Vendor B")
    );
    assert_eq!(table.vendor_for_oui(0x3333ff), Some("Example Vendor C"));
    assert_eq!(table.vendor_for_mac("33:33:00:00:00:0a"), None);
    assert_eq!(table.vendor_for_mac("bad"), None);
}

#[test]
fn flow_app_rules_match_preparsed_cidr_port_and_protocol_by_priority() {
    let rules = FlowAppRulesSnapshot::from_raw(RawFlowAppRulesSnapshot {
        rules: vec![
            RawFlowAppRule {
                name: "generic-tcp-443".into(),
                app_name: "https".into(),
                priority: 10,
                protocol: Some(6),
                dst_port: Some(443),
                src_port: None,
                partition: None,
                src_cidr: None,
                dst_cidr: None,
            },
            RawFlowAppRule {
                name: "api-v4".into(),
                app_name: "example-api".into(),
                priority: 10,
                protocol: Some(6),
                dst_port: Some(443),
                src_port: Some(8443),
                partition: Some("default".into()),
                src_cidr: Some("192.0.2.0/24".into()),
                dst_cidr: Some("198.51.100.0/24".into()),
            },
            RawFlowAppRule {
                name: "dns-v6".into(),
                app_name: "dns".into(),
                priority: 20,
                protocol: Some(17),
                dst_port: Some(53),
                src_port: None,
                partition: None,
                src_cidr: None,
                dst_cidr: Some("2001:db8::/32".into()),
            },
        ],
    })
    .expect("builds");

    assert_eq!(
        FlowAppRulesSnapshot::default().classify("default", Some(6), None, None, None, Some(443)),
        "https"
    );
    let v4_src: IpAddr = "192.0.2.42".parse().unwrap();
    let v4_dst: IpAddr = "198.51.100.7".parse().unwrap();
    let other_dst: IpAddr = "203.0.113.7".parse().unwrap();
    assert_eq!(
        rules.classify(
            "default",
            Some(6),
            Some(v4_src),
            Some(v4_dst),
            Some(8443),
            Some(443)
        ),
        "example-api"
    );
    assert_eq!(
        rules.classify(
            "other",
            Some(6),
            Some(v4_src),
            Some(v4_dst),
            Some(8443),
            Some(443)
        ),
        "https"
    );
    assert_eq!(
        rules.classify(
            "default",
            Some(6),
            Some(v4_src),
            Some(v4_dst),
            Some(1234),
            Some(443)
        ),
        "https"
    );
    assert_eq!(
        rules.classify(
            "default",
            Some(6),
            Some(v4_src),
            Some(other_dst),
            None,
            Some(443)
        ),
        "https"
    );
    assert_eq!(
        rules.classify(
            "default",
            Some(17),
            Some(v4_src),
            Some(other_dst),
            None,
            Some(443)
        ),
        "unknown"
    );

    let v6_src: IpAddr = "2001:db8::1".parse().unwrap();
    let v6_dst: IpAddr = "2001:db8::53".parse().unwrap();
    assert_eq!(
        rules.classify(
            "default",
            Some(17),
            Some(v6_src),
            Some(v6_dst),
            None,
            Some(53)
        ),
        "dns"
    );
}

#[test]
fn network_tries_and_axis_mqtt_perform_expected_lookups() {
    let tries = NetworkTriesSnapshot::from_raw(RawNetworkTriesSnapshot {
        prefix_tag_enrichment_enabled: true,
        geo_tag_derivation_enabled: false,
        providers: vec![
            ProviderPrefixEntry {
                cidr: "198.51.100.0/24".into(),
                provider: "ExampleNet".into(),
            },
            ProviderPrefixEntry {
                cidr: "198.51.100.128/25".into(),
                provider: "ExampleNet-Sub".into(),
            },
        ],
        prefix_tags: vec![PrefixTagEntry {
            cidr: "192.0.2.0/24".into(),
            tags: vec!["doc".into(), "lab".into()],
        }],
        geo: vec![GeoPrefixEntry {
            cidr: "2001:db8::/32".into(),
            geo: GeoEntry {
                country_code: Some("ZZ".into()),
                region: Some("EX".into()),
                city: Some("ExampleCity".into()),
                asn: Some(64503),
                lat: None,
                lon: None,
            },
        }],
    })
    .expect("builds");

    assert_eq!(
        tries.provider_for("198.51.100.10".parse().unwrap()),
        Some("ExampleNet")
    );
    assert_eq!(
        tries.provider_for("198.51.100.200".parse().unwrap()),
        Some("ExampleNet-Sub")
    );
    assert_eq!(
        tries.prefix_tags_for("192.0.2.5".parse().unwrap()),
        Some(&["doc".to_string(), "lab".to_string()][..])
    );
    assert_eq!(
        tries
            .geo_for("2001:db8::99".parse().unwrap())
            .and_then(|g| g.asn),
        Some(64503)
    );

    let axis = AxisMqttSnapshot::from_raw(RawAxisMqttSnapshot {
        axis_event_rules: vec![AxisEventRule {
            rule_id: "r1".into(),
            topic_match: "axis/events/motion".into(),
            event_type: Some("motion".into()),
            severity_id: Some(2),
        }],
        mqtt_devices: vec![MqttDeviceAttribution {
            client_id: "cam-01".into(),
            device_uid: "sr:cam-01".into(),
            partition: Some("default".into()),
            topic_prefix: Some("axis/events".into()),
        }],
    })
    .expect("builds");
    assert_eq!(axis.rules_for_topic("axis/events/motion").len(), 1);
    assert_eq!(
        axis.device_for_client("cam-01")
            .map(|d| d.device_uid.as_str()),
        Some("sr:cam-01")
    );
}

#[test]
fn edge_snapshot_resolves_partitions_and_revocation_windows() {
    let grants = EdgeGrantsSnapshot::from_raw(RawEdgeGrantsSnapshot {
        partitions: [("scope".into(), "default".into())].into(),
        grants: [],
        revoked_intervals: vec![
            RevokedInterval {
                revocation_id: "rev-spool".into(),
                agent_id: "agent-01".into(),
                partition: "default".into(),
                spool_id: Some("spool-a".into()),
                start_ns: 500,
                end_ns: 600,
                reason: Some("replayed".into()),
            },
            RevokedInterval {
                revocation_id: "rev-all".into(),
                agent_id: "agent-01".into(),
                partition: "default".into(),
                spool_id: None,
                start_ns: 900,
                end_ns: 950,
                reason: Some("compromised".into()),
            },
        ],
    })
    .expect("builds");

    assert_eq!(grants.partition("scope"), Some("default"));
    assert_eq!(grants.partition("missing"), None);
    assert!(grants.is_interval_revoked("agent-01", "default", Some("spool-a"), 550));
    assert!(grants.is_interval_revoked("agent-01", "default", Some("spool-b"), 925));
    assert!(!grants.is_interval_revoked("agent-01", "default", Some("spool-a"), 700));
    // Different spool is not affected by spool-specific revocation.
    assert!(!grants.is_interval_revoked("agent-01", "default", Some("spool-b"), 550));
}

#[test]
fn registry_readiness_gates_on_enabled_datasets_only() {
    let registry = SnapshotRegistry::new();
    assert!(!registry.is_ready_for_datasets(&["logs"]));
    assert!(registry.is_ready_for_datasets(&[]));

    let load = |name: SnapshotName, payload: &[u8]| {
        let m = manifest_for(name, 1, payload);
        registry.apply_snapshot_bytes(&m, payload).expect("loads");
    };

    load(SnapshotName::Settings, br#"{}"#);
    load(SnapshotName::DeviceAttribution, br#"{}"#);
    // otel_traces only needs Settings + DeviceAttribution.
    assert!(registry.is_ready_for_datasets(&["otel_traces"]));
    // logs still needs RuleSet + ZenBundle.
    assert!(!registry.is_ready_for_datasets(&["logs"]));
    assert_eq!(
        registry.missing_snapshots_for_datasets(&["logs"]),
        vec![SnapshotName::RuleSet, SnapshotName::ZenBundle]
    );

    load(SnapshotName::RuleSet, br#"{}"#);
    load(SnapshotName::ZenBundle, br#"{}"#);
    assert!(registry.is_ready_for_datasets(&["logs", "otel_traces"]));
    // flows still not ready until OuiTable + FlowAppRules + NetworkTries arrive.
    assert!(!registry.is_ready_for_datasets(&["flows"]));

    let health = registry.health_report();
    assert_eq!(health.len(), SnapshotName::ALL.len());
}

#[test]
fn malformed_rule_update_keeps_the_compiled_log_matcher() {
    let reg = SnapshotRegistry::new();
    let name = SnapshotName::RuleSet;
    let good =
        br#"{"log_rules":[{"rule_id":"one","signal":"log","match":{"body_contains":"alert"}}]}"#;
    reg.apply_snapshot_bytes(&manifest_for(name, 1, good), good)
        .unwrap();
    for bad in [
        br#"{"log_rules":[{"rule_id":"bad","signal":"log","match":[]}]}"#.as_slice(),
        br#"{"log_rules":[null]}"#.as_slice(),
        br#"{"promotion_rules":[false]}"#.as_slice(),
    ] {
        assert!(
            reg.apply_snapshot_bytes(&manifest_for(name, 2, bad), bad)
                .is_err()
        );
        let active = reg.rule_set.load().unwrap();
        assert_eq!(active.version, 1);
        assert_eq!(active.value.index.stats().log_rules, 1);
    }
}

mod zen;

#[test]
fn malformed_limits_do_not_disable_flush_or_discard_valid_snapshot_entries() {
    let s: TelemetryWriterSettingsSnapshot = serde_json::from_str(
        r#"{
        "flush_rows":{"logs":4294967296,"events":42},
        "flush_bytes":{"logs":18446744073709551616},
        "flush_age_ms":{"logs":-1},
        "bucket_counts":{"logs":1025,"events":8}
    }"#,
    )
    .unwrap();
    assert_eq!(s.flush_rows_for("logs", 100), 100);
    assert_eq!(s.flush_rows_for("events", 100), 42);
    assert_eq!(s.flush_bytes_for("logs", 4096), 4096);
    assert_eq!(s.flush_age_ms_for("logs", 250), 250);
    assert_eq!(s.bucket_counts, BTreeMap::from([("events".into(), 8)]));
}

#[test]
fn anomaly_config_snapshot_is_optional_validates_and_preserves_previous_version() {
    assert_eq!(
        SnapshotName::parse("anomaly_config"),
        Some(SnapshotName::AnomalyConfig)
    );
    assert_eq!(SnapshotName::AnomalyConfig.as_str(), "anomaly_config");

    let registry = SnapshotRegistry::new();
    for dataset in [
        "logs",
        "events",
        "metrics",
        "snmp_traps",
        "trivy",
        "falco",
        "otel_metrics",
        "otel_traces",
        "rum",
        "mtr",
        "availability",
        "flows",
        "flow_attribution",
        "axis_mqtt",
        "edge_records",
    ] {
        assert!(
            !crate::required_snapshots_for_dataset(dataset).contains(&SnapshotName::AnomalyConfig),
            "existing dataset '{dataset}' must not require anomaly_config"
        );
    }

    let v1 = br#"{
        "window_size": 300,
        "min_samples": 30,
        "n_sigma": 3.5,
        "confirm_slots": 5,
        "scorer_enabled": true,
        "gnmi_evaluation_interval_secs": 10,
        "emission": {"cooldown_secs": 120, "budget_per_tick": 50},
        "metric_denylist": ["gnmi.interface.mtu"],
        "metric_class_overrides": {
            "interface": {"enabled": false, "drift_mode": "off", "min_std_floor": 65536.0}
        }
    }"#;
    registry
        .apply_snapshot_bytes(&manifest_for(SnapshotName::AnomalyConfig, 1, v1), v1)
        .expect("valid anomaly_config loads");

    let loaded = registry.anomaly_config.load().expect("slot populated");
    assert_eq!(loaded.version, 1);
    assert_eq!(loaded.value.gnmi_evaluation_interval_secs, Some(10));
    assert_eq!(
        loaded
            .value
            .metric_class_overrides
            .get("interface")
            .and_then(|c| c.enabled),
        Some(false)
    );

    let invalid = br#"{"window_size": 20, "min_samples": 30}"#;
    let err = registry
        .apply_snapshot_bytes(
            &manifest_for(SnapshotName::AnomalyConfig, 2, invalid),
            invalid,
        )
        .expect_err("min_samples > window_size must fail");
    assert!(matches!(err, SnapshotError::Build { .. }));
    assert_eq!(registry.anomaly_config.version(), Some(1));
    assert_eq!(registry.anomaly_config.health().rejected_version, Some(2));
}
