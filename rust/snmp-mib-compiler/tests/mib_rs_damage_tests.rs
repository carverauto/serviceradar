//! Tests of the parser fixes in `third_party/rust_patches/mib-rs-0.10.0`: text that is no
//! ASN.1 gives no name and no OID, and what stands around it is read.

use crate::fixtures::{Collection, Compiled, enterprise, module_text, scalar};
use snmp_mib::Kind;

const ROOT: &str = "acme OBJECT IDENTIFIER ::= { enterprises 99999 }\n";

fn compile(body: &str) -> Compiled {
    Collection::single(&module_text("ACME-MIB", &format!("{ROOT}{body}\n"))).compile()
}

/// The names of ACME-MIB in the catalog and the end of their OIDs, except the root.
fn names(compiled: &Compiled) -> Vec<(String, String)> {
    let mut detail = compiled.detail();
    detail.retain(|line| line["type"] == "oid" && line["module"] == "ACME-MIB");
    let names = detail.iter().map(|line| {
        let oid = line["oid"].as_str().unwrap();
        let end = oid.strip_prefix("1.3.6.1.4.1.99999.").unwrap_or(oid);
        (line["name"].as_str().unwrap().to_string(), end.to_string())
    });
    let is_root = |name: &(String, String)| name.0 == "acme" && name.1.ends_with(".99999");
    names.filter(|name| !is_root(name)).collect()
}

fn pairs(names: &[(&str, &str)]) -> Vec<(String, String)> {
    let names = names.iter();
    names.map(|(a, b)| (a.to_string(), b.to_string())).collect()
}

/// A comment can stand at each `~`.
const COMMENTED: &str = "~
tank ~ OBJECT IDENTIFIER ::= ~ { acme ~ 1 ~ }
~ level OBJECT-TYPE ~ SYNTAX INTEGER { up(1), ~ down(2) ~ } ~ ACCESS read-only ~ STATUS mandatory
~ DESCRIPTION \"d\" ~ ::= { tank 2 }
more OBJECT-TYPE SYNTAX Integer32 (0..10) ~ MAX-ACCESS read-only STATUS current ~ ::= { tank 3 }
low NOTIFICATION-TYPE OBJECTS { level, ~ more } ~ STATUS current DESCRIPTION \"d\" ::= { acme 0 5 }
old TRAP-TYPE ~ ENTERPRISE acme ~ DESCRIPTION \"d\" ~ ::= 4 ~
";

/// A mark that starts a comment in another language hides the rest of its line, and the text
/// after it defines nothing.
#[test]
fn a_comment_of_another_language_is_skipped() {
    // Two findings in one line with one text are one.
    let places = COMMENTED.matches('~').count();
    let lines = COMMENTED.lines().filter(|line| line.contains('~')).count();
    let entries = |compiled: &Compiled| {
        let mut detail = compiled.detail();
        detail.retain(|line| line["type"] == "oid");
        detail
    };
    let expected = entries(&compile(&COMMENTED.replace('~', "")));
    assert_eq!(names(&compile(&COMMENTED.replace('~', ""))).len(), 5);
    let mut comments = vec![" /* 7 } */ ".to_string(), "/* x*/".to_string()];
    for mark in [
        " #",
        " //",
        "//",
        " /*",
        " *",
        " %",
        " !",
        " &",
        " ==",
        " ~~",
        " \u{2013}",
        " \u{2014}",
    ] {
        for text in [
            "",
            "the root",
            "tank OBJECT IDENTIFIER ::= { acme 7 }",
            "level OBJECT-TYPE SYNTAX Integer32 ACCESS read-only STATUS mandatory ::= { acme 7 }",
            "This is the END of the first part",
            "was \"(0..5)\" }",
            "[Page 3]",
        ] {
            comments.push(format!("{mark} {text}\n"));
        }
    }
    for comment in comments {
        let compiled = compile(&COMMENTED.replace('~', &comment));
        assert_eq!(entries(&compiled), expected, "{comment}");
        let errors = compiled.findings("parse_error").len();
        let expected = if comment.ends_with('\n') {
            places
        } else {
            lines
        };
        assert_eq!(errors, expected, "{comment}");
    }
}

/// What was skipped can be a step or the name of one, so the OID is not known.
#[test]
fn an_oid_with_an_unexpected_character_is_not_read() {
    let characters = [
        "?",
        "=",
        "@",
        "$",
        "<",
        "\u{a7}",
        "\u{e9}",
        "\u{43f}\u{43e}",
    ];
    let oids = [
        "acme ~(4) 7",
        "acme ~ 7",
        "acme 7 ~",
        "acme ~",
        "acme\n ~\n 7",
        "acme~\n 7",
        "~, 2 7",
        "~ 2 7",
        // The number is behind the mark.
        "acme # 7\n",
        "acme // 7\n",
    ];
    for character in characters {
        for oid in oids {
            let oid = oid.replace('~', character);
            let node = format!("lost OBJECT IDENTIFIER ::= {{ {oid} }}\n");
            for lost in [node, scalar("lost", &oid)] {
                let below = scalar("below", "lost 1") + &scalar("last", "acme 8");
                let compiled = compile(&format!("{lost}{below}"));
                assert_eq!(names(&compiled), pairs(&[("last", "8")]), "{lost}");
                let unresolved = compiled.findings("unresolved_object");
                let unresolved: Vec<&str> = unresolved.iter().map(|it| it.2).collect();
                assert_eq!(unresolved, ["lost", "below"], "{lost}");
            }
        }
    }
}

/// The word in front of it is not its name, and an unfinished definition does not get its OID.
#[test]
fn a_definition_whose_name_cannot_be_read_gives_nothing_its_oid() {
    let befores = [
        "Level ::= Foo",
        "Level ::= TEXTUAL-CONVENTION STATUS current DESCRIPTION \"d\" SYNTAX Foo",
        "open TRAP-TYPE ENTERPRISE acme DESCRIPTION \"d\"",
        "open OBJECT IDENTIFIER ::=",
        "open OBJECT-TYPE SYNTAX Integer32 ACCESS",
    ];
    let object = scalar("", "acme 1");
    let after = [
        " OBJECT IDENTIFIER ::= { acme 1 }\n",
        &object,
        " TRAP-TYPE ENTERPRISE acme DESCRIPTION \"d\" ::= 6\n",
    ];
    for before in befores {
        for name in ["?", "@", "\u{e9}", "\u{43f}\u{43e}", "other}"] {
            for after in after {
                let last = scalar("last", "acme 8");
                let compiled = compile(&format!("{before}\n{name}{after}{last}"));
                let case = format!("{before}\n{name}{after}");
                assert_eq!(names(&compiled), pairs(&[("last", "8")]), "{case}");
                assert!(!compiled.findings("parse_error").is_empty(), "{case}");
            }
        }
    }
}

/// The closing quote is missing, or there is one too many, so every string after it would
/// begin where one ends. The strings are in step again at the next line of code.
#[test]
fn a_quote_too_many_or_too_few_costs_one_definition_its_kind() {
    let object = |number: usize| {
        let text = "\"The on/off state, 1 = on.\n Its INDEX is in %.\"";
        let oid = format!("acme {number}");
        scalar(&format!("obj{number}"), &oid).replace("\"x\"", text)
    };
    let objects: Vec<String> = (1..=6).map(object).collect();
    let expected: Vec<_> = (1..=6)
        .map(|number| (format!("obj{number}"), number.to_string()))
        .collect();
    for damaged in 0..objects.len() {
        for (from, to) in [
            ("%.\"", "%."),
            ("%.\"", "%.\"\""),
            ("%.\"", "%.\" \""),
            ("\"The", "The"),
            ("\"The", "\" \"The"),
            ("state", "\"state"),
        ] {
            let mut objects = objects.clone();
            objects[damaged] = objects[damaged].replace(from, to);
            let compiled = compile(&objects.concat());
            let case = format!("{damaged}: {to}");
            assert_eq!(names(&compiled), expected, "{case}");
            for (index, _) in objects.iter().enumerate().filter(|it| it.0 != damaged) {
                let oid = enterprise(&[99999, u32::try_from(index).unwrap() + 1]);
                let entry = compiled.catalog.get(&oid).unwrap();
                assert_eq!(entry.kind(), Kind::Scalar, "{case}: {index}");
            }
            assert!(!compiled.findings("parse_error").is_empty(), "{case}");
        }
    }
}

/// Behind a word, a mark that ends the line is dirt, and one that shows nothing always is.
#[test]
fn a_mark_behind_a_word_does_not_cost_the_word() {
    let body = "tank OBJECT IDENTIFIER~\n ::= { acme 1 }\n\
        level~\n OBJECT-TYPE~\n SYNTAX Integer32~\n MAX-ACCESS read-only~\n STATUS current~\n\
        ::= { tank 2 }\n\
        old TRAP-TYPE~\n ENTERPRISE acme~\n ::= 3~\n";
    let expected = pairs(&[("old", "0.3"), ("tank", "1"), ("level", "1.2")]);
    let places = body.matches('~').count();
    for (mark, errors) in [
        ("\\", places),
        ("*", places),
        ("$ \t", places),
        ("%", places),
        ("@ -- x", places),
        ("\u{200b}", 0),
        ("\u{ad}", 0),
        ("\u{feff} ", 0),
    ] {
        let compiled = compile(&body.replace('~', mark));
        assert_eq!(names(&compiled), expected, "{mark:?}");
        let level = compiled.catalog.get(&enterprise(&[99999, 1, 2])).unwrap();
        assert_eq!(level.kind(), Kind::Scalar, "{mark:?}");
        assert_eq!(compiled.findings("parse_error").len(), errors, "{mark:?}");
    }
}

/// The name is missing altogether, whatever the unfinished definition before it ends with.
#[test]
fn a_definition_without_a_name_gives_nothing_its_oid() {
    let befores = [
        "open OBJECT-TYPE SYNTAX Integer32 MAX-ACCESS read-only STATUS current DESCRIPTION \"x\"",
        "open OBJECT-GROUP",
        "open TRAP-TYPE ENTERPRISE acme DESCRIPTION \"x\"",
        "open NOTIFICATION-TYPE OBJECTS { last } STATUS current DESCRIPTION \"x\"",
        "open MODULE-IDENTITY LAST-UPDATED \"202001010000Z\"",
    ];
    let object = scalar("", "acme 7");
    let last = scalar("last", "acme 8");
    for before in befores {
        for after in [
            "OBJECT IDENTIFIER ::= { acme 7 }\n",
            "OBJECT IDENTIFIER : ::= { acme 7 }\n",
            &object,
            &object.replace("SYNTAX", ": SYNTAX"),
            "TRAP-TYPE , ENTERPRISE acme DESCRIPTION \"d\" ::= 6\n",
            "TRAP-TYPE ENTERPRISE acme DESCRIPTION \"d\" ::= 6\n",
        ] {
            let compiled = compile(&format!("{before}\n{after}{last}"));
            let case = format!("{before}\n{after}");
            assert_eq!(names(&compiled), pairs(&[("last", "8")]), "{case}");
            assert!(!compiled.findings("parse_error").is_empty(), "{case}");
        }
    }
    // A keyword that is written twice starts no definition.
    let twice = scalar("level", "acme 1").replace("OBJECT-TYPE", "OBJECT-TYPE OBJECT-TYPE");
    let compiled = compile(&format!("{twice}{last}"));
    assert_eq!(names(&compiled), pairs(&[("level", "1"), ("last", "8")]));
}

/// The mark hides the rest of the line also when it touches the word before it. Inside a word
/// it is a part of the word.
#[test]
fn a_comment_of_another_language_can_touch_the_word_before_it() {
    let hidden = "fake OBJECT IDENTIFIER ::= { acme 7 }";
    let before = "tank OBJECT IDENTIFIER ::= { acme\n 1 }\n";
    for mark in [
        "#", "%", "!", "&", "*", "==", "~~", "//", "/*", "\u{2013}", "@#", "##",
    ] {
        let trap = format!("old TRAP-TYPE ENTERPRISE acme ::= 5{mark} {hidden}\n");
        let word = before.replace("acme\n", &format!("acme{mark} {hidden}\n"));
        let expected = pairs(&[("old", "0.5"), ("tank", "1")]);
        let compiled = compile(&format!("{trap}{word}"));
        if mark == "@#" {
            // The `@` can be a step of the OID.
            assert_eq!(names(&compiled), pairs(&[("old", "0.5")]), "{mark}");
        } else {
            assert_eq!(names(&compiled), expected, "{mark}");
        }
    }
    for mark in ["#", "%", "!", "&", "*", "\u{2013}"] {
        let word = before.replace("acme\n", &format!("acme{mark}port"));
        let last = scalar("last", "acme 8");
        let compiled = compile(&format!("{word}{last}"));
        assert_eq!(names(&compiled), pairs(&[("last", "8")]), "{mark}");
    }
}
