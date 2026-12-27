//! Which definition of a type counts, and what a type that cannot be read means.

use crate::fixtures::{Collection, Compiled, enterprise, line_of, module_text, scalar};

fn object(name: &str, syntax: &str, oid: &str) -> String {
    scalar(name, oid).replace("Integer32", syntax)
}

fn labels(compiled: &Compiled, oid: &[u32]) -> Vec<(i64, String)> {
    let entry = compiled.catalog.get(&enterprise(oid)).unwrap();
    let Some(values) = entry.enumeration() else {
        return Vec::new();
    };
    let values = values.iter();
    values
        .map(|(value, label)| (value, label.to_string()))
        .collect()
}

/// Only the last definition of a type says what the type is.
#[test]
fn a_replaced_type_leaves_nothing_behind() {
    for first in ["DisplayString", "Missing", "Level", "AcmeState"] {
        let body = format!(
            "Level ::= AcmeState\nAcmeState ::= {first}\n\
             AcmeState ::= INTEGER {{ up(1), down(2) }}\n{}",
            object("level", "Level", "enterprises 99999 1")
        );
        let text = module_text("ACME-MIB", &body);
        let text = text.replace("IMPORTS", "IMPORTS DisplayString FROM SNMPv2-TC");
        let compiled = Collection::single(&text).compile();
        let values = [(1, "up".to_string()), (2, "down".to_string())];
        assert_eq!(labels(&compiled, &[99999, 1]), values, "{first}");
        let entry = compiled.catalog.get(&enterprise(&[99999, 1])).unwrap();
        assert_eq!(entry.display_hint(), None, "{first}");
        assert_eq!(compiled.findings("unresolved_reference"), [], "{first}");
        let reason = "defined 2 times, first in line 4; only the last one that can be read is used";
        assert_eq!(
            compiled.findings("duplicate_name"),
            [("acme/module.mib", 5, "AcmeState", reason)]
        );
    }
}

/// A type that cannot be read has the parse error as its only finding, because no type has
/// an OID. Its name means nothing else, neither the standard type nor an import, and what
/// uses it is reported.
#[test]
fn a_type_that_cannot_be_read_keeps_its_name() {
    let rest = "DESCRIPTION \"x\" SYNTAX INTEGER { open(1), shut(2) }";
    for broken in [
        format!("TruthValue TEXTUAL-CONVENTION {rest}"),
        format!("TruthValue ::= TEXTUAL-CONVENTION {rest}"),
        "TruthValue ::= INTEGER { open(x) }".to_string(),
        "TruthValue ::= SEQUENCE { open }".to_string(),
    ] {
        let own = object("own", "TruthValue", "enterprises 99999 1");
        let text = module_text("ACME-MIB", &format!("{broken}\n{own}"));
        let text = text.replace("IMPORTS", "IMPORTS TruthValue FROM OTHER-MIB");
        let other = module_text("OTHER-MIB", "TruthValue ::= INTEGER { other(9) }");
        let user = object("user", "TruthValue", "enterprises 99998 1");
        let user = module_text("USER-MIB", &user);
        let user = user.replace("IMPORTS", "IMPORTS TruthValue FROM ACME-MIB");
        let files = [
            ("acme.mib", &*text),
            ("other.mib", &other),
            ("user.mib", &user),
        ];
        let compiled = Collection::new().pack("acme", "vendor", &files).compile();
        for oid in [[99999, 1], [99998, 1]] {
            assert_eq!(labels(&compiled, &oid), [], "{broken}");
        }
        let findings = compiled.findings("unresolved_reference");
        let reasons: Vec<&str> = findings.iter().map(|finding| finding.3).collect();
        let reason = |name: &str| {
            format!(
                "unresolved type: {name:?} references \"TruthValue\", whose definition cannot be used"
            )
        };
        assert_eq!(reasons, [reason("own"), reason("user")], "{broken}");
        assert_eq!(compiled.findings("unresolved_object"), [], "{broken}");
        assert_eq!(compiled.findings("missing_import"), [], "{broken}");
        assert!(!compiled.findings("parse_error").is_empty(), "{broken}");
    }
}

/// A type that can be read counts, whichever is written first.
#[test]
fn a_readable_type_is_used_next_to_one_that_cannot_be_read() {
    let good = "AcmeState ::= INTEGER { up(1) }\n";
    let bad = "AcmeState TEXTUAL-CONVENTION SYNTAX INTEGER { bad(1) }\n";
    let level = object("level", "AcmeState", "enterprises 99999 1");
    for body in [format!("{good}{bad}{level}"), format!("{bad}{good}{level}")] {
        let compiled = Collection::single(&module_text("ACME-MIB", &body)).compile();
        assert_eq!(labels(&compiled, &[99999, 1]), [(1, "up".to_string())]);
        assert_eq!(compiled.findings("unresolved_reference"), []);
        assert_eq!(compiled.findings("unresolved_object"), []);
    }
}

/// A bit whose number is no position is reported and left out, also in a list of names
/// behind a type of bits.
#[test]
fn a_bit_without_a_position_does_not_become_bit_0() {
    let bits = "{ bad(-1), first(0), last(524279), huge(524280) }";
    let body = [
        "Flags ::= BITS { first(0) }\n".to_string(),
        format!("Fewer ::= Flags {bits}\n"),
        object("direct", &format!("BITS {bits}"), "enterprises 99999 1"),
        object("refined", &format!("Flags {bits}"), "enterprises 99999 2"),
        object("typed", "Fewer", "enterprises 99999 3"),
    ];
    let text = module_text("ACME-MIB", &body.concat());
    let compiled = Collection::single(&text).compile();
    for last in 1..=3 {
        let entry = compiled.catalog.get(&enterprise(&[99999, last])).unwrap();
        let bits: Vec<(i64, &str)> = entry.enumeration().unwrap().iter().collect();
        assert_eq!(bits, [(0, "first"), (524279, "last")], "{last}");
    }
    let errors = compiled.findings("parse_error");
    for part in ["Fewer", "SYNTAX BITS", "SYNTAX Flags"] {
        let at = line_of(&text, part);
        let found = errors.iter().filter(|finding| finding.1 == at).count();
        assert_eq!(found, 2, "{part}: {errors:?}");
    }
}
