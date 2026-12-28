use super::*;
use addon_sdk::{
    SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT, SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_ID,
    SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_VERSION, SIGNAL_SCHEMA_METADATA_PAYLOAD_KIND,
    SIGNAL_SCHEMA_METADATA_PRODUCER_ID, SIGNAL_SCHEMA_METADATA_PRODUCER_VERSION,
    SIGNAL_SCHEMA_METADATA_SCHEMA_ID, SIGNAL_SCHEMA_METADATA_SCHEMA_VERSION,
    SIGNAL_SCHEMA_METADATA_SIGNAL_TYPE,
};

fn manifest_root_value<'a>(manifest: &'a str, key: &str) -> &'a str {
    let prefix = format!("{key}:");

    manifest
        .lines()
        .find_map(|line| {
            line.strip_prefix(&prefix)
                .map(|value| value.trim().trim_matches('"'))
        })
        .unwrap_or_else(|| panic!("manifest is missing root key {key}"))
}

fn manifest_signal_value<'a>(manifest: &'a str, schema_id: &str, key: &str) -> &'a str {
    let schema_prefix = format!("  - id: {schema_id}");
    let value_prefix = format!("{key}:");
    let mut selected = false;

    for line in manifest.lines() {
        if line.starts_with("  - id:") {
            selected = line == schema_prefix;
            continue;
        }

        if selected {
            if !line.starts_with("    ") {
                break;
            }

            if let Some(value) = line.trim().strip_prefix(&value_prefix) {
                return value.trim().trim_matches('"');
            }
        }
    }

    panic!("manifest schema {schema_id} is missing key {key}")
}

#[test]
fn emitted_dns_ref_matches_the_shipped_manifest_and_contract() {
    let manifest = include_str!("../../../addons/powerdns/addon.yaml");
    let contract: Value = serde_json::from_str(include_str!(
        "../../../addons/powerdns/display/dns_activity.display.json"
    ))
    .expect("dns display contract json");
    let message = dnsmessage::PbdnsMessage {
        r#type: dnsmessage::pbdns_message::Type::DnsResponseType as i32,
        time_sec: Some(1),
        response: Some(dnsmessage::pbdns_message::DnsResponse {
            applied_policy: Some("test-policy".to_owned()),
            applied_policy_kind: Some(dnsmessage::pbdns_message::PolicyKind::Nxdomain as i32),
            ..Default::default()
        }),
        ..Default::default()
    };
    let record = map_message_to_record(&message, &Config::default()).expect("record");
    let metadata = &record.metadata;

    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_PRODUCER_ID)
            .map(String::as_str),
        Some(manifest_root_value(manifest, "id"))
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_PRODUCER_VERSION)
            .map(String::as_str),
        Some(manifest_root_value(manifest, "version"))
    );

    let schema_id = metadata
        .get(SIGNAL_SCHEMA_METADATA_SCHEMA_ID)
        .expect("schema id");

    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_SCHEMA_VERSION)
            .map(String::as_str),
        Some(manifest_signal_value(manifest, schema_id, "version"))
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT)
            .map(String::as_str),
        Some(manifest_signal_value(
            manifest,
            schema_id,
            "display_contract"
        ))
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_ID)
            .map(String::as_str),
        Some(manifest_signal_value(
            manifest,
            schema_id,
            "display_contract_id"
        ))
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_VERSION)
            .map(String::as_str),
        Some(manifest_signal_value(
            manifest,
            schema_id,
            "display_contract_version"
        ))
    );
    assert_eq!(contract["schema_id"].as_str(), Some(schema_id.as_str()));
    assert_eq!(
        contract["schema_version"].as_str(),
        metadata
            .get(SIGNAL_SCHEMA_METADATA_SCHEMA_VERSION)
            .map(String::as_str)
    );
    assert_eq!(
        contract["id"].as_str(),
        metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_ID)
            .map(String::as_str)
    );
    assert_eq!(
        contract["version"].as_str(),
        metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_VERSION)
            .map(String::as_str)
    );
}

fn health_test_state(now: Instant) -> State {
    State {
        config: Config::default(),
        config_hash: String::new(),
        listener: None,
        counters: Counters::default(),
        degradations: Degradations::default(),
        generation: 7,
        configured_at: now,
        last_producer_activity_at: None,
        active_producer_connections: 0,
    }
}

#[test]
fn health_allows_producer_connection_grace() {
    let now = Instant::now();
    let state = health_test_state(now);

    assert_eq!(health_status(&state, now).0, HealthStatus::Healthy);
}

#[test]
fn health_degrades_when_no_producer_connects() {
    let now = Instant::now();
    let mut state = health_test_state(now);
    state.configured_at = now - PRODUCER_CONNECT_GRACE - Duration::from_secs(1);

    let (status, reason) = health_status(&state, now);

    assert_eq!(status, HealthStatus::Degraded);
    assert!(reason.contains("no PowerDNS Recursor protobuf producer connected"));
    assert!(reason.contains(DEFAULT_LISTEN_ADDR));
    assert!(reason.contains("logging.protobuf_servers"));
}

#[test]
fn active_producer_keeps_health_healthy() {
    let now = Instant::now();
    let mut state = health_test_state(now);
    state.configured_at = now - PRODUCER_CONNECT_GRACE - Duration::from_secs(1);

    assert!(register_producer_connection(&mut state, 7, now));
    assert_eq!(health_status(&state, now).0, HealthStatus::Healthy);
}

#[test]
fn producer_reconnect_clears_transient_error_without_policy_hit() {
    let now = Instant::now();
    let mut state = health_test_state(now);
    state.degradations.producer = Some("connection reset by peer".to_owned());

    assert_eq!(health_status(&state, now).0, HealthStatus::Degraded);
    assert!(register_producer_connection(&mut state, 7, now));

    assert_eq!(state.degradations.producer, None);
    assert_eq!(health_status(&state, now).0, HealthStatus::Healthy);
}

#[test]
fn producer_reconnect_preserves_non_producer_degradations() {
    let now = Instant::now();
    let mut state = health_test_state(now);
    state.degradations.listener = Some("listener failed".to_owned());
    state.degradations.producer = Some("connection reset by peer".to_owned());
    state.degradations.telemetry = Some("no active telemetry receiver".to_owned());

    assert!(register_producer_connection(&mut state, 7, now));

    assert_eq!(state.degradations.producer, None);
    assert_eq!(
        state.degradations.listener.as_deref(),
        Some("listener failed")
    );
    assert_eq!(
        state.degradations.telemetry.as_deref(),
        Some("no active telemetry receiver")
    );
    assert_eq!(
        health_status(&state, now),
        (HealthStatus::Degraded, "listener failed".to_owned())
    );
}

#[test]
fn producer_disconnect_gets_reconnect_grace() {
    let now = Instant::now();
    let mut state = health_test_state(now);
    state.configured_at = now - PRODUCER_CONNECT_GRACE - Duration::from_secs(1);
    assert!(register_producer_connection(&mut state, 7, now));

    unregister_producer_connection(&mut state, 7, now);

    assert_eq!(state.active_producer_connections, 0);
    assert_eq!(health_status(&state, now).0, HealthStatus::Healthy);
    assert_eq!(
        health_status(&state, now + PRODUCER_CONNECT_GRACE).0,
        HealthStatus::Degraded
    );
}

#[test]
fn stale_listener_generation_cannot_change_connection_health() {
    let now = Instant::now();
    let mut state = health_test_state(now);

    assert!(!register_producer_connection(&mut state, 6, now));
    assert_eq!(state.active_producer_connections, 0);

    unregister_producer_connection(&mut state, 6, now);
    assert_eq!(state.active_producer_connections, 0);
    assert_eq!(state.last_producer_activity_at, None);
}

#[test]
fn rpz_response_maps_to_ocsf_dns_activity() {
    let message = dnsmessage::PbdnsMessage {
        r#type: dnsmessage::pbdns_message::Type::DnsResponseType as i32,
        from: Some(vec![192, 168, 2, 10]),
        to: Some(vec![192, 168, 2, 44]),
        from_port: Some(53000),
        to_port: Some(53),
        time_sec: Some(1_812_456_000),
        time_usec: Some(42),
        id: Some(1234),
        question: Some(dnsmessage::pbdns_message::DnsQuestion {
            q_name: Some("bad.example.".to_owned()),
            q_type: Some(1),
            q_class: Some(1),
        }),
        response: Some(dnsmessage::pbdns_message::DnsResponse {
            rcode: Some(3),
            applied_policy: Some("hagezi-pro".to_owned()),
            applied_policy_type: Some(dnsmessage::pbdns_message::PolicyType::Qname as i32),
            applied_policy_trigger: Some("bad.example.".to_owned()),
            applied_policy_hit: Some("bad.example".to_owned()),
            applied_policy_kind: Some(dnsmessage::pbdns_message::PolicyKind::Nxdomain as i32),
            ..Default::default()
        }),
        ..Default::default()
    };

    let record = map_message_to_record(&message, &Config::default()).expect("record");
    let event: Value = addon_sdk::ocsf::decode(&record.payload).expect("OCSF protobuf");

    assert_eq!(event["class_uid"], 4003);
    assert_eq!(event["category_uid"], 4);
    assert_eq!(event["type_uid"], 400_302);
    assert_eq!(event["query"]["hostname"], "bad.example");
    assert_eq!(event["src_endpoint"]["ip"], "192.168.2.10");
    assert_eq!(event["firewall_rule"]["name"], "hagezi-pro");
    assert_eq!(event["firewall_rule"]["category"], "QNAME");
    assert_eq!(event["firewall_rule"]["type"], "NXDOMAIN");
    assert_eq!(event["action_id"], 2);
    assert_eq!(event["disposition_id"], 2);
    assert_eq!(event["severity_id"], 3);
    assert_eq!(event["log_name"], "pdns.ocsf");
    assert_eq!(event["log_provider"], "powerdns");
    assert_eq!(
        event["message"],
        "PowerDNS RPZ NXDOMAIN match for bad.example via hagezi-pro"
    );
    assert_eq!(event["actor"], json!({}));
    assert_eq!(event["device"], json!({"name": "powerdns"}));
    assert_eq!(event["observables"], json!([]));

    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_PRODUCER_ID),
        Some(&ADDON_ID.to_owned())
    );
    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_PRODUCER_VERSION),
        Some(&ADDON_VERSION.to_owned())
    );
    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_SCHEMA_ID),
        Some(&DNS_ACTIVITY_SCHEMA_ID.to_owned())
    );
    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_SCHEMA_VERSION),
        Some(&DNS_ACTIVITY_SCHEMA_VERSION.to_owned())
    );
    assert_eq!(
        record
            .metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_ID),
        Some(&DNS_ACTIVITY_DISPLAY_CONTRACT_ID.to_owned())
    );
    assert_eq!(
        record
            .metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_VERSION),
        Some(&DNS_ACTIVITY_DISPLAY_CONTRACT_VERSION.to_owned())
    );
    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT),
        Some(&DNS_ACTIVITY_DISPLAY_CONTRACT_PATH.to_owned())
    );
    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_SIGNAL_TYPE),
        Some(&"event".to_owned())
    );
    assert_eq!(
        record.metadata.get(SIGNAL_SCHEMA_METADATA_PAYLOAD_KIND),
        Some(&"ocsf_event".to_owned())
    );
}

#[test]
fn rpz_only_filters_non_policy_messages() {
    let message = dnsmessage::PbdnsMessage {
        r#type: dnsmessage::pbdns_message::Type::DnsResponseType as i32,
        response: Some(dnsmessage::pbdns_message::DnsResponse::default()),
        ..Default::default()
    };

    assert!(map_message_to_record(&message, &Config::default()).is_none());
}

#[test]
fn network_error_rcode_maps_to_failure() {
    let message = dnsmessage::PbdnsMessage {
        r#type: dnsmessage::pbdns_message::Type::DnsResponseType as i32,
        time_sec: Some(1),
        response: Some(dnsmessage::pbdns_message::DnsResponse {
            rcode: Some(65536),
            applied_policy_kind: Some(dnsmessage::pbdns_message::PolicyKind::Drop as i32),
            ..Default::default()
        }),
        ..Default::default()
    };

    let record = map_message_to_record(&message, &Config::default()).expect("record");
    let event: Value = addon_sdk::ocsf::decode(&record.payload).expect("OCSF protobuf");
    assert_eq!(event["rcode_id"], 99);
    assert_eq!(event["status_id"], 2);
    assert_eq!(event["status"], "Failure");
}

#[test]
fn policy_kinds_map_to_security_control_actions() {
    let cases = [
        (
            dnsmessage::pbdns_message::PolicyKind::NoAction,
            "NoAction",
            1,
            1,
            1,
        ),
        (dnsmessage::pbdns_message::PolicyKind::Drop, "Drop", 2, 6, 3),
        (
            dnsmessage::pbdns_message::PolicyKind::Nxdomain,
            "NXDOMAIN",
            2,
            2,
            3,
        ),
        (
            dnsmessage::pbdns_message::PolicyKind::Nodata,
            "NODATA",
            2,
            2,
            3,
        ),
        (
            dnsmessage::pbdns_message::PolicyKind::Truncate,
            "Truncate",
            2,
            2,
            3,
        ),
        (
            dnsmessage::pbdns_message::PolicyKind::Custom,
            "Custom",
            2,
            7,
            3,
        ),
    ];

    for (kind, kind_name, action_id, disposition_id, severity_id) in cases {
        let message = dnsmessage::PbdnsMessage {
            r#type: dnsmessage::pbdns_message::Type::DnsResponseType as i32,
            time_sec: Some(1),
            id: Some(kind as u32),
            response: Some(dnsmessage::pbdns_message::DnsResponse {
                applied_policy: Some("test-policy".to_owned()),
                applied_policy_kind: Some(kind as i32),
                ..Default::default()
            }),
            ..Default::default()
        };

        let record = map_message_to_record(&message, &Config::default()).expect("record");
        let event: Value = addon_sdk::ocsf::decode(&record.payload).expect("OCSF protobuf");

        assert_eq!(event["firewall_rule"]["type"], kind_name);
        assert_eq!(event["action_id"], action_id);
        assert_eq!(event["disposition_id"], disposition_id);
        assert_eq!(event["severity_id"], severity_id);
    }
}
