use super::*;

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
