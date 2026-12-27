//! Files that hold nothing or another module than listed, and packs whose modules are only
//! imported.

use crate::fixtures::{Collection, TANK_MIB, enterprise, module_text, scalar};
use serde_json::json;

/// A saved web page has an error in every line, but it is one file.
#[test]
fn a_file_without_a_module_is_reported_once_as_such() {
    let compiled = Collection::single("<html>\n<body>\nx\n</body>\n").compile();
    let nothing = compiled.findings("nothing_loaded");
    let places: Vec<_> = nothing.iter().map(|f| (f.0, f.1)).collect();
    assert_eq!(places, [("acme/module.mib", 1)], "{nothing:?}");
    let errors = compiled.findings("parse_error");
    assert!(errors.iter().any(|finding| finding.1 == 2), "{errors:?}");
}

#[test]
fn every_file_that_adds_nothing_is_reported_with_the_reason() {
    let types = module_text("TYPES-MIB", "Level ::= INTEGER (1..5)");
    let compiled = Collection::new()
        .pack(
            "acme",
            "vendor",
            &[
                ("binary.mib", "ACME-MIB DEFINITIONS ::= BEGIN \0 END"),
                ("empty.mib", " \n"),
                ("none.mib", "NONE-MIB DEFINITIONS ::= BEGIN\nEND\n"),
                ("readme.txt", "These are the modules of Acme."),
                ("tank.mib", TANK_MIB),
                ("types.mib", &types),
            ],
        )
        .compile();

    let findings = compiled.findings("nothing_loaded");
    let reasons: Vec<_> = findings
        .iter()
        .map(|(file, _, _, reason)| (*file, *reason))
        .collect();
    let [binary, empty, none, readme, .., types] = reasons[..] else {
        panic!("{reasons:?}");
    };
    assert_eq!(binary, ("acme/binary.mib", "the file is not text"));
    assert_eq!(empty, ("acme/empty.mib", "the file is empty"));
    assert_eq!(
        none,
        (
            "acme/none.mib",
            "the module has no definition that can be read"
        )
    );
    assert_eq!(readme.0, "acme/readme.txt");
    assert_eq!(types, ("acme/types.mib", "the module defines only types"));
    assert!(!reasons.iter().any(|(file, _)| *file == "acme/tank.mib"));
}

#[test]
fn a_file_with_another_module_than_listed_is_reported() {
    let compiled = Collection::single(TANK_MIB)
        .with(
            "files",
            json!([{"path": "acme/module.mib", "module": "PUMP-MIB"}]),
        )
        .compile();

    assert_eq!(
        compiled.findings("module_mismatch"),
        [(
            "acme/module.mib",
            1,
            "",
            "the manifest lists module \"PUMP-MIB\" for this file"
        )]
    );
}

/// Two files have BASE-B-MIB, but only the older one is listed for it. FIRST-MIB reads the
/// other file, before or after the import of BASE-B-MIB.
#[test]
fn a_module_that_is_not_listed_for_its_file_is_not_used() {
    let base = |date: &str, number: u32| {
        format!(
            "BASE-B-MIB DEFINITIONS ::= BEGIN\n\
             IMPORTS MODULE-IDENTITY, enterprises FROM SNMPv2-SMI;\n\
             second MODULE-IDENTITY LAST-UPDATED \"{date}\" ORGANIZATION \"x\"\n\
             CONTACT-INFO \"x\" DESCRIPTION \"x\" ::= {{ enterprises {number} }}\nEND\n"
        )
    };
    let first = module_text(
        "BASE-A-MIB",
        "first OBJECT IDENTIFIER ::= { enterprises 99001 }",
    );
    let both = first + &base("202501010000Z", 99003);
    let older = base("202001010000Z", 99002);
    let reader = |module: &str, base: &str, from: &str| {
        format!(
            "{module} DEFINITIONS ::= BEGIN IMPORTS {base} FROM {from};\n\
             {base}Tank OBJECT IDENTIFIER ::= {{ {base} 5 }}\nEND\n"
        )
    };
    let second = reader("MIDDLE-MIB", "second", "BASE-B-MIB");
    for module in ["AAA-MIB", "ZZZ-MIB"] {
        let first = reader(module, "first", "BASE-A-MIB");
        let compiled = Collection::new()
            .pack(
                "upload",
                "operator",
                &[("f.mib", &first), ("s.mib", &second)],
            )
            .pack(
                "shipped",
                "standard",
                &[("a.mib", &both), ("b.mib", &older)],
            )
            .with("import_only", json!(true))
            .with(
                "files",
                json!([
                    {"path": "shipped/a.mib", "module": "BASE-A-MIB"},
                    {"path": "shipped/b.mib", "module": "BASE-B-MIB"},
                ]),
            )
            .compile();

        let names = [99001, 99002, 99003].map(|number| compiled.name(&enterprise(&[number, 5])));
        let expected = [
            &format!("{module}::firstTank"),
            "MIDDLE-MIB::secondTank",
            "",
        ];
        assert_eq!(names, expected);
        assert_eq!(
            compiled.findings("module_mismatch"),
            [(
                "shipped/a.mib",
                5,
                "",
                "the manifest does not list module \"BASE-B-MIB\" for this file"
            )]
        );
        assert_eq!(compiled.findings("duplicate_module"), []);
    }
}

/// The catalog of the shipped pack is read after this one, so a registered name here would
/// hide the definition there. A severity for a notification there has no use here.
#[test]
fn an_operator_layer_leaves_shipped_names_to_the_shipped_catalog() {
    let reader = "ACME-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS OBJECT-TYPE, Integer32 FROM SNMPv2-SMI acmeTankMib FROM ACME-TANK-MIB;\n";
    let reader = format!("{reader}{}END\n", scalar("level", "acmeTankMib 9"));
    let compiled = Collection::new()
        .pack("upload", "operator", &[("r.mib", &reader)])
        .pack("shipped", "vendor", &[("tank.mib", TANK_MIB)])
        .with("import_only", json!(true))
        .with(
            "files",
            json!([{"path": "shipped/tank.mib", "module": "ACME-TANK-MIB"}]),
        )
        .list(
            "enterprise_numbers",
            json!({"99999": "Acme Tanks", "99998": "Example Pumps"}),
        )
        .list(
            "severities",
            json!([{"module": "ACME-TANK-MIB", "notification": "tankLow", "severity": "high"}]),
        )
        .compile();

    let names: Vec<&str> = compiled.catalog.iter().map(|entry| entry.name()).collect();
    assert_eq!(names, ["level"]);
    assert_eq!(
        compiled.findings("unused_severity"),
        [(
            "",
            0,
            "tankLow",
            "the output has no notification with this name"
        )]
    );
}
