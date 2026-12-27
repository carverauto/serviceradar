//! Tests of the parser fixes in `third_party/rust_patches/mib-rs-0.10.0`: a mistake around
//! the definitions of a module does not lose them.

use crate::fixtures::{
    Collection, Compiled, enterprise, line_of, module_text, scalar, scalar_module,
};
use snmp_mib::Kind;

const ROOT: &str = "acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n";

/// Compiles a module that needs `base` from BASE-MIB, which is 99999.
fn compile_with_base(text: &str) -> Compiled {
    let base = module_text(
        "BASE-MIB",
        "base OBJECT IDENTIFIER ::= { enterprises 99999 }",
    );
    let files = [("a.mib", text), ("base.mib", &base)];
    Collection::new().pack("acme", "vendor", &files).compile()
}

fn name(compiled: &Compiled, oid: &[u32]) -> String {
    compiled.name(&enterprise(&[&[99999], oid].concat()))
}

fn error_lines(compiled: &Compiled) -> Vec<u64> {
    let errors = compiled.findings("parse_error");
    errors.iter().map(|error| error.1).collect()
}

const IMPORTS: &str = "IMPORTS OBJECT-TYPE, Integer32, enterprises FROM SNMPv2-SMI \
    base FROM BASE-MIB;";

#[test]
fn exports_without_a_semicolon_end_before_the_imports() {
    for exports in [
        "EXPORTS level",
        "EXPORTS -- all --",
        "EXPORTS a, OBJECT-TYPE, b",
    ] {
        let level = scalar("level", "base 1");
        let text = format!("ACME-MIB DEFINITIONS ::= BEGIN\n{exports}\n{IMPORTS}\n{level}END\n");
        let compiled = compile_with_base(&text);
        assert_eq!(name(&compiled, &[1]), "ACME-MIB::level", "{exports}");
        assert_eq!(error_lines(&compiled), [3], "{exports}");
    }
}

#[test]
fn exports_without_a_semicolon_end_before_a_definition() {
    let firsts = [
        "first OBJECT-TYPE SYNTAX INTEGER ACCESS read-only STATUS mandatory ::= { iso 9 }",
        "current OBJECT IDENTIFIER ::= { iso 9 }",
        "First ::= INTEGER",
        "Counter ::= [APPLICATION 1] IMPLICIT INTEGER",
        "OBJECT-TYPE MACRO ::= BEGIN x END",
    ];
    for first in firsts {
        let text = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN\nEXPORTS tank, OBJECT-TYPE\n{first}\n\
             tank OBJECT IDENTIFIER ::= {{ iso 9 1 }}\nEND\n"
        );
        let compiled = Collection::single(&text).compile();
        assert_eq!(compiled.name(&[1, 9, 1]), "ACME-MIB::tank", "{first}");
        assert_eq!(error_lines(&compiled), [3], "{first}");
    }
}

#[test]
fn imports_are_read_wherever_they_stand() {
    for before in [
        "This is a \"stray\" text { 5 }",
        "early OBJECT IDENTIFIER ::= { iso 9 }",
        "early OBJECT IDENTIFIER ::= { iso",
        "early OBJECT-TYPE SYNTAX DEFVAL {",
        "IMPORTS TimeTicks FROM SNMPv2-SMI;",
    ] {
        let level = scalar("level", "base 1");
        let text = format!("ACME-MIB DEFINITIONS ::= BEGIN\n{before}\n{IMPORTS}\n{level}END\n");
        let compiled = compile_with_base(&text);
        assert_eq!(name(&compiled, &[1]), "ACME-MIB::level", "{before}");
        assert!(!error_lines(&compiled).is_empty(), "{before}");
        let unresolved = compiled.findings("unresolved_object");
        assert!(
            unresolved.iter().all(|it| it.2 == "early"),
            "{unresolved:?}"
        );
    }
}

/// A module with a lowercase name can stand in front of a dot also before its import.
#[test]
fn imports_after_an_oid_tell_its_modules() {
    // The mark in front of the module is skipped wherever the imports stand.
    for imports in [
        "IMPORTS base FROM acme-Base-MIB;",
        "IMPORTS base FROM : acme-Base-MIB;",
        "IMPORTS a, 5 b FROM GONE-MIB { iso 3 } base FROM , acme-Base-MIB;",
    ] {
        check_imports_after_an_oid(imports);
    }
}

fn check_imports_after_an_oid(imports: &str) {
    let base = "acme-Base-MIB DEFINITIONS ::= BEGIN\n\
        base OBJECT IDENTIFIER ::= { iso 9 }\nEND\n";
    let steps = "tank OBJECT IDENTIFIER ::= { acme-Base-MIB.base 2 }\n\
        pump OBJECT IDENTIFIER ::= { iso acme-Base-MIB.old(8) 3 }\n\
        level OBJECT IDENTIFIER ::= { iso.lone(7) 4 }";
    let mut results = Vec::new();
    for body in [format!("{imports}\n{steps}"), format!("{steps}\n{imports}")] {
        let text = format!("ACME-MIB DEFINITIONS ::= BEGIN\n{body}\nEND\n");
        let files = [("base.mib", base), ("acme.mib", &*text)];
        let compiled = Collection::new().pack("acme", "vendor", &files).compile();
        let oids: [&[u32]; 5] = [&[1, 9, 2], &[1, 8], &[1, 8, 3], &[1, 7], &[1, 7, 4]];
        results.push(oids.map(|oid| compiled.name(oid).to_string()));
    }
    assert_eq!(results[0], results[1]);
    assert_eq!(results[0][0], "ACME-MIB::tank");
    assert_eq!(results[0][1], "acme-Base-MIB::old");
}

/// A mistake costs only the clause that it is in, and invents no definition.
#[test]
fn a_mistake_in_the_imports_keeps_the_clauses_after_it() {
    for (first, errors) in [
        ("TRUE, current, 3com FROM GONE-MIB", 0),
        ("a FROM GONE-MIB { iso org(3) 5 }", 0),
        ("a FROM GONE-MIB { iso org(3)", 1),
        ("a, 5 6 \"x\" 7 b FROM GONE-MIB", 1),
        ("a = b FROM GONE-MIB", 1),
        ("SIZE, a FROM GONE-MIB", 1),
        ("a FROM { GONE-MIB b FROM GONE-MIB", 2),
    ] {
        let imports = IMPORTS.replace("IMPORTS", &format!("IMPORTS {first}"));
        let level = scalar("level", "base 1");
        let text = format!("ACME-MIB DEFINITIONS ::= BEGIN\n{imports}\n{level}END\n");
        let compiled = compile_with_base(&text);
        assert_eq!(name(&compiled, &[1]), "ACME-MIB::level", "{first}");
        assert_eq!(error_lines(&compiled), vec![2; errors], "{first}");
        assert_eq!(compiled.findings("unresolved_object"), [], "{first}");
        assert!(!compiled.findings("missing_import").is_empty(), "{first}");
    }
}

/// The last module of the imports is not the name of a definition whose name is missing.
#[test]
fn a_definition_without_a_name_does_not_take_one_from_the_imports() {
    let level = scalar("level", "enterprises 99999 1");
    let body = format!("OBJECT IDENTIFIER ::= {{ enterprises 99999 }}\n{level}");
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
    assert_eq!(name(&compiled, &[]), "");
    assert_eq!(name(&compiled, &[1]), "ACME-MIB::level");
    assert_eq!(compiled.findings("missing_import"), []);
}

/// The FROM line and the name of the module identity are missing. The name in front of the
/// comma is imported, and not defined.
#[test]
fn an_import_does_not_become_the_name_of_the_module_identity() {
    let text = "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS\n enterprises, MODULE-IDENTITY\n\
        LAST-UPDATED \"202601020000Z\" ORGANIZATION \"x\" CONTACT-INFO \"x\" DESCRIPTION \"x\"\n\
        ::= { tank 2 }\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n\
        tank OBJECT IDENTIFIER ::= { acme 1 }\nEND\n";
    let compiled = Collection::single(text).compile();
    let names = [&[][..], &[1], &[1, 2]].map(|oid| name(&compiled, oid));
    assert_eq!(names, ["ACME-MIB::acme", "ACME-MIB::tank", ""]);
    assert_eq!(compiled.findings("unresolved_object"), []);
}

/// Blanks at the end of a line do not change where a comment ends.
#[test]
fn a_line_of_dashes_is_a_comment_with_blanks_after_it() {
    for (dashes, blanks) in [
        (5, " "),
        (13, "\t"),
        (77, "  \t"),
        (5, "\u{c}"),
        (9, " \u{a0}"),
    ] {
        let line = format!("{}{blanks}", "-".repeat(dashes));
        let level = scalar("level", "base 1")
            .replace("Integer32", &format!("INTEGER {{\n a(1), {line}\n b(2) }}"));
        let text = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN\n{line}\n{IMPORTS}\n{level}\
             tank OBJECT IDENTIFIER ::=\n{line}\n {{ base 2 }}\nEND\n{line}"
        );
        let compiled = compile_with_base(&text);
        let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
        assert_eq!(entry.enumeration().unwrap().iter().count(), 2, "{dashes}");
        assert_eq!(name(&compiled, &[2]), "ACME-MIB::tank", "{dashes}");
        assert_eq!(compiled.findings("parse_error"), [], "{dashes}");
    }
}

/// An apostrophe in text is not the start of a literal that reaches to the next one.
#[test]
fn an_apostrophe_does_not_swallow_what_follows() {
    let first = scalar("alpha", "acme 1");
    let last = scalar_module("ACME-B-MIB", "beta", 99998);
    let bytes = "bytes OBJECT-TYPE SYNTAX OCTET STRING ACCESS read-only STATUS mandatory \
        DEFVAL { '00\n FF'H } ::= { acme 7 }\n";
    let bodies = [
        format!("{first}Acme's objects\n"),
        format!("{first}-- the Acme -- vendor's objects\n"),
        first.replace("::=", "DEFVAL { 'FFH }\n ::="),
        first.replace("::=", "DEFVAL { 'FF\n }\n ::="),
        format!("{first}'\n"),
    ];
    for body in bodies {
        for between in ["", "This is Acme's second module\n"] {
            let body = format!("{ROOT}{body}{bytes}");
            let text = format!("{}{between}{last}", module_text("ACME-A-MIB", &body));
            let compiled = Collection::single(&text).compile();
            assert_eq!(name(&compiled, &[1]), "ACME-A-MIB::alpha", "{text}");
            let bytes = compiled.catalog.get(&enterprise(&[99999, 7])).unwrap();
            assert_eq!((bytes.name(), bytes.kind()), ("bytes", Kind::Scalar));
            let beta = compiled.name(&enterprise(&[99998, 1]));
            assert_eq!(beta, "ACME-B-MIB::beta", "{text}");
        }
    }
}

#[test]
fn a_string_without_its_end_does_not_swallow_the_next_module() {
    let first = scalar_module("ACME-A-MIB", "alpha", 99999).replace("\"x\"", "\"text");
    let first = first.replace("END", "beta2 OBJECT IDENTIFIER ::= { alpha 1 }\nEND");
    let macro_text = module_text("ACME-A-MIB", "M MACRO ::= BEGIN \"x y ::= z END");
    let tail = scalar_module("ACME-C-MIB", "gamma", 99997);
    let plain = scalar_module("ACME-B-MIB", "beta", 99998);
    let with_oid = plain.replacen("DEFINITIONS", "{ iso 3 }\n  DEFINITIONS", 1);
    let no_string = plain.replace("DESCRIPTION \"x\"", "");
    for first in [&first, &macro_text] {
        for last in [&plain, &with_oid, &no_string] {
            for text in [format!("{first}\n  {last}"), format!("{first}{last}{tail}")] {
                let compiled = Collection::single(&text).compile();
                let beta = compiled.name(&enterprise(&[99998, 1]));
                assert_eq!(beta, "ACME-B-MIB::beta", "{text}");
            }
        }
    }
    let text = format!("{first}{tail}");
    let compiled = Collection::single(&text).compile();
    let errors = compiled.findings("parse_error");
    let line = line_of(&text, "\"text");
    let expected = (line, "unterminated string literal");
    assert!(
        errors.iter().any(|it| (it.1, it.3) == expected),
        "{errors:?}"
    );
}

/// A description can quote a module, whatever comes after it.
#[test]
fn a_string_that_quotes_a_module_is_read_to_its_end() {
    let quoted = "\"For example:\nFOO-MIB DEFINITIONS ::= BEGIN\n\
        x OBJECT-TYPE DESCRIPTION \"\"y\"\" ::= { foo 1 }\nEND\n\"";
    let object = scalar("level", "acme 1").replace("\"x\"", quoted);
    let group = format!(
        "all MODULE-COMPLIANCE STATUS current DESCRIPTION {quoted} MODULE GROUP some \
         DESCRIPTION {quoted} OBJECT level DESCRIPTION {quoted} ::= {{ acme 2 }}\n\
         flags OBJECT-TYPE SYNTAX OCTET STRING UNITS {quoted} ACCESS read-only STATUS mandatory \
         REFERENCE {quoted} DEFVAL {{ {quoted} }} ::= {{ acme 3 }}\n\
         down TRAP-TYPE ENTERPRISE acme DESCRIPTION {quoted} ::= 4\n"
    );
    let text = module_text("ACME-MIB", &format!("{ROOT}{object}{group}"));
    let compiled = Collection::single(&text).compile();
    let detail = compiled.detail();
    let quote = quoted[1..quoted.len() - 1].replace("\"\"", "\"");
    for (name, kind, field) in [
        ("level", "scalar", "description"),
        ("all", "compliance", "description"),
        ("flags", "scalar", "reference"),
        ("down", "notification", "description"),
    ] {
        let entry = detail.iter().find(|line| line["name"] == name).unwrap();
        assert_eq!(entry["kind"], kind, "{name}");
        let words = |text: &str| text.split_whitespace().collect::<Vec<_>>().join(" ");
        let written = entry[field].as_str().map(words);
        assert_eq!(written, Some(words(&quote)), "{name}");
    }
    assert_eq!(compiled.findings("parse_error"), []);
}

#[test]
fn an_extra_end_before_a_type_or_macro_does_not_end_the_module() {
    for next in [
        "AcmeState ::= INTEGER { up(1) }",
        "Counter ::= [APPLICATION 1] IMPLICIT INTEGER",
        "OBJECT-TYPE MACRO ::= BEGIN x END",
        "current OBJECT IDENTIFIER ::= { iso 9 }",
    ] {
        let body = format!("{ROOT}END\n{next}\n{}", scalar("level", "acme 1"));
        let text = module_text("ACME-MIB", &body);
        let compiled = Collection::single(&text).compile();
        assert_eq!(name(&compiled, &[1]), "ACME-MIB::level", "{next}");
        assert_eq!(error_lines(&compiled), [line_of(&text, "END")], "{next}");
    }
}

#[test]
fn a_broken_definition_ends_before_a_macro_or_a_basic_type() {
    for next in [
        "OBJECT-TYPE MACRO ::= BEGIN x END",
        "Counter ::= [APPLICATION 1] IMPLICIT INTEGER",
    ] {
        let level = scalar("level", "acme 1");
        let body = format!("{ROOT}open OBJECT-TYPE SYNTAX\n{next}\nOther ::= INTEGER\n{level}");
        let text = module_text("ACME-MIB", &body);
        let compiled = Collection::single(&text).compile();
        assert_eq!(name(&compiled, &[1]), "ACME-MIB::level", "{next}");
        assert_eq!(error_lines(&compiled), [line_of(&text, next)], "{next}");
    }
}
