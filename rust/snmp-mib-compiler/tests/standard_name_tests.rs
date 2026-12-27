//! The names of the roots and of SNMPv2-SMI and RFC1155-SMI, which need no import.

use crate::fixtures::Collection;
use crate::oid_step_tests::{SMI, check, compile, text};

/// SNMPv2-SMI of RFC 1442 leaves out `org` and `dod`, and RFC1155-SMI has them only as labels.
#[test]
fn a_label_of_the_standard_modules_is_a_standard_name() {
    let internet = "iso org(3) dod(6) 1";
    for smi in [
        "iso 3 6 1 4 1",
        "iso org(3) dod(6) internet(1) private(4) 1",
    ] {
        check(
            &[
                ("SNMPv2-SMI", "", &[("enterprises", smi)]),
                (
                    "RFC1155-SMI",
                    "",
                    &[("internet", internet), ("private", "internet 4")],
                ),
                (
                    "ACME-MIB",
                    SMI,
                    &[
                        ("acme", "iso org dod internet private enterprises 99999"),
                        ("tank", "acme 1"),
                        ("other", "org(1) 9"),
                    ],
                ),
            ],
            &[
                ("other", "1.3.9"),
                ("enterprises", "1.3.6.1.4.1"),
                ("internet", "1.3.6.1"),
                ("private", "1.3.6.1.4"),
                ("acme", "ACME"),
                ("tank", "ACME.1"),
            ],
        );
    }
}

/// A first step names a root for other modules too, unless a later step has its name.
#[test]
fn a_first_step_of_a_standard_module_is_a_standard_name() {
    check(
        &[
            (
                "SNMPv2-SMI",
                "",
                &[
                    ("a", "itu(0) 7"),
                    ("b", "org(1) 8"),
                    ("enterprises", "iso org(3) 6 1 4 1"),
                ],
            ),
            ("ACME-MIB", "", &[("c", "itu(1) 9"), ("d", "org 9")]),
        ],
        &[
            ("a", "0.7"),
            ("b", "1.3.8"),
            ("enterprises", "1.3.6.1.4.1"),
            ("c", "0.9"),
            ("d", "1.3.9"),
        ],
    );
}

/// The vendor module needs the standard nodes, whichever module is resolved first.
#[test]
fn a_standard_module_that_uses_a_vendor_module_does_not_change_it() {
    let smi = [
        ("internet", "iso 3 6 1"),
        ("private", "internet 4"),
        ("enterprises", "private 1"),
        ("extra", "ACME-MIB.acme 9"),
    ];
    for reversed in [false, true] {
        let acme = [
            ("acme", "internet private enterprises 99999"),
            ("private", "acme 4"),
            ("tank", "private 1"),
        ];
        let modules = [("SNMPv2-SMI", "", &smi[..]), ("ACME-MIB", "", &acme[..])];
        let compiled = compile(&modules, reversed);
        let names = [&[99999][..], &[99999, 4], &[99999, 4, 1], &[99999, 9]]
            .map(|oid| compiled.name(&crate::fixtures::enterprise(oid)));
        let expected = [
            "ACME-MIB::acme",
            "ACME-MIB::private",
            "ACME-MIB::tank",
            "SNMPv2-SMI::extra",
        ];
        assert_eq!(names, expected, "reversed: {reversed}");
    }
}

/// The steps before the one that fails are standard nodes.
#[test]
fn a_standard_definition_that_fails_still_names_its_first_steps() {
    let smi = [
        ("broken", "iso org(3) missing 1"),
        ("enterprises", "iso 3 6 1 4 1"),
    ];
    let acme = [("org", "iso 9"), ("x", "iso org 7")];
    let modules = [("SNMPv2-SMI", "", &smi[..]), ("ACME-MIB", "", &acme[..])];
    for reversed in [false, true] {
        let compiled = compile(&modules, reversed);
        let names = [&[1, 9][..], &[1, 3, 7], &[1, 9, 7]].map(|oid| compiled.name(oid));
        let expected = ["ACME-MIB::org", "ACME-MIB::x", ""];
        assert_eq!(names, expected, "reversed: {reversed}");
    }
}

/// SNMPv2-SMI has the names of all roots, also when nothing uses them.
#[test]
fn every_root_is_a_name_of_the_standard_module() {
    let smi = "SNMPv2-SMI DEFINITIONS ::= BEGIN\n\
        enterprises OBJECT IDENTIFIER ::= { iso 3 6 1 4 1 }\nEND\n";
    let labels = text(
        (
            "ACME-MIB",
            SMI,
            &[("x", "first(0) 9 1"), ("y", "third(2) 9 2")],
        ),
        false,
    );
    let compiled = Collection::new()
        .pack("base", "standard", &[("smi.mib", smi)])
        .pack("acme", "vendor", &[("acme.mib", &labels)])
        .compile();
    let names = [0, 1, 2].map(|root| compiled.name(&[root]));
    let roots = ["ccitt", "iso", "joint-iso-ccitt"].map(|root| format!("SNMPv2-SMI::{root}"));
    assert_eq!(names, roots);
    let conflicts = compiled.findings("name_conflict");
    let mut lost: Vec<&str> = conflicts.iter().map(|finding| finding.2).collect();
    lost.sort_unstable();
    assert_eq!(lost, ["first", "third"]);
}

#[test]
fn a_root_can_be_imported_and_is_no_name_for_another_node() {
    let import = "enterprises, iso, ccitt, joint-iso-ccitt FROM SNMPv2-SMI";
    let definitions = [
        ("a", "enterprises 99999 iso(1) 1"),
        ("b", "enterprises 99999 SNMPv2-SMI.ccitt(2) 1"),
        ("c", "iso 3 6 1 4 1 99999 3"),
    ];
    let compiled = compile(&[("ACME-MIB", import, &definitions)], false);
    assert_eq!(compiled.findings("missing_import"), []);
    let names = [[99999, 1], [99999, 2], [99999, 3]]
        .map(|oid| compiled.name(&crate::fixtures::enterprise(&oid)));
    assert_eq!(names, ["", "", "ACME-MIB::c"]);
}
