//! Tests of the parser fixes in `third_party/rust_patches/mib-rs-0.10.0`: a mistake in one
//! clause of a definition does not cost its name, its OID or its kind.

use crate::fixtures::{Collection, Compiled, enterprise, line_of, module_text, scalar};
use serde_json::Value;
use snmp_mib::Kind;

const ROOT: &str = "acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n";

fn compile(body: &str) -> (Compiled, String) {
    let text = module_text("ACME-MIB", &format!("{ROOT}{body}\n"));
    (Collection::single(&text).compile(), text)
}

fn name(compiled: &Compiled, oid: &[u32]) -> String {
    compiled.name(&enterprise(&[&[99999], oid].concat()))
}

/// The enterprise and the number make the OID of a trap.
#[test]
fn a_trap_keeps_its_oid_when_a_clause_cannot_be_read() {
    for clauses in [
        "ENTERPRISE acme VARIABLES { level acme } DESCRIPTION \"t\"",
        "ENTERPRISE acme VARIABLES { level DESCRIPTION \"t\"",
        "ENTERPRISE acme VARIABLES { level }; DESCRIPTION \"t\"",
        "ENTERPRISE acme, VARIABLES { level }",
        "ENTERPRISE: acme STATUS mandatory",
        "ENTERPRISE acme VARIABLE { level } DESCRIPTION \"t\"",
        "ENTERPRISE acme \"t\"",
        "ENTERPRISE acme DESCRIPTION: \"t\"",
        "ENTERPRISE acme DESCRIPTION \"t\" REFERENCE",
        "ENTERPRISE { acme VARIABLES { 5 }",
        "ENTERPRISE { acme } VARIABLES { 5 }",
    ] {
        let last = "last TRAP-TYPE ENTERPRISE acme ::= 6";
        let level = scalar("level", "acme 1");
        let (compiled, text) = compile(&format!("{level}down TRAP-TYPE {clauses} ::= 5\n{last}"));
        let expected = if clauses.starts_with("ENTERPRISE { acme V") {
            ""
        } else {
            "ACME-MIB::down"
        };
        assert_eq!(name(&compiled, &[0, 5]), expected, "{clauses}");
        assert_eq!(name(&compiled, &[0, 6]), "ACME-MIB::last", "{clauses}");
        let line = line_of(&text, "down TRAP-TYPE");
        assert_eq!(compiled.findings("parse_error")[0].1, line, "{clauses}");
    }
}

/// An enterprise that the parser cannot keep gives no OID, not that of a part of it.
#[test]
fn a_trap_never_gets_the_oid_of_a_part_of_its_enterprise() {
    for (enterprise, expected) in [
        ("{ acme }", "ACME-MIB::down"),
        ("{ acme 7 }", ""),
        ("acme 7", ""),
        ("acme.7", ""),
        ("acme.level", ""),
        ("ACME-MIB.acme", ""),
        ("acme(7)", ""),
        ("acme level", ""),
    ] {
        let trap = format!("down TRAP-TYPE ENTERPRISE {enterprise} DESCRIPTION \"t\" ::= 5");
        let (compiled, _) = compile(&trap);
        assert_eq!(name(&compiled, &[0, 5]), expected, "{enterprise}");
        let errors = compiled.findings("parse_error").len();
        assert_eq!(errors == 0, !expected.is_empty(), "{enterprise}");
    }
}

/// The mark is reported, and the definition is read. An unfinished definition before it does
/// not get its OID.
#[test]
fn a_stray_mark_after_a_name_is_skipped() {
    for (definition, kind) in [
        ("tank, OBJECT IDENTIFIER ::= { acme 1 }", Kind::Node),
        ("tank; OBJECT IDENTIFIER ::= { acme 1 }", Kind::Node),
        (
            "tank: OBJECT-TYPE SYNTAX INTEGER ACCESS read-only STATUS mandatory ::= { acme 1 }",
            Kind::Scalar,
        ),
    ] {
        for before in [
            "",
            "open OBJECT IDENTIFIER ::=\n",
            "open TRAP-TYPE ENTERPRISE\n",
        ] {
            let (compiled, text) = compile(&format!("{before}{definition}"));
            let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
            assert_eq!(
                (entry.name(), entry.kind()),
                ("tank", kind),
                "{before}{definition}"
            );
            let line = line_of(&text, definition);
            let errors = compiled.findings("parse_error");
            assert!(errors.iter().any(|error| error.1 == line), "{errors:?}");
        }
    }
    let (compiled, _) = compile(&format!(
        "{}Levels, ::= INTEGER {{ low(1) }}",
        scalar("level", "acme 1").replace("Integer32", "Levels")
    ));
    let level = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
    assert_eq!(level.enumeration().unwrap().label(1), Some("low"));
}

/// A name with a dot is no name, and its last part is not the name of the definition.
#[test]
fn a_dot_in_a_name_costs_only_that_definition() {
    for before in ["", "open OBJECT IDENTIFIER ::=\n"] {
        for definition in [
            scalar("acme.port", "acme 1"),
            "a.acme.port OBJECT IDENTIFIER ::= { acme 1 }\n".to_string(),
            "acme.port TRAP-TYPE ENTERPRISE acme ::= 1\n".to_string(),
        ] {
            let last = scalar("last", "acme 2");
            let (compiled, text) = compile(&format!("{before}{definition}{last}"));
            let names = [&[1][..], &[0, 1], &[2]].map(|oid| name(&compiled, oid));
            assert_eq!(names, ["", "", "ACME-MIB::last"], "{before}{definition}");
            let expected = (line_of(&text, "acme.port"), "\"acme.port\" is not a name");
            let errors = compiled.findings("parse_error");
            assert!(
                errors.iter().any(|it| (it.1, it.3) == expected),
                "{errors:?}"
            );
        }
    }
}

/// `{ up(1), down(2) }` would be the OID 1.2. The first OID counts, also when the text goes on.
#[test]
fn a_list_in_a_clause_is_not_the_oid_of_its_object() {
    let object = scalar("tank", "acme 1").replace("Integer32", "INTEGER { up(1), down(2) }");
    for (before, after) in [
        ("INTEGER {", "INTEGER ::= {"),
        ("::=", "DEFVAL ::= { up(1), down(2) } ::="),
        ("::=", "DEFVAL ::= { acme } ::="),
        (
            "::= { acme 1 }",
            "? ? } ::= { acme 1 } REFERENCE \"x\" ::= { acme 2 }",
        ),
    ] {
        let (compiled, _) = compile(&object.replace(before, after));
        let names = [&[1][..], &[2]].map(|oid| name(&compiled, oid));
        assert_eq!(names, ["ACME-MIB::tank", ""], "{after}");
        assert_eq!(compiled.name(&[1, 2]), "", "{after}");
        assert_eq!(name(&compiled, &[]), "ACME-MIB::acme", "{after}");
    }
}

/// With a brace too early, the steps in front of it are the OID of something else. A new line
/// is the rest of another definition.
#[test]
fn an_oid_does_not_end_in_front_of_more_steps() {
    for steps in [
        "acme 5 } 6",
        "acme 5 } 6 7",
        "acme 5 } 6 step(7) 8",
        "acme 5 } step(6) 7",
        "acme 5 } step 6",
        "acme 5 } step",
    ] {
        let open = format!("open OBJECT IDENTIFIER ::= {{ {steps} }}\n");
        let below = scalar("below", "open 9") + &scalar("last", "acme 8");
        let (compiled, _) = compile(&format!("{open}{below}"));
        let names = [&[5][..], &[5, 9], &[8]].map(|oid| name(&compiled, oid));
        assert_eq!(names, ["", "", "ACME-MIB::last"], "{steps}");
        assert_eq!(compiled.findings("unresolved_object").len(), 2, "{steps}");
    }
    // The OID of a definition that is damaged too is not taken instead.
    let other = "other} IDENTIFIER ::= { acme 6 }";
    let (compiled, _) = compile(&format!(
        "open OBJECT IDENTIFIER ::= {{ acme 5 }} 6 }}\n{other}"
    ));
    let names = [&[5][..], &[6]].map(|oid| name(&compiled, oid));
    assert_eq!(names, ["", ""]);
    for after in [
        "}",
        "7",
        "\n 7 }",
        "\n acme 7 }",
        "next } OBJECT IDENTIFIER ::= { acme 6 }",
    ] {
        let (compiled, _) = compile(&format!("tank OBJECT IDENTIFIER ::= {{ acme 5 }} {after}"));
        assert_eq!(name(&compiled, &[5]), "ACME-MIB::tank", "{after}");
    }
}

/// Every definition here is read as if the mark `~` were not there.
#[test]
fn a_stray_mark_does_not_cost_a_definition_its_kind() {
    let body = "\
root MODULE-IDENTITY LAST-UPDATED ~ \"202601020000Z\" ORGANIZATION \"o\" ~ \
CONTACT-INFO \"c\" DESCRIPTION \"d\" ~ REVISION ~ \"202601020000Z\" DESCRIPTION ~ \"r\" ~ \
::= { acme 1 }
Hint ::= ~ TEXTUAL-CONVENTION ~ DISPLAY-HINT ~ \"d\" ~ STATUS ~ current ~ DESCRIPTION \"x\" ~ \
REFERENCE ~ \"r\" ~ SYNTAX ~ Integer32
table OBJECT-TYPE SYNTAX SEQUENCE OF ~ Row MAX-ACCESS ~ not-accessible ~ STATUS ~ current ~ \
DESCRIPTION ~ \"t\" ::= { acme 2 }
row OBJECT-TYPE ~ SYNTAX ~ Row ~ MAX-ACCESS not-accessible STATUS current DESCRIPTION \"r\" ~ \
REFERENCE \"r\" ~ INDEX ~ { ~ index ~ } ~ ::= { table 1 }
Row ::= SEQUENCE { ~ index ~ Integer32, level Hint }
index OBJECT-TYPE SYNTAX Integer32 MAX-ACCESS read-only STATUS current DESCRIPTION \"i\" \
::= { row 1 }
level OBJECT-TYPE SYNTAX INTEGER { ~ low(1), ~ high(2) ~ } ~ UNITS ~ \"u\" ~ \
MAX-ACCESS read-only STATUS current DESCRIPTION \"l\" ~ DEFVAL ~ { low ~ } ~ ::= { row 2 }
high NOTIFICATION-TYPE ~ OBJECTS ~ { ~ index ~ } ~ STATUS ~ current DESCRIPTION ~ \"n\" ~ \
REFERENCE \"r\" ~ ::= { acme 0 3 }
group OBJECT-GROUP ~ OBJECTS { index, ~ level } ~ STATUS current ~ DESCRIPTION \"g\" \
::= { acme 4 }
all MODULE-COMPLIANCE ~ STATUS current DESCRIPTION \"a\" ~ MODULE ~ MANDATORY-GROUPS { ~ group } \
~ GROUP ~ group ~ DESCRIPTION \"g\" ~ OBJECT ~ level ~ SYNTAX Hint ~ WRITE-SYNTAX Hint ~ \
MIN-ACCESS ~ read-only ~ DESCRIPTION \"o\" ~ ::= { acme 5 }
agent AGENT-CAPABILITIES PRODUCT-RELEASE ~ \"p\" ~ STATUS current DESCRIPTION \"a\" ~ \
SUPPORTS ~ ACME-MIB ~ INCLUDES { group } ~ VARIATION ~ level ~ ACCESS ~ read-only ~ \
CREATION-REQUIRES { index } ~ DEFVAL { 1 } ~ DESCRIPTION \"v\" ::= { acme 6 }
down TRAP-TYPE ~ ENTERPRISE ~ acme ~ VARIABLES ~ { index } ~ DESCRIPTION ~ \"t\" ~ \
REFERENCE \"r\" ~ ::= ~ 7
";
    let parts: Vec<_> = body.split('~').collect();
    // Everything that the detail file says about the names of the module.
    let entries = |body: &str| {
        let (compiled, text) = compile(body);
        let mut entries = compiled.detail();
        entries.retain(|line| line["type"] == "oid" && line["module"] == "ACME-MIB");
        for entry in &mut entries {
            // The syntax is the text of the file, also with a stray mark.
            if let Some(syntax) = entry.get("syntax").and_then(Value::as_str) {
                entry["syntax"] = syntax.replace([' ', '.', ',', ';', ':'], "").into();
            }
        }
        let errors = compiled.findings("parse_error");
        assert!(errors.len() <= 1, "{text}: {errors:?}");
        (entries, errors.len())
    };
    let (expected, errors) = entries(&parts.concat());
    let kinds: Vec<_> = expected.iter().map(|line| &line["kind"]).collect();
    let written = "node notification notification module-identity table row column column group \
        compliance capabilities";
    assert_eq!(kinds, written.split(' ').collect::<Vec<_>>());
    assert_eq!(errors, 0);
    let check = |damaged: &str, mark: &str, context: &str| {
        let (entries, errors) = entries(damaged);
        let changed = entries.iter().find(|entry| !expected.contains(entry));
        assert_eq!(
            (changed, entries.len()),
            (None, expected.len()),
            "{context}"
        );
        // A comma behind the last name of a list is no error.
        assert!(errors == 1 || mark == ",", "{context}");
    };
    for at in 1..parts.len() {
        for mark in [",", ";", ":", "."] {
            let damaged = [parts[..at].concat(), parts[at..].concat()].join(mark);
            let near = &parts[at - 1..=at];
            check(&damaged, mark, &format!("{mark} in {near:?}"));
        }
    }
    // Between two names, a mark stands for the comma, but a dot can belong to a name.
    for mark in [";", ":"] {
        let damaged = parts
            .concat()
            .replace("{ index,  level }", &format!("{{ index{mark} level }}"));
        assert_ne!(damaged, parts.concat());
        check(&damaged, mark, mark);
    }
}

#[test]
fn a_default_value_does_not_cost_the_object_its_kind() {
    let labels = "INTEGER { FALSE(0), TRUE(1) }";
    for (syntax, value, errors) in [
        (labels, "TRUE }", 0),
        ("BITS { NULL(0), a(1) }", "{ NULL, a } }", 0),
        ("OBJECT IDENTIFIER", "{ acme current(5) 1 } }", 0),
        ("IpAddress", "0.0.0.0 }", 1),
        ("IpAddress", "{ 0.0.0.0 } }", 1),
        ("BITS { a(0), b(1) }", "{ a b, a } }", 1),
        ("BITS { a(0), b(1) }", "{ a, 5 } }", 1),
        ("Integer32", "( 5 ) }", 1),
        ("Integer32", "5 { 6 } 7 }", 1),
        // Without the last brace.
        (labels, "TRUE", 1),
        ("Integer32", "5 { 6 }", 1),
        ("BITS { a(0), b(1) }", "{ a, b }", 1),
        ("BITS { a(0), b(1) }", "{ a, ( }", 2),
    ] {
        let level = scalar("level", "acme 1").replace("Integer32", syntax);
        let level = level.replace("::=", &format!("DEFVAL {{ {value} ::="));
        let (compiled, text) = compile(&format!("{level}{}", scalar("last", "acme 2")));
        let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
        assert_eq!(
            (entry.name(), entry.kind()),
            ("level", Kind::Scalar),
            "{value}"
        );
        assert_eq!(name(&compiled, &[2]), "ACME-MIB::last", "{value}");
        let lines: Vec<_> = compiled
            .findings("parse_error")
            .iter()
            .map(|it| it.1)
            .collect();
        assert_eq!(lines, vec![line_of(&text, "DEFVAL"); errors], "{value}");
    }
}

#[test]
fn a_compliance_can_name_a_module_with_a_lowercase_name() {
    let compliance = "all MODULE-COMPLIANCE STATUS current DESCRIPTION \"a\" \
        MODULE acme-Base-MIB MANDATORY-GROUPS { group } ::= { acme 5 }";
    let (compiled, _) = compile(compliance);
    let detail = compiled.detail();
    let all = detail.iter().find(|line| line["name"] == "all").unwrap();
    assert_eq!(all["kind"], "compliance");
    assert_eq!(compiled.findings("parse_error"), []);
}
