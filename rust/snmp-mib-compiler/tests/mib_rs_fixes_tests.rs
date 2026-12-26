//! One test for each fix in `third_party/rust_patches/mib-rs-0.10.0`. Each fails, or ends
//! the test process, with the published crate.

use crate::fixtures::{
    Collection, Compiled, TANK_MIB, enterprise, line_of, module_text, scalar, scalar_module,
};
use mib_rs::{Loader, source};
use snmp_mib::Kind;

#[test]
fn deep_type_nesting_is_a_parse_error() {
    // More levels than any stack holds.
    let depth = 200_000;
    let body = format!(
        "Deep ::= {}INTEGER{}\n{}",
        "CHOICE { a ".repeat(depth),
        " }".repeat(depth),
        scalar("after", "enterprises 99999 1")
    );
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();

    let errors = compiled.findings("parse_error");
    assert!(
        errors.iter().any(|(_, line, _, reason)| (*line, *reason)
            == (3, "type is nested more than 32 levels deep")),
        "{errors:?}"
    );
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::after");
}

#[test]
fn a_long_import_chain_loads() {
    let length = 5_000;
    let modules = (0..length).map(|number| {
        let next = number + 1;
        let text = format!(
            "M{number}-MIB DEFINITIONS ::= BEGIN IMPORTS x{next} FROM M{next}-MIB;\n\
             x{number} OBJECT IDENTIFIER ::= {{ enterprises {number} }}\nEND\n"
        );
        (format!("M{number}-MIB"), text.into_bytes())
    });
    let last = module_text(
        &format!("M{length}-MIB"),
        &format!("x{length} OBJECT IDENTIFIER ::= {{ enterprises 99999 }}"),
    );
    let modules = modules.chain([(format!("M{length}-MIB"), last.into_bytes())]);
    let mib = Loader::new()
        .source(source::memory_modules(modules))
        .modules(["M0-MIB"])
        .load()
        .unwrap();
    assert!(mib.module(&format!("M{length}-MIB")).is_some());
}

#[test]
fn a_long_chain_of_definitions_resolves() {
    let length = 100_000;
    // The parent comes last, so every definition waits for the next one.
    let chain: String = (0..length)
        .map(|number| format!("x{number} OBJECT IDENTIFIER ::= {{ x{} 1 }}\n", number + 1))
        .collect();
    let body = format!("{chain}x{length} OBJECT IDENTIFIER ::= {{ enterprises 99999 }}");
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();

    let last = format!("ACME-MIB::x{}", length - 1);
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), last);
}

/// Every level multiplies the ranges of the level below it.
#[test]
fn nested_range_lists_stay_small() {
    let ranges = vec!["0..100"; 2_000].join(" | ");
    let mut body = format!("Type0 ::= Integer32 ({ranges})\n");
    for number in 1..6 {
        body += &format!("Type{number} ::= Type{} ({ranges})\n", number - 1);
    }
    body += &scalar("level", "enterprises 99999 1").replace("Integer32", "Type5");
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::level");
}

#[test]
fn an_oid_with_more_than_128_numbers_is_reported() {
    let numbers = |count: usize| vec!["1"; count].join(" ");
    let body = [
        scalar("longest", &format!("enterprises {}", numbers(122))),
        scalar("tooLong", &format!("enterprises {}", numbers(123))),
    ];
    let text = module_text("ACME-MIB", &body.concat());
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[1; 122])), "ACME-MIB::longest");
    let [(_, line, name, reason)] = compiled.findings("unresolved_object")[..] else {
        panic!("expected one finding");
    };
    assert_eq!((line, name), (line_of(&text, "tooLong"), "tooLong"));
    assert!(reason.contains("more than 128 numbers"), "{reason}");
}

/// The enterprise has 127 numbers, so the OID of its trap would have 129.
#[test]
fn a_trap_oid_with_more_than_128_numbers_is_reported() {
    let numbers = vec!["1"; 121].join(" ");
    let text = format!(
        "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS enterprises FROM RFC1155-SMI TRAP-TYPE FROM RFC-1215;\n\
         acme OBJECT IDENTIFIER ::= {{ enterprises {numbers} }}\n\
         acmeRestart TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= 12\nEND\n"
    );
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[1; 121])), "ACME-TRAP-MIB::acme");
    let [(_, line, name, reason)] = compiled.findings("unresolved_object")[..] else {
        panic!("expected one finding");
    };
    assert_eq!((line, name), (line_of(&text, "acmeRestart"), "acmeRestart"));
    assert!(reason.contains("more than 128 numbers"), "{reason}");
}

/// Compiles two scalars, of which `damage` changes the first. Both have to be there.
/// Returns the line of the first parse error and what is left of the first scalar.
fn both_scalars_with(damage: impl Fn(&str) -> String) -> (u64, Kind) {
    let first = scalar("first", "enterprises 99999 1");
    let damaged = damage(&first);
    assert_ne!(damaged, first);
    let body = format!("{damaged}{}", scalar("second", "first 7"));
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();

    assert_eq!(
        compiled.name(&enterprise(&[99999, 1, 7])),
        "ACME-MIB::second"
    );
    let first = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
    assert_eq!(first.name(), "first");
    (compiled.findings("parse_error")[0].1, first.kind())
}

#[test]
fn a_stray_mark_does_not_lose_the_definition() {
    for (clause, line) in [("Integer32", 4), ("read-only", 5), ("current", 6)] {
        let mark = format!("{clause}.");
        let left = both_scalars_with(|text| text.replace(clause, &mark));
        assert_eq!(left, (line, Kind::Scalar), "after {clause}");
    }
    let assignment = both_scalars_with(|text| text.replace("::=", "; ::="));
    assert_eq!(assignment, (8, Kind::Scalar));
}

/// The first OID of a module carries all others.
#[test]
fn a_stray_mark_inside_an_oid_does_not_lose_the_module() {
    let written = "{ enterprises acme(99999) 2 }";
    for damaged in [
        "{ enterprises, acme(99999) 2 }",
        "{ enterprises. 99999 2 }",
        "{ enterprises acme(99999) 2; }",
    ] {
        let text = TANK_MIB.replace(written, damaged);
        let compiled = Collection::single(&text).compile();

        let level = compiled.name(&enterprise(&[99999, 2, 1, 1, 2]));
        assert_eq!(level, "ACME-TANK-MIB::tankLevel", "{damaged}");
        let errors = compiled.findings("parse_error");
        assert_eq!(errors[0].1, line_of(&text, damaged), "{damaged}");
    }
}

/// It is no longer an object, but the definitions below it need its OID.
#[test]
fn a_definition_that_cannot_be_read_keeps_its_oid() {
    let left = both_scalars_with(|text| text.replace("STATUS current", "STATUS ( ( current"));
    assert_eq!(left, (6, Kind::Node));
}

/// Compiles a module that starts with `head` and needs two names from another module.
fn both_imports_with(head: &str) -> Compiled {
    let base = module_text(
        "BASE-MIB",
        "base OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
         other OBJECT IDENTIFIER ::= { enterprises 99998 }",
    );
    let text = format!(
        "ACME-MIB DEFINITIONS ::= BEGIN\n{head}\n{}{}\nEND\n",
        scalar("level", "base 1"),
        scalar("state", "other 1")
    );
    let compiled = Collection::new()
        .pack("acme", "vendor", &[("a.mib", &text), ("base.mib", &base)])
        .compile();
    let names = [99999, 99998].map(|number| compiled.name(&enterprise(&[number, 1])));
    assert_eq!(names, ["ACME-MIB::level", "ACME-MIB::state"], "{head}");
    compiled
}

#[test]
fn a_typing_error_in_the_imports_keeps_the_module() {
    for head in [
        "IMPORTS base, other FROM BASE-MIB OBJECT-TYPE, Integer32 FROM SNMPv2-SMI",
        "IMPORTS base,, other FROM BASE-MIB OBJECT-TYPE, Integer32 FROM SNMPv2-SMI;",
        "IMPORTS base. other FROM BASE-MIB OBJECT-TYPE, Integer32 FROM SNMPv2-SMI;",
        "IMPORTS base, other FROM BASE-MIB OBJECT-TYPE, 32 FROM SNMPv2-SMI;",
        "IMPORTS base, other FROM BASE-MIB OBJECT-TYPE, Integer32 FROM SNMPv2-SMI extra;",
        "IMPORTS base, other FROM BASE-MIB OBJECT-TYPE, Integer32 FROM 32;",
        "IMPORTS OBJECT-TYPE, Integer32 FROM . SNMPv2-SMI base, other FROM BASE-MIB;",
        ". IMPORTS base, other FROM BASE-MIB OBJECT-TYPE, Integer32 FROM SNMPv2-SMI;",
    ] {
        let compiled = both_imports_with(head);
        assert!(!compiled.findings("parse_error").is_empty(), "{head}");
    }
}

#[test]
fn imports_after_exports_are_read() {
    let compiled = both_imports_with(
        "EXPORTS level, state;\n\
         IMPORTS base, other FROM BASE-MIB OBJECT-TYPE, Integer32 FROM SNMPv2-SMI;",
    );
    assert!(compiled.findings("parse_error").is_empty());
}

#[test]
fn text_that_belongs_to_no_module_does_not_lose_the_modules_after_it() {
    let first = scalar_module("ACME-A-MIB", "alpha", 99999);
    let last = scalar_module("ACME-B-MIB", "beta", 99998);
    let last = last.replacen("DEFINITIONS", "{ enterprises 99998 } DEFINITIONS", 1);
    let bad_header =
        scalar_module("ACME-C-MIB", "gamma", 99997).replace("DEFINITIONS", "DEFINITION");
    for between in [".", "END", bad_header.as_str()] {
        let text = format!("{first}{between}\n{last}");
        let compiled = Collection::single(&text).compile();

        let names = [99999, 99998].map(|number| compiled.name(&enterprise(&[number, 1])));
        assert_eq!(
            names,
            ["ACME-A-MIB::alpha", "ACME-B-MIB::beta"],
            "{between}"
        );
        let lines: Vec<_> = compiled
            .findings("parse_error")
            .iter()
            .map(|(_, line, ..)| *line)
            .collect();
        assert_eq!(lines, [first.lines().count() as u64 + 1], "{between}");
    }
}

/// The missing END is reported in the first module. Also after a definition that cannot
/// be read, and before a header with a module OID.
#[test]
fn a_missing_end_ends_the_module_at_the_next_header() {
    let first = scalar_module("ACME-A-MIB", "alpha", 99999);
    let first = first.strip_suffix("END\n").unwrap().to_string();
    let broken = format!("{first}broken OBJECT-TYPE ::= ::=\n");
    let plain = scalar_module("ACME-B-MIB", "beta", 99998);
    let with_oid = plain.replacen("DEFINITIONS", "{ enterprises 99998 } DEFINITIONS", 1);
    for head in [&first, &broken] {
        for last in [&plain, &with_oid] {
            let text = format!("{head}{last}");
            let compiled = Collection::single(&text).compile();

            let names = [99999, 99998].map(|number| compiled.name(&enterprise(&[number, 1])));
            assert_eq!(names, ["ACME-A-MIB::alpha", "ACME-B-MIB::beta"], "{text}");
            let header = line_of(&text, "ACME-B-MIB");
            let errors = compiled.findings("parse_error");
            assert!(
                errors
                    .iter()
                    .any(|(_, line, _, reason)| *line < header && *reason == "expected END"),
                "{errors:?}"
            );
        }
    }
}

/// The first definition of `x` names itself, which would be a circle. Only the last one
/// counts, so `x` and the definition below it resolve.
#[test]
fn a_repeated_name_resolves_by_its_last_definition() {
    let body = "x OBJECT IDENTIFIER ::= { x 1 }\n\
        x OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        y OBJECT IDENTIFIER ::= { x 2 }";
    let text = module_text("ACME-MIB", body);
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::x");
    assert_eq!(compiled.name(&enterprise(&[99999, 2])), "ACME-MIB::y");
    let repeated = compiled.findings("duplicate_name");
    assert_eq!(repeated.len(), 1, "{repeated:?}");
}

/// An OID, the imports or a module OID that is not closed does not swallow the header
/// of the next module.
#[test]
fn an_unclosed_part_does_not_swallow_the_next_header() {
    let first = scalar_module("ACME-A-MIB", "alpha", 99999);
    let first = first.strip_suffix("END\n").unwrap();
    let open_oid = format!("{first}x OBJECT IDENTIFIER ::= {{ enterprises 1\n");
    let open_imports = "ACME-A-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS OBJECT-TYPE FROM SNMPv2-SMI enterprises, Integer32\n"
        .to_string();
    let open_header = "ACME-A-MIB { enterprises 99999\n".to_string();
    let open_from = "ACME-A-MIB DEFINITIONS ::= BEGIN\nIMPORTS OBJECT-TYPE FROM\n".to_string();
    let open_enterprise = format!("{first}t TRAP-TYPE ENTERPRISE\n");
    let open_list = format!("{first}g OBJECT-GROUP OBJECTS {{ alpha,\n");
    let open_qualified = format!("{first}y OBJECT IDENTIFIER ::= {{ ACME-A-MIB.\n");
    let last = scalar_module("ACME-B-MIB", "beta", 99998);
    for head in [
        open_oid,
        open_imports,
        open_header,
        open_from,
        open_enterprise,
        open_list,
        open_qualified,
    ] {
        let text = format!("{head}{last}");
        let compiled = Collection::single(&text).compile();
        assert_eq!(
            compiled.name(&enterprise(&[99998, 1])),
            "ACME-B-MIB::beta",
            "{head}"
        );
    }
}

/// Only the last definition of a name counts, also when it is of another kind. An SMIv1
/// trap has no OID and is not removed by a later definition.
#[test]
fn the_last_definition_of_a_name_counts_whatever_its_kind() {
    let body = format!(
        "{}x OBJECT IDENTIFIER ::= {{ enterprises 99999 2 }}\n",
        scalar("x", "enterprises 99999 1")
    );
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
    let x = compiled.catalog.get(&enterprise(&[99999, 2])).unwrap();
    assert_eq!((x.name(), x.kind()), ("x", Kind::Node));
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "");

    let text = "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS enterprises, NOTIFICATION-TYPE FROM SNMPv2-SMI TRAP-TYPE FROM RFC-1215;\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        acmeEvent TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= 12\n\
        acmeEvent NOTIFICATION-TYPE STATUS current DESCRIPTION \"y\" ::= { acme 0 5 }\nEND\n";
    let compiled = Collection::single(text).compile();
    assert_eq!(
        compiled.name(&enterprise(&[99999, 0, 12])),
        "ACME-TRAP-MIB::acmeEvent"
    );
}

/// A module may define a notification as a NOTIFICATION-TYPE and as a TRAP-TYPE of the
/// same name (RFC 3584 section 2.1.2). Each keeps its own OID, objects and description.
#[test]
fn a_trap_and_a_notification_with_one_name_both_count() {
    let trap = "acmeEvent TRAP-TYPE ENTERPRISE acme VARIABLES { acmeA } \
        DESCRIPTION \"Trap.\" ::= 12\n";
    let notification = "acmeEvent NOTIFICATION-TYPE OBJECTS { acmeB } STATUS current \
        DESCRIPTION \"Notification.\" ::= { acme 0 5 }\n";
    for (first, second) in [(trap, notification), (notification, trap)] {
        let text = format!(
            "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
             IMPORTS OBJECT-TYPE, Integer32, enterprises, NOTIFICATION-TYPE FROM SNMPv2-SMI \
             TRAP-TYPE FROM RFC-1215;\n\
             acme OBJECT IDENTIFIER ::= {{ enterprises 99999 }}\n{}{}{first}{second}END\n",
            scalar("acmeA", "acme 1"),
            scalar("acmeB", "acme 2"),
        );
        let compiled = Collection::single(&text).compile();
        let detail = compiled.detail();
        for (number, object, description) in [(12, "acmeA", "Trap."), (5, "acmeB", "Notification.")]
        {
            let oid = enterprise(&[99999, 0, number]);
            let entry = compiled.catalog.get(&oid).unwrap();
            let objects: Vec<&str> = entry.objects().map(|object| object.name()).collect();
            assert_eq!(
                (entry.name(), objects),
                ("acmeEvent", vec![object]),
                "{first}"
            );
            let written = oid.iter().map(u32::to_string).collect::<Vec<_>>().join(".");
            let line = detail.iter().find(|line| line["oid"] == written.as_str());
            assert_eq!(line.unwrap()["description"], description, "{first}");
        }
    }
}

/// The value of an SMIv1 trap is a number below its enterprise, so a node and a trap
/// below it may share a name (RFC 1215).
#[test]
fn a_trap_and_a_node_with_one_name_both_count() {
    let text = format!(
        "ACME-PROC-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS OBJECT-TYPE, Integer32, enterprises FROM SNMPv2-SMI TRAP-TYPE FROM RFC-1215;\n\
         acmeProc OBJECT IDENTIFIER ::= {{ enterprises 99999 3 }}\n\
         acmeTraps OBJECT IDENTIFIER ::= {{ acmeProc 10 }}\n\
         {}\
         acmeProc TRAP-TYPE ENTERPRISE acmeTraps DESCRIPTION \"x\" ::= 1\nEND\n",
        scalar("acmeLoad", "acmeProc 1")
    );
    let compiled = Collection::single(&text).compile();

    let names = [
        &[99999, 3][..],
        &[99999, 3, 10],
        &[99999, 3, 1],
        &[99999, 3, 10, 0, 1],
    ]
    .map(|oid| compiled.name(&enterprise(oid)));
    assert_eq!(
        names,
        ["acmeProc", "acmeTraps", "acmeLoad", "acmeProc"]
            .map(|name| format!("ACME-PROC-MIB::{name}"))
    );
    let trap = compiled
        .catalog
        .get(&enterprise(&[99999, 3, 10, 0, 1]))
        .unwrap();
    assert_eq!(trap.kind(), Kind::Notification);
    assert_eq!(compiled.findings("unresolved_object"), []);
}

/// The details of a module come from its MODULE-IDENTITY, also when a later definition
/// takes its name.
#[test]
fn a_module_keeps_its_details_when_its_identity_name_is_defined_again() {
    let followers = [
        "acmeMib OBJECT IDENTIFIER ::= { enterprises 99999 }",
        "acmeMib AGENT-CAPABILITIES PRODUCT-RELEASE \"1\" STATUS current \
         DESCRIPTION \"c\" ::= { enterprises 99999 }",
    ];
    for follower in followers {
        let text = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN\n\
             IMPORTS MODULE-IDENTITY, enterprises FROM SNMPv2-SMI \
             AGENT-CAPABILITIES FROM SNMPv2-CONF;\n\
             acmeMib MODULE-IDENTITY LAST-UPDATED \"202601020000Z\" ORGANIZATION \"Acme\" \
             CONTACT-INFO \"help@example.com\" DESCRIPTION \"Acme things.\" \
             ::= {{ enterprises 99999 }}\n{follower}\nEND\n"
        );
        let compiled = Collection::single(&text).compile();
        let detail = compiled.detail();
        let module = detail.iter().find(|line| line["type"] == "module").unwrap();
        assert_eq!(
            (
                &module["organization"],
                &module["contact"],
                &module["description"]
            ),
            (
                &"Acme".into(),
                &"help@example.com".into(),
                &"Acme things.".into()
            ),
            "{follower}"
        );
        assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::acmeMib");
    }
}

/// A clause that is not closed ends where the next definition starts, and that definition
/// keeps its name and OID.
#[test]
fn an_unclosed_oid_does_not_take_the_next_definition() {
    let unclosed = scalar("broken", "enterprises 99999 1");
    let unclosed = unclosed.replace(" }", "");
    let list = "n NOTIFICATION-TYPE OBJECTS { good, \n".to_string();
    let object = "broken OBJECT-TYPE\n SYNTAX Integer32\n MAX-ACCESS read-only\n \
        STATUS current\n DESCRIPTION \"x\"\n";
    let heads = [
        unclosed,
        list,
        format!("{object} INDEX {{ idx,\n"),
        format!("{object} DEFVAL {{\n"),
        format!("{object} DEFVAL {{ {{\n"),
        format!("{object} DEFVAL {{ {{ \"s\"\n"),
        "broken OBJECT-TYPE\n SYNTAX INTEGER { ok(1),\n".to_string(),
        "broken OBJECT-TYPE\n SYNTAX\n".to_string(),
        "Broken ::= SEQUENCE { a Integer32,\n".to_string(),
    ];
    for head in &heads {
        let body = format!("{head}{}", scalar("good", "enterprises 99999 2"));
        let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
        assert_eq!(
            compiled.name(&enterprise(&[99999, 2])),
            "ACME-MIB::good",
            "{head}"
        );
        assert_eq!(compiled.name(&enterprise(&[99999, 1])), "", "{head}");
    }
}

/// A plain OID after a broken definition keeps its name and OID, however its tokens are
/// spread over lines, and so do the definitions below it.
#[test]
fn a_broken_definition_does_not_take_a_following_plain_oid() {
    let followers = [
        "acmeCompliances OBJECT IDENTIFIER ::= { acmeConformance 1 }\n",
        "acmeCompliances OBJECT IDENTIFIER\n    ::= { acmeConformance 1 }\n",
        "acmeCompliances OBJECT IDENTIFIER -- compliances\n ::= { acmeConformance 1 }\n",
    ];
    for follower in followers {
        let body = format!(
            "acmeConformance OBJECT IDENTIFIER ::= {{ enterprises 99999 9 }}\n\
             broken OBJECT-TYPE\n SYNTAX Integer32\n MAX-ACCESS read-only\n \
             STATUS current\n DESCRIPTION \"x\"\n INDEX {{ idx,\n{follower}{}",
            scalar("acmeLevel", "acmeCompliances 1")
        );
        let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
        assert_eq!(
            compiled.name(&enterprise(&[99999, 9, 1])),
            "ACME-MIB::acmeCompliances",
            "{follower}"
        );
        assert_eq!(
            compiled.name(&enterprise(&[99999, 9, 1, 1])),
            "ACME-MIB::acmeLevel",
            "{follower}"
        );
    }
}

/// An SMIv1 module whose groups follow its objects.
#[test]
fn groups_after_objects_in_an_smiv1_module_keep_their_names() {
    let text = "ACME-V1-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS enterprises FROM RFC1155-SMI OBJECT-TYPE FROM RFC-1212;\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        acmeLevel OBJECT-TYPE\n SYNTAX INTEGER\n ACCESS read-only\n STATUS mandatory\n \
        DESCRIPTION \"l\"\n ::= { acme 1 }\n\
        acmeGroups OBJECT IDENTIFIER -- groups\n ::= { acme 2 }\n\
        acmeSub OBJECT IDENTIFIER\n ::= { acmeGroups 1 }\nEND\n";
    let compiled = Collection::single(text).compile();
    let names =
        [&[99999, 1][..], &[99999, 2], &[99999, 2, 1]].map(|oid| compiled.name(&enterprise(oid)));
    assert_eq!(
        names,
        ["acmeLevel", "acmeGroups", "acmeSub"].map(|name| format!("ACME-V1-MIB::{name}"))
    );
}

/// A notification whose OID does not resolve keeps its name to itself, so it does not
/// take the node of a trap with the same name.
#[test]
fn an_unresolved_notification_does_not_take_the_node_of_a_trap() {
    let text = format!(
        "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS OBJECT-TYPE, Integer32, enterprises, NOTIFICATION-TYPE FROM SNMPv2-SMI \
         TRAP-TYPE FROM RFC-1215;\n\
         acme OBJECT IDENTIFIER ::= {{ enterprises 99999 }}\n{}{}\
         acmeEvent TRAP-TYPE ENTERPRISE acme VARIABLES {{ acmeA }} \
         DESCRIPTION \"Trap.\" ::= 12\n\
         acmeEvent NOTIFICATION-TYPE OBJECTS {{ acmeB }} STATUS current \
         DESCRIPTION \"Notification.\" ::= {{ missing 0 5 }}\nEND\n",
        scalar("acmeA", "acme 1"),
        scalar("acmeB", "acme 2"),
    );
    let compiled = Collection::single(&text).compile();

    let entry = compiled.catalog.get(&enterprise(&[99999, 0, 12])).unwrap();
    let objects: Vec<&str> = entry.objects().map(|object| object.name()).collect();
    assert_eq!((entry.name(), objects), ("acmeEvent", vec!["acmeA"]));
    let detail = compiled.detail();
    let line = detail
        .iter()
        .find(|line| line["oid"] == "1.3.6.1.4.1.99999.0.12");
    assert_eq!(line.unwrap()["description"], "Trap.");
}

/// Imports without their `;` end before a type assignment or a textual convention, and
/// the names of macros in the imports are still read.
#[test]
fn imports_without_a_semicolon_end_before_a_type() {
    let types = [
        "AcmeState ::= INTEGER { up(1), down(2) }",
        "AcmeState ::= TEXTUAL-CONVENTION STATUS current DESCRIPTION \"s\" \
         SYNTAX INTEGER { up(1), down(2) }",
    ];
    for state in types {
        let text = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN\n\
             IMPORTS OBJECT-TYPE, enterprises FROM SNMPv2-SMI TEXTUAL-CONVENTION FROM SNMPv2-TC\n\
             {state}\n\
             acmeState OBJECT-TYPE\n SYNTAX AcmeState\n MAX-ACCESS read-only\n \
             STATUS current\n DESCRIPTION \"x\"\n ::= {{ enterprises 99999 1 }}\nEND\n"
        );
        let compiled = Collection::single(&text).compile();
        let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
        let labels: Vec<_> = entry.enumeration().unwrap().iter().collect();
        assert_eq!(labels, [(1, "up"), (2, "down")], "{state}");
    }
}

/// Names right before `::=` or before `OBJECT IDENTIFIER` that do not start a definition
/// are read as part of the definition they are in.
#[test]
fn clauses_that_look_like_a_definition_start_are_read() {
    let text = "ACME-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS OBJECT-TYPE, Integer32, enterprises FROM SNMPv2-SMI TRAP-TYPE FROM RFC-1215;\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        acmeTable OBJECT-TYPE SYNTAX SEQUENCE OF AcmeEntry MAX-ACCESS not-accessible \
        STATUS current DESCRIPTION \"t\" ::= { acme 1 }\n\
        acmeEntry OBJECT-TYPE SYNTAX AcmeEntry MAX-ACCESS not-accessible STATUS current \
        DESCRIPTION \"e\" INDEX { acmeIdx } ::= { acmeTable 1 }\n\
        AcmeEntry ::= SEQUENCE { acmeIdx Integer32, acmeOid OBJECT IDENTIFIER }\n\
        acmeIdx OBJECT-TYPE SYNTAX Integer32 MAX-ACCESS read-only STATUS current \
        DESCRIPTION \"i\" ::= { acmeEntry 1 }\n\
        acmeOid OBJECT-TYPE SYNTAX OBJECT IDENTIFIER MAX-ACCESS read-only STATUS current \
        DESCRIPTION \"o\" ::= { acmeEntry 2 }\n\
        acmeEvent TRAP-TYPE ENTERPRISE acme ::= 7\nEND\n";
    let compiled = Collection::single(text).compile();

    assert_eq!(compiled.findings("parse_error"), []);
    let column = compiled
        .catalog
        .get(&enterprise(&[99999, 1, 1, 2]))
        .unwrap();
    assert_eq!((column.name(), column.kind()), ("acmeOid", Kind::Column));
    assert_eq!(
        compiled.name(&enterprise(&[99999, 0, 7])),
        "ACME-MIB::acmeEvent"
    );
}

#[test]
fn an_extra_end_between_definitions_does_not_end_the_module() {
    let body = format!(
        "{}END\n{}",
        scalar("first", "enterprises 99999 1"),
        scalar("second", "enterprises 99999 2")
    );
    let text = module_text("ACME-MIB", &body);
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 2])), "ACME-MIB::second");
    assert_eq!(compiled.findings("parse_error")[0].1, line_of(&text, "END"));
}

#[test]
fn a_module_with_a_lowercase_name_is_loaded_and_can_be_imported() {
    let lower = module_text(
        "acme-Base-MIB",
        "base OBJECT IDENTIFIER ::= { enterprises 99999 }",
    );
    let reader = format!(
        "ACME-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS OBJECT-TYPE, Integer32 FROM SNMPv2-SMI base FROM acme-Base-MIB;\n{}\nEND\n",
        scalar("level", "base 1")
    );
    let collection = Collection::new().pack(
        "acme",
        "vendor",
        &[("base.mib", &lower), ("level.mib", &reader)],
    );
    let compiled = collection.compile();
    assert_eq!(compiled.name(&enterprise(&[99999])), "acme-Base-MIB::base");
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::level");

    // The file sources of the library skipped it without a message.
    let source = source::file(collection.path().join("acme/base.mib")).unwrap();
    assert_eq!(source.list_modules().unwrap(), ["acme-Base-MIB"]);
}

/// The published crate keeps such a number as 0, so `bad` would take `.99999.0` and the
/// object below it the OID of `real`.
#[test]
fn a_number_that_does_not_fit_in_an_oid_drops_the_definition() {
    let body = format!(
        "{}bad OBJECT IDENTIFIER ::= {{ enterprises 99999 4294967296 }}\n{}",
        scalar("real", "enterprises 99999 0 1"),
        scalar("below", "bad 1")
    );
    let text = module_text("ACME-MIB", &body);
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 0])), "");
    assert_eq!(compiled.name(&enterprise(&[99999, 0, 1])), "ACME-MIB::real");
    let errors = compiled.findings("parse_error");
    assert!(
        errors
            .iter()
            .any(|(_, line, _, reason)| *line == line_of(&text, "bad OBJECT")
                && reason.contains("not a valid u32")),
        "{errors:?}"
    );
    let unresolved: Vec<_> = compiled
        .findings("unresolved_object")
        .iter()
        .map(|(_, _, name, _)| *name)
        .collect();
    assert_eq!(unresolved, ["below"]);
}

#[test]
fn a_trap_number_that_does_not_fit_drops_the_trap() {
    let text = "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS enterprises FROM RFC1155-SMI TRAP-TYPE FROM RFC-1215;\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        tooBig TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= 4294967296\n\
        fits TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= 1\nEND\n";
    let compiled = Collection::single(text).compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 0, 0])), "");
    assert_eq!(
        compiled.name(&enterprise(&[99999, 0, 1])),
        "ACME-TRAP-MIB::fits"
    );
    let errors = compiled.findings("parse_error");
    assert!(
        errors.iter().any(|(_, line, _, _)| *line == 4),
        "{errors:?}"
    );
}

#[test]
fn an_enumeration_value_that_does_not_fit_drops_only_that_value() {
    let object = scalar("state", "enterprises 99999 1").replace(
        "Integer32",
        "INTEGER { ok(1), huge(9223372036854775808), low(2) }",
    );
    let compiled = Collection::single(&module_text("ACME-MIB", &object)).compile();

    let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
    let values = entry.enumeration().unwrap();
    let labels = [0, 1, 2].map(|value| values.label(value));
    assert_eq!(labels, [None, Some("ok"), Some("low")]);
}

/// The published crate leaves out the parent constraint when there are this many pairs.
#[test]
fn many_range_alternatives_keep_the_parent_constraint() {
    let list = |values: Vec<u32>| {
        let values: Vec<String> = values.iter().map(u32::to_string).collect();
        values.join(" | ")
    };
    let even = list((0..=512).step_by(2).collect());
    let odd = list((1..=513).step_by(2).chain([100]).collect());
    let body = format!(
        "Even ::= Integer32 ({even})\nOdd ::= Even ({odd})\n{}",
        scalar("level", "enterprises 99999 1").replace("Integer32", "Odd")
    );
    let text = module_text("ACME-MIB", &body);
    let mib = Loader::new()
        .source(source::memory("ACME-MIB", text))
        .modules(["ACME-MIB"])
        .load()
        .unwrap();

    let ranges = mib.object("level").unwrap().effective_ranges();
    let ranges: Vec<_> = ranges
        .iter()
        .map(|range| (range.min.as_i64(), range.max.as_i64()))
        .collect();
    assert_eq!(ranges, [(Some(100), Some(100))]);
}

/// The published crate keeps such a bound and compares every alternative with every
/// alternative of the parent, so each level multiplies the ranges.
#[test]
fn a_range_with_a_bound_that_cannot_be_read_is_dropped_and_reported() {
    let ranges = vec!["UNKNOWN..100"; 300].join(" | ");
    let mut body = format!("Type0 ::= Integer32 ({ranges})\n");
    for number in 1..4 {
        body += &format!("Type{number} ::= Type{} ({ranges})\n", number - 1);
    }
    body += &scalar("level", "enterprises 99999 1").replace("Integer32", "Type3");
    body += &scalar("inline", "enterprises 99999 2").replace("Integer32", "Integer32 (UNKNOWN..5)");
    body += &scalar("plain", "enterprises 99999 3");
    let text = module_text("ACME-MIB", &body);
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::level");
    let reported = compiled.findings("unresolved_reference");
    assert!(
        reported
            .iter()
            .any(|(_, line, _, reason)| *line == 3 && reason.contains("UNKNOWN")),
        "{reported:?}"
    );

    let mib = Loader::new()
        .source(source::memory("ACME-MIB", text))
        .modules(["ACME-MIB"])
        .load()
        .unwrap();
    let ranges = |name| {
        let object = mib.object(name).unwrap();
        let ranges = object.effective_ranges().iter();
        let ranges = ranges.map(|range| (range.min.as_i64(), range.max.as_i64()));
        (
            object.effective_ranges_constrained(),
            ranges.collect::<Vec<_>>(),
        )
    };
    assert_eq!(ranges("level"), ranges("plain"));
    assert_eq!(ranges("inline"), ranges("plain"));
}
