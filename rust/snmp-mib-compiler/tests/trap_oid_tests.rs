//! The OIDs of SMIv1 traps, which come from their enterprise.

use crate::oid_step_tests::{SMI, check, compile};

/// A trap is never the enterprise of another trap, whatever the modules are called.
#[test]
fn a_trap_does_not_hide_the_enterprise_with_its_name() {
    for module in ["AAA-MIB", "ZZZ-MIB"] {
        check(
            &[
                (module, "", &[("acmeDown", "trap tank 2")]),
                ("B-MIB", SMI, &[("tankNode", "enterprises tank(99999)")]),
                (
                    "C-MIB",
                    SMI,
                    &[("tank", "trap top 5"), ("top", "enterprises 99990")],
                ),
            ],
            &[
                ("acmeDown", "ACME.0.2"),
                ("tankNode", "ACME"),
                ("tank", "1.3.6.1.4.1.99990.0.5"),
                ("top", "1.3.6.1.4.1.99990"),
            ],
        );
    }
    for import in ["alarm FROM B-MIB", ""] {
        let compiled = compile(
            &[
                (
                    "A-MIB",
                    import,
                    &[("alarm", "trap alarm 1"), ("clear", "trap alarm 2")],
                ),
                ("B-MIB", SMI, &[("alarm", "enterprises 99999")]),
            ],
            false,
        );
        let names = [[99999, 0, 1], [99999, 0, 2]].map(|oid| {
            let oid = crate::fixtures::enterprise(&oid);
            compiled.name(&oid)
        });
        assert_eq!(names, ["A-MIB::alarm", "A-MIB::clear"], "{import}");
    }
}

/// One other module can write a label at two nodes.
#[test]
fn a_trap_does_not_guess_between_two_nodes_of_one_module() {
    check(
        &[
            ("ACME-MIB", "", &[("down", "trap acme 7")]),
            (
                "OTHER-MIB",
                SMI,
                &[
                    ("a", "enterprises acme(99999) 1"),
                    ("b", "enterprises acme(99998) 1"),
                ],
            ),
        ],
        &[("down", ""), ("a", "ACME.1"), ("b", "1.3.6.1.4.1.99998.1")],
    );
}

/// Another module can use the name in a way that gives no node, or that no definition can use.
#[test]
fn a_trap_does_not_guess_when_a_module_means_another_or_no_node() {
    let failed_import = "enterprises FROM SNMPv2-SMI acme FROM MISSING-MIB";
    let label = ("x", "enterprises acme(99999) 1");
    let others: [(&str, &[(&str, &str)]); 7] = [
        (failed_import, &[label]),
        (SMI, &[label, ("acme", "trap enterprises 3")]),
        (SMI, &[("x", "enterprises MISSING-MIB.acme(99999) 1")]),
        (SMI, &[("acme", "missing 1")]),
        (SMI, &[("x", "missing acme(5) 1")]),
        (
            SMI,
            &[("x", "enterprises acme(99998) 1"), ("acme", "missing 3")],
        ),
        (
            SMI,
            &[
                ("x", "enterprises acme(99998) 1"),
                ("acme", "trap enterprises 3"),
            ],
        ),
    ];
    for (imports, other) in others {
        let modules = [
            ("ACME-MIB", "", &[("down", "trap acme 7")][..]),
            ("B-MIB", imports, other),
            ("C-MIB", SMI, &[("tank", "enterprises acme(99999) 1")]),
        ];
        let compiled = compile(&modules, false);
        let unresolved = compiled.findings("unresolved_object");
        assert!(
            unresolved.iter().any(|finding| finding.2 == "down"),
            "{imports}, {other:?}"
        );
    }
}

/// The uses of the name in other modules agree, also when one of them imports it.
#[test]
fn a_trap_can_use_a_name_that_other_modules_share() {
    let import = "enterprises FROM SNMPv2-SMI acme FROM C-MIB";
    let label = [
        ("x", "enterprises acme(99999) 1"),
        ("y", "enterprises C-MIB.acme(99999) 2"),
    ];
    check(
        &[
            ("ACME-MIB", "", &[("down", "trap acme 7")]),
            ("B-MIB", import, &label),
            ("C-MIB", SMI, &[("acme", "enterprises 99999")]),
        ],
        &[
            ("down", "ACME.0.7"),
            ("x", "ACME.1"),
            ("y", "ACME.2"),
            ("acme", "ACME"),
        ],
    );
}

/// A label that the definitions of the module cannot use is no enterprise either, and an
/// import says which module has the name.
#[test]
fn a_trap_does_not_look_past_an_import_that_fails() {
    let import = "enterprises FROM SNMPv2-SMI acme FROM MISSING-MIB";
    check(
        &[(
            "ACME-MIB",
            import,
            &[
                ("tank", "enterprises acme(99999) 1"),
                ("down", "trap acme 7"),
            ],
        )],
        &[("tank", "ACME.1"), ("down", "")],
    );
    check(
        &[
            ("ACME-MIB", import, &[("down", "trap acme 7")]),
            ("OTHER-MIB", SMI, &[("acme", "enterprises 99999")]),
        ],
        &[("down", ""), ("acme", "ACME")],
    );
}

/// Each trap has its own OID, so another definition with its name does not count for it.
#[test]
fn a_trap_without_an_oid_is_reported_next_to_a_definition_with_its_name() {
    for (first, second) in [
        ("trap enterprises 7", "trap missing 8"),
        ("enterprises 99999", "trap missing 8"),
        ("trap enterprises 7", ""),
        ("enterprises 99999", "trap enterprises 4294967296"),
    ] {
        let modules = [("ACME-MIB", SMI, &[("down", first), ("down", second)][..])];
        let compiled = compile(&modules, false);
        let findings = compiled.findings("unresolved_object");
        let places: Vec<_> = findings.iter().map(|finding| finding.1).collect();
        assert_eq!(places, [4], "{first}, {second}");
    }
}

/// A trap that cannot be read has no OID either. It is reported, and it leaves the import,
/// the standard name and the node of another module alone that have its name.
#[test]
fn a_trap_that_cannot_be_read_does_not_hide_what_has_its_name() {
    let base = ("BASE-MIB", SMI, &[("acme", "enterprises 99999")][..]);
    let imports = "enterprises FROM SNMPv2-SMI acme FROM BASE-MIB";
    for damage in ["acme 4294967296", "acme STATUS current 3"] {
        let broken = format!("trap {damage}");
        check(
            &[
                (
                    "ACME-MIB",
                    imports,
                    &[
                        ("down", "trap acme 1"),
                        ("tank", "acme 5"),
                        ("std", "mgmt 99990"),
                        ("mgmt", &broken),
                    ],
                ),
                base,
            ],
            &[
                ("down", "ACME.0.1"),
                ("tank", "ACME.5"),
                ("std", "1.3.6.1.2.99990"),
                ("mgmt", ""),
                ("acme", "ACME"),
            ],
        );
        for imports in [imports, SMI] {
            let modules = [
                (
                    "ACME-MIB",
                    imports,
                    &[("acme", broken.as_str()), ("down", "trap acme 1")][..],
                ),
                base,
            ];
            let compiled = compile(&modules, false);
            let down = crate::fixtures::enterprise(&[99999, 0, 1]);
            assert_eq!(
                compiled.name(&down),
                "ACME-MIB::down",
                "{damage}, {imports}"
            );
            let findings = compiled.findings("unresolved_object");
            let reason = "unresolved OID: \"acme\" is a trap that cannot be read";
            assert_eq!(findings, [("acme/ACME-MIB.mib", 3, "acme", reason)]);
        }
    }
}
