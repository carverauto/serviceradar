//! Damaged modules must end in a report, never in a panic.

use crate::fixtures::{Collection, TANK_MIB, enterprise, scalar_module};
use proptest::prelude::*;

/// Pieces that change the structure of a module when they are in the wrong place.
const PIECES: [&str; 16] = [
    "",
    ".",
    ";",
    ",",
    "{",
    "}",
    "(",
    ")",
    "\"",
    "::=",
    "END",
    "BEGIN",
    "OBJECT-TYPE",
    "MACRO ::= BEGIN",
    "4294967296",
    "--",
];

fn damaged() -> impl Strategy<Value = String> {
    let words: Vec<&str> = TANK_MIB.split_inclusive(char::is_whitespace).collect();
    let count = words.len();
    let changes = prop::collection::vec((0..count, 0..PIECES.len(), any::<bool>()), 1..8);
    changes.prop_map(move |changes| {
        let mut words: Vec<String> = words.iter().map(ToString::to_string).collect();
        for (at, piece, keep) in changes {
            let old = if keep {
                words[at].clone()
            } else {
                String::new()
            };
            words[at] = format!("{} {old}", PIECES[piece]);
        }
        words.concat()
    })
}

proptest! {
    #![proptest_config(ProptestConfig { failure_persistence: None, ..ProptestConfig::default() })]

    #[test]
    fn a_damaged_module_never_stops_the_others(text in damaged()) {
        let good = scalar_module("ACME-PUMP-MIB", "pumpSpeed", 99998);
        let compiled = Collection::new()
            .pack("acme", "vendor", &[("a.mib", &text), ("b.mib", &good)])
            .compile();
        prop_assert_eq!(compiled.name(&enterprise(&[99998, 1])), "ACME-PUMP-MIB::pumpSpeed");
    }

    /// The text is too short for a name above the limit, which would be refused.
    #[test]
    fn any_text_after_a_header_is_accepted(text in "[ -~\n]{0,255}") {
        let text = format!("ACME-MIB DEFINITIONS ::= BEGIN\n{text}");
        prop_assert!(Collection::single(&text).try_compile().is_ok());
    }
}
