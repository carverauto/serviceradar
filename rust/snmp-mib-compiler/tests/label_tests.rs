//! Names written inside an OID, as in `{ enterprises acme(99999) 1 }`.

use crate::fixtures::{Collection, Compiled, enterprise, line_of, module_text, scalar};

fn node(name: &str, oid: &str) -> String {
    format!("{name} OBJECT IDENTIFIER ::= {{ {oid} }}\n")
}

fn vendor_pack(files: &[(&str, &str)]) -> Compiled {
    Collection::new().pack("acme", "vendor", files).compile()
}

fn unresolved(compiled: &Compiled) -> Vec<&str> {
    let findings = compiled.findings("unresolved_object");
    let mut names: Vec<&str> = findings.iter().map(|finding| finding.2).collect();
    names.sort_unstable();
    names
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

/// The parent and the number decide, also when the module writes the label elsewhere.
#[test]
fn one_label_at_two_places_leaves_each_definition_at_its_own_oid() {
    let definitions = [
        (
            node("tankLow", "enterprises 99999 tanks(1) traps(0) 1"),
            &[99999, 1, 0, 1][..],
        ),
        (
            node("pumpLow", "enterprises 99999 pumps(2) traps(0) 1"),
            &[99999, 2, 0, 1],
        ),
        (node("oldLow", "enterprises acme(99998) 1"), &[99998, 1]),
        (node("newLow", "enterprises acme(99997) 1"), &[99997, 1]),
    ];
    let names = ["tankLow", "pumpLow", "oldLow", "newLow"];
    let text: String = definitions.iter().map(|(text, _)| text.as_str()).collect();
    let reversed: String = definitions
        .iter()
        .rev()
        .map(|(text, _)| text.as_str())
        .collect();
    for body in [text, reversed] {
        let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
        for (name, (_, oid)) in names.iter().zip(&definitions) {
            assert_eq!(
                compiled.name(&enterprise(oid)),
                format!("ACME-MIB::{name}"),
                "{body}"
            );
        }
        for oid in [&[99999, 1, 0][..], &[99999, 2, 0]] {
            assert_eq!(compiled.name(&enterprise(oid)), "ACME-MIB::traps", "{body}");
        }
        for oid in [99998, 99997] {
            assert_eq!(
                compiled.name(&enterprise(&[oid])),
                "ACME-MIB::acme",
                "{body}"
            );
        }
        assert_eq!(compiled.findings("name_conflict"), [], "{body}");
    }
}

/// SNMPv2-SMI defines `security` and `mgmt`, and `iso` is the first number of its tree.
#[test]
fn a_label_with_the_name_of_a_standard_node_stays_below_its_parent() {
    let body = [
        node("keys", "enterprises 99999 security(5) 1"),
        node("settings", "enterprises 99999 mgmt(2) 1"),
        node("container", "enterprises 99999 iso(3) 1"),
    ];
    let compiled = Collection::single(&module_text("ACME-MIB", &body.concat())).compile();

    let names = [[5, 1], [2, 1], [3, 1]].map(|[label, last]| {
        let name = compiled.name(&enterprise(&[99999, label, last]));
        (compiled.name(&enterprise(&[99999, label])), name)
    });
    let expected = [
        ("security", "keys"),
        ("mgmt", "settings"),
        ("iso", "container"),
    ]
    .map(|(label, name)| (format!("ACME-MIB::{label}"), format!("ACME-MIB::{name}")));
    assert_eq!(names, expected);
}

/// The number of a first step says nothing about its parent, and no tree starts at 5.
#[test]
fn a_first_step_that_does_not_resolve_is_reported_and_its_number_is_not_used() {
    let own = node("products", "missing 1") + &node("tank", "products(5) 1");
    let imported = "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS products FROM MISSING-MIB;\n\
        tank OBJECT IDENTIFIER ::= { products(1) 1 }\nEND\n";
    let cases = [
        (
            module_text("ACME-MIB", &node("tank", "products(5) 1")),
            &["tank"][..],
        ),
        (module_text("ACME-MIB", &node("tank", "5 1")), &["tank"]),
        (module_text("ACME-MIB", &own), &["products", "tank"]),
        (imported.to_string(), &["tank"]),
    ];
    for (text, expected) in &cases {
        let compiled = Collection::single(text).compile();
        assert_eq!(unresolved(&compiled), *expected, "{text}");
        for oid in [&[5][..], &[5, 1], &[1, 1]] {
            assert_eq!(compiled.name(oid), "", "{text}");
        }
    }
}

#[test]
fn a_first_step_can_name_a_root_of_the_tree() {
    let body = node("tank", "top(1) 9 1");
    let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
    assert_eq!(compiled.name(&[1, 9, 1]), "ACME-MIB::tank");
}

/// No module defines `iso`, so it counts as a definition of SNMPv2-SMI, whichever module
/// is resolved first.
#[test]
fn the_name_of_a_root_wins_against_a_label() {
    let smi = "SNMPv2-SMI DEFINITIONS ::= BEGIN\n\
        org OBJECT IDENTIFIER ::= { iso 3 }\nEND\n";
    for module in ["ACME-MIB", "ZETA-MIB"] {
        let text = format!(
            "{module} DEFINITIONS ::= BEGIN\n{}END\n",
            node("tank", "first(1) 9 1")
        );
        let compiled = Collection::new()
            .pack("base", "standard", &[("smi.mib", smi), ("tank.mib", &text)])
            .compile();
        assert_eq!(compiled.name(&[1]), "SNMPv2-SMI::iso", "{module}");
        let conflicts = compiled.findings("name_conflict");
        let lost: Vec<&str> = conflicts.iter().map(|finding| finding.2).collect();
        assert_eq!(lost, ["first"], "{module}");
    }
}

/// `text` defines a trap with the enterprise `acme`, which other modules write as a label.
fn trap_with_labels(definition: &str, labels: &[u32]) -> Compiled {
    let trap = format!(
        "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS TRAP-TYPE FROM RFC-1215;\n{definition}\
         acmeDown TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= 7\nEND\n"
    );
    let mut files = vec![("trap.mib".to_string(), trap)];
    for (index, number) in labels.iter().enumerate() {
        let body = node(
            &format!("tank{index}"),
            &format!("enterprises acme({number}) 1"),
        );
        files.push((
            format!("{index}.mib"),
            module_text(&format!("TANK{index}-MIB"), &body),
        ));
    }
    let files: Vec<(&str, &str)> = files
        .iter()
        .map(|(file, text)| (&**file, &**text))
        .collect();
    vendor_pack(&files)
}

/// Old modules leave out the import of the enterprise. Its name then has to lead to one node.
#[test]
fn a_trap_takes_the_enterprise_of_another_module_only_when_it_is_certain() {
    let compiled = trap_with_labels("", &[99999, 99999]);
    assert_eq!(
        compiled.name(&enterprise(&[99999, 0, 7])),
        "ACME-MIB::acmeDown"
    );

    let failed = node("acme", "missing 1");
    for (definition, labels, expected) in [
        ("", &[99999, 99998][..], &["acmeDown"][..]),
        (&failed, &[99999], &["acme", "acmeDown"]),
    ] {
        let compiled = trap_with_labels(definition, labels);
        assert_eq!(unresolved(&compiled), expected, "{definition}");
        for number in labels {
            assert_eq!(
                compiled.name(&enterprise(&[*number, 0, 7])),
                "",
                "{definition}"
            );
        }
    }
}

/// `acme` means the definition of ACME-SMI, which is reported and skipped.
#[test]
fn a_label_with_the_name_of_a_failed_definition_elsewhere_names_nothing() {
    let failed = module_text("ACME-SMI", &node("acme", "missing 1"));
    for (import, label) in [("acme FROM ACME-SMI", "acme"), ("", "ACME-SMI.acme")] {
        let text = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS enterprises FROM SNMPv2-SMI {import};\n{}END\n",
            node("tank", &format!("enterprises {label}(99999) 1"))
        );
        let compiled = vendor_pack(&[("a.mib", &text), ("s.mib", &failed)]);
        assert_eq!(compiled.name(&enterprise(&[99999])), "", "{label}");
        assert_eq!(
            compiled.name(&enterprise(&[99999, 1])),
            "ACME-MIB::tank",
            "{label}"
        );
        assert_eq!(unresolved(&compiled), ["acme"], "{label}");
    }
}

/// A module that writes a label at two nodes means the first one in the text.
#[test]
fn a_definition_can_use_a_label_that_is_written_before_or_after_it() {
    let tank = node("tank", "enterprises acme(99999) 1");
    let other = node("other", "enterprises acme(99998) 1");
    let pump = node("pump", "acme 2");
    for body in [
        [&*pump, &*tank, &*other],
        [&*tank, &*pump, &*other],
        [&*tank, &*other, &*pump],
    ] {
        let body = body.concat();
        let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
        assert_eq!(
            compiled.name(&enterprise(&[99999, 2])),
            "ACME-MIB::pump",
            "{body}"
        );
        assert_eq!(unresolved(&compiled), [""; 0], "{body}");
    }
}

/// A definition whose number does not fit has no OID, but it still has its name.
#[test]
fn a_label_does_not_replace_a_definition_that_cannot_be_read() {
    let number = "4294967296";
    for bad in [
        node("bad", &format!("enterprises {number}")),
        node("bad", &format!("enterprises x({number})")),
        node("bad", &format!("ACME-MIB.acme({number})")),
        format!("bad TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\" ::= {number}\n"),
    ] {
        let acme = node("acme", "enterprises 99999");
        let label = node("valve", "enterprises bad(99998) 1");
        let below = node("pump", "bad 2");
        let text = module_text("ACME-MIB", &[acme, bad.clone(), label, below].concat());
        let compiled = vendor_pack(&[("acme.mib", &text)]);
        assert_eq!(unresolved(&compiled), ["bad", "pump"], "{bad}");
        assert_eq!(compiled.name(&enterprise(&[99998])), "", "{bad}");
        assert_eq!(compiled.name(&enterprise(&[99998, 1])), "ACME-MIB::valve");
    }
}

/// The first definition of this name can be read, so it keeps its OID.
#[test]
fn a_definition_that_cannot_be_read_does_not_drop_one_with_its_name() {
    let body = node("tank", "enterprises 99999") + &node("tank", "enterprises 4294967296");
    let text = module_text("ACME-MIB", &body);
    let compiled = vendor_pack(&[("acme.mib", &text)]);
    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::tank");
}

/// An SMIv1 trap that another module has is a definition too.
#[test]
fn a_label_with_the_name_of_a_trap_of_another_module_names_nothing() {
    let other = "OTHER-MIB DEFINITIONS ::= BEGIN\nIMPORTS enterprises FROM RFC1155-SMI;\n\
        acme TRAP-TYPE ENTERPRISE enterprises DESCRIPTION \"x\" ::= 3\nEND\n";
    for (import, label) in [("acme FROM OTHER-MIB", "acme"), ("", "OTHER-MIB.acme")] {
        let text = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN\nIMPORTS enterprises FROM RFC1155-SMI {import};\n{}END\n",
            node("tank", &format!("enterprises {label}(99999) 1"))
        );
        let compiled = vendor_pack(&[("acme.mib", &text), ("other.mib", other)]);
        assert_eq!(compiled.name(&enterprise(&[99999])), "", "{label}");
        assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::tank");
    }
}

/// `OTHER-MIB.pumps(99999)` is a name of OTHER-MIB, wherever it is written.
#[test]
fn a_qualified_label_belongs_to_the_module_in_front_of_it() {
    let other = module_text("OTHER-MIB", &node("other", "enterprises 99998"));
    for body in [
        node("tank", "enterprises OTHER-MIB.pumps(99999) 1"),
        // The label is the last step here, and the definition has the node.
        node("tank", "enterprises 99999 1") + &node("acme", "enterprises OTHER-MIB.pumps(99999)"),
        node("tank", "enterprises OTHER-MIB.pumps(99999) 1") + &node("bad", "pumps 2"),
    ] {
        let text = module_text("ACME-MIB", &body);
        let compiled = vendor_pack(&[("acme.mib", &text), ("other.mib", &other)]);
        let number = enterprise(&[99999]);
        assert_eq!(
            compiled.name(&[&number[..], &[1]].concat()),
            "ACME-MIB::tank"
        );
        assert_eq!(compiled.name(&[&number[..], &[2]].concat()), "");
        if body.contains("acme") {
            assert_eq!(compiled.name(&number), "ACME-MIB::acme");
            assert_eq!(compiled.findings("name_conflict")[0].2, "pumps");
            let findings = compiled.report["findings"].as_array().unwrap();
            let lost = findings.iter().find(|f| f["kind"] == "name_conflict");
            assert_eq!(lost.unwrap()["module"], "OTHER-MIB");
        } else {
            assert_eq!(compiled.name(&number), "OTHER-MIB::pumps");
        }
        for line in compiled.detail() {
            assert!(line["name"] != "pumps" || line["module"] == "OTHER-MIB");
        }
    }
}

/// The same name of two modules is two names, also when a definition of a third one has it.
#[test]
fn every_module_in_front_of_a_label_is_in_the_report() {
    let labels = node("tank", "enterprises A-MIB.pumps(99999) 1")
        + &node("well", "enterprises B-MIB.pumps(99999) 2");
    let labels = module_text("ACME-MIB", &labels);
    for winner in ["acme", "pumps"] {
        let other = module_text("OTHER-MIB", &node(winner, "enterprises 99999"));
        let compiled = vendor_pack(&[("acme.mib", &labels), ("other.mib", &other)]);
        let name = compiled.name(&enterprise(&[99999]));
        assert_eq!(name, format!("OTHER-MIB::{winner}"));
        let findings = compiled.report["findings"].as_array().unwrap();
        let lost = findings.iter().filter(|f| f["kind"] == "name_conflict");
        let lost: Vec<_> = lost
            .map(|f| (&f["line"], &f["module"], &f["name"]))
            .collect();
        let line = |module: &str| line_of(&labels, module).into();
        let (first, second) = (line("A-MIB."), line("B-MIB."));
        let expected = [
            (&first, &"A-MIB".into(), &"pumps".into()),
            (&second, &"B-MIB".into(), &"pumps".into()),
        ];
        assert_eq!(lost, expected, "{winner}");
    }
}

/// The last definition of a name counts, but the labels of the others are names that the
/// module writes too. A name means the first one in the text, as always.
#[test]
fn the_labels_of_a_replaced_definition_count() {
    let first = node("x", "enterprises alpha(99999) gamma(5) 1");
    let last = node("x", "enterprises beta(99999) gamma(6) 2");
    let rest = node("acme", "enterprises 99999") + &scalar("level", "gamma 7");
    let text = module_text("ACME-MIB", &format!("{first}{last}{rest}"));
    let trap = "PUMP-MIB DEFINITIONS ::= BEGIN\nIMPORTS TRAP-TYPE FROM RFC-1215;\n\
        pumpDown TRAP-TYPE ENTERPRISE gamma DESCRIPTION \"x\" ::= 7\nEND\n";
    let compiled = vendor_pack(&[("acme.mib", &text), ("pump.mib", trap)]);

    // The module writes `gamma` at two nodes, so another module cannot mean one of them.
    assert_eq!(unresolved(&compiled), ["pumpDown"]);
    assert_eq!(compiled.name(&enterprise(&[99999])), "ACME-MIB::acme");
    assert_eq!(compiled.name(&enterprise(&[99999, 5, 1])), "");
    assert_eq!(compiled.name(&enterprise(&[99999, 6, 2])), "ACME-MIB::x");
    assert_eq!(
        compiled.name(&enterprise(&[99999, 5, 7])),
        "ACME-MIB::level"
    );
    let conflicts = compiled.findings("name_conflict");
    let mut lost: Vec<&str> = conflicts.iter().map(|finding| finding.2).collect();
    lost.sort_unstable();
    assert_eq!(lost, ["alpha", "beta"]);
    assert_eq!(compiled.findings("duplicate_name").len(), 1);
}
