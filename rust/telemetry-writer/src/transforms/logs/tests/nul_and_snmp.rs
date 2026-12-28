use std::borrow::Cow;

use serde_json::{Value, json};
use serviceradar_telemetry_proto::state_input;

use super::*;
use crate::tables::DatasetId;
use crate::transforms::events::transform_events;
use crate::transforms::logs::nul;

#[test]
fn nul_helpers_borrow_clean_inputs_and_replace_nul_otherwise() {
    let clean = "clean-utf8-λ";
    let clean_cow = nul::replace_nul_cow(clean);
    assert!(matches!(clean_cow, Cow::Borrowed(_)));
    assert!(std::ptr::eq(clean_cow.as_ref(), clean));

    let clean_json = r#"{"service":"svc-a","msg":"ok"}"#;
    let clean_json_cow = nul::replace_json_nul_cow(clean_json);
    assert!(matches!(clean_json_cow, Cow::Borrowed(_)));
    assert!(std::ptr::eq(clean_json_cow.as_ref(), clean_json));

    let literal = r#"{"query":"literal\\u0000"}"#;
    assert!(matches!(nul::replace_json_nul_cow(literal), Cow::Borrowed(s) if s == literal));

    assert_eq!(nul::replace_nul_cow("a\0b\0"), "a\u{FFFD}b\u{FFFD}");
    assert_eq!(
        nul::replace_json_nul_cow(r#"{"a":"x\u0000y","lit":"\\u0000","odd":"\\\u0000"}"#),
        "{\"a\":\"x\u{FFFD}y\",\"lit\":\"\\\\u0000\",\"odd\":\"\\\\\u{FFFD}\"}"
    );
}

#[test]
fn json_log_replaces_nul_in_text_keys_and_values_and_keeps_literal_escape() {
    let payload = br#"{"service_name":"svc\u0000a","body":"bad\u0000msg","attributes":{"k\u00001":"v\u00001","lit":"\\u0000"}}"#;
    let mut sinks = ndjson_sinks();
    assert_eq!(
        run(&msg("logs.auth.sshd", payload), &mut sinks),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(row["service_name"], "svc\u{FFFD}a");
    assert_eq!(row["body"], "bad\u{FFFD}msg");
    assert_eq!(row["attributes"]["k\u{FFFD}1"], "v\u{FFFD}1");
    assert_eq!(row["attributes"]["lit"], "\\u0000");
    assert!(row["attributes"].get("k\u{0000}1").is_none());
}

#[test]
fn otlp_log_replaces_nul_bytes_across_columns_and_attributes() {
    let mut record = Vec::new();
    pb::fixed64(1, 1_700_000_000_000_000_000, &mut record);
    pb::str(3, "ERR\0OR", &mut record);
    pb::bytes(5, &pb::any_str("before\0after"), &mut record);
    pb::bytes(6, &pb::kv_str("detail", "x\0y"), &mut record);
    let mut resource = Vec::new();
    pb::bytes(1, &pb::kv_str("service.name", "svc\0otlp"), &mut resource);
    let mut scope_logs = Vec::new();
    pb::bytes(2, &record, &mut scope_logs);
    let mut rl = Vec::new();
    pb::bytes(1, &resource, &mut rl);
    pb::bytes(2, &scope_logs, &mut rl);
    let mut req = Vec::new();
    pb::bytes(1, &rl, &mut req);

    let mut sinks = ndjson_sinks();
    assert_eq!(
        run(&msg("logs.otel", &req), &mut sinks),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(row["severity_text"], "ERR\u{FFFD}OR");
    assert_eq!(row["body"], "before\u{FFFD}after");
    assert_eq!(row["service_name"], "svc\u{FFFD}otlp");
    assert_eq!(row["attributes"]["detail"], "x\u{FFFD}y");
    assert_eq!(
        row["resource_attributes"]["service.name"],
        "svc\u{FFFD}otlp"
    );
}

#[test]
fn promotion_alert_request_replaces_nul_in_alert_fields_and_config() {
    let reg = SnapshotRegistry::new();
    let rules = json!({
        "promotion_rules": [{
            "rule_id": "promo-nul-test",
            "name": "Alert\0Title",
            "match": {"subject_prefix": "logs.auth."},
            "event": {
                "severity_id": 4,
                "alert": {
                    "enabled": true,
                    "title": "Cfg\0Title",
                    "description": "Cfg\0Desc"
                }
            }
        }]
    });
    apply_test_snapshot(&reg, "rule_set", &serde_json::to_vec(&rules).unwrap());
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let payload = br#"{"service_name":"app\u0000svc","body":"boom\u0000here"}"#;
    let mut sinks = ndjson_sinks();
    let mut out = TransformOutputs::default();
    assert_eq!(
        transform(
            &msg("logs.auth.sshd", payload),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let alert_req = out
        .state_inputs
        .iter()
        .find_map(|s| match s.payload.as_ref() {
            Some(state_input::Payload::PromotionAlertRequest(r)) => Some(r),
            _ => None,
        })
        .expect("expected PromotionAlertRequest");
    assert_eq!(alert_req.title, "Alert\u{FFFD}Title");
    assert_eq!(alert_req.description, "boom\u{FFFD}here");
    assert_eq!(alert_req.service_name, "app\u{FFFD}svc");
    let cfg: Value = serde_json::from_str(&alert_req.alert_config_json).unwrap();
    assert_eq!(cfg["title"], "Cfg\u{FFFD}Title");
    assert_eq!(cfg["description"], "Cfg\u{FFFD}Desc");
}

#[test]
fn ocsf_event_replaces_nul_in_text_json_and_default_raw_data() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let payload = br#"{"id":"019bc186-e5d0-706b-bc94-0d3c741db8fc","class_uid":1008,"category_uid":1,"type_uid":100801,"activity_id":1,"message":"ev\u0000msg","metadata":{"note":"m\u0000v","lit":"\\u0000"}}"#;
    let mut sinks = ndjson_sinks();
    let mut out = TransformOutputs::default();
    assert_eq!(
        transform_events(
            DatasetId::Events,
            &msg("events.ocsf.test", payload),
            &ctx,
            &mut ScratchArena::with_defaults(),
            &mut sinks,
            &mut out,
        )
        .unwrap(),
        TransformOutcome::Stored
    );
    let row = &rows(&sinks, TableId::Events)[0];
    assert_eq!(row["message"], "ev\u{FFFD}msg");
    assert_eq!(row["metadata"]["note"], "m\u{FFFD}v");
    assert_eq!(row["metadata"]["lit"], "\\u0000");
    let raw = row["raw_data"].as_str().unwrap();
    assert!(raw.contains("ev\u{FFFD}msg") && raw.contains("m\u{FFFD}v"));
    assert!(!raw.contains("ev\\u0000msg") && !raw.contains("m\\u0000v"));
    assert!(raw.contains(r#"\\u0000"#));
}

#[test]
fn snmp_trap_engine_otlp_zstd_batch_round_trips_through_telemetry_writer() {
    use snmp_mib::{Catalog, Definition, Kind, Severity, write_catalog};
    use snmp_trap::{
        Block, CollectorInfo, LayeredCatalog, OTLP_NORMALIZED_SCHEMA, Trap, catalog_digest_hex,
        compress_otlp_batch, encode_log_record_entry, translate_trap, trap_subject,
        wrap_scope_logs_request,
    };
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};
    use std::sync::Arc;

    let shipped_bytes = write_catalog(&[
        Definition::new(
            vec![1, 3, 6, 1, 6, 3, 1, 1, 5, 3],
            "linkDown",
            "IF-MIB",
            "standard",
            Kind::Notification,
        )
        .with_severity(Some(Severity::Medium)),
        Definition::new(
            vec![1, 3, 6, 1, 2, 1, 31, 1, 1, 1, 1],
            "ifName",
            "IF-MIB",
            "standard",
            Kind::Column,
        )
        .with_display_hint("255a"),
        Definition::new(
            vec![1, 3, 6, 1, 2, 1, 2, 2, 1, 8],
            "ifOperStatus",
            "IF-MIB",
            "standard",
            Kind::Column,
        )
        .with_enumeration(vec![(1, "up".into()), (2, "down".into())]),
    ])
    .unwrap();
    let shipped_digest = catalog_digest_hex(&shipped_bytes);
    let shipped = Arc::new(Catalog::from_bytes(&shipped_bytes).unwrap());
    let catalog = LayeredCatalog::with_digests(Some((shipped, shipped_digest.clone())), None);

    let datagram = super::collector_e2e::link_down();
    let decoded = Trap::decode(&datagram).unwrap();
    let source: SocketAddr = "192.0.2.10:50162".parse().unwrap();
    let translated = translate_trap(&decoded, source, datagram.len(), &catalog);

    let collector = CollectorInfo {
        service_name: "serviceradar-trapd",
        service_version: "0.1.0",
        service_instance: "trapd-0",
        scope_name: "serviceradar.trapd",
        scope_version: "0.1.0",
    };
    let mut entries = Vec::new();
    encode_log_record_entry(
        &translated,
        1_750_000_000_000_000_000,
        1_750_000_000_123_000_000,
        &collector,
        &mut entries,
    );
    let mut req = Vec::new();
    wrap_scope_logs_request(&entries, &collector, &mut req);
    let compressed = compress_otlp_batch(&req, 1).unwrap();

    let subject = trap_subject(
        "site01",
        Block::of(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 10))),
    );
    let mut m = msg(&subject, &compressed);
    m.log_schema = Some(OTLP_NORMALIZED_SCHEMA);
    m.ingest_agent_id = "agent-must-be-ignored";
    m.ingest_partition = "partition-must-be-ignored";

    let mut sinks = ndjson_sinks();
    assert_eq!(run(&m, &mut sinks), TransformOutcome::Stored);

    let row = &rows(&sinks, TableId::Logs)[0];
    assert_eq!(row["event_name"], "IF-MIB::linkDown");
    assert_eq!(row["severity_text"], "WARN");
    assert_eq!(row["severity_number"], 13);
    assert_eq!(
        row["body"],
        "linkDown from 192.0.2.10: ifName eth7, ifOperStatus down"
    );
    assert_eq!(row["source"], "snmp");
    assert_eq!(row["source_ip"], "192.0.2.10");
    assert_eq!(row["service_name"], "serviceradar-trapd");
    assert_eq!(row["service_instance"], "trapd-0");
    assert_eq!(row["ingest_agent_id"], "");
    assert_eq!(row["ingest_partition"], "site01");

    let row_text = row.to_string();
    assert!(!row_text.contains("secret-comm"));
    assert!(!row_text.contains("hdr-secret"));

    let snmp = &row["attributes"]["snmp"];
    assert_eq!(snmp["trap"]["oid"], "1.3.6.1.6.3.1.1.5.3");
    assert_eq!(snmp["trap"]["name"], "linkDown");
    assert_eq!(snmp["trap"]["module"], "IF-MIB");
    assert_eq!(snmp["trap"]["resolved"], true);
    assert_eq!(snmp["vars"]["ifName"], "eth7");
    assert_eq!(snmp["vars"]["ifOperStatus"], "down");
    assert_eq!(snmp["catalog"]["shipped_digest"], shipped_digest);
    assert!(snmp["catalog"].get("operator_digest").is_none());
    let vbs = snmp["varbinds"].as_array().unwrap();
    assert!(vbs.iter().any(|vb| {
        vb["name"] == "ifName" && vb["instance"] == "7" && vb["display_value"] == "eth7"
    }));
    assert!(vbs.iter().all(|vb| vb["oid"] != "1.3.6.1.6.3.18.1.4.0"));
}

#[test]
fn snmp_trap_attributes_require_a_confirmed_ip_in_the_decoded_partition() {
    use snapshot_client::{ConfirmedAddressEntry, RawDeviceAttributionSnapshot};

    let reg = SnapshotRegistry::new();
    let attr_bytes = serde_json::to_vec(&RawDeviceAttributionSnapshot {
        addresses: vec![
            ConfirmedAddressEntry {
                partition: "site.east".to_owned(),
                ip: "192.0.2.10".to_owned(),
                device_uid: "sr:11111111-2222-3333-4444-555555555555".to_owned(),
                confirmed: true,
            },
            ConfirmedAddressEntry {
                partition: "site.east".to_owned(),
                ip: "192.0.2.11".to_owned(),
                device_uid: "sr:22222222-3333-4444-5555-666666666666".to_owned(),
                confirmed: false,
            },
        ],
        ..Default::default()
    })
    .unwrap();
    apply_test_snapshot(&reg, "device_attribution", &attr_bytes);

    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };

    for (subject, ip, expected) in [
        (
            "traps.snmp.v1.site_2eeast.b003",
            "192.0.2.10",
            Some("sr:11111111-2222-3333-4444-555555555555"),
        ),
        ("traps.snmp.v1.site_2eeast.b003", "192.0.2.11", None),
        ("traps.snmp.v1.west.b003", "192.0.2.10", None),
    ] {
        let mut record = Vec::new();
        pb::fixed64(1, 1_700_000_000_000_000_000, &mut record);
        pb::bytes(
            6,
            &pb::kv_str("serviceradar.column.source_ip", ip),
            &mut record,
        );
        let req = swapped_order_request(&record);
        let compressed = zstd::encode_all(req.as_slice(), 1).unwrap();
        let mut m = msg(subject, &compressed);
        m.log_schema = Some("otlp-normalized-v1");
        let mut sinks = ndjson_sinks();
        assert_eq!(
            transform(
                &m,
                &ctx,
                &mut ScratchArena::with_defaults(),
                &mut sinks,
                &mut TransformOutputs::default()
            )
            .unwrap(),
            TransformOutcome::Stored
        );
        let row = &rows(&sinks, TableId::Logs)[0];
        assert_eq!(row["source_ip"], ip);
        assert_eq!(
            row["attributes"]["device_uid"].as_str(),
            expected,
            "{subject}: {ip}"
        );
    }
}

#[test]
fn malformed_trap_subjects_cannot_attribute_rows() {
    let compressed = zstd::encode_all(swapped_order_request(&[]).as_slice(), 1).unwrap();
    for subject in [
        "traps.snmp.v1.east",
        "traps.snmp.v1.east.b007.extra",
        "traps.snmp.v1.east.b128",
        "traps.snmp.v1._zz.b000",
        "traps.snmp.v1.east.b+01",
    ] {
        let mut m = msg(subject, &compressed);
        m.log_schema = Some("otlp-normalized-v1");
        let mut sinks = ndjson_sinks();
        assert!(
            matches!(run(&m,&mut sinks), TransformOutcome::DeadLetter {ref reason, ..} if reason == "invalid_snmp_trap_subject"),
            "{subject}"
        );
        assert!(rows(&sinks, TableId::Logs).is_empty());
    }
}

#[test]
fn retired_collector_subjects_do_not_reach_the_generic_log_processor() {
    for subject in [
        "logs.snmp",
        "logs.snmp.example",
        "logs.v1.b001.snmp",
        "logs.syslog",
        "logs.syslog.processed",
        "logs.v1.b010.syslog",
    ] {
        let mut sinks = ndjson_sinks();
        let message = msg(subject, br#"{"body":"synthetic"}"#);
        assert!(
            matches!(run(&message, &mut sinks),TransformOutcome::DeadLetter {ref reason,..} if reason=="unsupported_log_subject"),
            "{subject}"
        );
        assert!(rows(&sinks, TableId::Logs).is_empty());
    }
}

#[test]
fn collector_subjects_require_binary_payloads() {
    for subject in ["logs.normalized.syslog", "logs.otel"] {
        let mut sinks = ndjson_sinks();
        let mut message = msg(subject, br#"{"body":"synthetic"}"#);
        message.log_schema = Some("otlp-normalized-v1");
        assert!(
            matches!(
                run(&message, &mut sinks),
                TransformOutcome::DeadLetter { .. }
            ),
            "{subject}"
        );
        assert!(rows(&sinks, TableId::Logs).is_empty());
    }
}
