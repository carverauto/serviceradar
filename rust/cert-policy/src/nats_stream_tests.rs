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
