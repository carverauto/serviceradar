//! Which module an import, a chain of imports and a module name in front of a name lead to.

use crate::fixtures::{Collection, enterprise, module_text};
use crate::oid_step_tests::{SMI, check, compile};

const SYSTEM: (&str, &str, &[(&str, &str)]) = (
    "RFC1213-MIB",
    "mgmt FROM RFC1155-SMI",
    &[("system", "mgmt 1 1")],
);

/// An old module name stands for the new one wherever a module writes it.
#[test]
fn an_old_module_name_works_in_a_chain_and_in_front_of_a_name() {
    check(
        &[
            ("A-MIB", "system FROM B-MIB", &[("chained", "system 99991")]),
            (
                "B-MIB",
                "system FROM RFC-1213",
                &[
                    ("direct", "system 99992"),
                    ("qualified", "RFC-1213.system 99993"),
                ],
            ),
            SYSTEM,
        ],
        &[
            ("chained", "1.3.6.1.2.1.1.99991"),
            ("direct", "1.3.6.1.2.1.1.99992"),
            ("qualified", "1.3.6.1.2.1.1.99993"),
            ("system", "1.3.6.1.2.1.1"),
        ],
    );
}

/// The first import that has the symbol counts, whichever is written first. One that does
/// not have it is reported.
#[test]
fn a_symbol_can_come_from_the_second_module_that_it_is_imported_from() {
    let empty = ("EMPTY-MIB", SMI, &[("other", "enterprises 99998")][..]);
    let base = ("BASE-MIB", SMI, &[("acme", "enterprises 99999")][..]);
    let later = ("LATER-MIB", SMI, &[("acme", "enterprises 99997")][..]);
    for (imports, missing) in [
        (
            "acme FROM EMPTY-MIB acme FROM BASE-MIB",
            "from \"EMPTY-MIB\"",
        ),
        ("acme FROM BASE-MIB acme FROM EMPTY-MIB", ""),
        ("acme FROM ABSENT-MIB acme FROM BASE-MIB", "ABSENT-MIB"),
        ("acme FROM BASE-MIB acme FROM LATER-MIB", ""),
    ] {
        let modules = [
            ("A-MIB", "acme FROM B-MIB", &[("chained", "acme 1")][..]),
            ("B-MIB", imports, &[("direct", "acme 2")]),
            empty,
            base,
            later,
        ];
        let compiled = compile(&modules, false);
        let names = [1, 2].map(|last| compiled.name(&crate::fixtures::enterprise(&[99999, last])));
        assert_eq!(names, ["A-MIB::chained", "B-MIB::direct"], "{imports}");
        let findings = compiled.findings("missing_import");
        assert_eq!(
            findings.len(),
            usize::from(!missing.is_empty()),
            "{imports}"
        );
        assert!(findings.iter().all(|finding| finding.3.contains(missing)));
    }
}

/// Every module imports the symbol from two others, so the number of ways through them
/// doubles with every module. Each module is looked at once.
#[test]
fn many_ways_to_a_missing_symbol_are_searched_once() {
    let names: Vec<String> = (0..60).map(|number| format!("M{number}-MIB")).collect();
    let imports: Vec<String> = (0..60)
        .map(|number| {
            let next = |step: usize| (number + step).min(59);
            format!("acme FROM M{}-MIB acme FROM M{}-MIB", next(1), next(2))
        })
        .collect();
    let definitions = [("tank", "acme 1")];
    let modules = names.iter().zip(&imports);
    let modules: Vec<_> = modules
        .map(|(name, imports)| (name.as_str(), imports.as_str(), &definitions[..]))
        .collect();
    let compiled = compile(&modules, false);
    assert_eq!(compiled.findings("unresolved_object").len(), 60);
}

/// Every module imports the symbol from all others, so it is asked for once for every pair.
#[test]
fn modules_that_all_miss_one_symbol_are_searched_once() {
    let count = 200;
    let names: Vec<String> = (0..count).map(|number| format!("M{number}-MIB")).collect();
    let from = |name| names.iter().filter(move |other| *other != name);
    let imports: Vec<String> = names
        .iter()
        .map(|name| {
            from(name)
                .map(|other| format!("acme FROM {other} "))
                .collect()
        })
        .collect();
    let definitions = [("tank", "acme 1")];
    let modules = names.iter().zip(&imports);
    let modules: Vec<_> = modules
        .map(|(name, imports)| (name.as_str(), imports.as_str(), &definitions[..]))
        .collect();
    let compiled = compile(&modules, false);
    assert_eq!(compiled.findings("unresolved_object").len(), count);
    let missing = compiled.findings("missing_import").len();
    assert_eq!(missing, count * (count - 1));
}

/// The module with the written name has the symbol, so the one that the name stands for does not
/// decide what it means, also when that one has all symbols of the import.
#[test]
fn an_old_module_name_means_its_own_symbols_first() {
    let new = "base OBJECT IDENTIFIER ::= { enterprises 99002 }\n\
        extra OBJECT IDENTIFIER ::= { enterprises 99003 }\n";
    let old = "base OBJECT IDENTIFIER ::= { enterprises 99001 }\n";
    let forwarded = "OLD-MIB DEFINITIONS ::= BEGIN IMPORTS base, extra FROM RFC-1213; END\n";
    let forwarding = "RFC1213-MIB DEFINITIONS ::= BEGIN IMPORTS base, extra FROM NEW-MIB; END\n";
    for symbols in ["base, extra", "extra, base"] {
        for source in ["RFC-1213", "OLD-MIB"] {
            for new in [
                module_text("RFC1213-MIB", new),
                format!("{forwarding}{}", module_text("NEW-MIB", new)),
            ] {
                let text = format!(
                    "ACME-MIB DEFINITIONS ::= BEGIN IMPORTS {symbols} FROM {source};\n\
                     tank OBJECT IDENTIFIER ::= {{ base 5 }}\n\
                     pump OBJECT IDENTIFIER ::= {{ extra 5 }}\nEND\n"
                );
                let old = module_text("RFC-1213", old);
                let files = [
                    ("a.mib", text.as_str()),
                    ("forwarded.mib", forwarded),
                    ("new.mib", &new),
                    ("old.mib", &old),
                ];
                let compiled = Collection::new().pack("acme", "vendor", &files).compile();
                let names = [99001, 99003].map(|parent| compiled.name(&enterprise(&[parent, 5])));
                assert_eq!(names, ["ACME-MIB::tank", "ACME-MIB::pump"], "{text}{new}");
            }
        }
    }
}

/// Another symbol that comes from the second module earlier does not change that.
#[test]
fn a_symbol_comes_from_the_first_import_that_has_it() {
    let first = module_text(
        "FIRST-MIB",
        "base OBJECT IDENTIFIER ::= { enterprises 99001 }\n",
    );
    let second = module_text(
        "SECOND-MIB",
        "base OBJECT IDENTIFIER ::= { enterprises 99002 }\n\
         extra OBJECT IDENTIFIER ::= { enterprises 99003 }\n",
    );
    let text = "ACME-MIB DEFINITIONS ::= BEGIN\n\
        IMPORTS extra FROM SECOND-MIB base FROM FIRST-MIB base FROM SECOND-MIB;\n\
        tank OBJECT IDENTIFIER ::= { base 5 }\nEND\n";
    let files = [
        ("a.mib", text),
        ("first.mib", &first),
        ("second.mib", &second),
    ];
    let compiled = Collection::new().pack("acme", "vendor", &files).compile();
    assert_eq!(compiled.name(&enterprise(&[99001, 5])), "ACME-MIB::tank");
}
