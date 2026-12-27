//! What a module name means when several packs have a module with it.

use crate::fixtures::{Collection, Compiled, enterprise, line_of, module_text, scalar_module};

/// `name` at `{ base 5 }`, where `base` is imported from `from`.
fn reader(module: &str, name: &str, base: &str, from: &str) -> String {
    format!(
        "{module} DEFINITIONS ::= BEGIN IMPORTS {base} FROM {from};\n\
         {name} OBJECT IDENTIFIER ::= {{ {base} 5 }}\nEND\n"
    )
}

fn node(module: &str, name: &str, oid: &str) -> String {
    module_text(module, &format!("{name} OBJECT IDENTIFIER ::= {{ {oid} }}"))
}

fn files<const N: usize>(texts: &[String; N]) -> [(String, &str); N] {
    std::array::from_fn(|number| (format!("{number}.mib"), texts[number].as_str()))
}

/// Packs as (name, class, texts), in the order of the manifest.
fn compile<const N: usize>(packs: &[(&str, &str, [String; N])]) -> Compiled {
    let mut collection = Collection::new();
    for (name, class, texts) in packs {
        let files = files(texts);
        let files = files.each_ref().map(|(file, text)| (file.as_str(), *text));
        collection = collection.pack(name, class, &files);
    }
    collection.compile()
}

/// FOREIGN-MIB needs the DEEP-MIB of its own pack, and only one can be used. The names of the
/// modules must not decide about it.
#[test]
fn another_vendor_does_not_decide_which_module_an_import_gets() {
    let none = String::new;
    for sibling in ["AAA-MIB", "ZZZ-MIB"] {
        for foreign in ["AA-FOREIGN-MIB", "ZZ-FOREIGN-MIB"] {
            let compiled = compile(&[
                (
                    "other",
                    "vendor",
                    [
                        node("DEEP-MIB", "deep", "enterprises 99002"),
                        reader(foreign, "foreign", "deep", "DEEP-MIB"),
                        none(),
                    ],
                ),
                (
                    "standard",
                    "standard",
                    [
                        node("DEEP-MIB", "deep", "enterprises 99001"),
                        reader("LEVEL-MIB", "level", "deep", "DEEP-MIB"),
                        none(),
                    ],
                ),
                (
                    "acme",
                    "vendor",
                    [
                        reader("DIRECT-MIB", "direct", "deep", "DEEP-MIB"),
                        reader("MIDDLE-MIB", "middle", "level", "LEVEL-MIB"),
                        reader(sibling, "sibling", "foreign", foreign),
                    ],
                ),
            ]);
            // `level` and `direct` have one OID, and the standard name wins.
            assert_eq!(
                compiled.name(&enterprise(&[99001, 5, 5])),
                "MIDDLE-MIB::middle",
                "{sibling} {foreign}"
            );
            let conflicts = compiled.findings("name_conflict");
            let direct: Vec<_> = conflicts.iter().filter(|f| f.2 == "direct").collect();
            assert!(direct[0].3.contains("99001.5 "), "{direct:?}");
            let copies = compiled.findings("import_from_other_copy");
            assert_eq!(copies.len(), 1, "{copies:?}");
            assert_eq!((copies[0].0, copies[0].2), ("other/1.mib", "DEEP-MIB"));
        }
    }
}

/// The import of an old name leads to the old and to the new module, wherever they are, but
/// to an unrelated pack only when the pack and the standard modules have neither.
#[test]
fn an_old_module_name_stands_for_two_modules_in_any_related_pack() {
    let text = "ACME-MIB DEFINITIONS ::= BEGIN IMPORTS older, newer FROM RFC-1213;\n\
        a OBJECT IDENTIFIER ::= { older 5 }\nb OBJECT IDENTIFIER ::= { newer 5 }\nEND\n";
    for (old_in, new_in, has_old, has_new) in [
        ("acme", "acme", true, true),
        ("acme", "standard", true, true),
        ("standard", "acme", true, true),
        ("standard", "standard", true, true),
        ("acme", "other", true, false),
        ("standard", "other", true, false),
        ("other", "acme", false, true),
        ("other", "standard", false, true),
        ("other", "other", true, true),
    ] {
        let old = node("RFC-1213", "older", "enterprises 99001");
        let new = node("RFC1213-MIB", "newer", "enterprises 99002");
        let packs = [
            ("other", "vendor"),
            ("standard", "standard"),
            ("acme", "vendor"),
        ];
        let packs = packs.map(|(pack, class)| {
            let here = |place: &str, text: &String| match place == pack {
                true => text.clone(),
                false => String::new(),
            };
            let own = here("acme", &text.to_string());
            (pack, class, [here(old_in, &old), here(new_in, &new), own])
        });
        let compiled = compile(&packs);
        let case = format!("{old_in} {new_in}");
        let name = |found| {
            if found {
                ("ACME-MIB::a", "ACME-MIB::b")
            } else {
                ("", "")
            }
        };
        assert_eq!(
            compiled.name(&enterprise(&[99001, 5])),
            name(has_old).0,
            "{case}"
        );
        assert_eq!(
            compiled.name(&enterprise(&[99002, 5])),
            name(has_new).1,
            "{case}"
        );
        let missing = compiled.findings("missing_import");
        assert_eq!(
            missing.len(),
            usize::from(!has_old) + usize::from(!has_new),
            "{case}"
        );
        // The report names the module that was read.
        let read = missing
            .iter()
            .filter(|it| it.3.contains("read as \"RFC1213-MIB\""));
        assert_eq!(read.count(), usize::from(!has_old), "{case}");
        let foreign = compiled.findings("import_from_other_pack").len();
        assert_eq!(
            foreign,
            if has_old && old_in == "other" { 2 } else { 0 },
            "{case}"
        );
    }
}

/// The compiler brings SNMPv2-SMI, so no pack needs it. The copy of another vendor, or its
/// module with the old name, is not what the own modules mean.
#[test]
fn another_vendor_does_not_replace_a_module_that_the_compiler_brings() {
    let wrong = |module: &str| {
        format!(
            "{module} DEFINITIONS ::= BEGIN\nenterprises OBJECT IDENTIFIER ::= {{ iso 9 }}\nEND\n"
        )
    };
    for name in ["SNMPv2-SMI", "SNMPv2-SMI-v1"] {
        let compiled = compile(&[
            (
                "other",
                "vendor",
                [
                    wrong(name),
                    reader("FOREIGN-MIB", "foreign", "enterprises", name),
                ],
            ),
            (
                "acme",
                "vendor",
                [
                    reader("ACME-MIB", "acme", "enterprises", name),
                    reader("MIDDLE-MIB", "middle", "foreign", "FOREIGN-MIB"),
                ],
            ),
        ]);
        assert_eq!(compiled.name(&enterprise(&[5])), "ACME-MIB::acme", "{name}");
        let copies = compiled.findings("import_from_other_copy");
        let files: Vec<&str> = copies.iter().map(|finding| finding.0).collect();
        assert_eq!(files, ["other/1.mib"], "{name}: {copies:?}");
    }
}

/// ACME-MIB uses names of SNMPv2-SMI without an import, and nothing in its pack names that
/// module. The copy that another vendor uses does not say what they mean.
#[test]
fn another_vendor_does_not_decide_about_names_that_need_no_import() {
    let copy = "SNMPv2-SMI DEFINITIONS ::= BEGIN\n\
        enterprises OBJECT IDENTIFIER ::= { iso org(3) dod(6) internet(1) private(4) 1 }\n\
        acme OBJECT IDENTIFIER ::= { enterprises 99998 }\nEND\n";
    let acme = "ACME-MIB DEFINITIONS ::= BEGIN IMPORTS enterprises FROM RFC1155-SMI;\n\
        tank OBJECT IDENTIFIER ::= { enterprises acme(99999) 1 }\n\
        pump OBJECT IDENTIFIER ::= { acme 2 }\nEND\n";
    let middle = reader("MIDDLE-MIB", "middle", "foreign", "FOREIGN-MIB");
    let foreign = reader("FOREIGN-MIB", "foreign", "enterprises", "SNMPv2-SMI");
    let compiled = compile(&[
        ("other", "vendor", [copy.to_string(), foreign]),
        ("acme", "vendor", [acme.to_string(), middle]),
    ]);
    assert_eq!(compiled.name(&enterprise(&[99999, 2])), "ACME-MIB::pump");
    assert_eq!(compiled.name(&enterprise(&[99998, 2])), "");
    let copies = compiled.findings("import_from_other_copy");
    let files: Vec<&str> = copies.iter().map(|finding| finding.0).collect();
    assert_eq!(files, ["other/1.mib"], "{copies:?}");
}

/// Only another vendor has the module that replaced RFC-1213, and MIDDLE-MIB brings it. The
/// report tells which symbols come from there.
#[test]
fn a_symbol_from_the_replacement_of_another_vendor_is_reported() {
    let old = "older OBJECT IDENTIFIER ::= { enterprises 99001 }";
    let new = "newer OBJECT IDENTIFIER ::= { enterprises 99002 }";
    let imported = |imports: &str, name: &str| {
        let import = format!("IMPORTS {imports};");
        (import, format!("a OBJECT IDENTIFIER ::= {{ {name} 6 }}"))
    };
    let qualified = |body: &str| {
        let import = "IMPORTS enterprises FROM RFC1155-SMI;".to_string();
        (import, body.to_string())
    };
    let twice = |first: &str| {
        let last = "a OBJECT IDENTIFIER ::= { enterprises 99004 6 }";
        qualified(&format!("a OBJECT IDENTIFIER ::= {{ {first} }}\n{last}"))
    };
    let newer = "a OBJECT IDENTIFIER ::= { RFC-1213.newer 6 }";
    let too_long = newer.replace("{ RFC", &format!("{{ enterprises {}RFC", "1 ".repeat(123)));
    // The modules, the number that `a` is below, and the lines that are reported.
    let cases = [
        // Each symbol goes by itself.
        (
            old,
            new,
            imported("older,\nnewer FROM RFC-1213", "newer"),
            Some(99002),
            vec![2],
        ),
        (
            old,
            new,
            imported("older FROM RFC-1213", "older"),
            Some(99001),
            vec![],
        ),
        // The first import that has the symbol counts, and only once.
        (
            old,
            new,
            imported("newer FROM RFC-1213\nnewer FROM RFC-1213", "newer"),
            Some(99002),
            vec![1],
        ),
        (
            old,
            new,
            imported("newer FROM RFC-1213\nnewer FROM RFC1213-MIB", "newer"),
            Some(99002),
            vec![1],
        ),
        (
            old,
            new,
            imported("newer FROM RFC1213-MIB\nnewer FROM RFC-1213", "newer"),
            Some(99002),
            vec![],
        ),
        // The name of the module stands in front of the symbol.
        (old, new, qualified(newer), Some(99002), vec![2]),
        (
            old,
            new,
            qualified("a OBJECT IDENTIFIER ::= { RFC-1213.older 6 }"),
            Some(99001),
            vec![],
        ),
        (
            old,
            new,
            qualified("a OBJECT IDENTIFIER ::= { RFC-1213.newer(7) 6 }"),
            Some(99002),
            vec![2],
        ),
        // Behind another step, the number decides and not the name.
        (
            old,
            new,
            qualified("a OBJECT IDENTIFIER ::= { enterprises RFC-1213.newer(99003) 6 }"),
            Some(99003),
            vec![],
        ),
        // The symbol is a label of the new module.
        (
            old,
            "other OBJECT IDENTIFIER ::= { enterprises newer(99002) 1 }",
            qualified(newer),
            Some(99002),
            vec![2],
        ),
        // The old module has the symbol, but it has no OID there.
        (
            "newer OBJECT IDENTIFIER ::= { missing 1 }",
            new,
            qualified(newer),
            None,
            vec![],
        ),
        // The OID is too long in front of the symbol, which is not looked up.
        (old, new, qualified(&too_long), None, vec![]),
        // Only the last `a` counts, but a label of the first one is used.
        (
            old,
            new,
            twice("RFC-1213.newer label(7) 1"),
            Some(99004),
            vec![2],
        ),
        (old, new, twice("RFC-1213.newer(7) 6"), Some(99004), vec![]),
        (
            old,
            new,
            twice("enterprises label(99005) RFC-1213.newer"),
            Some(99004),
            vec![],
        ),
    ];
    for (old, new, (imports, body), number, lines) in cases {
        let acme = format!("ACME-MIB DEFINITIONS ::= BEGIN {imports}\n{body}\nEND\n");
        let compiled = compile(&[
            (
                "other",
                "vendor",
                [
                    module_text("RFC1213-MIB", new),
                    reader("FOREIGN-MIB", "foreign", "enterprises", "RFC1213-MIB"),
                    String::new(),
                ],
            ),
            (
                "acme",
                "vendor",
                [
                    module_text("RFC-1213", old),
                    acme.clone(),
                    reader("MIDDLE-MIB", "middle", "foreign", "FOREIGN-MIB"),
                ],
            ),
        ]);
        if let Some(number) = number {
            let name = compiled.name(&enterprise(&[number, 6]));
            assert_eq!(name, "ACME-MIB::a", "{acme}");
        }
        let findings = compiled.findings("import_from_other_pack");
        let taken =
            "newer is not in it and is taken from RFC1213-MIB in pack other, file other/0.mib";
        let taken = findings.iter().filter(|it| it.3 == taken);
        let expected = lines.iter().map(|&line| ("acme/1.mib", line, "RFC-1213"));
        let reported: Vec<_> = taken.map(|it| (it.0, it.1, it.2)).collect();
        assert_eq!(reported, Vec::from_iter(expected), "{acme} {findings:?}");
    }
}

/// Conformance references report the selected alias at each use. Neither the local
/// older symbol nor the unrelated global symbol comes from the replacement.
#[test]
fn conformance_reports_only_symbols_taken_from_the_replacement() {
    let new = module_text(
        "RFC1213-MIB",
        r#"
newer OBJECT-TYPE SYNTAX Integer32 MAX-ACCESS read-only STATUS current DESCRIPTION "x" ::= { enterprises 99002 }
items OBJECT-GROUP OBJECTS { newer } STATUS current DESCRIPTION "x" ::= { enterprises 99003 }"#,
    );
    let body = r#"ACME-MIB DEFINITIONS ::= BEGIN
IMPORTS enterprises FROM SNMPv2-SMI AGENT-CAPABILITIES, MODULE-COMPLIANCE FROM SNMPv2-CONF;
agent AGENT-CAPABILITIES PRODUCT-RELEASE "1" STATUS current DESCRIPTION "a"
SUPPORTS RFC-1213 INCLUDES { items }
VARIATION newer ACCESS read-only
CREATION-REQUIRES { newer, older, unrelated } DESCRIPTION "v" ::= { enterprises 99005 }
all MODULE-COMPLIANCE STATUS current DESCRIPTION "a" MODULE RFC-1213
MANDATORY-GROUPS { items }
GROUP items DESCRIPTION "g"
OBJECT newer MIN-ACCESS read-only DESCRIPTION "o" ::= { enterprises 99006 }
END"#;
    let middle = reader("MIDDLE-MIB", "middle", "foreign", "FOREIGN-MIB")
        .replace("IMPORTS", "IMPORTS unrelated FROM GLOBAL-MIB");
    let compiled = compile(&[
        (
            "other",
            "vendor",
            [
                new,
                reader("FOREIGN-MIB", "foreign", "enterprises", "RFC1213-MIB"),
                node("GLOBAL-MIB", "unrelated", "enterprises 99009"),
            ],
        ),
        (
            "acme",
            "vendor",
            [
                node("RFC-1213", "older", "enterprises 99001"),
                body.to_string(),
                middle,
            ],
        ),
    ]);
    let reported: Vec<_> = compiled
        .findings("import_from_other_pack")
        .into_iter()
        .filter(|it| it.0 == "acme/1.mib" && it.2 == "RFC-1213")
        .map(|it| (it.1, it.3.split_whitespace().next().unwrap()))
        .collect();
    assert_eq!(
        reported,
        [
            (4, "items"),
            (5, "newer"),
            (6, "newer"),
            (8, "items"),
            (9, "items"),
            (10, "newer"),
        ]
    );
}

/// ACOM-MIB has the same text in two packs, but means another SHARED-MIB in each.
#[test]
fn a_copy_with_the_same_text_is_reported_when_its_imports_differ() {
    for (second, reported) in [(99002, 1), (99001, 0)] {
        let shared = |number| node("SHARED-MIB", "shared", &format!("enterprises {number}"));
        let acom = || reader("ACOM-MIB", "acom", "shared", "SHARED-MIB");
        let compiled = compile(&[
            ("north", "vendor", [shared(99001), acom(), String::new()]),
            (
                "south",
                "vendor",
                [
                    shared(second),
                    acom(),
                    reader("PUMP-MIB", "pump", "acom", "ACOM-MIB"),
                ],
            ),
            (
                "acme",
                "vendor",
                [
                    reader("ACME-MIB", "acme", "acom", "ACOM-MIB"),
                    reader("TANK-MIB", "tank", "pump", "PUMP-MIB"),
                    String::new(),
                ],
            ),
        ]);
        assert_eq!(
            compiled.name(&enterprise(&[99001, 5, 5, 5])),
            "TANK-MIB::tank"
        );
        let copies = compiled.findings("import_from_other_copy");
        assert_eq!(copies.len(), reported, "{copies:?}");
        if let [(file, _, name, reason)] = copies[..] {
            assert_eq!((file, name), ("south/1.mib", "SHARED-MIB"));
            let expected = "the copy in pack north, file north/0.mib is used, not the one in \
                pack south, file south/0.mib";
            assert_eq!(reason, expected);
        }
    }
}

/// PUMP-MIB is in another pack and named only inside OIDs.
#[test]
fn a_module_that_is_named_only_in_an_oid_is_found_in_every_pack() {
    let text = "ACME-MIB DEFINITIONS ::= BEGIN IMPORTS enterprises FROM SNMPv2-SMI;\n\
        below OBJECT IDENTIFIER ::= { PUMP-MIB.pumps 5 }\n\
        beside OBJECT IDENTIFIER ::= { enterprises PUMP-MIB.pumps(99002) 5 }\nEND\n";
    let node = |name, oid| node("PUMP-MIB", name, oid);
    for (class, pump, below, label) in [
        ("standard", node("pumps", "enterprises 99001"), true, ""),
        ("vendor", node("pumps", "enterprises 99001"), true, ""),
        ("vendor", node("pumps", "missing 1"), false, ""),
        (
            "vendor",
            node("other", "enterprises 1"),
            false,
            "PUMP-MIB::pumps",
        ),
        ("vendor", String::new(), false, "PUMP-MIB::pumps"),
    ] {
        let case = format!("{class}: {pump}");
        let compiled = compile(&[
            ("acme", "vendor", [text.to_string()]),
            ("other", class, [pump.clone()]),
        ]);
        let expected = if below { "ACME-MIB::below" } else { "" };
        assert_eq!(compiled.name(&enterprise(&[99001, 5])), expected, "{case}");
        assert_eq!(compiled.name(&enterprise(&[99002])), label, "{case}");
        assert_eq!(compiled.name(&enterprise(&[99002, 5])), "ACME-MIB::beside");

        assert_eq!(compiled.findings("missing_import"), [], "{case}");
        let unresolved = compiled.findings("unresolved_object");
        let unresolved = unresolved.iter().filter(|finding| finding.2 == "below");
        assert_eq!(unresolved.count(), usize::from(!below), "{case}");
        let foreign = compiled.findings("import_from_other_pack");
        let foreign: Vec<_> = foreign.iter().map(|f| (f.0, f.1, f.2)).collect();
        let reported = [("acme/0.mib", line_of(text, "below"), "PUMP-MIB")];
        let expected: &[_] = if class == "vendor" && !pump.is_empty() {
            &reported
        } else {
            &[]
        };
        assert_eq!(foreign, expected, "{case}");
    }
}

/// Only the module that replaced the old one exists, and no import names either.
#[test]
fn an_old_module_name_in_an_oid_leads_to_the_new_module() {
    let text = "ACME-MIB DEFINITIONS ::= BEGIN\n\
        below OBJECT IDENTIFIER ::= { RFC-1213.pumps 5 }\nEND\n";
    for (class, foreign) in [("standard", 0), ("vendor", 1)] {
        let compiled = compile(&[
            ("acme", "vendor", [text.to_string()]),
            (
                "other",
                class,
                [node("RFC1213-MIB", "pumps", "enterprises 99001")],
            ),
        ]);
        assert_eq!(compiled.name(&enterprise(&[99001, 5])), "ACME-MIB::below");
        let reported = compiled.findings("import_from_other_pack");
        assert_eq!(reported.len(), foreign, "{reported:?}");
        assert_eq!(compiled.findings("unresolved_object"), []);
    }
}

/// A definition that is not used needs no module, except for the labels in its OID, which are
/// kept.
#[test]
fn a_repeated_definition_that_is_not_used_needs_a_module_only_for_its_labels() {
    for (steps, needed) in [("5", false), ("5 valve(2) 3", true)] {
        let text = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN IMPORTS enterprises FROM SNMPv2-SMI;\n\
             tank OBJECT IDENTIFIER ::= {{ PUMP-MIB.pumps {steps} }}\n\
             tank OBJECT IDENTIFIER ::= {{ enterprises 99999 }}\nEND\n"
        );
        let compiled = compile(&[
            ("acme", "vendor", [text]),
            (
                "other",
                "vendor",
                [scalar_module("PUMP-MIB", "pumps", 99001)],
            ),
        ]);
        assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::tank");
        let label = compiled.name(&enterprise(&[99001, 1, 5, 2]));
        assert_eq!(label, if needed { "ACME-MIB::valve" } else { "" });
        let foreign = compiled.findings("import_from_other_pack").len();
        assert_eq!(foreign, usize::from(needed), "{steps}");
    }
}
