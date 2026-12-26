//! One test for each fix in `third_party/rust_patches/mib-rs-0.10.0`. Each fails, or ends
//! the test process, with the published crate.

use crate::fixtures::{Collection, enterprise, line_of, module_text, scalar};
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

/// A definition whose OID does not resolve stays unresolved, in either file order, even
/// when another definition writes its name as a label `x(99999)` or
/// `ACME-MIB.x(99999)`. Nothing below it resolves either, and the label names nothing,
/// because a reader would take it for the definition.
#[test]
fn a_label_does_not_give_its_node_to_an_unresolved_definition() {
    let definitions = [
        scalar("x", "missing 1"),
        "x NOTIFICATION-TYPE STATUS current DESCRIPTION \"n\" ::= { missing 0 1 }\n".to_string(),
        "x OBJECT IDENTIFIER ::= { missing 1 }\n".to_string(),
    ];
    let labels = ["x(99999)", "ACME-MIB.x(99999)"];
    for x in &definitions {
        for label in labels {
            let y = format!("y OBJECT IDENTIFIER ::= {{ enterprises {label} 2 }}\n");
            let z = scalar("z", "x 5");
            for body in [format!("{x}{y}{z}"), format!("{y}{z}{x}")] {
                let text = format!(
                    "ACME-MIB DEFINITIONS ::= BEGIN\n\
                     IMPORTS OBJECT-TYPE, NOTIFICATION-TYPE, Integer32, enterprises \
                     FROM SNMPv2-SMI;\n{body}END\n"
                );
                let compiled = Collection::single(&text).compile();

                assert_eq!(
                    compiled.name(&enterprise(&[99999, 2])),
                    "ACME-MIB::y",
                    "{body}"
                );
                assert_eq!(compiled.name(&enterprise(&[99999])), "", "{body}");
                let detail = compiled.detail();
                assert!(detail.iter().all(|line| line["name"] != "x"), "{body}");
                assert_eq!(compiled.name(&enterprise(&[99999, 5])), "", "{body}");
                let mut unresolved: Vec<&str> = compiled
                    .findings("unresolved_object")
                    .iter()
                    .map(|finding| finding.2)
                    .collect();
                unresolved.sort_unstable();
                assert_eq!(unresolved, ["x", "z"], "{body}");
            }
        }
    }
}

/// A label whose name no definition has still names its node.
#[test]
fn a_label_without_a_definition_names_its_node() {
    let body = "y OBJECT IDENTIFIER ::= { enterprises acme(99999) 2 }";
    let compiled = Collection::single(&module_text("ACME-MIB", body)).compile();
    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::acme");
    assert_eq!(compiled.name(&enterprise(&[99999, 2])), "ACME-MIB::y");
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
