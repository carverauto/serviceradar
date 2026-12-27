use crate::fixtures::{
    Collection, TANK_MIB, enterprise, line_of, module_text, scalar, scalar_module,
};
use serde_json::json;

/// `reader` at `{ base 5 }`, where `base` is imported from `from`.
fn importer(module: &str, from: &str) -> String {
    format!(
        "{module} DEFINITIONS ::= BEGIN\n\
         IMPORTS OBJECT-TYPE, Integer32 FROM SNMPv2-SMI base FROM {from};\n{}\nEND\n",
        scalar("reader", "base 5")
    )
}

fn base(module: &str, number: u32) -> String {
    let body = format!("base OBJECT IDENTIFIER ::= {{ enterprises {number} }}");
    module_text(module, &body)
}

#[test]
fn the_order_of_files_does_not_change_any_output() {
    let state = scalar_module("ACME-A-MIB", "alpha", 99998);
    let files = [
        ("a.mib", state.as_str()),
        ("b.mib", TANK_MIB),
        // A second copy, so that one of them has to be chosen.
        ("c.mib", TANK_MIB),
    ];
    let mut reversed = files;
    reversed.reverse();

    let compile = |files| Collection::new().pack("acme", "vendor", files).compile();
    assert_eq!(compile(&files).output, compile(&reversed).output);
}

#[test]
fn packs_that_reuse_a_module_name_each_import_their_own_copy() {
    let compiled = Collection::new()
        .pack(
            "north",
            "vendor",
            &[
                ("base.mib", &base("SYSTEM-MIB", 99001)),
                ("reader.mib", &importer("NORTH-MIB", "SYSTEM-MIB")),
            ],
        )
        .pack(
            "south",
            "vendor",
            &[
                ("base.mib", &base("SYSTEM-MIB", 99002)),
                ("reader.mib", &importer("SOUTH-MIB", "SYSTEM-MIB")),
            ],
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99001, 5])), "NORTH-MIB::reader");
    assert_eq!(compiled.name(&enterprise(&[99002, 5])), "SOUTH-MIB::reader");
    let bases = [99001, 99002].map(|number| {
        let base = compiled.catalog.get(&enterprise(&[number])).unwrap();
        (base.name(), base.pack())
    });
    assert_eq!(bases, [("base", "north"), ("base", "south")]);
}

#[test]
fn an_import_prefers_the_standard_modules_to_another_vendor() {
    let compiled = Collection::new()
        .pack("other", "vendor", &[("b.mib", &base("BASE-MIB", 99001))])
        .pack(
            "acme",
            "vendor",
            &[("r.mib", &importer("ACME-MIB", "BASE-MIB"))],
        )
        .pack(
            "standard",
            "standard",
            &[("b.mib", &base("BASE-MIB", 99002))],
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99002, 5])), "ACME-MIB::reader");
    assert!(compiled.findings("import_from_other_pack").is_empty());
}

#[test]
fn an_import_from_another_vendor_works_and_is_reported() {
    let compiled = Collection::new()
        .pack(
            "acme",
            "vendor",
            &[("r.mib", &importer("ACME-MIB", "BASE-MIB"))],
        )
        .pack("other", "vendor", &[("b.mib", &base("BASE-MIB", 99001))])
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99001, 5])), "ACME-MIB::reader");
    assert_eq!(
        compiled.findings("import_from_other_pack"),
        [(
            "acme/r.mib",
            2,
            "BASE-MIB",
            "the module was found in pack other, file other/b.mib"
        )]
    );
}

/// `other` and `early` both have a SYSTEM-MIB. The module of `other` needs its own.
#[test]
fn a_module_from_another_vendor_keeps_its_own_imports() {
    let middle = "MIDDLE-MIB DEFINITIONS ::= BEGIN IMPORTS base FROM SYSTEM-MIB;\n\
        middle OBJECT IDENTIFIER ::= { base 3 }\nEND\n";
    let reader = importer("ACME-MIB", "MIDDLE-MIB").replace("base", "middle");
    let compiled = Collection::new()
        .pack("early", "vendor", &[("s.mib", &base("SYSTEM-MIB", 99001))])
        .pack("acme", "vendor", &[("r.mib", &reader)])
        .pack(
            "other",
            "vendor",
            &[("m.mib", middle), ("s.mib", &base("SYSTEM-MIB", 99002))],
        )
        .compile();

    assert_eq!(
        compiled.name(&enterprise(&[99002, 3, 5])),
        "ACME-MIB::reader"
    );
}

#[test]
fn an_import_only_pack_resolves_imports_and_stays_out_of_the_catalog() {
    let compiled = Collection::new()
        .pack(
            "upload",
            "operator",
            &[("r.mib", &importer("ACME-MIB", "BASE-MIB"))],
        )
        .pack(
            "shipped",
            "standard",
            &[("b.mib", &base("BASE-MIB", 99001))],
        )
        .with("import_only", json!(true))
        .with(
            "files",
            json!([
                {"path": "shipped/b.mib", "module": "BASE-MIB"},
                // Nothing imports it, so nothing reads it.
                {"path": "shipped/absent.mib", "module": "UNUSED-MIB"},
            ]),
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99001, 5])), "ACME-MIB::reader");
    assert_eq!(compiled.name(&enterprise(&[99001])), "");
}

/// The manifest lists such a file once for each of its modules.
#[test]
fn a_file_with_two_modules_is_not_a_copy_of_itself() {
    let both = base("BASE-A-MIB", 99001) + &base("BASE-B-MIB", 99002).replace("base", "second");
    let reader = "ACME-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS base FROM BASE-A-MIB second FROM BASE-B-MIB;\n\
        one OBJECT IDENTIFIER ::= { base 5 }\n\
        two OBJECT IDENTIFIER ::= { second 5 }\nEND\n";
    for import_only in [true, false] {
        let compiled = Collection::new()
            .pack("upload", "operator", &[("r.mib", reader)])
            .pack("shipped", "standard", &[("both.mib", &both)])
            .with("import_only", json!(import_only))
            .with(
                "files",
                json!([
                    {"path": "shipped/both.mib", "module": "BASE-A-MIB"},
                    {"path": "shipped/both.mib", "module": "BASE-B-MIB"},
                ]),
            )
            .compile();

        assert_eq!(compiled.name(&enterprise(&[99001, 5])), "ACME-MIB::one");
        assert_eq!(compiled.name(&enterprise(&[99002, 5])), "ACME-MIB::two");
        assert!(compiled.findings("duplicate_module").is_empty());
    }
}

/// `ACME-MIB` of a date, with `name` at `{ enterprises 99999 1 }`.
fn copy(date: &str, name: &str) -> String {
    format!(
        "ACME-MIB DEFINITIONS ::= BEGIN\n\
             IMPORTS MODULE-IDENTITY, OBJECT-TYPE, Integer32, enterprises FROM SNMPv2-SMI;\n\
             acme MODULE-IDENTITY LAST-UPDATED \"{date}\" ORGANIZATION \"x\" CONTACT-INFO \"x\"\n\
             DESCRIPTION \"x\" ::= {{ enterprises 99999 }}\n{}\nEND\n",
        scalar(name, "acme 1")
    )
}

#[test]
fn the_newest_copy_of_a_module_in_a_pack_is_used() {
    let compiled = Collection::new()
        .pack(
            "acme",
            "vendor",
            &[
                // The year without a century is 1999, not the newest.
                ("a.mib", &copy("9901010000Z", "oldest")),
                ("b.mib", &copy("202501010000Z", "newest")),
                ("c.mib", &copy("202001010000Z", "older")),
            ],
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::newest");
    let reported = compiled.findings("duplicate_module");
    let files: Vec<_> = reported
        .iter()
        .map(|(file, _, _, reason)| (*file, *reason))
        .collect();
    assert_eq!(
        files,
        [
            ("acme/a.mib", "the copy in acme/b.mib, line 1 is used"),
            ("acme/c.mib", "the copy in acme/b.mib, line 1 is used"),
        ]
    );
}

/// Only the newer copy reaches the compiler, and its lines stay those of the file.
#[test]
fn the_newest_copy_of_a_module_in_a_file_is_used() {
    let first = copy("202001010000Z", "first");
    let second = copy("202501010000Z", "second").replace("\nEND", &scalar("lost", "absent 1"));
    let second = second + "END\n";
    let text = first.clone() + &second;
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::second");
    let line = first.lines().count() as u64 + 1;
    assert_eq!(
        compiled.findings("duplicate_module"),
        [(
            "acme/module.mib",
            1,
            "",
            format!("the copy in acme/module.mib, line {line} is used").as_str()
        )]
    );
    let unresolved: Vec<_> = compiled
        .findings("unresolved_object")
        .iter()
        .map(|(_, line, name, _)| (*name, *line))
        .collect();
    assert_eq!(unresolved, [("lost", line_of(&text, "lost OBJECT-TYPE"))]);
}

/// A part "." of a path says nothing, so these are one file, and the order of the list must
/// not decide how its path is written.
#[test]
fn a_file_listed_under_two_spellings_is_written_with_its_plain_path() {
    let spellings = ["acme/./tank.mib", "acme/tank.mib", "./acme/tank.mib"];
    let compile = |spellings: &[&str]| {
        let files: Vec<_> = spellings.iter().map(|path| json!({"path": path})).collect();
        Collection::new()
            .pack("acme", "vendor", &[("tank.mib", TANK_MIB)])
            .with("files", json!(files))
            .compile()
            .output
    };
    let mut reversed = spellings;
    reversed.reverse();
    let outputs = [compile(&spellings), compile(&reversed)];
    assert_eq!(outputs[0], outputs[1]);
    let detail = std::str::from_utf8(outputs[0].detail()).unwrap();
    let module: serde_json::Value = serde_json::from_str(detail.lines().next().unwrap()).unwrap();
    assert_eq!(module["file"], "acme/tank.mib");
}

/// Every clause and every module that imports from another vendor is reported.
#[test]
fn every_import_from_another_vendor_is_reported() {
    let two = "TWO-MIB DEFINITIONS ::= BEGIN\nIMPORTS base FROM BASE-MIB\n\
        base FROM BASE-MIB;\ntwo OBJECT IDENTIFIER ::= { base 2 }\nEND\n";
    let compiled = Collection::new()
        .pack(
            "acme",
            "vendor",
            &[("r.mib", &importer("ACME-MIB", "BASE-MIB")), ("t.mib", two)],
        )
        .pack("other", "vendor", &[("b.mib", &base("BASE-MIB", 99001))])
        .compile();

    let places: Vec<_> = compiled
        .findings("import_from_other_pack")
        .iter()
        .map(|(file, line, _, _)| (*file, *line))
        .collect();
    assert_eq!(
        places,
        [("acme/r.mib", 2), ("acme/t.mib", 2), ("acme/t.mib", 3)]
    );
}

/// `acme` has a SYSTEM-MIB of its own, so MIDDLE-MIB of `other` cannot have the copy of
/// `other` in the compile of `acme`. That is reported.
#[test]
fn an_import_that_cannot_have_the_copy_of_its_own_pack_is_reported() {
    let middle = "MIDDLE-MIB DEFINITIONS ::= BEGIN IMPORTS base FROM SYSTEM-MIB;\n\
        middle OBJECT IDENTIFIER ::= { base 3 }\nEND\n";
    let reader = importer("ACME-MIB", "MIDDLE-MIB").replace("base", "middle");
    let compile = |other_system: &str| {
        Collection::new()
            .pack(
                "acme",
                "vendor",
                &[("r.mib", &reader), ("s.mib", &base("SYSTEM-MIB", 99001))],
            )
            .pack(
                "other",
                "vendor",
                &[("m.mib", middle), ("s.mib", other_system)],
            )
            .compile()
    };

    let compiled = compile(&base("SYSTEM-MIB", 99002));
    assert_eq!(
        compiled.findings("import_from_other_copy"),
        [(
            "other/m.mib",
            1,
            "SYSTEM-MIB",
            "the copy in pack acme, file acme/s.mib is used, not the one in pack other, \
             file other/s.mib"
        )]
    );

    let same = compile(&base("SYSTEM-MIB", 99001));
    assert!(same.findings("import_from_other_copy").is_empty());
}

/// An enterprise of the importing module: 99998 in the older copy, 99999 in the newer.
fn dated_base(date: &str, number: u32) -> String {
    format!(
        "BASE-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS MODULE-IDENTITY, enterprises FROM SNMPv2-SMI;\n\
         base MODULE-IDENTITY LAST-UPDATED \"{date}\" ORGANIZATION \"x\" CONTACT-INFO \"x\"\n\
         DESCRIPTION \"x\" ::= {{ enterprises {number} }}\nEND\n"
    )
}

#[test]
fn an_import_only_pack_uses_the_newest_listed_copy() {
    let compiled = Collection::new()
        .pack(
            "upload",
            "operator",
            &[("r.mib", &importer("ACME-MIB", "BASE-MIB"))],
        )
        .pack(
            "shipped",
            "standard",
            &[
                ("a.mib", &dated_base("202001010000Z", 99998)),
                ("z.mib", &dated_base("202501010000Z", 99999)),
            ],
        )
        .with("import_only", json!(true))
        .with(
            "files",
            json!([
                {"path": "shipped/a.mib", "module": "BASE-MIB"},
                {"path": "shipped/z.mib", "module": "BASE-MIB"},
            ]),
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 5])), "ACME-MIB::reader");
    assert_eq!(compiled.name(&enterprise(&[99998, 5])), "");
}

#[test]
fn every_unused_copy_is_reported_against_the_copy_that_is_used() {
    let compiled = Collection::new()
        .pack(
            "acme",
            "vendor",
            &[
                ("a.mib", &copy("202001010000Z", "oldest")),
                ("b.mib", &copy("202301010000Z", "older")),
                ("c.mib", &copy("202501010000Z", "newest")),
            ],
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::newest");
    let reported: Vec<_> = compiled
        .findings("duplicate_module")
        .iter()
        .map(|(file, _, _, reason)| (*file, *reason))
        .collect();
    assert_eq!(
        reported,
        [
            ("acme/a.mib", "the copy in acme/c.mib, line 1 is used"),
            ("acme/b.mib", "the copy in acme/c.mib, line 1 is used"),
        ]
    );
}

/// Month 13 sorts after December as text.
#[test]
fn an_impossible_revision_counts_as_none_and_is_reported() {
    let compiled = Collection::new()
        .pack(
            "acme",
            "vendor",
            &[
                ("a.mib", &copy("202613400000Z", "impossible")),
                ("b.mib", &copy("202612010000Z", "valid")),
            ],
        )
        .compile();

    assert_eq!(compiled.name(&enterprise(&[99999, 1])), "ACME-MIB::valid");
    assert_eq!(
        compiled.findings("invalid_revision"),
        [(
            "acme/a.mib",
            3,
            "",
            "LAST-UPDATED \"202613400000Z\" is not a date, so the module has no revision"
        )]
    );
}
