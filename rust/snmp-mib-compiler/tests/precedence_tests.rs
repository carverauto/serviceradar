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

/// Modules of one pack share a tree that keeps one name for each OID.
#[test]
fn labels_of_one_pack_compete_and_every_losing_one_is_reported() {
    let module = |name: &str, date: &str, number: u32, label: &str| {
        let object = scalar(label, &format!("enterprises {label}Label(99999) {number}"));
        dated(name, date, number, &object)
    };
    let oldest = module("AAA-MIB", "202401010000Z", 1, "oldest");
    let newest = module("MMM-MIB", "202601010000Z", 2, "newest");
    let older = module("ZZZ-MIB", "202501010000Z", 3, "older");
    let files = [("a.mib", &*oldest), ("m.mib", &*newest), ("z.mib", &*older)];
    let compiled = Collection::new().pack("acme", "vendor", &files).compile();

    assert_eq!(compiled.name(&enterprise(&[99999])), "MMM-MIB::newestLabel");
    let reason = format!(
        "1.3.6.1.4.1.99999 is named MMM-MIB::newestLabel by pack acme, file acme/m.mib, line {}",
        line_of(&newest, "newestLabel(99999)")
    );
    let line = |text: &str, label: &str| line_of(text, &format!("{label}(99999)"));
    assert_eq!(
        compiled.findings("name_conflict"),
        [
            (
                "acme/a.mib",
                line(&oldest, "oldestLabel"),
                "oldestLabel",
                &*reason
            ),
            (
                "acme/z.mib",
                line(&older, "olderLabel"),
                "olderLabel",
                &*reason
            ),
        ]
    );
}

/// A definition wins against a newer label, also when the label is the last step of
/// another definition.
#[test]
fn a_label_that_loses_to_a_definition_of_its_pack_is_reported() {
    let definition = "acme OBJECT IDENTIFIER ::= { enterprises 99999 }";
    let definition = dated("AAA-MIB", "202501010000Z", 1, definition);
    let step = scalar("level", "enterprises stepLabel(99999) 7");
    let step = dated("MMM-MIB", "202601010000Z", 2, &step);
    let last = "tanks OBJECT IDENTIFIER ::= { enterprises lastLabel(99999) }";
    let last = dated("ZZZ-MIB", "202401010000Z", 3, last);
    let files = [
        ("a.mib", &*definition),
        ("m.mib", &*step),
        ("z.mib", &*last),
    ];
    let compiled = Collection::new().pack("acme", "vendor", &files).compile();

    assert_eq!(compiled.name(&enterprise(&[99999])), "AAA-MIB::acme");
    let conflicts = compiled.findings("name_conflict");
    let lost: Vec<(&str, u64, &str)> = conflicts
        .iter()
        .map(|(file, line, name, _)| (*file, *line, *name))
        .collect();
    assert_eq!(
        lost,
        [
            ("acme/m.mib", line_of(&step, "stepLabel"), "stepLabel"),
            ("acme/z.mib", line_of(&last, "lastLabel"), "lastLabel"),
            ("acme/z.mib", line_of(&last, "lastLabel"), "tanks"),
        ]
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
