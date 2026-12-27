use crate::fixtures::{Collection, TANK_MIB, enterprise};
use serde_json::json;
use snmp_mib::{Kind, Severity};

#[test]
fn a_module_becomes_names_labels_hints_units_and_notification_objects() {
    let compiled = Collection::single(TANK_MIB)
        .list(
            "severities",
            json!([{"module": "ACME-TANK-MIB", "notification": "tankLow", "severity": "high"}]),
        )
        .compile();
    let get = |rest: &[u32]| compiled.catalog.get(&enterprise(rest)).unwrap();

    let level = get(&[99999, 2, 1, 1, 2]);
    assert_eq!(
        (level.name(), level.module(), level.pack(), level.kind()),
        ("tankLevel", "ACME-TANK-MIB", "acme", Kind::Column)
    );
    // Both come through the textual convention.
    assert_eq!(level.display_hint(), Some("d-1"));
    let state = get(&[99999, 2, 1, 1, 3]).enumeration().unwrap();
    assert_eq!((state.is_bits(), state.label(2)), (false, Some("leaking")));

    assert_eq!(level.units(), Some("litres"));
    let flags = get(&[99999, 2, 1, 1, 4]).enumeration().unwrap();
    assert_eq!((flags.is_bits(), flags.label(1)), (true, Some("covered")));
    assert_eq!(get(&[99999, 2, 1]).kind(), Kind::Table);
    assert_eq!(get(&[99999, 2, 1, 1]).kind(), Kind::Row);

    let low = get(&[99999, 2, 0, 1]);
    assert_eq!((low.name(), low.kind()), ("tankLow", Kind::Notification));
    assert_eq!(low.severity(), Some(Severity::High));
    let objects: Vec<_> = low
        .objects()
        .map(|object| (object.name(), object.oid().collect::<Vec<_>>()))
        .collect();
    assert_eq!(
        objects,
        [
            ("tankLevel", enterprise(&[99999, 2, 1, 1, 2])),
            ("tankState", enterprise(&[99999, 2, 1, 1, 3])),
        ]
    );
}

#[test]
fn module_identities_and_labels_inside_an_oid_are_plain_nodes() {
    let compiled = Collection::single(TANK_MIB).compile();

    let identity = compiled.catalog.get(&enterprise(&[99999, 2])).unwrap();
    assert_eq!(
        (identity.name(), identity.kind()),
        ("acmeTankMib", Kind::Node)
    );
    // Only written as `acme(99999)` inside the OID of the identity.
    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-TANK-MIB::acme");
}

#[test]
fn a_version_1_trap_gets_the_oid_that_a_converted_trap_has() {
    let text = "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS enterprises FROM RFC1155-SMI TRAP-TYPE FROM RFC-1215;\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        acmeRestart TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= 12\nEND\n";
    let compiled = Collection::single(text).compile();

    let trap = compiled.catalog.get(&enterprise(&[99999, 0, 12])).unwrap();
    assert_eq!(
        (trap.name(), trap.kind()),
        ("acmeRestart", Kind::Notification)
    );
}

/// With the enterprise `snmp` the number is that of a generic trap, which a received trap
/// carries as an OID below snmpTraps.
#[test]
fn a_generic_version_1_trap_gets_the_oid_of_the_generic_trap() {
    let trap = |name: &str, enterprise: &str, number: u32| {
        format!("{name} TRAP-TYPE ENTERPRISE {enterprise} DESCRIPTION \"x\" ::= {number}\n")
    };
    let text = format!(
        "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS mgmt, internet FROM RFC1155-SMI TRAP-TYPE FROM RFC-1215;\n\
         snmp OBJECT IDENTIFIER ::= {{ mgmt 1 11 }}\n\
         snmpTraps OBJECT IDENTIFIER ::= {{ internet 6 3 1 1 5 }}\n{}{}{}{}{}{}END\n",
        trap("firstGeneric", "snmp", 0),
        trap("secondGeneric", "snmpTraps", 1),
        trap("lastGeneric", "snmp", 5),
        trap("specific", "snmp", 6),
        trap("firstOther", "snmpTraps", 6),
        trap("lastOther", "snmpTraps", u32::MAX),
    );
    let compiled = Collection::single(&text).compile();

    let generic = |number| compiled.name(&[1, 3, 6, 1, 6, 3, 1, 1, 5, number]);
    assert_eq!(generic(1), "ACME-TRAP-MIB::firstGeneric");
    assert_eq!(generic(2), "ACME-TRAP-MIB::secondGeneric");
    assert_eq!(generic(6), "ACME-TRAP-MIB::lastGeneric");
    let specific = compiled.name(&[1, 3, 6, 1, 2, 1, 11, 0, 6]);
    assert_eq!(specific, "ACME-TRAP-MIB::specific");
    // Also below snmpTraps, any other number belongs to the enterprise.
    let other = |number| compiled.name(&[1, 3, 6, 1, 6, 3, 1, 1, 5, 0, number]);
    assert_eq!(other(6), "ACME-TRAP-MIB::firstOther");
    assert_eq!(other(u32::MAX), "ACME-TRAP-MIB::lastOther");
    assert_eq!(generic(7), "");
}

#[test]
fn a_registered_enterprise_has_a_name_only_where_no_module_gives_one() {
    let compiled = Collection::single(TANK_MIB)
        .list(
            "enterprise_numbers",
            json!({"99999": "Acme Tanks", "99998": "Example Pumps"}),
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-TANK-MIB::acme");
    let (entry, rest) = compiled
        .catalog
        .longest_prefix(&enterprise(&[99998, 4, 1]))
        .map(|(entry, rest)| (entry, rest.to_vec()))
        .unwrap();
    assert_eq!(
        (entry.name(), entry.kind(), rest),
        ("Example Pumps", Kind::Enterprise, vec![4, 1])
    );
}

#[test]
fn the_detail_file_describes_modules_and_the_tree() {
    let detail = Collection::single(TANK_MIB).compile().detail();

    let module = &detail[0];
    assert_eq!(module["type"], "module");
    assert_eq!(module["module"], "ACME-TANK-MIB");
    assert_eq!(module["file"], "acme/module.mib");
    assert_eq!(module["revision"], "202601020000Z");
    assert_eq!(module["imports"], json!(["SNMPv2-SMI", "SNMPv2-TC"]));

    let index = detail.iter().find(|line| line["name"] == "tankIndex");
    assert_eq!(
        index.unwrap(),
        &json!({
            "type": "oid",
            "oid": "1.3.6.1.4.1.99999.2.1.1.1",
            "parent": "1.3.6.1.4.1.99999.2.1.1",
            "name": "tankIndex",
            "module": "ACME-TANK-MIB",
            "pack": "acme",
            "kind": "column",
            "status": "current",
            "access": "not-accessible",
            "syntax": "Integer32 (1..10)",
            "description": "Number of the tank.",
        })
    );
    let entry = detail.iter().find(|line| line["name"] == "tankEntry");
    assert_eq!(entry.unwrap()["index"], json!(["tankIndex"]));
    // The number 0 between them has no name, so the parent is further up.
    let low = detail.iter().find(|line| line["name"] == "tankLow");
    assert_eq!(low.unwrap()["parent"], "1.3.6.1.4.1.99999.2");
}
