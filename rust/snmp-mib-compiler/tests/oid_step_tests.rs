//! Which node each step of an OID means. Every case gives the same result when the
//! definitions of its modules are written in the opposite order.

use crate::fixtures::{Collection, Compiled};

/// Name, imports, and definitions as name and OID. An OID `trap <enterprise> <number>` is an
/// SMIv1 trap.
pub(crate) type Module<'a> = (&'a str, &'a str, &'a [(&'a str, &'a str)]);

pub(crate) const SMI: &str = "enterprises FROM SNMPv2-SMI";
pub(crate) const ACME: &str = "1.3.6.1.4.1.99999";

fn text((name, imports, definitions): Module<'_>, reversed: bool) -> String {
    let mut lines: Vec<String> = definitions
        .iter()
        .map(|(name, oid)| match oid.strip_prefix("trap ") {
            Some(trap) => {
                let (enterprise, number) = trap.split_once(' ').unwrap();
                format!("{name} TRAP-TYPE ENTERPRISE {enterprise} DESCRIPTION \"x\" ::= {number}\n")
            }
            None => format!("{name} OBJECT IDENTIFIER ::= {{ {oid} }}\n"),
        })
        .collect();
    if reversed {
        lines.reverse();
    }
    format!(
        "{name} DEFINITIONS ::= BEGIN\nIMPORTS TRAP-TYPE FROM RFC-1215 {imports};\n{}END\n",
        lines.concat()
    )
}

pub(crate) fn compile(modules: &[Module<'_>], reversed: bool) -> Compiled {
    let files: Vec<(String, String)> = modules
        .iter()
        .map(|module| (format!("{}.mib", module.0), text(*module, reversed)))
        .collect();
    let files: Vec<(&str, &str)> = files.iter().map(|(a, b)| (&**a, &**b)).collect();
    Collection::new().pack("acme", "vendor", &files).compile()
}

/// Every definition in `modules` has to be in `expected`, with its OID or an empty text when
/// it is reported as unresolved.
#[track_caller]
pub(crate) fn check(modules: &[Module<'_>], expected: &[(&str, &str)]) {
    for reversed in [false, true] {
        let compiled = compile(modules, reversed);
        let detail = compiled.detail();
        let unresolved = compiled.findings("unresolved_object");
        let mut defined: Vec<(&str, String)> = Vec::new();
        for (name, _) in modules.iter().flat_map(|module| module.2) {
            if unresolved.iter().any(|finding| finding.2 == *name) {
                defined.push((name, String::new()));
                continue;
            }
            let line = detail.iter().find(|line| line["name"] == *name);
            let oid = line.map_or_else(|| "missing".to_string(), |line| dotted(&line["oid"]));
            defined.push((name, oid));
        }
        defined.sort();
        let mut expected: Vec<(&str, String)> = expected
            .iter()
            .map(|(name, oid)| (*name, oid.replace("ACME", ACME)))
            .collect();
        expected.sort();
        assert_eq!(defined, expected, "reversed: {reversed}, {modules:?}");
    }
}

fn dotted(oid: &serde_json::Value) -> String {
    match oid {
        serde_json::Value::String(oid) => oid.clone(),
        numbers => {
            let numbers = numbers.as_array().unwrap().iter();
            let numbers: Vec<String> = numbers.map(ToString::to_string).collect();
            numbers.join(".")
        }
    }
}

/// `private`, `mgmt` and `internet` are standard names. A module can use them for its own
/// nodes, and still write out the path from the root.
#[test]
fn a_written_out_path_means_the_standard_nodes() {
    let path = "iso org dod internet private enterprises 99999";
    check(
        &[
            (
                "ACME-SMI",
                SMI,
                &[
                    ("acme", path),
                    ("acmeSec", "acme security(5)"),
                    ("acmeDir", "acme directory(1) 1"),
                    ("acmePriv", "acme private(4) 1"),
                ],
            ),
            ("ACME-TANK-MIB", "acme FROM ACME-SMI", &[("tank", "acme 7")]),
        ],
        &[
            ("acme", "ACME"),
            ("acmeSec", "ACME.5"),
            ("acmeDir", "ACME.1.1"),
            ("acmePriv", "ACME.4.1"),
            ("tank", "ACME.7"),
        ],
    );
    check(
        &[(
            "ACME-MIB",
            "",
            &[
                ("acme", path),
                ("private", "acme 4"),
                ("mgmt", "acme 2"),
                ("level", "private 1"),
                ("std", "iso org dod internet mgmt mib-2 99990"),
            ],
        )],
        &[
            ("acme", "ACME"),
            ("private", "ACME.4"),
            ("mgmt", "ACME.2"),
            ("level", "ACME.4.1"),
            ("std", "1.3.6.1.2.1.99990"),
        ],
    );
    for (acme, tank) in [
        ("internet(1) 4 1 99999", "acme internet(3) 1"),
        ("private 1 99999", "acme private(3) 1"),
    ] {
        check(
            &[("ACME-MIB", "", &[("acme", acme), ("tank", tank)])],
            &[("acme", "ACME"), ("tank", "ACME.3.1")],
        );
    }
}

/// A label does not change what a standard name means, also when nothing imports it.
#[test]
fn a_standard_name_comes_before_a_label() {
    check(
        &[(
            "ACME-MIB",
            SMI,
            &[
                ("tank", "enterprises 99999 mgmt(2) 1"),
                ("std", "mgmt 1 99990"),
            ],
        )],
        &[("tank", "ACME.2.1"), ("std", "1.3.6.1.2.1.99990")],
    );
}

/// A definition of the module comes before everything else. When it has no OID, nothing
/// takes its place.
#[test]
fn a_definition_that_fails_is_not_replaced() {
    let failed = ("mgmt", "missing 2");
    check(
        &[(
            "ACME-MIB",
            SMI,
            &[
                failed,
                ("tank", "mgmt 1"),
                ("pump", "mgmt(2) 7"),
                ("down", "trap mgmt 3"),
            ],
        )],
        &[("mgmt", ""), ("tank", ""), ("pump", ""), ("down", "")],
    );
    check(
        &[
            ("ACME-SMI", SMI, &[failed]),
            ("ACME-MIB", "mgmt FROM ACME-SMI", &[("tank", "mgmt 1")]),
        ],
        &[("mgmt", ""), ("tank", "")],
    );
    let import = "enterprises FROM SNMPv2-SMI acme FROM OTHER-MIB";
    check(
        &[
            (
                "ACME-MIB",
                import,
                &[
                    ("acme", "missing 1"),
                    ("tank", "acme 5"),
                    ("down", "trap acme 7"),
                ],
            ),
            ("OTHER-MIB", SMI, &[("other", "enterprises acme(99990)")]),
        ],
        &[
            ("acme", ""),
            ("tank", ""),
            ("down", ""),
            ("other", "1.3.6.1.4.1.99990"),
        ],
    );
    check(
        &[(
            "ACME-MIB",
            SMI,
            &[("iso", "enterprises 99999 1"), ("tank", "iso 5")],
        )],
        &[("iso", "ACME.1"), ("tank", "ACME.1.5")],
    );
}

/// The number of a first step is used when its name is only a label.
#[test]
fn a_first_step_with_the_number_of_a_root_goes_by_its_number() {
    check(
        &[(
            "ACME-MIB",
            SMI,
            &[
                ("x", "top(1) 9 1"),
                ("z", "top(2) 9 2"),
                ("std", "itu-t(0) 5 99990"),
                ("sub", "std itu-t(3) 1"),
                ("twice", "root(2) 9 root(3) 5"),
            ],
        )],
        &[
            ("x", "1.9.1"),
            ("z", "2.9.2"),
            ("std", "0.5.99990"),
            ("sub", "0.5.99990.3.1"),
            ("twice", "2.9.3.5"),
        ],
    );
    check(
        &[("ACME-MIB", SMI, &[("a", "org(3) 6 1 4 1 99999 org(5) 1")])],
        &[("a", "ACME.5.1")],
    );
    // The module says that these names are something else.
    let import = "enterprises FROM SNMPv2-SMI products FROM MISSING-MIB";
    check(
        &[(
            "ACME-MIB",
            import,
            &[
                ("down", "trap enterprises 7"),
                ("a", "down(1) 9 5"),
                ("b", "products(1) 9 6"),
            ],
        )],
        &[("down", "1.3.6.1.4.1.0.7"), ("a", ""), ("b", "")],
    );
}

#[test]
fn a_label_can_be_used_before_and_after_it_is_written() {
    check(
        &[
            (
                "ACME-MIB",
                SMI,
                &[
                    ("tank", "enterprises acme(99999) 1"),
                    ("pump", "acme 2"),
                    ("own", "ACME-MIB.acme 3"),
                    ("std", "itu-t(0) 4 99990"),
                    ("other", "itu-t 99991"),
                ],
            ),
            ("ZETA-MIB", "", &[("far", "ACME-MIB.acme 4")]),
        ],
        &[
            ("tank", "ACME.1"),
            ("pump", "ACME.2"),
            ("own", "ACME.3"),
            ("far", "ACME.4"),
            ("std", "0.4.99990"),
            ("other", "0.99991"),
        ],
    );
}

/// A name that the module uses for a trap, an import or a name of another module is not the
/// name of a label.
#[test]
fn a_name_that_is_something_else_does_not_mean_a_label() {
    let import = "enterprises FROM SNMPv2-SMI products FROM MISSING-MIB";
    check(
        &[(
            "ACME-MIB",
            import,
            &[
                ("acme", "trap enterprises 7"),
                ("tank", "enterprises acme(99999) products(3) 1"),
                ("pump", "acme 2"),
                ("valve", "products 2"),
            ],
        )],
        &[
            ("acme", "1.3.6.1.4.1.0.7"),
            ("tank", "ACME.3.1"),
            ("pump", ""),
            ("valve", ""),
        ],
    );
    check(
        &[
            (
                "ACME-MIB",
                SMI,
                &[
                    ("a", "enterprises 99999 OTHER-MIB.acme(1) 1"),
                    ("b", "enterprises acme(99998) 1"),
                    ("c", "acme 2"),
                    ("d", "OTHER-MIB.valve(5) 1"),
                    ("e", "valve 2"),
                ],
            ),
            (
                "OTHER-MIB",
                SMI,
                &[
                    ("acmeRoot", "enterprises acme(99990) 9"),
                    ("valve", "enterprises 99991"),
                ],
            ),
        ],
        &[
            ("a", "ACME.1.1"),
            ("b", "1.3.6.1.4.1.99998.1"),
            ("c", "1.3.6.1.4.1.99998.2"),
            ("d", "1.3.6.1.4.1.99991.1"),
            ("e", ""),
            ("acmeRoot", "1.3.6.1.4.1.99990.9"),
            ("valve", "1.3.6.1.4.1.99991"),
        ],
    );
}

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
                    ],
                ),
            ],
            &[
                ("enterprises", "1.3.6.1.4.1"),
                ("internet", "1.3.6.1"),
                ("private", "1.3.6.1.4"),
                ("acme", "ACME"),
                ("tank", "ACME.1"),
            ],
        );
    }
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

/// Only the steps up to a label matter to a definition that uses it. A real circle is
/// reported and leaves the others alone.
#[test]
fn definitions_that_name_each_other_resolve_unless_they_are_a_circle() {
    let path = "iso org(3) dod(6) internet(1) private(4) enterprises(1) 99999";
    let tanks = format!("{path} tank 5");
    let uses = "enterprises acme(99999) tools(1) 8";
    check(
        &[(
            "ACME-MIB",
            "",
            &[
                ("tanks", &tanks),
                ("tank", "enterprises 99999 1"),
                ("a", uses),
                ("b", "tools pumps(2) 6"),
                ("c", "enterprises 99999 tools pumps 7"),
            ],
        )],
        &[
            ("tanks", "ACME.1.5"),
            ("tank", "ACME.1"),
            ("a", "ACME.1.8"),
            ("b", "ACME.1.2.6"),
            ("c", "ACME.1.2.7"),
        ],
    );
    check(
        &[(
            "ACME-MIB",
            SMI,
            &[
                ("a", "b 1"),
                ("b", "c 1"),
                ("c", "a 1"),
                ("d", "a 2"),
                ("self", "self 1"),
                ("good", "enterprises 99999"),
            ],
        )],
        &[
            ("a", ""),
            ("b", ""),
            ("c", ""),
            ("d", ""),
            ("self", ""),
            ("good", "ACME"),
        ],
    );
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

/// The names of two first steps are two parents, whatever their numbers are.
#[test]
fn a_first_step_with_another_name_is_not_a_repeated_oid() {
    let definitions: Vec<(String, String)> = (0..1100)
        .flat_map(|index| {
            [
                (format!("p{index}"), format!("enterprises 99999 {index}")),
                (format!("c{index}"), format!("p{index}(1) 1")),
            ]
        })
        .collect();
    let definitions: Vec<(&str, &str)> = definitions.iter().map(|(a, b)| (&**a, &**b)).collect();
    let compiled = compile(&[("ACME-MIB", SMI, &definitions)], false);
    assert_eq!(compiled.findings("unresolved_object"), []);
    let last = crate::fixtures::enterprise(&[99999, 1099, 1]);
    assert_eq!(compiled.name(&last), "ACME-MIB::c1099");
}
