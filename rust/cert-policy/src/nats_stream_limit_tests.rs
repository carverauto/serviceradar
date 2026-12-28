use super::*;

fn stream(max_bytes: i64, owner: Option<&str>) -> Config {
    Config {
        max_bytes,
        metadata: owner
            .map(|owner| ("serviceradar.owner".to_string(), owner.to_string()))
            .into_iter()
            .collect(),
        ..Default::default()
    }
}

#[test]
fn a_stream_gets_the_configured_size_or_a_default_when_it_has_none() {
    for (existing, owner, configured, expected) in [
        (-1, None, None, Some(2_147_483_648)),
        (-1, None, Some(500), Some(500)),
        (700, None, Some(500), Some(500)),
        (500, None, Some(500), None),
        // Nothing configured: a limit that someone set stays.
        (700, None, None, None),
        // The owner decides, whatever is configured here.
        (700, Some("otel-log-collector"), Some(500), None),
    ] {
        assert_eq!(
            new_limit(&stream(existing, owner), configured),
            expected,
            "existing={existing} owner={owner:?} configured={configured:?}"
        );
    }
}

#[test]
fn the_size_comes_from_the_variable_of_the_stream() {
    let read = |value: &'static str| {
        configured_max_bytes("my-events", move |name| {
            (name == "SERVICERADAR_JS_MY_EVENTS_MAX_BYTES").then(|| value.into())
        })
    };
    assert_eq!(read(" 4096 ").unwrap(), Some(4096));
    assert_eq!(read("").unwrap(), None);
    assert_eq!(configured_max_bytes("my-events", |_| None).unwrap(), None);

    for invalid in [" ", "\t\n", "0", "-1", "2G", "1.5"] {
        let error = read(invalid).unwrap_err().to_string();
        assert!(
            error.contains("SERVICERADAR_JS_MY_EVENTS_MAX_BYTES"),
            "{error}"
        );
    }
}
