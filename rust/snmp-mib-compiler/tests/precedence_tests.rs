use crate::fixtures::{Collection, enterprise, line_of, module_text, scalar, scalar_module};
use serde_json::json;
use snmp_mib::{Kind, Severity};

/// The operator and standard packs come after a vendor pack here, so their class decides
/// and not the manifest.
#[test]
fn a_name_is_chosen_by_operator_standard_owner_and_manifest_order() {
    let packs = [
        ("owner", "vendor"),
        ("standard", "standard"),
        ("operator", "operator"),
        ("first", "vendor"),
        ("second", "vendor"),
    ];
    let winner = |without: &[&str]| {
        let mut collection = Collection::new();
        for (pack, class) in packs.iter().filter(|(pack, _)| !without.contains(pack)) {
            let module = format!("{}-MIB", pack.to_uppercase());
            let text = scalar_module(&module, &format!("{pack}Name"), 99999);
            collection = collection.pack(pack, class, &[("a.mib", &text)]);
            if *pack == "owner" {
                collection = collection.with("enterprises", json!([99999]));
            }
        }
        let compiled = collection.compile();
        let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
        entry.name().to_string()
    };

    assert_eq!(winner(&[]), "operatorName");
    assert_eq!(winner(&["operator"]), "standardName");
    assert_eq!(winner(&["operator", "standard"]), "ownerName");
    assert_eq!(winner(&["operator", "standard", "owner"]), "firstName");
}

#[test]
fn the_owner_of_an_enterprise_number_wins_against_an_earlier_pack() {
    let compiled = Collection::new()
        .pack(
            "early",
            "vendor",
            &[("a.mib", &scalar_module("EARLY-MIB", "early", 99999))],
        )
        .pack(
            "owner",
            "vendor",
            &[("a.mib", &scalar_module("OWNER-MIB", "owner", 99999))],
        )
        .with("enterprises", json!([99999]))
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "OWNER-MIB::owner");
    assert_eq!(
        compiled.findings("name_conflict"),
        [(
            "early/a.mib",
            3,
            "early",
            "1.3.6.1.4.1.99999.1 is named OWNER-MIB::owner by pack owner, file owner/a.mib, line 3"
        )]
    );
}

/// A module with a revision, whose identity is `{ enterprises 99998 number }`.
fn dated(module: &str, date: &str, number: u32, body: &str) -> String {
    format!(
        "{module} DEFINITIONS ::= BEGIN\n\
         IMPORTS MODULE-IDENTITY, OBJECT-TYPE, Integer32, enterprises FROM SNMPv2-SMI;\n\
         mib{number} MODULE-IDENTITY LAST-UPDATED \"{date}\" ORGANIZATION \"x\"\n\
         CONTACT-INFO \"x\" DESCRIPTION \"x\" ::= {{ enterprises 99998 {number} }}\n{body}\nEND\n"
    )
}

#[test]
fn the_newest_revision_wins_inside_a_pack() {
    let object = |name: &str| scalar(name, "enterprises 99999 1");
    let older = dated("AAA-MIB", "202501010000Z", 1, &object("older"));
    let newer = dated("ZZZ-MIB", "202601010000Z", 2, &object("newer"));
    let compiled = Collection::new()
        .pack("acme", "vendor", &[("a.mib", &older), ("z.mib", &newer)])
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ZZZ-MIB::newer");
}

#[test]
fn an_object_wins_against_a_plain_name_of_the_same_module() {
    let body = format!(
        "aPlain OBJECT IDENTIFIER ::= {{ enterprises 99999 1 }}\n{}",
        scalar("tankLevel", "enterprises 99999 1")
    );
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();

    let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
    assert_eq!((entry.name(), entry.kind()), ("tankLevel", Kind::Scalar));
}

#[test]
fn a_newer_plain_name_keeps_what_an_older_module_of_the_pack_says() {
    let object = scalar("oldLevel", "enterprises 99999 1")
        .replace("MAX-ACCESS", "UNITS \"litres\" MAX-ACCESS");
    let plain = "newLevel OBJECT IDENTIFIER ::= { enterprises 99999 1 }";
    let older = dated("AAA-MIB", "202501010000Z", 1, &object);
    let newer = dated("ZZZ-MIB", "202601010000Z", 2, plain);
    let compiled = Collection::new()
        .pack("acme", "vendor", &[("a.mib", &older), ("z.mib", &newer)])
        .compile();

    let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
    assert_eq!((entry.module(), entry.name()), ("ZZZ-MIB", "newLevel"));
    assert_eq!(
        (entry.kind(), entry.units()),
        (Kind::Scalar, Some("litres"))
    );
    let detail = compiled.detail();
    let line = detail.iter().find(|line| line["name"] == "newLevel");
    assert_eq!(line.unwrap()["syntax"], "Integer32");
}

/// Two vendors can use one OID for different things.
#[test]
fn a_plain_name_takes_nothing_from_another_pack() {
    let plain = module_text(
        "FIRST-MIB",
        "group OBJECT IDENTIFIER ::= { enterprises 99999 1 }",
    );
    let compiled = Collection::new()
        .pack("first", "vendor", &[("a.mib", &plain)])
        .pack(
            "second",
            "vendor",
            &[("a.mib", &scalar_module("SECOND-MIB", "level", 99999))],
        )
        .compile();

    let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
    assert_eq!((entry.name(), entry.kind()), ("group", Kind::Node));
}

/// `{ enterprises pumps(99999) 7 }` in an operator module must not rename the enterprise.
#[test]
fn a_label_inside_an_oid_does_not_win_against_a_definition() {
    let vendor = module_text(
        "ACME-MIB",
        "acme OBJECT IDENTIFIER ::= { enterprises 99999 }",
    );
    let upload = module_text("UPLOAD-MIB", &scalar("mine", "enterprises pumps(99999) 7"));
    let compiled = Collection::new()
        .pack("upload", "operator", &[("a.mib", &upload)])
        .pack("acme", "vendor", &[("a.mib", &vendor)])
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::acme");
    assert_eq!(compiled.name(&enterprise(&[99999, 7])), "UPLOAD-MIB::mine");
}

/// The label is reported at its own line, not at the line of the module.
#[test]
fn a_label_that_loses_is_reported_at_its_line() {
    let vendor = module_text(
        "ACME-MIB",
        "acme OBJECT IDENTIFIER ::= { enterprises 99999 }",
    );
    let upload = module_text(
        "UPLOAD-MIB",
        &format!(
            "{}{}",
            scalar("first", "enterprises 99998 1"),
            scalar("mine", "enterprises pumps(99999) 7")
        ),
    );
    let compiled = Collection::new()
        .pack("upload", "operator", &[("a.mib", &upload)])
        .pack("acme", "vendor", &[("a.mib", &vendor)])
        .compile();

    let conflicts = compiled.findings("name_conflict");
    let lost: Vec<(u64, &str)> = conflicts
        .iter()
        .map(|(_, line, name, _)| (*line, *name))
        .collect();
    assert_eq!(
        lost,
        [(line_of(&upload, "pumps(99999)"), "pumps")],
        "{conflicts:?}"
    );
}

/// `pumps(99998)` below a missing parent creates no node, so the label of 99999 is the
/// one in the second definition.
#[test]
fn a_label_with_another_number_does_not_give_the_line() {
    let vendor = module_text(
        "ACME-MIB",
        "acme OBJECT IDENTIFIER ::= { enterprises 99999 }",
    );
    let upload = module_text(
        "UPLOAD-MIB",
        &format!(
            "{}{}",
            scalar("lost", "missingParent pumps(99998) 1"),
            scalar("mine", "enterprises pumps(99999) 7")
        ),
    );
    let compiled = Collection::new()
        .pack("upload", "operator", &[("a.mib", &upload)])
        .pack("acme", "vendor", &[("a.mib", &vendor)])
        .compile();

    let conflicts = compiled.findings("name_conflict");
    let lost: Vec<(u64, &str)> = conflicts
        .iter()
        .map(|(_, line, name, _)| (*line, *name))
        .collect();
    assert_eq!(
        lost,
        [(line_of(&upload, "pumps(99999)"), "pumps")],
        "{conflicts:?}"
    );
}

/// The definition is then in the catalog of the shipped pack, which readers ask second.
#[test]
fn a_label_inside_an_oid_is_left_out_next_to_an_import_only_pack() {
    let vendor = module_text(
        "ACME-MIB",
        "acme OBJECT IDENTIFIER ::= { enterprises 99999 }",
    );
    let upload = module_text("UPLOAD-MIB", &scalar("mine", "enterprises pumps(99999) 7"));
    let compiled = Collection::new()
        .pack("upload", "operator", &[("a.mib", &upload)])
        .pack("acme", "vendor", &[("a.mib", &vendor)])
        .with("import_only", json!(true))
        .with(
            "files",
            json!([{"path": "acme/a.mib", "module": "ACME-MIB"}]),
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999])), "");
    assert_eq!(compiled.name(&enterprise(&[99999, 7])), "UPLOAD-MIB::mine");
}

/// Two vendors can use one OID for different notifications.
#[test]
fn a_severity_of_a_losing_notification_of_another_pack_is_not_used() {
    let notification = |module: &str, name: &str| {
        format!(
            "{module} DEFINITIONS ::= BEGIN\n\
             IMPORTS NOTIFICATION-TYPE, enterprises FROM SNMPv2-SMI;\n\
             {name} NOTIFICATION-TYPE STATUS current DESCRIPTION \"x\"\n\
             ::= {{ enterprises 99999 0 1 }}\nEND\n"
        )
    };
    let compiled = Collection::new()
        .pack(
            "first",
            "vendor",
            &[("a.mib", &notification("FIRST-MIB", "low"))],
        )
        .pack(
            "second",
            "vendor",
            &[("a.mib", &notification("SECOND-MIB", "tankLow"))],
        )
        .list(
            "severities",
            json!([{"module": "SECOND-MIB", "notification": "tankLow", "severity": "critical"}]),
        )
        .compile();

    let entry = compiled.catalog.get(&enterprise(&[99999, 0, 1])).unwrap();
    assert_eq!((entry.name(), entry.severity()), ("low", None));
    assert!(compiled.findings("unused_severity").is_empty());
}

/// The notification gives the kind of the entry, so it gives the severity too.
#[test]
fn a_newer_plain_name_keeps_the_severity_of_the_notification_of_its_pack() {
    let notification = "tankLow NOTIFICATION-TYPE STATUS current DESCRIPTION \"x\"\n\
        ::= { enterprises 99999 0 1 }";
    let older = dated("AAA-MIB", "202501010000Z", 1, notification)
        .replace("OBJECT-TYPE,", "NOTIFICATION-TYPE,");
    let plain = "newLow OBJECT IDENTIFIER ::= { enterprises 99999 0 1 }";
    let newer = dated("ZZZ-MIB", "202601010000Z", 2, plain);
    let compiled = Collection::new()
        .pack("acme", "vendor", &[("a.mib", &older), ("z.mib", &newer)])
        .list(
            "severities",
            json!([{"module": "AAA-MIB", "notification": "tankLow", "severity": "critical"}]),
        )
        .compile();

    let entry = compiled.catalog.get(&enterprise(&[99999, 0, 1])).unwrap();
    assert_eq!(
        (entry.name(), entry.kind(), entry.severity()),
        ("newLow", Kind::Notification, Some(Severity::Critical))
    );
}
