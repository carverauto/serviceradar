use super::super::tests::{GIB, collector_config};
use super::*;

fn existing_stream(
    max_bytes: i64,
    replicas: usize,
    owner: Option<&str>,
) -> jetstream::stream::Config {
    let mut metadata = HashMap::new();
    if let Some(owner) = owner {
        metadata.insert(OWNER_METADATA_KEY.to_string(), owner.to_string());
    }
    jetstream::stream::Config {
        name: "ARANCINI_CAUSAL".to_string(),
        subjects: vec![
            "arancini.peers.>".to_string(),
            "arancini.routers.>".to_string(),
            "arancini.updates.>".to_string(),
        ],
        storage: StorageType::File,
        retention: RetentionPolicy::Limits,
        max_bytes,
        max_age: Duration::from_secs(24 * 60 * 60),
        num_replicas: replicas,
        metadata,
        ..Default::default()
    }
}

#[test]
fn existing_ten_gib_stream_is_reconciled_to_two_gib() {
    let existing = existing_stream(10 * GIB, 1, Some(OWNER));

    let plan = plan_stream_reconcile(&existing, &collector_config(2 * GIB, 1))
        .expect("a 10 GiB stream configured at 2 GiB must be updated");

    assert_eq!(plan.before.max_bytes, 10 * GIB);
    assert_eq!(plan.after.max_bytes, 2 * GIB);
    assert_eq!(plan.config.max_bytes, 2 * GIB);
    assert_eq!(plan.config.discard, DiscardPolicy::New);
}

#[test]
fn replicas_are_reconciled_on_an_existing_stream() {
    let existing = existing_stream(2 * GIB, 1, Some(OWNER));

    let plan = plan_stream_reconcile(&existing, &collector_config(2 * GIB, 3))
        .expect("a replica change must be applied");

    assert_eq!(plan.before.num_replicas, 1);
    assert_eq!(plan.config.num_replicas, 3);
}

#[test]
fn claim_overrides_an_event_writer_claim() {
    let existing = existing_stream(GIB, 1, Some("event-writer"));

    let plan = plan_stream_reconcile(&existing, &collector_config(2 * GIB, 1))
        .expect("an event-writer claim must be overridden");

    assert_eq!(plan.before.owner.as_deref(), Some("event-writer"));
    assert_eq!(
        plan.config
            .metadata
            .get(OWNER_METADATA_KEY)
            .map(String::as_str),
        Some(OWNER)
    );
    assert_eq!(plan.config.max_bytes, 2 * GIB);

    // Converged: the next start finds its own claim and shape and issues no update.
    assert!(plan_stream_reconcile(&plan.config, &collector_config(2 * GIB, 1)).is_none());
}

#[test]
fn claim_overrides_an_event_writer_claim_even_when_the_shape_matches() {
    let existing = existing_stream(2 * GIB, 1, Some("event-writer"));

    let plan = plan_stream_reconcile(&existing, &collector_config(2 * GIB, 1))
        .expect("the claim alone must trigger an update");

    assert_eq!(
        plan.config
            .metadata
            .get(OWNER_METADATA_KEY)
            .map(String::as_str),
        Some(OWNER)
    );
}

#[test]
fn legacy_stream_without_metadata_is_claimed_without_waiting() {
    let existing = existing_stream(10 * GIB, 1, None);

    let plan = plan_stream_reconcile(&existing, &collector_config(2 * GIB, 1))
        .expect("a legacy stream must be claimed");

    assert_eq!(plan.before.owner, None);
    assert_eq!(plan.after.owner.as_deref(), Some(OWNER));
    assert_eq!(plan.config.max_bytes, 2 * GIB);
}

#[test]
fn claim_and_shrink_preserve_existing_subjects_and_other_metadata() {
    let mut existing = existing_stream(10 * GIB, 1, Some("event-writer"));
    existing.subjects = vec![
        "bgp.causal.extra.>".to_string(),
        "arancini.updates.>".to_string(),
    ];
    existing
        .metadata
        .insert("example.note".to_string(), "kept".to_string());

    let mut config = collector_config(2 * GIB, 1);
    config.stream_subjects = Some(vec!["arancini.peer.>".to_string()]);

    let plan = plan_stream_reconcile(&existing, &config).expect("update planned");

    assert_eq!(plan.after.owner.as_deref(), Some(OWNER));
    assert_eq!(plan.config.max_bytes, 2 * GIB);
    assert_eq!(
        plan.config.subjects,
        vec![
            "bgp.causal.extra.>".to_string(),
            "arancini.updates.>".to_string(),
            "arancini.peer.>".to_string(),
            "arancini.peers.>".to_string(),
            "arancini.routers.>".to_string(),
        ]
    );
    assert_eq!(
        plan.config.metadata.get("example.note").map(String::as_str),
        Some("kept")
    );
    assert_eq!(plan.config.max_age, existing.max_age);
    assert_eq!(plan.config.retention, existing.retention);
}

/// The configured age is a ceiling. The incident shape (discard-new, limits, no
/// age limit) never frees space once full, so an unlimited age, like a longer one,
/// is lowered to the ceiling; a shorter age is a stricter bound and is kept.
#[test]
fn max_age_is_reconciled_to_at_most_the_configured_age() {
    const DAY: Duration = Duration::from_secs(24 * 60 * 60);
    let config = collector_config(2 * GIB, 1);
    let existing_with_age = |max_age| {
        let mut existing = existing_stream(2 * GIB, 1, Some(OWNER));
        existing.discard = DiscardPolicy::New;
        existing.max_age = max_age;
        existing
    };

    for unbounded in [Duration::ZERO, 7 * DAY] {
        let plan = plan_stream_reconcile(&existing_with_age(unbounded), &config)
            .unwrap_or_else(|| panic!("max_age {unbounded:?} must be lowered to {DAY:?}"));
        assert_eq!(plan.before.max_age, unbounded);
        assert_eq!(plan.config.max_age, DAY);
        assert!(plan_stream_reconcile(&plan.config, &config).is_none());
    }

    let shorter = existing_with_age(DAY / 4);
    assert!(plan_stream_reconcile(&shorter, &config).is_none());
}

#[test]
fn unbounded_discard_new_limits_stream_is_refused() {
    let mut stream = desired_stream_config(&collector_config(2 * GIB, 1));
    assert!(ensure_bounded_age(&stream).is_ok());

    stream.max_age = Duration::ZERO;
    assert!(ensure_bounded_age(&stream).is_err());

    stream.discard = DiscardPolicy::Old;
    assert!(ensure_bounded_age(&stream).is_ok());
}

#[test]
fn absent_stream_is_created_claimed_at_the_configured_shape() {
    let mut config = collector_config(2 * GIB, 3);
    config.stream_max_age_secs = std::num::NonZeroU64::new(6 * 60 * 60).unwrap();
    let created = desired_stream_config(&config);

    assert_eq!(created.name, "ARANCINI_CAUSAL");
    assert_eq!(created.max_bytes, 2 * GIB);
    assert_eq!(created.max_age, Duration::from_secs(6 * 60 * 60));
    assert_eq!(created.num_replicas, 3);
    assert_eq!(created.discard, DiscardPolicy::New);
    assert_eq!(
        created.metadata.get(OWNER_METADATA_KEY).map(String::as_str),
        Some(OWNER)
    );
    assert_eq!(
        created.subjects,
        vec![
            "arancini.peers.>".to_string(),
            "arancini.routers.>".to_string(),
            "arancini.updates.>".to_string(),
        ]
    );
}
