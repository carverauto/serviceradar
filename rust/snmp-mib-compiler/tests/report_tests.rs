use crate::fixtures::{Collection, TANK_MIB, enterprise, line_of, module_text, scalar};
use serde_json::json;

#[test]
fn a_missing_module_and_a_missing_symbol_are_reported_where_they_are_imported() {
    let text = format!(
        "ACME-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS OBJECT-TYPE, Integer32, enterprises FROM SNMPv2-SMI\n\
         lost FROM ABSENT-MIB\n\
         nothing FROM ACME-TANK-MIB;\n{}\nEND\n",
        scalar("found", "enterprises 99998 1")
    );
    let compiled = Collection::new()
        .pack(
            "acme",
            "vendor",
            &[("a.mib", &text), ("tank.mib", TANK_MIB)],
        )
        .compile();

    let missing: Vec<_> = compiled
        .findings("missing_import")
        .iter()
        .map(|(file, line, _, reason)| {
            let module = ["ABSENT-MIB", "nothing"]
                .into_iter()
                .find(|name| reason.contains(name));
            (*file, *line, module)
        })
        .collect();
    assert_eq!(
        missing,
        [
            ("acme/a.mib", 3, Some("ABSENT-MIB")),
            ("acme/a.mib", 4, Some("nothing")),
        ]
    );
    assert_eq!(compiled.name(&enterprise(&[99998, 1])), "ACME-MIB::found");
}

#[test]
fn every_object_without_an_oid_is_reported_with_its_line() {
    let body = [
        scalar("orphan", "absent 1"),
        scalar("child", "orphan 2"),
        scalar("placed", "enterprises 99999 1"),
    ];
    let text = module_text("ACME-MIB", &body.concat());
    let compiled = Collection::single(&text).compile();

    let objects = compiled.findings("unresolved_object");
    let places: Vec<_> = objects
        .iter()
        .map(|(_, line, name, _)| (*name, *line))
        .collect();
    assert_eq!(
        places,
        [
            ("orphan", line_of(&text, "orphan OBJECT-TYPE")),
            ("child", line_of(&text, "child OBJECT-TYPE")),
        ]
    );
    assert!(objects[0].3.contains("absent"), "{}", objects[0].3);
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::placed");
}

#[test]
fn a_type_that_does_not_exist_is_reported_and_the_object_keeps_its_name() {
    let body = scalar("level", "enterprises 99999 1").replace("Integer32", "AbsentType");
    let text = module_text("ACME-MIB", &body);
    let compiled = Collection::single(&text).compile();

    let [(_, line, _, reason)] = compiled.findings("unresolved_reference")[..] else {
        panic!("expected one finding");
    };
    assert_eq!(line, line_of(&text, "SYNTAX AbsentType"));
    assert!(reason.contains("AbsentType"), "{reason}");
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::level");
}

/// The resolver reads only the first 128 KiB of a text to see whether it is a module, so
/// a module that starts later in its file must reach it as a text of its own.
#[test]
fn a_module_after_a_large_module_in_one_file_is_read_and_reported_at_its_lines() {
    let comment = format!("-- {}\n", "x".repeat(96)).repeat(1_500);
    let large = module_text(
        "ACME-LARGE-MIB",
        &format!("{comment}{}", scalar("large", "enterprises 99999 1")),
    );
    assert!(large.len() > 128 * 1024);
    let small = module_text(
        "ACME-SMALL-MIB",
        &format!(
            "{}{}",
            scalar("small", "enterprises 99999 2"),
            scalar("odd", "enterprises 99999 3").replace("Integer32", "AbsentType")
        ),
    );
    let text = format!("{large}{small}");
    let compiled = Collection::single(&text).compile();

    assert_eq!(
        compiled.name(&enterprise(&[99999, 1])),
        "ACME-LARGE-MIB::large"
    );
    assert_eq!(
        compiled.name(&enterprise(&[99999, 2])),
        "ACME-SMALL-MIB::small"
    );
    assert_eq!(
        compiled.name(&enterprise(&[99999, 3])),
        "ACME-SMALL-MIB::odd"
    );
    let reported = compiled.findings("unresolved_reference");
    let lines: Vec<u64> = reported.iter().map(|(_, line, _, _)| *line).collect();
    assert_eq!(lines, [line_of(&text, "SYNTAX AbsentType")], "{reported:?}");
}

/// Each definition gets the message about its own OID.
#[test]
fn two_definitions_without_an_oid_on_one_line_keep_their_own_reasons() {
    let body = "a OBJECT IDENTIFIER ::= { missingA 1 } b OBJECT IDENTIFIER ::= { missingB 2 }";
    let text = module_text("ACME-MIB", body);
    let compiled = Collection::single(&text).compile();

    let objects = compiled.findings("unresolved_object");
    let reasons: Vec<(&str, bool)> = objects
        .iter()
        .map(|(_, _, name, reason)| {
            (
                *name,
                reason.contains(&format!("missing{}", name.to_uppercase())),
            )
        })
        .collect();
    assert_eq!(reasons, [("a", true), ("b", true)], "{objects:?}");
}

/// `x(99999)` inside another OID names a step, but does not give `x` its own OID.
#[test]
fn a_label_does_not_hide_a_definition_without_an_oid() {
    let body = "x OBJECT IDENTIFIER ::= { missing 1 }\n\
        y OBJECT IDENTIFIER ::= { enterprises x(99999) 2 }";
    let text = module_text("ACME-MIB", body);
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 2])), "ACME-MIB::y");
    let objects = compiled.findings("unresolved_object");
    let names: Vec<(u64, &str)> = objects
        .iter()
        .map(|(_, line, name, _)| (*line, *name))
        .collect();
    assert_eq!(names, [(line_of(&text, "missing"), "x")], "{objects:?}");
}

#[test]
fn only_the_last_definition_of_a_name_is_reported_without_an_oid() {
    let body = "x OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        x OBJECT IDENTIFIER ::= { missing 1 }";
    let text = module_text("ACME-MIB", body);
    let compiled = Collection::single(&text).compile();

    let objects = compiled.findings("unresolved_object");
    let names: Vec<(u64, &str)> = objects
        .iter()
        .map(|(_, line, name, _)| (*line, *name))
        .collect();
    assert_eq!(names, [(line_of(&text, "missing"), "x")], "{objects:?}");
    let repeated = compiled.findings("duplicate_name");
    assert_eq!(repeated.len(), 1, "{repeated:?}");
    assert_eq!(repeated[0].2, "x");
}

#[test]
fn a_name_that_is_defined_twice_is_reported_and_has_the_last_oid() {
    let body = [
        scalar("level", "enterprises 99999 1"),
        scalar("level", "enterprises 99999 2"),
    ];
    let text = module_text("ACME-MIB", &body.concat());
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 2])), "ACME-MIB::level");
    assert_eq!(
        compiled.findings("duplicate_name"),
        [(
            "acme/module.mib",
            9,
            "level",
            "defined 2 times, first in line 3; only the last one with an OID that can be read and SMIv1 traps get an OID"
        )]
    );
}

#[test]
fn every_file_that_adds_nothing_is_reported_with_the_reason() {
    let types = module_text("TYPES-MIB", "Level ::= INTEGER (1..5)");
    let compiled = Collection::new()
        .pack(
            "acme",
            "vendor",
            &[
                ("binary.mib", "ACME-MIB DEFINITIONS ::= BEGIN \0 END"),
                ("empty.mib", " \n"),
                ("none.mib", "NONE-MIB DEFINITIONS ::= BEGIN\nEND\n"),
                ("readme.txt", "These are the modules of Acme."),
                ("tank.mib", TANK_MIB),
                ("types.mib", &types),
            ],
        )
        .compile();

    let findings = compiled.findings("nothing_loaded");
    let reasons: Vec<_> = findings
        .iter()
        .map(|(file, _, _, reason)| (*file, *reason))
        .collect();
    let [binary, empty, none, readme, .., types] = reasons[..] else {
        panic!("{reasons:?}");
    };
    assert_eq!(binary, ("acme/binary.mib", "the file is not text"));
    assert_eq!(empty, ("acme/empty.mib", "the file is empty"));
    assert_eq!(
        none,
        (
            "acme/none.mib",
            "the module has no definition that can be read"
        )
    );
    assert_eq!(readme.0, "acme/readme.txt");
    assert_eq!(types, ("acme/types.mib", "the module defines only types"));
    assert!(!reasons.iter().any(|(file, _)| *file == "acme/tank.mib"));
}

#[test]
fn a_file_with_another_module_than_listed_is_reported() {
    let compiled = Collection::single(TANK_MIB)
        .with(
            "files",
            json!([{"path": "acme/module.mib", "module": "PUMP-MIB"}]),
        )
        .compile();

    assert_eq!(
        compiled.findings("module_mismatch"),
        [(
            "acme/module.mib",
            1,
            "",
            "the manifest lists module \"PUMP-MIB\" for this file"
        )]
    );
}

#[test]
fn a_severity_without_a_notification_is_reported() {
    let compiled = Collection::single(TANK_MIB)
        .list(
            "severities",
            json!([{"module": "ACME-TANK-MIB", "notification": "tankLwo", "severity": "high"}]),
        )
        .compile();

    assert_eq!(
        compiled.findings("unused_severity"),
        [("", 0, "tankLwo", "no module defines this notification")]
    );
}

/// `tankLevel` is an object, not a notification.
#[test]
fn a_severity_for_an_object_is_reported_and_not_used() {
    let compiled = Collection::single(TANK_MIB)
        .list(
            "severities",
            json!([{"module": "ACME-TANK-MIB", "notification": "tankLevel", "severity": "high"}]),
        )
        .compile();

    assert_eq!(
        compiled.findings("unused_severity"),
        [("", 0, "tankLevel", "no module defines this notification")]
    );
    let level = compiled
        .catalog
        .get(&enterprise(&[99999, 2, 1, 1, 2]))
        .unwrap();
    assert_eq!((level.name(), level.severity()), ("tankLevel", None));
}

/// An old module name stands for the new one symbol by symbol, also next to a module that
/// has the old name and only a part of the symbols.
#[test]
fn a_missing_symbol_of_an_old_module_name_is_reported_and_the_others_are_used() {
    let text = "ACME-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS enterprises, absent FROM SNMPv2-SMI-v1\n\
        local, sysDescr, lost FROM RFC-1213;\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        tank OBJECT IDENTIFIER ::= { local 1 }\n\
        below OBJECT IDENTIFIER ::= { sysDescr 99999 }\nEND\n";
    let old = module_text(
        "RFC-1213",
        "local OBJECT IDENTIFIER ::= { enterprises 99998 }",
    );
    let new = "RFC1213-MIB DEFINITIONS ::= BEGIN\nIMPORTS mgmt FROM RFC1155-SMI;\n\
        sysDescr OBJECT IDENTIFIER ::= { mgmt 1 1 1 }\nEND\n";
    let files = [("a.mib", text), ("old.mib", &old), ("new.mib", new)];
    let compiled = Collection::new().pack("acme", "vendor", &files).compile();

    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::acme");
    assert_eq!(compiled.name(&enterprise(&[99998, 1])), "ACME-MIB::tank");
    let below = [1, 3, 6, 1, 2, 1, 1, 1, 99999];
    assert_eq!(compiled.name(&below), "ACME-MIB::below");
    let missing = compiled.findings("missing_import");
    let lines: Vec<u64> = missing.iter().map(|finding| finding.1).collect();
    assert_eq!(lines, [2, 3]);
    for (finding, symbol) in missing.iter().zip(["absent", "lost"]) {
        assert!(finding.3.contains(symbol), "{finding:?}");
    }
}

/// The resolver itself skips an import of macros only.
#[test]
fn an_import_of_macros_from_a_module_that_no_pack_has_is_reported() {
    let text = "ACME-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS enterprises FROM SNMPv2-SMI\n\
        OBJECT-TYPE FROM ABSENT-MIB;\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\nEND\n";
    let compiled = Collection::single(text).compile();

    assert_eq!(
        compiled.findings("missing_import"),
        [(
            "acme/module.mib",
            3,
            "ABSENT-MIB",
            "no pack has the module ABSENT-MIB"
        )]
    );
}

/// The row has its own OID, so only the reference is missing.
#[test]
fn a_row_that_augments_an_unknown_row_keeps_its_oid() {
    let table = |name: &str, syntax: &str, oid: &str, rest: &str| {
        format!(
            "{name} OBJECT-TYPE SYNTAX {syntax} MAX-ACCESS not-accessible STATUS current \
             DESCRIPTION \"x\" {rest} ::= {{ {oid} }}\n"
        )
    };
    let body = [
        table(
            "tankTable",
            "SEQUENCE OF TankEntry",
            "enterprises 99999",
            "",
        ),
        table(
            "tankEntry",
            "TankEntry",
            "tankTable 1",
            "AUGMENTS { missingEntry }",
        ),
        "TankEntry ::= SEQUENCE { tankLevel Integer32 }\n".to_string(),
        scalar("tankLevel", "tankEntry 1"),
    ];
    let compiled = Collection::single(&module_text("ACME-MIB", &body.concat())).compile();
    assert_eq!(
        compiled.name(&enterprise(&[99999, 1])),
        "ACME-MIB::tankEntry"
    );
    assert_eq!(compiled.findings("unresolved_object"), []);
    let findings = compiled.findings("unresolved_reference");
    let reasons: Vec<&str> = findings.iter().map(|finding| finding.3).collect();
    let expected = "unresolved AUGMENTS: \"tankEntry\" references unknown row \"missingEntry\"";
    assert_eq!(reasons, [expected]);
}

/// The notification imports nothing, so its object is found by name in another module.
#[test]
fn an_object_of_a_notification_is_the_only_object_with_its_name() {
    let notification = module_text(
        "ACME-MIB",
        "up NOTIFICATION-TYPE OBJECTS { level } STATUS current DESCRIPTION \"x\"\n\
         ::= { enterprises 99992 0 1 }\n",
    );
    let object = module_text("LEVEL-MIB", &scalar("level", "enterprises 99991 1"));
    for (other, found) in [
        (
            "q OBJECT IDENTIFIER ::= { enterprises 99990 level(3) 1 }\n".to_string(),
            true,
        ),
        (
            "level TRAP-TYPE ENTERPRISE enterprises DESCRIPTION \"x\" ::= 3\n".to_string(),
            true,
        ),
        (scalar("level", "enterprises 99990 1"), false),
        (scalar("level", "missing 1"), false),
        (
            "level OBJECT IDENTIFIER ::= { enterprises 99990 1 }\n".to_string()
                + &scalar("pressure", "enterprises 99990 1"),
            true,
        ),
    ] {
        let files = [
            ("a.mib", module_text("AAA-MIB", &other)),
            ("level.mib", object.clone()),
            ("acme.mib", notification.clone()),
        ];
        let files = files.each_ref().map(|(name, text)| (*name, text.as_str()));
        let compiled = Collection::new().pack("acme", "vendor", &files).compile();
        let entry = compiled.catalog.get(&enterprise(&[99992, 0, 1])).unwrap();
        let objects: Vec<&str> = entry.objects().map(|object| object.name()).collect();
        let findings = compiled.findings("unresolved_reference");
        let expected: (&[&str], _) = if found { (&["level"], 0) } else { (&[], 1) };
        assert_eq!((&objects[..], findings.len()), expected, "{other}");
    }
}

/// Modules declare objects of other modules again as identifiers. That is the object with the
/// same name and OID, and no other one.
#[test]
fn an_identifier_stands_for_the_object_with_its_name_and_oid() {
    let identifier = "level OBJECT IDENTIFIER ::= { enterprises 99990 1 }\n";
    let up = "up NOTIFICATION-TYPE OBJECTS { level } STATUS current DESCRIPTION \"x\"\n\
         ::= { enterprises 99992 0 1 }\n";
    let trap = "up TRAP-TYPE ENTERPRISE tank VARIABLES { level } DESCRIPTION \"x\" ::= 1\n\
         tank OBJECT IDENTIFIER ::= { enterprises 99992 }\n";
    let header = "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS enterprises FROM SNMPv2-SMI";
    let level = module_text("LEVEL-MIB", identifier);
    // The first object at an OID is the one that the resolver prefers.
    let another = module_text("AAA-MIB", &scalar("pressure", "enterprises 99990 1"));
    for (object, oid, found) in [("level", 1, 1), ("level", 2, 0), ("pressure", 1, 0)] {
        let other = scalar(object, &format!("enterprises 99990 {oid}"));
        let other = module_text("OTHER-MIB", &other);
        for notification in [up, trap] {
            for acme in [
                format!("{header};\n{identifier}{notification}END\n"),
                format!("{header} level FROM LEVEL-MIB;\n{notification}END\n"),
                format!("{header} {object} FROM OTHER-MIB;\n{identifier}{notification}END\n"),
            ] {
                let files = [
                    ("another.mib", another.as_str()),
                    ("other.mib", &other),
                    ("level.mib", &level),
                    ("acme.mib", &acme),
                ];
                let compiled = Collection::new().pack("acme", "vendor", &files).compile();
                let entry = compiled.catalog.get(&enterprise(&[99992, 0, 1])).unwrap();
                assert_eq!(entry.objects().count(), found, "{object} {oid}: {acme}");
                let findings = compiled.findings("unresolved_reference");
                assert_eq!(findings.len(), 1 - found, "{object} {oid}: {acme}");
            }
        }
    }
}

/// The object that the module means has no OID, so an object elsewhere is not the one.
#[test]
fn an_object_without_an_oid_is_missing_from_its_notification() {
    let up = "up NOTIFICATION-TYPE OBJECTS { level } STATUS current DESCRIPTION \"x\"\n\
         ::= { enterprises 99992 0 1 }\n";
    let trap = "up TRAP-TYPE ENTERPRISE tank VARIABLES { level } DESCRIPTION \"x\" ::= 1\n\
         tank OBJECT IDENTIFIER ::= { enterprises 99992 }\n";
    let failed = scalar("level", "missing 1");
    let levels = [
        failed.as_str(),
        "level OBJECT IDENTIFIER ::= { missing 1 }\n",
        "level OBJECT IDENTIFIER ::= { enterprises 4294967296 }\n",
        "",
    ];
    for level in levels {
        for notification in [up, trap] {
            let import = format!(
                "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS enterprises FROM SNMPv2-SMI\n\
                 level FROM LEVEL-MIB;\n{notification}END\n"
            );
            let own = module_text("ACME-MIB", &format!("{level}{notification}"));
            let other = module_text("OTHER-MIB", &scalar("level", "enterprises 99990 1"));
            let imported = module_text("LEVEL-MIB", level);
            for (acme, own) in [(import, false), (own, true)] {
                if own && level.is_empty() {
                    continue;
                }
                let files = [
                    ("other.mib", other.as_str()),
                    ("level.mib", &imported),
                    ("acme.mib", &acme),
                ];
                let compiled = Collection::new().pack("acme", "vendor", &files).compile();
                let entry = compiled.catalog.get(&enterprise(&[99992, 0, 1])).unwrap();
                assert_eq!(entry.objects().count(), 0, "{acme}");
                let findings = compiled.findings("unresolved_reference");
                assert_eq!(findings.len(), 1, "{acme}");
            }
        }
    }
}

/// A definition with an OID that cannot be read is one of the definitions with its name, but
/// one that can be read gets the OID.
#[test]
fn a_repeated_name_is_reported_when_an_oid_cannot_be_read() {
    let good = "level OBJECT IDENTIFIER ::= { enterprises 99999 }\n";
    let bad = "level OBJECT IDENTIFIER ::= { enterprises 4294967296 }\n";
    for (first, second, name, unresolved) in [
        (good, bad, "ACME-MIB::level", 0),
        (bad, good, "ACME-MIB::level", 0),
        (bad, bad, "", 1),
    ] {
        let text = module_text("ACME-MIB", &format!("{first}{second}"));
        let compiled = Collection::single(&text).compile();
        assert_eq!(compiled.name(&enterprise(&[99999])), name, "{text}");
        assert_eq!(compiled.findings("duplicate_name").len(), 1, "{text}");
        let missing = compiled.findings("unresolved_object").len();
        assert_eq!(missing, unresolved, "{text}");
    }
}
