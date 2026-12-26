//! Tests of the parser fixes in `third_party/rust_patches/mib-rs-0.10.0`: a file with a
//! mistake keeps every definition that can still be read.

use crate::fixtures::{
    Collection, Compiled, TANK_MIB, enterprise, line_of, module_text, scalar, scalar_module,
};
use mib_rs::source;
use snmp_mib::Kind;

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
    let open_exports = "ACME-A-MIB DEFINITIONS ::= BEGIN\nEXPORTS alpha, a {\n".to_string();
    let open_macro = format!("{first}M MACRO ::= BEGIN x ::= \"y\" z {{\n");
    let last = scalar_module("ACME-B-MIB", "beta", 99998);
    let with_oid = last.replace(
        "DEFINITIONS",
        "{ SNMPv2-SMI.enterprises acme(3) } -- x --\nDEFINITIONS",
    );
    for head in [
        open_oid,
        open_imports,
        open_header,
        open_from,
        open_enterprise,
        open_list,
        open_qualified,
        open_exports,
        open_macro,
    ] {
        for last in [&last, &with_oid] {
            for between in ["", "-- x --"] {
                let text = format!("{head}{between}{last}");
                let compiled = Collection::single(&text).compile();
                let name = compiled.name(&enterprise(&[99998, 1]));
                assert_eq!(name, "ACME-B-MIB::beta", "{text}");
            }
        }
    }
}

/// The END of a macro can follow a comment without a blank.
#[test]
fn a_macro_ends_after_a_comment() {
    let macro_text = "M MACRO ::= BEGIN x APPEND END-x -- END --END\n";
    let text = module_text(
        "ACME-MIB",
        &format!("{macro_text}{}", scalar("level", "enterprises 99999 1")),
    );
    let compiled = Collection::single(&text).compile();
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::level");
    assert!(compiled.findings("parse_error").is_empty());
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
        "acmeCompliances OBJECT IDENTIFIER ; ::= { acmeConformance 1 }\n",
        "acmeCompliances OBJECT IDENTIFIER -- c\n , -- d\n ::= { acmeConformance 1 }\n",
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

/// One stray mark after `::=` costs neither a trap nor a definition after a broken one.
#[test]
fn a_stray_mark_after_an_assignment_is_skipped() {
    let text = "ACME-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS OBJECT-TYPE, enterprises FROM SNMPv2-SMI TRAP-TYPE FROM RFC-1215;\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        alarm TRAP-TYPE ENTERPRISE acme ::= , 7\n\
        level OBJECT-TYPE SYNTAX acme ::= , { acme 1 }\n\
        below OBJECT IDENTIFIER ::= { level 1 }\nEND\n";
    let compiled = Collection::single(text).compile();
    for (oid, name) in [
        (&[99999, 0, 7][..], "ACME-MIB::alarm"),
        (&[99999, 1], "ACME-MIB::level"),
        (&[99999, 1, 1], "ACME-MIB::below"),
    ] {
        assert_eq!(compiled.name(&enterprise(oid)), name);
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

/// A module can write its own name and those of its imports in front of a dot. The dot after
/// any other lowercase name is a mistake between two steps.
#[test]
fn a_lowercase_module_can_stand_in_front_of_a_name() {
    let base = "root OBJECT IDENTIFIER ::= { enterprises acme-Base-MIB.base(99999) 1 }\n\
         tank OBJECT IDENTIFIER ::= { acme-Base-MIB.base 2 }\n";
    let base = module_text("acme-Base-MIB", base);
    let reader = "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS enterprises FROM SNMPv2-SMI\n\
        root FROM acme-Base-MIB;\n\
        level OBJECT IDENTIFIER ::= { acme-Base-MIB.root 3 }\n\
        pump OBJECT IDENTIFIER ::= { enterprises.pumps(99998) 1 }\nEND\n";
    let files = [("base.mib", &*base), ("level.mib", reader)];
    let compiled = Collection::new().pack("acme", "vendor", &files).compile();
    for (oid, name) in [
        (&[99999][..], "acme-Base-MIB::base"),
        (&[99999, 1], "acme-Base-MIB::root"),
        (&[99999, 2], "acme-Base-MIB::tank"),
        (&[99999, 1, 3], "ACME-MIB::level"),
        (&[99998, 1], "ACME-MIB::pump"),
    ] {
        assert_eq!(compiled.name(&enterprise(oid)), name);
    }
    assert_eq!(compiled.findings("parse_error").len(), 1);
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
