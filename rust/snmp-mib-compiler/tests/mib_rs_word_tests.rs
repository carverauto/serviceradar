//! Tests of the parser fixes in `third_party/rust_patches/mib-rs-0.10.0`: which characters
//! make a word, and which words are names.

use crate::fixtures::{Collection, Compiled, enterprise, line_of, module_text, scalar};
use snmp_mib::Kind;

const ROOT: &str = "acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n";

/// Compiles a file with `~` replaced by bytes that need not be UTF-8.
fn compile_with(text: &str, bytes: &[u8]) -> Compiled {
    let collection = Collection::single(text);
    let parts: Vec<_> = text.split('~').map(str::as_bytes).collect();
    let path = collection.path().join("acme/module.mib");
    std::fs::write(path, parts.join(bytes)).unwrap();
    collection.compile()
}

fn names<const N: usize>(compiled: &Compiled, oids: [&[u32]; N]) -> [String; N] {
    oids.map(|oid| compiled.name(&enterprise(&[&[99999], oid].concat())))
}

#[test]
fn a_name_can_start_with_a_digit() {
    let text = format!(
        "3ACME-MIB DEFINITIONS ::= BEGIN\n\
         IMPORTS OBJECT-TYPE, enterprises FROM SNMPv2-SMI TRAP-TYPE FROM RFC-1215;\n{ROOT}\
         step OBJECT IDENTIFIER ::= {{ acme 3label(43) 1 }}\n\
         3tank OBJECT IDENTIFIER ::= {{ acme 1 }}\n\
         below OBJECT IDENTIFIER ::= {{ 3tank 2 }}\n\
         qualified OBJECT IDENTIFIER ::= {{ 3ACME-MIB.3tank 3 }}\n\
         10gigPort OBJECT-TYPE SYNTAX INTEGER {{ down(1), 100mbps(2), 2-wire(3) }} (1..3)\n \
         ACCESS read-only STATUS mandatory ::= {{ acme 2 }}\n\
         802dot TRAP-TYPE ENTERPRISE acme ::= 5\nEND\n"
    );
    let compiled = Collection::single(&text).compile();

    assert_eq!(compiled.findings("parse_error"), []);
    let oids: [&[u32]; 8] = [
        &[43],
        &[43, 1],
        &[1],
        &[1, 2],
        &[1, 3],
        &[2],
        &[0, 5],
        &[3, 43, 1],
    ];
    let expected = [
        "3label",
        "step",
        "3tank",
        "below",
        "qualified",
        "10gigPort",
        "802dot",
    ];
    let mut expected: Vec<_> = expected.map(|name| format!("3ACME-MIB::{name}")).into();
    expected.push(String::new());
    assert_eq!(names(&compiled, oids).to_vec(), expected);
    let port = compiled.catalog.get(&enterprise(&[99999, 2])).unwrap();
    let labels: Vec<_> = port.enumeration().unwrap().iter().collect();
    assert_eq!(labels, [(1, "down"), (2, "100mbps"), (3, "2-wire")]);
}

/// Marks that editors and page breaks leave in a file are blanks, also in front of a word.
#[test]
fn a_byte_order_mark_or_page_break_is_a_blank() {
    let first = module_text(
        "ACME-A-MIB",
        &format!("{ROOT}~alpha OBJECT IDENTIFIER ::= {{ acme\n~ 5\n 1 ~}}"),
    );
    let last = module_text(
        "ACME-B-MIB",
        "~beta OBJECT IDENTIFIER ::= { enterprises 99998 }",
    );
    let text = format!("~{first}~{last}~");
    let marks: [&[u8]; 12] = [
        b"\xef\xbb\xbf",
        b"\x0c",
        b"\x0b",
        b"\x1a",
        b"\xc2\xa0",
        b"\xa0",
        b"\x85",
        b"\x08",
        b"\xc2\xad",
        "\u{200b}".as_bytes(),
        "\u{2028}".as_bytes(),
        "\u{3000}".as_bytes(),
    ];
    for mark in marks {
        let compiled = compile_with(&text, mark);
        assert_eq!(
            names(&compiled, [&[5, 1]]),
            ["ACME-A-MIB::alpha"],
            "{mark:?}"
        );
        let beta = compiled.name(&enterprise(&[99998]));
        assert_eq!(beta, "ACME-B-MIB::beta", "{mark:?}");
        assert_eq!(compiled.findings("parse_error"), [], "{mark:?}");
    }
}

/// It costs neither the rest of its line nor the module after it.
#[test]
fn an_unexpected_character_alone_is_skipped() {
    let text = module_text(
        "ACME-MIB",
        &format!("{ROOT}~ tank OBJECT IDENTIFIER ::= {{ acme\n 5\n 1 }}"),
    );
    for character in ["$", "?", "=", "\u{a7}"] {
        let compiled = compile_with(&format!("~ {text}"), character.as_bytes());
        assert_eq!(
            names(&compiled, [&[5, 1]]),
            ["ACME-MIB::tank"],
            "{character}"
        );
        // The first one is in no module.
        assert_eq!(compiled.findings("parse_error").len(), 1, "{character}");
    }
}

/// The word around it is no name: no part of the word is published, and nothing else gets
/// its OID.
#[test]
fn an_unexpected_character_spoils_its_word() {
    for word in [
        "_tank",
        "$tank",
        "ta$nk",
        "tank$",
        "ta\u{e9}nk",
        "tank\u{e9}",
        "ta\u{200b}nk",
        "ta\u{feff}nk",
        "\u{e0}tank",
        "3$",
    ] {
        let text = module_text(
            "ACME-MIB",
            &format!(
                "{ROOT}open OBJECT IDENTIFIER ::=\n\
                 {word} OBJECT IDENTIFIER ::= {{ acme 1 }}\n\
                 {}step OBJECT IDENTIFIER ::= {{ acme {word} 3 }}\n\
                 label OBJECT IDENTIFIER ::= {{ acme {word}(4) 1 }}\n{}",
                scalar(word, "acme 2"),
                scalar("last", "acme 5"),
            ),
        );
        let compiled = Collection::single(&text).compile();
        let oids: [&[u32]; 7] = [&[], &[1], &[2], &[3], &[4], &[4, 1], &[5]];
        let expected = ["ACME-MIB::acme", "", "", "", "", "", "ACME-MIB::last"];
        assert_eq!(names(&compiled, oids), expected, "{word}");
        let errors = compiled.findings("parse_error");
        let line = line_of(&text, &format!("{word} OBJECT-TYPE"));
        assert!(errors.iter().any(|error| error.1 == line), "{errors:?}");
    }
}

/// Status and access words and reserved ASN.1 words.
const KEYWORDS: [&str; 6] = [
    "current",
    "mandatory",
    "optional",
    "read-only",
    "NULL",
    "MAX",
];

#[test]
fn a_keyword_can_be_a_name() {
    for word in KEYWORDS {
        let base = module_text(
            "BASE-MIB",
            &format!(
                "{ROOT}{}{word} OBJECT IDENTIFIER ::= {{ acme 2 }}",
                scalar("before", "acme 1"),
            ),
        );
        let label = module_text(
            "LABEL-MIB",
            &format!("x OBJECT IDENTIFIER ::= {{ enterprises 99999 3 {word}(4) 5 }}"),
        );
        let user = format!(
            "ACME-MIB DEFINITIONS ::= BEGIN\n\
             IMPORTS {word} FROM BASE-MIB OBJECT-TYPE FROM SNMPv2-SMI;\n\
             level OBJECT-TYPE SYNTAX INTEGER {{ {word}(1) }} ACCESS read-only STATUS mandatory \
             DEFVAL {{ {word} }} ::= {{ {word} 1 }}\n\
             tank OBJECT IDENTIFIER ::= {{ BASE-MIB.{word} 2 }}\nEND\n"
        );
        let own = module_text(
            "OWN-MIB",
            &format!(
                "own OBJECT IDENTIFIER ::= {{ enterprises 99999 9 }}\n{}\
                 high NOTIFICATION-TYPE OBJECTS {{ {word} }} STATUS current DESCRIPTION \"x\" \
                 ::= {{ own 0 1 }}",
                scalar(word, "own 1"),
            ),
        );
        let files = [
            ("a.mib", &*user),
            ("base.mib", &base),
            ("label.mib", &label),
            ("own.mib", &own),
        ];
        let compiled = Collection::new().pack("acme", "vendor", &files).compile();

        assert_eq!(compiled.findings("parse_error"), [], "{word}");
        let oids: [&[u32]; 5] = [&[2], &[3, 4], &[2, 1], &[2, 2], &[9, 1]];
        let expected = [
            format!("BASE-MIB::{word}"),
            format!("LABEL-MIB::{word}"),
            "ACME-MIB::level".to_string(),
            "ACME-MIB::tank".to_string(),
            format!("OWN-MIB::{word}"),
        ];
        assert_eq!(names(&compiled, oids), expected);
        let high = compiled
            .catalog
            .get(&enterprise(&[99999, 9, 0, 1]))
            .unwrap();
        assert_eq!(high.kind(), Kind::Notification, "{word}");
        assert_eq!(high.objects().count(), 1, "{word}");
    }
}

/// A definition without its end does not take the name or the OID of the next one.
#[test]
fn an_unclosed_definition_ends_before_a_name_that_is_a_keyword() {
    let object = "open OBJECT-TYPE SYNTAX Integer32";
    let heads = [
        "open TRAP-TYPE ENTERPRISE acme VARIABLES".to_string(),
        "open TRAP-TYPE ENTERPRISE".to_string(),
        "open OBJECT IDENTIFIER ::=".to_string(),
        "open OBJECT IDENTIFIER ::= { acme 4".to_string(),
        format!("{object} ACCESS"),
        format!("{object} ACCESS read-only STATUS"),
        format!("{object} ACCESS read-only STATUS mandatory DEFVAL {{"),
        format!("{object} ACCESS read-only STATUS mandatory DESCRIPTION"),
    ];
    for word in KEYWORDS {
        for head in &heads {
            for next in [
                scalar(word, "acme 6"),
                format!("{word} OBJECT IDENTIFIER ::= {{ acme 6 }}\n"),
            ] {
                let text = module_text("ACME-MIB", &format!("{ROOT}{head}\n{next}"));
                let compiled = Collection::single(&text).compile();
                let name = names(&compiled, [&[6]]);
                assert_eq!(name, [format!("ACME-MIB::{word}")], "{text}");
            }
        }
    }
}
