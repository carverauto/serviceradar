use crate::fixtures::{Collection, enterprise, line_of, module_text, scalar, scalar_module};
use snmp_mib_compiler::{CompileError, CompileErrorKind};

/// The limit that stopped a compile.
fn limit(result: Result<crate::fixtures::Compiled, CompileError>) -> &'static str {
    match result.map(|_| ()).unwrap_err().kind() {
        CompileErrorKind::Limit { limit, .. } => limit,
        kind => panic!("expected a limit, found {kind:?}"),
    }
}

fn import_chain(length: usize) -> String {
    let modules = (0..length).map(|number| {
        let next = number + 1;
        format!(
            "CHAIN{number}-MIB DEFINITIONS ::= BEGIN\nIMPORTS base FROM CHAIN{next}-MIB;\n\
             x{number} OBJECT IDENTIFIER ::= {{ base {number} }}\nEND\n"
        )
    });
    let last = module_text(
        &format!("CHAIN{length}-MIB"),
        "base OBJECT IDENTIFIER ::= { enterprises 99999 }",
    );
    modules.chain([last]).collect()
}

/// Every module passes `base` on from the next one, so the resolver follows thousands of
/// modules for each import.
#[test]
fn a_long_import_chain_compiles() {
    let length = 3_000;
    let compiled = Collection::single(&import_chain(length)).compile();
    assert_eq!(compiled.name(&enterprise(&[99999, 0])), "CHAIN0-MIB::x0");
    let last = format!("CHAIN{}-MIB::x{}", length - 1, length - 1);
    assert_eq!(
        compiled.name(&enterprise(&[99999, length as u32 - 1])),
        last
    );
    assert_eq!(compiled.findings("missing_import"), []);
}

/// Neither module defines `base`, which each imports from the other.
#[test]
fn a_circle_of_imports_is_reported() {
    let text = "A-MIB DEFINITIONS ::= BEGIN\nIMPORTS base FROM B-MIB enterprises FROM SNMPv2-SMI;\n\
        a OBJECT IDENTIFIER ::= { base 1 }\nfine OBJECT IDENTIFIER ::= { enterprises 99999 }\nEND\n\
        B-MIB DEFINITIONS ::= BEGIN\nIMPORTS base FROM A-MIB;\n\
        b OBJECT IDENTIFIER ::= { base 2 }\nEND\n";
    let compiled = Collection::single(text).compile();
    assert_eq!(compiled.name(&enterprise(&[99999])), "A-MIB::fine");
    let missing = compiled.findings("missing_import");
    let lines: Vec<u64> = missing.iter().map(|(_, line, _, _)| *line).collect();
    assert_eq!(lines, [2, 7], "{missing:?}");
    assert!(
        missing
            .iter()
            .all(|(_, _, _, reason)| reason.contains("\"base\""))
    );
}

/// Two modules that import from each other are common. Only the chain counts.
#[test]
fn modules_that_import_from_each_other_are_accepted() {
    let text = "A-MIB DEFINITIONS ::= BEGIN\nIMPORTS b FROM B-MIB enterprises FROM SNMPv2-SMI;\n\
        a OBJECT IDENTIFIER ::= { enterprises 99999 }\na2 OBJECT IDENTIFIER ::= { b 2 }\nEND\n\
        B-MIB DEFINITIONS ::= BEGIN\nIMPORTS a FROM A-MIB;\n\
        b OBJECT IDENTIFIER ::= { a 1 }\nEND\n";
    let compiled = Collection::single(text).compile();
    let oid = enterprise(&[99999, 1, 2]);
    assert_eq!(compiled.name(&oid), "A-MIB::a2");
}

/// The enumeration comes from the last type of the chain.
#[test]
fn a_long_type_chain_compiles() {
    let length = 3_000;
    let types: String = (1..length)
        .map(|number| format!("Type{number} ::= Type{}\n", number + 1))
        .collect();
    let body = format!(
        "{types}Type{length} ::= INTEGER {{ up(1), down(2) }}\n{}",
        scalar("level", "enterprises 99999 1").replace("Integer32", "Type1")
    );
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
    let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
    let values: Vec<(i64, &str)> = entry.enumeration().unwrap().iter().collect();
    assert_eq!(values, [(1, "up"), (2, "down")]);
    assert_eq!(compiled.findings("unresolved_reference"), []);
}

/// Types in a circle, and a chain of types that leads into it. Every type of the circle is
/// reported, and the result does not depend on the order in which types are visited.
#[test]
fn a_circle_of_types_is_reported() {
    let circle: String = (0..40)
        .map(|number| format!("Circle{number} ::= Circle{}\n", (number + 1) % 40))
        .collect();
    let chain: String = (0..30)
        .map(|number| format!("Tail{number} ::= Tail{}\n", number + 1))
        .collect();
    let body = format!(
        "{circle}{chain}Tail30 ::= Circle0\n{}{}",
        scalar("level", "enterprises 99999 1"),
        scalar("tail", "enterprises 99999 2").replace("Integer32", "Tail0")
    );
    let text = module_text("ACME-MIB", &body);
    let compiled = Collection::single(&text).compile();
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::level");
    let reported = compiled.findings("unresolved_reference");
    let circle_lines: Vec<u64> = (0..40)
        .map(|number| line_of(&text, &format!("Circle{number} ::=")))
        .collect();
    for line in &circle_lines {
        assert!(
            reported.iter().any(|(_, at, _, _)| at == line),
            "line {line}: {reported:?}"
        );
    }
    assert_eq!(Collection::single(&text).compile().output, compiled.output);
}

#[test]
fn mass_duplicates_are_refused() {
    let same_name: String = (0..1100)
        .map(|number| format!("x OBJECT IDENTIFIER ::= {{ enterprises {number} }}\n"))
        .collect();
    let refused = Collection::single(&module_text("ACME-MIB", &same_name)).try_compile();
    assert_eq!(limit(refused), "repeated names");

    let unreadable = "x OBJECT IDENTIFIER ::= { enterprises 4294967296 }\n".repeat(1100);
    let refused = Collection::single(&module_text("ACME-MIB", &unreadable)).try_compile();
    assert_eq!(limit(refused), "repeated names");

    let same_oid: String = (0..1100)
        .map(|number| format!("x{number} OBJECT IDENTIFIER ::= {{ enterprises 1 }}\n"))
        .collect();
    let refused = Collection::single(&module_text("ACME-MIB", &same_oid)).try_compile();
    assert_eq!(limit(refused), "repeated OIDs");
}

#[test]
fn a_file_that_is_too_large_is_refused() {
    let text = " ".repeat(64 * 1024 * 1024 + 1);
    let refused = Collection::single(&text).try_compile();
    assert_eq!(limit(refused), "file size in bytes");
}

#[test]
fn a_path_outside_the_manifest_directory_is_refused() {
    let text = scalar_module("ACME-MIB", "level", 99999);
    for path in [
        "../module.mib",
        "/etc/hosts",
        "acme/../../module.mib",
        "./",
        "",
    ] {
        let error = Collection::single(&text)
            .with("files", serde_json::json!([{"path": path}]))
            .try_compile()
            .map(|_| ())
            .unwrap_err();
        assert!(
            matches!(error.kind(), CompileErrorKind::Manifest(reason) if reason.contains(path)),
            "{error}"
        );
    }
}

/// They have no OID, so they are no repetition of each other.
#[test]
fn many_definitions_with_an_oid_that_cannot_be_read_do_not_refuse_the_compile() {
    let unreadable: String = (0..1100)
        .map(|number| format!("x{number} OBJECT IDENTIFIER ::= {{ enterprises 99999999999 }}\n"))
        .collect();
    let text = unreadable + "acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n";
    let compiled = Collection::single(&module_text("ACME-MIB", &text)).compile();
    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::acme");
    assert_eq!(compiled.findings("unresolved_object").len(), 1100);
}

/// A version 1 trap has no OID of its own until it is resolved.
#[test]
fn mass_traps_with_one_number_are_refused() {
    let traps: String = (0..1100)
        .map(|number| format!("trap{number} TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= 1\n"))
        .collect();
    let text = format!(
        "ACME-TRAP-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS enterprises FROM RFC1155-SMI TRAP-TYPE FROM RFC-1215;\n\
         acme OBJECT IDENTIFIER ::= {{ enterprises 99999 }}\n{traps}END\n"
    );
    let refused = Collection::single(&text).try_compile();
    assert_eq!(limit(refused), "repeated OIDs");
}

/// The report names the winner for every name that lost, so its size would be the number
/// of labels times the length of one name.
#[test]
fn a_name_that_is_too_long_is_refused() {
    let compile = |module: &str, definition: &str, label: &str| {
        let oid = format!("enterprises {label}(99999) 1");
        let body = format!("{definition} OBJECT IDENTIFIER ::= {{ {oid} }}");
        Collection::single(&module_text(module, &body)).try_compile()
    };
    let (longest, too_long) = ("a".repeat(255), "a".repeat(256));
    let compiled = compile("ACME-MIB", &longest, "acme").unwrap();
    let name = format!("ACME-MIB::{longest}");
    assert_eq!(compiled.name(&enterprise(&[99999, 1])), name);

    let module = "A".repeat(256);
    for refused in [
        compile("ACME-MIB", &too_long, "acme"),
        compile("ACME-MIB", "tank", &too_long),
        compile(&module, "tank", "acme"),
        compile("ACME-MIB", &format!("X MACRO ::= BEGIN {too_long} END tank"), "acme"),
        Collection::single(&format!(
            "ACME-MIB DEFINITIONS ::= BEGIN EXPORTS {too_long}; END"
        ))
        .try_compile(),
        Collection::single(&format!(
            "ACME-MIB DEFINITIONS ::= BEGIN EXPORTS \"; EXPORTS {too_long}; END"
        ))
        .try_compile(),
        // The list or the body never ends.
        Collection::single(&format!(
            "ACME-MIB DEFINITIONS ::= BEGIN EXPORTS {too_long}\n\
             PUMP-MIB DEFINITIONS ::= BEGIN END"
        ))
        .try_compile(),
        Collection::single(&format!("ACME-MIB DEFINITIONS ::= BEGIN EXPORTS {too_long}"))
            .try_compile(),
        Collection::single(&format!(
            "ACME-MIB DEFINITIONS ::= BEGIN X MACRO ::= BEGIN {too_long}"
        ))
        .try_compile(),
        Collection::single(&format!(
            "ACME-MIB DEFINITIONS ::= BEGIN EXPORTS \" {too_long}; END"
        ))
        .try_compile(),
        Collection::single(&format!(
            "ACME-MIB DEFINITIONS ::= BEGIN EXPORTS \"; {too_long} OBJECT IDENTIFIER ::= {{ iso 3 }} END"
        ))
        .try_compile(),
    ] {
        assert_eq!(limit(refused), "name length in bytes");
    }

    // These are repeated in findings too.
    let module = |import: &str, body: &str| {
        let text = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN\n\
             IMPORTS OBJECT-TYPE, enterprises FROM SNMPv2-SMI TRAP-TYPE FROM RFC-1215 {import};\n\
             {body}\nEND\n"
        );
        Collection::single(&text).try_compile()
    };
    let tank = "tank OBJECT IDENTIFIER ::= { enterprises 99999 }";
    let digits = format!("1_{}", "2".repeat(too_long.len() - 2));
    let level = |syntax: &str| {
        format!(
            "{tank}\nlevel OBJECT-TYPE SYNTAX {syntax} MAX-ACCESS read-only \
             STATUS current DESCRIPTION \"x\" ::= {{ tank 1 }}"
        )
    };
    for refused in [
        module(&format!("x FROM A{too_long}"), tank),
        module(&format!("{too_long} FROM ACME-SMI"), tank),
        module(
            "",
            &format!("tank OBJECT IDENTIFIER ::= {{ {too_long} 1 }}"),
        ),
        module(
            "",
            &format!("tank OBJECT IDENTIFIER ::= {{ A{too_long}.x 1 }}"),
        ),
        module(
            "",
            &format!("down TRAP-TYPE ENTERPRISE {too_long} DESCRIPTION \"x\" ::= 1"),
        ),
        module("", &level(&format!("INTEGER {{ {too_long}(1) }}"))),
        module("", &level(&format!("BITS {{ {too_long}(1) }}"))),
        module("", &level(&format!("INTEGER {{ 1{longest}(1) }}"))),
        module("", &format!("{digits} OBJECT IDENTIFIER ::= {{ iso 9 }}")),
        module("", &format!("EXPORTS {digits};")),
    ] {
        assert_eq!(limit(refused), "name length in bytes");
    }

    // Text after a module does not belong to it or to one before it, also when that one has
    // no END.
    for modules in [
        "ACME-MIB DEFINITIONS ::= BEGIN END",
        "ACME-MIB DEFINITIONS ::= BEGIN -- x --END",
        "ACME-MIB DEFINITIONS ::= BEGIN\nPUMP-MIB DEFINITIONS ::= BEGIN END",
    ] {
        let text = format!("{modules}\n{too_long}");
        assert!(Collection::single(&text).try_compile().is_ok(), "{modules}");
    }

    // Hex digits are no name, also in a body that is skipped.
    let digits = "A".repeat(256);
    for literal in [format!("'{digits}'H"), format!("'{digits}\n{digits}'h")] {
        let text = format!(
            "EXPORTS {literal};\nX MACRO ::= BEGIN {literal} END\n{}",
            level("INTEGER")
        );
        assert!(module("", &text).is_ok(), "{literal}");
    }
    let refused = module("", &format!("X MACRO ::= BEGIN '{digits}'x END\n{tank}"));
    assert_eq!(limit(refused), "name length in bytes");

    // Text that is no name can be long.
    let compiled = module(
        "",
        &format!("-- {too_long}\n{}", level("INTEGER"))
            .replace("\"x\"", &format!("\"{too_long}\"")),
    );
    assert_eq!(
        compiled.unwrap().name(&enterprise(&[99999, 1])),
        "ACME-MIB::level"
    );
    for mark in ["#", "%", "!", "&", "*", "//", "/*", "==", "\u{2013}"] {
        // The mark can touch the word before it.
        for blank in ["", " "] {
            let comment = format!("{blank}{mark} {too_long}\n");
            let bodies = format!("EXPORTS a, b{comment};\nX MACRO ::= BEGIN x{comment}END\n");
            let node = format!("tank OBJECT IDENTIFIER ::= {{ enterprises 99999 }}{comment}");
            let text = format!("{bodies}{node}{}", level(&format!("INTEGER{comment}")));
            let compiled = module("", &text).unwrap();
            let name = compiled.name(&enterprise(&[99999, 1]));
            assert_eq!(name, "ACME-MIB::level", "{comment}");
        }
    }
}
