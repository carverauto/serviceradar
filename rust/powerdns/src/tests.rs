use super::*;
use addon_sdk::{
    SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT, SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_ID,
    SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_VERSION, SIGNAL_SCHEMA_METADATA_PAYLOAD_KIND,
    SIGNAL_SCHEMA_METADATA_PRODUCER_ID, SIGNAL_SCHEMA_METADATA_PRODUCER_VERSION,
    SIGNAL_SCHEMA_METADATA_SCHEMA_ID, SIGNAL_SCHEMA_METADATA_SCHEMA_VERSION,
    SIGNAL_SCHEMA_METADATA_SIGNAL_TYPE,
};

#[derive(Debug, PartialEq, Eq)]
struct AddonManifest {
    id: String,
    version: String,
    signal_schemas: Vec<ManifestSignalSchema>,
}

#[derive(Debug, PartialEq, Eq)]
struct ManifestSignalSchema {
    id: String,
    version: String,
    signal_type: String,
    payload_kind: String,
    display_contract: String,
    display_contract_id: String,
    display_contract_version: String,
}

fn parse_yaml_scalar(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix('"') {
        let mut out = String::with_capacity(rest.len());
        let mut chars = rest.chars();
        while let Some(ch) = chars.next() {
            match ch {
                '"' => {
                    let tail = chars.as_str().trim();
                    assert!(
                        tail.is_empty() || tail.starts_with('#'),
                        "unexpected trailing YAML content after quoted scalar: {raw}"
                    );
                    return out;
                }
                '\\' => match chars.next() {
                    Some('"') => out.push('"'),
                    Some('\\') => out.push('\\'),
                    Some('n') => out.push('\n'),
                    Some('r') => out.push('\r'),
                    Some('t') => out.push('\t'),
                    Some(other) => {
                        out.push('\\');
                        out.push(other);
                    }
                    None => out.push('\\'),
                },
                other => out.push(other),
            }
        }
        panic!("unterminated double-quoted YAML scalar: {raw}");
    }
    if let Some(rest) = trimmed.strip_prefix('\'') {
        let mut out = String::with_capacity(rest.len());
        let mut chars = rest.chars().peekable();
        while let Some(ch) = chars.next() {
            if ch == '\'' {
                if chars.peek() == Some(&'\'') {
                    chars.next();
                    out.push('\'');
                } else {
                    let tail: String = chars.collect();
                    let tail = tail.trim();
                    assert!(
                        tail.is_empty() || tail.starts_with('#'),
                        "unexpected trailing YAML content after quoted scalar: {raw}"
                    );
                    return out;
                }
            } else {
                out.push(ch);
            }
        }
        panic!("unterminated single-quoted YAML scalar: {raw}");
    }
    let mut end = trimmed.len();
    for (idx, ch) in trimmed.char_indices() {
        if ch == '#' && idx > 0 && trimmed[..idx].ends_with(|c: char| c.is_whitespace()) {
            end = idx;
            break;
        }
    }
    trimmed[..end].trim().to_owned()
}

fn is_block_scalar(raw: &str) -> bool {
    matches!(
        raw.trim(),
        ">" | ">-" | ">+" | "|" | "|-" | "|+"
    )
}

fn split_yaml_mapping(line: &str) -> Option<(&str, &str)> {
    let (key, rest) = line.split_once(':')?;
    if !rest.is_empty() && !rest.starts_with(char::is_whitespace) {
        return None;
    }
    let key = key.trim();
    if key.is_empty() {
        return None;
    }
    Some((key, rest.trim()))
}

fn parse_addon_manifest(yaml: &str) -> AddonManifest {
    let mut root = std::collections::BTreeMap::<String, String>::new();
    let mut schemas = Vec::<std::collections::BTreeMap<String, String>>::new();
    let mut block_scalar_indent: Option<usize> = None;
    let mut in_signal_schemas = false;
    let mut item_indent: Option<usize> = None;

    for raw_line in yaml.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw_line.bytes().take_while(|b| *b == b' ').count();
        if let Some(parent_indent) = block_scalar_indent {
            if indent > parent_indent {
                continue;
            }
            block_scalar_indent = None;
        }
        if indent == 0 && matches!(trimmed, "---" | "...") {
            continue;
        }
        if in_signal_schemas {
            if indent == 0 {
                in_signal_schemas = false;
                item_indent = None;
            } else if trimmed == "-" || trimmed.starts_with("- ") || trimmed.starts_with("-\t") {
                if item_indent.is_none() || item_indent == Some(indent) {
                    item_indent = Some(indent);
                    let mut entry = std::collections::BTreeMap::new();
                    let rest = trimmed[1..].trim();
                    if let Some((key, value)) = split_yaml_mapping(rest) {
                        if is_block_scalar(value) {
                            block_scalar_indent = Some(indent);
                        } else if !value.is_empty() {
                            entry.insert(key.to_owned(), parse_yaml_scalar(value));
                        }
                    }
                    schemas.push(entry);
                    continue;
                }
            } else if let Some(cur_indent) = item_indent
                && indent > cur_indent
                && let Some(current) = schemas.last_mut()
                && let Some((key, value)) = split_yaml_mapping(trimmed)
            {
                if is_block_scalar(value) {
                    block_scalar_indent = Some(indent);
                } else if !value.is_empty() {
                    current.insert(key.to_owned(), parse_yaml_scalar(value));
                }
                continue;
            }
        }

        if indent == 0
            && let Some((key, value)) = split_yaml_mapping(trimmed)
        {
            if key == "signal_schemas" && value.is_empty() {
                in_signal_schemas = true;
                item_indent = None;
            } else if is_block_scalar(value) {
                block_scalar_indent = Some(indent);
            } else if !value.is_empty() {
                root.insert(key.to_owned(), parse_yaml_scalar(value));
            }
        }
    }

    let req = |map: &std::collections::BTreeMap<String, String>, key: &str| {
        map.get(key)
            .cloned()
            .unwrap_or_else(|| panic!("manifest is missing key {key}"))
    };

    AddonManifest {
        id: req(&root, "id"),
        version: req(&root, "version"),
        signal_schemas: schemas
            .into_iter()
            .map(|entry| ManifestSignalSchema {
                id: req(&entry, "id"),
                version: req(&entry, "version"),
                signal_type: req(&entry, "signal_type"),
                payload_kind: req(&entry, "payload_kind"),
                display_contract: req(&entry, "display_contract"),
                display_contract_id: req(&entry, "display_contract_id"),
                display_contract_version: req(&entry, "display_contract_version"),
            })
            .collect(),
    }
}

#[test]
fn emitted_dns_ref_matches_the_shipped_manifest_and_contract() {
    let manifest = parse_addon_manifest(include_str!("../../../addons/powerdns/addon.yaml"));
    let contract: Value = serde_json::from_str(include_str!(
        "../../../addons/powerdns/display/dns_activity.display.json"
    ))
    .expect("dns display contract json");
    let expected_schema_id = contract["schema_id"].as_str().expect("contract schema_id");
    let selected = manifest
        .signal_schemas
        .iter()
        .find(|schema| schema.id == expected_schema_id)
        .unwrap_or_else(|| panic!("manifest missing expected schema {expected_schema_id}"));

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
        Some(manifest.id.as_str())
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_PRODUCER_VERSION)
            .map(String::as_str),
        Some(manifest.version.as_str())
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_SCHEMA_ID)
            .map(String::as_str),
        Some(selected.id.as_str())
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_SCHEMA_VERSION)
            .map(String::as_str),
        Some(selected.version.as_str())
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_SIGNAL_TYPE)
            .map(String::as_str),
        Some(selected.signal_type.as_str())
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_PAYLOAD_KIND)
            .map(String::as_str),
        Some(selected.payload_kind.as_str())
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT)
            .map(String::as_str),
        Some(selected.display_contract.as_str())
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_ID)
            .map(String::as_str),
        Some(selected.display_contract_id.as_str())
    );
    assert_eq!(
        metadata
            .get(SIGNAL_SCHEMA_METADATA_DISPLAY_CONTRACT_VERSION)
            .map(String::as_str),
        Some(selected.display_contract_version.as_str())
    );
    assert_eq!(contract["schema_id"].as_str(), Some(selected.id.as_str()));
    assert_eq!(
        contract["schema_version"].as_str(),
        Some(selected.version.as_str())
    );
    assert_eq!(
        contract["id"].as_str(),
        Some(selected.display_contract_id.as_str())
    );
    assert_eq!(
        contract["version"].as_str(),
        Some(selected.display_contract_version.as_str())
    );

    let reformatted = parse_addon_manifest(&format!(
        "---\nid: '{}'\nversion: \"{}\" # inline comment\ndescription: |\n  - id: fake\nsignal_schemas:\n    -\n      version: '{}'\n      id: \"{}\"\n      signal_type: {}\n      payload_kind: '{}'\n      display_contract: \"{}\"\n      display_contract_id: {}\n      display_contract_version: \"{}\"\n",
        manifest.id,
        manifest.version,
        selected.version,
        selected.id,
        selected.signal_type,
        selected.payload_kind,
        selected.display_contract,
        selected.display_contract_id,
        selected.display_contract_version,
    ));
    assert_eq!(reformatted, manifest);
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
