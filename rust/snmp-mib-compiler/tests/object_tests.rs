//! What the catalog and the report say about tables, rows, columns and the objects of a
//! notification.

use crate::fixtures::{Collection, Compiled, enterprise, module_text, scalar};
use snmp_mib::Kind;

fn table(rest: &str) -> String {
    let object = |name: &str, syntax: &str, oid: &str, rest: &str| {
        format!(
            "{name} OBJECT-TYPE SYNTAX {syntax} MAX-ACCESS not-accessible STATUS current \
             DESCRIPTION \"x\" {rest} ::= {{ {oid} }}\n"
        )
    };
    [
        "acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n".to_string(),
        object("tankTable", "SEQUENCE OF TankEntry", "acme 1", ""),
        object("tankEntry", "TankEntry", "tankTable 1", rest),
        "TankEntry ::= SEQUENCE { level Integer32 }\n".to_string(),
        scalar("level", "tankEntry 1"),
    ]
    .concat()
}

/// The kind in the catalog, which the detail file has too.
fn kind(compiled: &Compiled, oid: &[u32]) -> Kind {
    let oid = enterprise(oid);
    let kind = compiled.catalog.get(&oid).unwrap().kind();
    let dotted: Vec<String> = oid.iter().map(u32::to_string).collect();
    let detail = compiled.detail();
    let line = detail.iter().find(|line| line["oid"] == dotted.join("."));
    let written = line.unwrap()["kind"].as_str().unwrap().to_string();
    assert_eq!(written, format!("{kind:?}").to_lowercase());
    kind
}

/// A label inside an OID only names the step, and only the OID right above counts.
#[test]
fn an_object_is_a_column_only_right_below_a_row() {
    let body = [
        table("INDEX { level }"),
        scalar("labelled", "acme tankEntry(7) 1"),
        scalar("deep", "tankEntry 7 1"),
        scalar("low", "tankTable tankEntry(1) 2"),
    ];
    let compiled = Collection::single(&module_text("ACME-MIB", &body.concat())).compile();
    assert_eq!(kind(&compiled, &[99999, 1, 1, 1]), Kind::Column);
    assert_eq!(kind(&compiled, &[99999, 1, 1, 2]), Kind::Column);
    assert_eq!(kind(&compiled, &[99999, 7, 1]), Kind::Scalar);
    assert_eq!(kind(&compiled, &[99999, 1, 1, 7, 1]), Kind::Scalar);
}

/// The row can be in another module, with or without an INDEX.
#[test]
fn an_object_below_a_row_of_another_module_is_a_column() {
    for index in ["INDEX { level }", ""] {
        for (import, own) in [
            (" tankEntry FROM ACME-MIB", ""),
            (
                "",
                "tankEntry OBJECT IDENTIFIER ::= { enterprises 99999 1 1 }\n",
            ),
        ] {
            let more = format!("{own}{}", scalar("more", "tankEntry 2"));
            let more = module_text("MORE-MIB", &more);
            let more = more.replace("FROM SNMPv2-SMI", &format!("FROM SNMPv2-SMI{import}"));
            let acme = module_text("ACME-MIB", &table(index));
            let files = [("acme.mib", acme.as_str()), ("more.mib", &more)];
            let compiled = Collection::new().pack("acme", "vendor", &files).compile();
            assert_eq!(kind(&compiled, &[99999, 1, 1, 2]), Kind::Column, "{more}");
        }
    }
}

/// A scalar of B-MIB has the OID of the row. The names of the modules do not decide which of
/// them the column below means.
#[test]
fn an_object_that_shares_the_node_of_a_row_does_not_hide_it() {
    for (rows, own) in [("A-MIB", "Z-MIB"), ("Z-MIB", "A-MIB")] {
        let more = module_text("C-MIB", &scalar("more", "tankEntry 2"));
        let more = more.replace("IMPORTS", &format!("IMPORTS tankEntry FROM {rows}"));
        let files = [
            ("rows.mib", module_text(rows, &table("INDEX { level }"))),
            (
                "own.mib",
                module_text(own, &scalar("beside", "enterprises 99999 1 1")),
            ),
            ("more.mib", more),
        ];
        let files = files.each_ref().map(|(file, text)| (*file, text.as_str()));
        let compiled = Collection::new().pack("acme", "vendor", &files).compile();
        assert_eq!(kind(&compiled, &[99999, 1, 1, 2]), Kind::Column, "{rows}");
    }
}

/// As in one module, the row needs no INDEX.
#[test]
fn an_object_below_a_table_of_another_module_is_a_row() {
    let body = table("");
    let start = body.find("tankEntry OBJECT-TYPE").unwrap();
    let (tables, rows) = body.split_at(start);
    let import = "IMPORTS tankTable FROM ACME-MIB";
    let event = scalar("event", "tankTable 6").replace("read-only", "not-accessible");
    let rows = module_text("MORE-MIB", &format!("{rows}{event}")).replace("IMPORTS", import);
    let tables = module_text("ACME-MIB", tables);
    let files = [("acme.mib", tables.as_str()), ("more.mib", &rows)];
    let compiled = Collection::new().pack("acme", "vendor", &files).compile();
    assert_eq!(kind(&compiled, &[99999, 1, 1]), Kind::Row);
    assert_eq!(kind(&compiled, &[99999, 1, 1, 1]), Kind::Column);
    assert_eq!(kind(&compiled, &[99999, 1, 6]), Kind::Scalar);
}

/// The import fails, so the clause does not mean the object of OTHER-MIB. An identifier with
/// the OID of the object is that object.
#[test]
fn an_index_does_not_take_an_object_of_another_module_for_a_known_name() {
    let other = module_text("OTHER-MIB", &scalar("plain", "enterprises 99998 1"));
    let empty = module_text("EMPTY-MIB", "");
    let import = "IMPORTS plain FROM EMPTY-MIB ";
    let same = "plain OBJECT IDENTIFIER ::= { enterprises 99998 1 }\n";
    let node = "plain OBJECT IDENTIFIER ::= { acme 9 }\n";
    for clause in ["INDEX { plain }", "AUGMENTS { plain }"] {
        for (import, own, reported) in [
            (import, "", 1),
            ("IMPORTS ", "", 0),
            ("IMPORTS ", same, 0),
            ("IMPORTS ", node, 1),
        ] {
            let text = module_text("ACME-MIB", &format!("{}{own}", table(clause)));
            let text = text.replace("IMPORTS ", import);
            let files = [
                ("acme.mib", text.as_str()),
                ("empty.mib", &empty),
                ("other.mib", &other),
            ];
            let compiled = Collection::new().pack("acme", "vendor", &files).compile();
            let findings = compiled.findings("unresolved_reference");
            assert_eq!(
                findings.len(),
                reported,
                "{clause} {import}{own}: {findings:?}"
            );
        }
    }
}

/// The clauses of a row need objects, as the objects of a notification do.
#[test]
fn an_index_that_is_no_object_is_reported() {
    for (clause, reported) in [
        ("INDEX { level }", 0),
        ("INDEX { plain }", 1),
        ("AUGMENTS { plain }", 1),
    ] {
        let plain = "plain OBJECT IDENTIFIER ::= { acme 9 }\n";
        let text = module_text("ACME-MIB", &format!("{}{plain}", table(clause)));
        let compiled = Collection::single(&text).compile();
        let findings = compiled.findings("unresolved_reference");
        assert_eq!(findings.len(), reported, "{clause}: {findings:?}");
        let named = |reason: &str| reason.contains("\"plain\"") && reason.contains("tankEntry");
        assert!(findings.iter().all(|finding| named(finding.3)));
    }
}

/// A label or a trap of the module is no object, so the only object with the name counts.
#[test]
fn a_label_or_a_trap_does_not_hide_the_object_of_a_notification() {
    let level = module_text("LEVEL-MIB", &scalar("level", "enterprises 99998 1"));
    let trap = |number: &str| {
        format!(
            "level TRAP-TYPE ENTERPRISE acme VARIABLES {{ level }} DESCRIPTION \"x\" ::= {number}\n"
        )
    };
    for (own, oid) in [
        (
            "q OBJECT IDENTIFIER ::= { acme level(3) 1 }\n".to_string(),
            None,
        ),
        (trap("7"), Some([99999, 0, 7])),
        (trap("4294967296"), None),
    ] {
        let body = format!(
            "acme OBJECT IDENTIFIER ::= {{ enterprises 99999 }}\n{own}\
             up NOTIFICATION-TYPE OBJECTS {{ level }} STATUS current DESCRIPTION \"x\"\n\
             ::= {{ acme 0 1 }}\n"
        );
        let acme = module_text("ACME-MIB", &body);
        let files = [("acme.mib", acme.as_str()), ("level.mib", &level)];
        let compiled = Collection::new().pack("acme", "vendor", &files).compile();
        for oid in [Some([99999, 0, 1]), oid].into_iter().flatten() {
            let entry = compiled.catalog.get(&enterprise(&oid)).unwrap();
            let objects: Vec<&str> = entry.objects().map(|object| object.name()).collect();
            assert_eq!(objects, ["level"], "{own}");
        }
        assert_eq!(compiled.findings("unresolved_reference"), [], "{own}");
    }
}

/// On one line a comment would hide the text after it. Blanks and marks that the parser skips
/// are left out too.
#[test]
fn the_syntax_in_the_detail_file_has_no_comments() {
    let syntax = "INTEGER { -- states --\n up(1),   -- working\n down(-2) --- broken ----\n\
        -----\n , -- a -- odd(3)\u{1a}\u{feff}@ -- b\n }";
    let body = scalar("level", "enterprises 99999").replace("Integer32", syntax);
    for body in [body.clone(), body.replace('\n', "\r\n")] {
        let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
        let detail = compiled.detail();
        let line = detail.iter().find(|line| line["name"] == "level").unwrap();
        assert_eq!(line["syntax"], "INTEGER { up(1), down(-2) , odd(3) }");
    }
}

/// The label or the trap has the OID of one of two objects with its name. Only an identifier
/// would tell which of them is meant.
#[test]
fn a_label_or_a_trap_does_not_choose_between_two_objects() {
    let level = |module: &str, oid: &str| module_text(module, &scalar("level", oid));
    let label = "q OBJECT IDENTIFIER ::= { enterprises level(99997) 1 }\n";
    let trap = "level TRAP-TYPE ENTERPRISE acme ::= 7\n";
    let up = "up NOTIFICATION-TYPE OBJECTS { level } STATUS current DESCRIPTION \"x\"\n\
         ::= { acme 0 1 }\n";
    let old = "up TRAP-TYPE ENTERPRISE acme VARIABLES { level } DESCRIPTION \"x\" ::= 1\n";
    for (own, oid) in [
        (label, "enterprises 99997"),
        (trap, "enterprises 99999 0 7"),
    ] {
        let named = level("NAMED-MIB", oid);
        let other = level("OTHER-MIB", "enterprises 99998");
        for notification in [up, old] {
            for (others, found) in [(vec![&named], 1), (vec![&named, &other], 0)] {
                let body = format!(
                    "acme OBJECT IDENTIFIER ::= {{ enterprises 99999 }}\n{own}{notification}"
                );
                let acme = module_text("ACME-MIB", &body);
                let mut files = vec![("acme.mib", acme.as_str())];
                let names = ["named.mib", "other.mib"];
                files.extend(
                    names
                        .into_iter()
                        .zip(others.iter().map(|text| text.as_str())),
                );
                let compiled = Collection::new().pack("acme", "vendor", &files).compile();
                let entry = compiled.catalog.get(&enterprise(&[99999, 0, 1])).unwrap();
                assert_eq!(entry.objects().count(), found, "{acme}");
                let findings = compiled.findings("unresolved_reference");
                assert_eq!(findings.len(), 1 - found, "{acme}: {findings:?}");
            }
        }
    }
}
