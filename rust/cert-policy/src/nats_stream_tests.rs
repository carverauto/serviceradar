use super::uncovered_subjects;

#[test]
fn only_a_pattern_that_matches_every_published_message_covers_the_subject() {
    for (stored, published, covered) in [
        ("logs.>", "logs.synthetic", true),
        ("logs.>", "logs.synthetic.>", true),
        ("logs.*", "logs.synthetic", true),
        ("logs.*", "logs.*", true),
        ("logs.synthetic", "logs.synthetic", true),
        // `>` needs at least one token after the prefix.
        ("logs.>", "logs", false),
        // One token cannot stand for a wildcard tail.
        ("logs.*", "logs.>", false),
        ("logs.*", "logs.synthetic.extra", false),
        ("logs.synthetic", "logs.*", false),
        ("logs.synthetic", "logs.other", false),
    ] {
        let uncovered = uncovered_subjects(&[stored.to_string()], &[published.to_string()]);
        assert_eq!(
            uncovered.is_empty(),
            covered,
            "stream subject {stored}, published subject {published}"
        );
    }
}

use super::covers as subject_covers;

#[test]
fn wildcard_covers_literals() {
    // the #4303/#4302 cases: the events stream's `logs.>` already owns these,
    // so the literal append must be skipped (no overlapping STREAM.UPDATE).
    assert!(subject_covers("logs.>", "logs.example"));
    assert!(subject_covers("logs.>", "logs.syslog"));
    assert!(subject_covers("logs.>", "logs.example.partition-a"));
    assert!(subject_covers("logs.*", "logs.example"));
    assert!(subject_covers("logs.example", "logs.example"));
}

#[test]
fn does_not_cover_unrelated_or_narrower() {
    assert!(!subject_covers("otel.>", "logs.example"));
    assert!(!subject_covers("logs.example", "logs.syslog"));
    assert!(!subject_covers("logs.*", "logs.example.extra"));
    // a literal pattern must not be treated as covering the wildcard
    assert!(!subject_covers("logs.example", "logs.>"));
}
