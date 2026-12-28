use crate::wire::{SNMP_TRAP_OID, SYS_UP_TIME, trap_v1, trap_v2c, varbind, vendor_oid};
use snmp_mib::{Catalog, Definition, Kind, Severity, write_catalog};
use snmp_trap::{
    CollectorInfo, LayeredCatalog, Trap, catalog_digest_hex, compress_otlp_batch,
    encode_log_record_entry, severity_to_otlp, translate_trap, translate_trap_with_limit,
    wrap_scope_logs_request,
};
use std::net::SocketAddr;
use std::sync::Arc;

const IF_NAME: &[u8] = &[0x2b, 6, 1, 2, 1, 31, 1, 1, 1, 1, 7];
const IF_NAME_8: &[u8] = &[0x2b, 6, 1, 2, 1, 31, 1, 1, 1, 1, 8];
const IF_OPER_STATUS: &[u8] = &[0x2b, 6, 1, 2, 1, 2, 2, 1, 8, 7];
const IF_PHYS_ADDR: &[u8] = &[0x2b, 6, 1, 2, 1, 2, 2, 1, 6, 7];
const SNMP_TRAP_COMMUNITY: &[u8] = &[0x2b, 6, 1, 6, 3, 18, 1, 4, 0];
const LINK_DOWN_OID: &[u8] = &[0x2b, 6, 1, 6, 3, 1, 1, 5, 3];

fn build_catalog(defs: Vec<Definition>) -> (Arc<Catalog>, String) {
    let bytes = write_catalog(&defs).expect("write catalog");
    let digest = catalog_digest_hex(&bytes);
    let catalog = Arc::new(Catalog::from_bytes(&bytes).expect("read catalog"));
    (catalog, digest)
}

fn shipped_catalog() -> (Arc<Catalog>, String) {
    build_catalog(vec![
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
        Definition::new(
            vec![1, 3, 6, 1, 2, 1, 2, 2, 1, 6],
            "ifPhysAddress",
            "IF-MIB",
            "standard",
            Kind::Column,
        )
        .with_display_hint("1x:"),
        Definition::new(
            vec![1, 3, 6, 1, 4, 1, 99999, 1],
            "sensorTemp",
            "SYNTH-MIB",
            "vendor",
            Kind::Scalar,
        )
        .with_display_hint("d-1")
        .with_units("C"),
        Definition::new(
            vec![1, 3, 6, 1, 4, 1, 99999, 2],
            "sensorFlags",
            "SYNTH-MIB",
            "vendor",
            Kind::Scalar,
        )
        .with_bits(vec![(0, "overtemp".into()), (2, "fanFault".into())]),
    ])
}

#[test]
fn translates_v2c_trap_with_enums_hints_units_bits_and_withholds_community() {
    let (shipped, shipped_digest) = shipped_catalog();
    let catalog = LayeredCatalog::with_digests(Some((shipped, shipped_digest.clone())), None);
    let datagram = trap_v2c(
        &[
            varbind(SYS_UP_TIME, 0x43, &[0x10, 0x92]),
            varbind(SNMP_TRAP_OID, 0x06, LINK_DOWN_OID),
            varbind(SNMP_TRAP_COMMUNITY, 0x04, b"synthetic-secret"),
            varbind(IF_NAME, 0x04, b"ethernet7"),
            varbind(IF_OPER_STATUS, 0x02, &[2]),
            varbind(IF_PHYS_ADDR, 0x04, &[0x02, 0x00, 0x5e, 0x10, 0x00, 0x01]),
            varbind(&vendor_oid(&[1, 0]), 0x02, &[0x01, 0x77]),
            varbind(&vendor_oid(&[2, 0]), 0x04, &[0xa0]),
        ]
        .concat(),
    );
    let trap = Trap::decode(&datagram).unwrap();
    let source: SocketAddr = "192.0.2.10:50162".parse().unwrap();
    let translated = translate_trap(&trap, source, datagram.len(), &catalog);

    assert_eq!(translated.event_name, "IF-MIB::linkDown");
    assert_eq!(translated.severity, Severity::Medium);
    assert_eq!(translated.severity_number, 13);
    assert_eq!(translated.severity_text, "WARN");
    assert!(translated.trap.resolved);
    assert_eq!(translated.trap.module.as_deref(), Some("IF-MIB"));
    assert_eq!(translated.trap.name.as_deref(), Some("linkDown"));
    assert_eq!(
        translated.shipped_digest.as_deref(),
        Some(shipped_digest.as_str())
    );
    assert_eq!(translated.operator_digest, None);
    assert_eq!(
        translated.body,
        "linkDown from 192.0.2.10: ifName ethernet7, ifOperStatus down, ifPhysAddress 02:00:5e:10:00:01, sensorTemp 37.5 C, sensorFlags overtemp,fanFault"
    );

    // Community varbind is completely withheld.
    let joined = format!("{translated:?}");
    assert!(!joined.contains("synthetic-secret"));
    assert!(
        !translated
            .varbinds
            .iter()
            .any(|vb| vb.oid == "1.3.6.1.6.3.18.1.4.0")
    );

    let vars: std::collections::HashMap<_, _> = translated.vars.iter().cloned().collect();
    assert_eq!(vars.get("ifName").map(String::as_str), Some("ethernet7"));
    assert_eq!(vars.get("ifOperStatus").map(String::as_str), Some("down"));
    assert_eq!(
        vars.get("ifPhysAddress").map(String::as_str),
        Some("02:00:5e:10:00:01")
    );
    assert_eq!(vars.get("sensorTemp").map(String::as_str), Some("37.5 C"));
    assert_eq!(
        vars.get("sensorFlags").map(String::as_str),
        Some("overtemp,fanFault")
    );
}

#[test]
fn operator_layer_overrides_shipped_name_and_severity() {
    let (shipped, shipped_digest) = shipped_catalog();
    let (operator, op_digest) = build_catalog(vec![
        Definition::new(
            vec![1, 3, 6, 1, 6, 3, 1, 1, 5, 3],
            "customLinkDown",
            "LOCAL-MIB",
            "operator",
            Kind::Notification,
        )
        .with_severity(Some(Severity::High)),
    ]);
    let catalog = LayeredCatalog::with_digests(
        Some((shipped, shipped_digest)),
        Some((operator, op_digest.clone())),
    );
    let datagram = trap_v1(&vendor_oid(&[7]), 2, &[0], &varbind(IF_NAME, 0x04, b"eth7"));
    let trap = Trap::decode(&datagram).unwrap();
    let translated = translate_trap(
        &trap,
        "192.0.2.20:162".parse().unwrap(),
        datagram.len(),
        &catalog,
    );

    assert_eq!(translated.event_name, "LOCAL-MIB::customLinkDown");
    assert_eq!(translated.severity, Severity::High);
    assert_eq!(
        (translated.severity_number, translated.severity_text),
        severity_to_otlp(Severity::High)
    );
    assert_eq!(
        translated.operator_digest.as_deref(),
        Some(op_digest.as_str())
    );
    // Varbind not overridden in operator layer still resolves from shipped.
    assert_eq!(translated.varbinds[0].name.as_deref(), Some("ifName"));
    assert_eq!(translated.varbinds[0].instance.as_deref(), Some("7"));
}

#[test]
fn repeated_varbind_names_include_instance_suffix_in_vars() {
    let (shipped, digest) = shipped_catalog();
    let catalog = LayeredCatalog::with_digests(Some((shipped, digest)), None);
    let datagram = trap_v2c(
        &[
            varbind(SNMP_TRAP_OID, 0x06, LINK_DOWN_OID),
            varbind(IF_NAME, 0x04, b"eth7"),
            varbind(IF_NAME_8, 0x04, b"eth8"),
        ]
        .concat(),
    );
    let trap = Trap::decode(&datagram).unwrap();
    let translated = translate_trap(
        &trap,
        "192.0.2.30:162".parse().unwrap(),
        datagram.len(),
        &catalog,
    );
    let vars: std::collections::HashMap<_, _> = translated.vars.into_iter().collect();
    assert_eq!(vars.get("ifName.7").map(String::as_str), Some("eth7"));
    assert_eq!(vars.get("ifName.8").map(String::as_str), Some("eth8"));
    assert!(!vars.contains_key("ifName"));
}

#[test]
fn oversized_trap_emits_decoded_fields_without_translation() {
    let (shipped, digest) = shipped_catalog();
    let catalog = LayeredCatalog::with_digests(Some((shipped, digest)), None);
    let datagram = trap_v2c(
        &[
            varbind(SNMP_TRAP_OID, 0x06, LINK_DOWN_OID),
            varbind(IF_NAME, 0x04, b"eth7"),
        ]
        .concat(),
    );
    let trap = Trap::decode(&datagram).unwrap();
    let translated = translate_trap_with_limit(
        &trap,
        "192.0.2.40:162".parse().unwrap(),
        datagram.len(),
        &catalog,
        16,
    );

    assert!(translated.oversized);
    assert!(!translated.trap.resolved);
    assert_eq!(translated.event_name, "1.3.6.1.6.3.1.1.5.3");
    assert_eq!(translated.severity, Severity::Informational);
    assert!(translated.varbinds[1].name.is_none());
    assert!(translated.vars.is_empty());
}

#[test]
fn otlp_encoder_produces_valid_zstd_compressed_payload() {
    let (shipped, digest) = shipped_catalog();
    let catalog = LayeredCatalog::with_digests(Some((shipped, digest)), None);
    let datagram = trap_v2c(
        &[
            varbind(SNMP_TRAP_OID, 0x06, LINK_DOWN_OID),
            varbind(IF_NAME, 0x04, b"eth7"),
        ]
        .concat(),
    );
    let trap = Trap::decode(&datagram).unwrap();
    let translated = translate_trap(
        &trap,
        "192.0.2.50:50162".parse().unwrap(),
        datagram.len(),
        &catalog,
    );
    let collector = CollectorInfo {
        service_name: "serviceradar-trapd",
        service_version: "0.1.0",
        service_instance: "trapd-0",
        scope_name: "serviceradar.trapd",
        scope_version: "0.1.0",
    };
    let mut records = Vec::new();
    encode_log_record_entry(
        &translated,
        1_750_000_000_000_000_000,
        1_750_000_000_123_000_000,
        &collector,
        &mut records,
    );
    let mut request = Vec::new();
    wrap_scope_logs_request(&records, &collector, &mut request);
    let compressed = compress_otlp_batch(&request, 1).expect("zstd compress");
    let decompressed = zstd::decode_all(compressed.as_slice()).expect("zstd decompress");
    assert_eq!(decompressed, request);
    // Ensure the raw protobuf bytes carry the event name and body without any secret.
    let raw_str = String::from_utf8_lossy(&request);
    assert!(raw_str.contains("IF-MIB::linkDown"));
    assert!(raw_str.contains("serviceradar.column.source_ip"));
    assert!(raw_str.contains("192.0.2.50"));
}

#[test]
fn v1_enterprise_trap_falls_back_to_longest_prefix_and_omits_redundant_body_prefix() {
    let (shipped, shipped_digest) = build_catalog(vec![
        Definition::new(
            vec![1, 3, 6, 1, 4, 1, 59999, 1],
            "synthEnterpriseTrapRoot",
            "SYNTH-ENTERPRISE-MIB",
            "vendor",
            Kind::Notification,
        )
        .with_severity(Some(Severity::High)),
        // Shorter than 7 arcs; must NOT match as a trap name fallback.
        Definition::new(
            vec![1, 3, 6, 1, 4, 1],
            "enterprises",
            "SNMPv2-SMI",
            "standard",
            Kind::Scalar,
        ),
    ]);
    let catalog = LayeredCatalog::with_digests(Some((shipped, shipped_digest)), None);

    // 1.3.6.1.4.1.59999.1.0.42 matches 1.3.6.1.4.1.59999.1 (8 arcs >= 7).
    let matched_dgram = trap_v1(&[0x2b, 6, 1, 4, 1, 0x83, 0xd4, 0x5f, 1], 6, &[42], &[]);
    let matched_trap = Trap::decode(&matched_dgram).unwrap();
    let matched = translate_trap(
        &matched_trap,
        "192.0.2.60:162".parse().unwrap(),
        matched_dgram.len(),
        &catalog,
    );
    assert!(matched.trap.resolved);
    assert_eq!(
        matched.event_name,
        "SYNTH-ENTERPRISE-MIB::synthEnterpriseTrapRoot"
    );
    assert_eq!(matched.severity, Severity::High);
    assert_eq!(matched.body, "synthEnterpriseTrapRoot from 192.0.2.60");
    assert!(!matched.body.starts_with("SNMP trap "));

    // 1.3.6.1.4.1.58888.9.0.7 only matches 1.3.6.1.4.1 (6 arcs < 7), so stays unresolved.
    let short_dgram = trap_v1(&[0x2b, 6, 1, 4, 1, 0x83, 0xcc, 0x08, 9], 6, &[7], &[]);
    let short_trap = Trap::decode(&short_dgram).unwrap();
    let unresolved = translate_trap(
        &short_trap,
        "192.0.2.61:162".parse().unwrap(),
        short_dgram.len(),
        &catalog,
    );
    assert!(!unresolved.trap.resolved);
    assert_eq!(unresolved.event_name, "1.3.6.1.4.1.58888.9.0.7");
    assert_eq!(unresolved.body, "1.3.6.1.4.1.58888.9.0.7 from 192.0.2.61");
    assert!(!unresolved.body.starts_with("SNMP trap "));
}
