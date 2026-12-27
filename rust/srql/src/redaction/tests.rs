use super::keys::normalize_key;
use super::*;
use crate::parser::Entity;
use serde_json::json;
use std::borrow::Cow;

#[test]
fn disabled_by_default_returns_values_verbatim_without_allocating() {
    let policy = RedactionPolicy::default();
    assert!(!policy.enabled);

    let body = "login failed password=example-not-a-secret";
    let result = policy.redact_text(body);
    assert!(matches!(result, Cow::Borrowed(_)));
    assert_eq!(result.as_ref(), body);

    let mut rows = vec![json!({
        "body": body,
        "attributes": { "password": "example-not-a-secret" }
    })];
    policy.redact_results_for_entity(&Entity::Logs, &mut rows);
    assert_eq!(rows[0]["body"], body);
    assert_eq!(rows[0]["attributes"]["password"], "example-not-a-secret");
}

#[test]
fn enabled_builtin_patterns_mask_body_and_attributes_across_shapes() {
    let policy = RedactionPolicy::builtin_enabled();

    let mut rows = vec![json!({
        "body": "login failed password=example-not-a-secret",
        "attributes": {
            "client_secret": "example-client-secret",
            "authorization": "Bearer example-token",
            "note": r#"payload {"api_key":"example-api-key"} ok"#,
            "safe": "hello world",
            "key": "cache-key-001"
        }
    })];
    policy.redact_results_for_entity(&Entity::Logs, &mut rows);

    assert_eq!(rows[0]["body"], "login failed password=[REDACTED]");
    assert_eq!(rows[0]["attributes"]["client_secret"], "[REDACTED]");
    assert_eq!(rows[0]["attributes"]["authorization"], "[REDACTED]");
    assert_eq!(
        rows[0]["attributes"]["note"],
        r#"payload {"api_key":"[REDACTED]"} ok"#
    );
    assert_eq!(rows[0]["attributes"]["safe"], "hello world");
    assert_eq!(rows[0]["attributes"]["key"], "cache-key-001");
}

#[test]
fn enabled_builtin_patterns_cover_erlang_and_elixir_renderings_and_idempotence() {
    let policy = RedactionPolicy::builtin_enabled();

    assert_eq!(
        policy.redact_text(r#"password => <<"example-bin">>"#),
        r#"password => <<"[REDACTED]">>"#
    );
    assert_eq!(
        policy.redact_text(r#"{:password, "example-tuple"}"#),
        r#"{:password, "[REDACTED]"}"#
    );
    assert_eq!(policy.redact_text("key: <<1, 2,\n 3>>"), "key: [REDACTED]");
    assert_eq!(
        policy.redact_text(r#"password=[REDACTED] <<"stale-bin">>"#),
        "password=[REDACTED]"
    );

    let once = policy.redact_text("authorization: Bearer example-jwt");
    assert_eq!(once, "authorization: [REDACTED]");
    assert_eq!(policy.redact_text(&once), once);
}

#[test]
fn enabled_extra_attribute_keys_are_masked_recursively() {
    let policy = RedactionPolicy::with_extra_keys(["account_pin"]);
    let mut rows = vec![json!({
        "body": "event received",
        "attributes": {
            "account_pin": "0000",
            "nested": {
                "ACCOUNT-PIN": "1111",
                "items": [{ "user_account_pin": "2222", "keep": "ok" }]
            }
        }
    })];
    policy.redact_results_for_entity(&Entity::Events, &mut rows);

    assert_eq!(rows[0]["attributes"]["account_pin"], "[REDACTED]");
    assert_eq!(rows[0]["attributes"]["nested"]["ACCOUNT-PIN"], "[REDACTED]");
    assert_eq!(
        rows[0]["attributes"]["nested"]["items"][0]["user_account_pin"],
        "[REDACTED]"
    );
    assert_eq!(rows[0]["attributes"]["nested"]["items"][0]["keep"], "ok");
}

#[test]
fn dotted_policy_key_masks_the_same_field_in_attributes_and_log_text() {
    let policy = RedactionPolicy::with_extra_keys(["account.pin"]);
    let mut rows = vec![json!({
        "attributes": {"account.pin": "4321", "pin": "public"},
        "body": r#"{"account.pin":"4321"}"#,
        "message": r#"account.pin=4321 {"Account..Pin", "4321"} pin=public"#,
        "detail": r#"{\"account.pin\":\"4321\"}"#
    })];
    policy.redact_results_for_entity(&Entity::Logs, &mut rows);
    assert_eq!(rows[0], json!({
        "attributes": {"account.pin": "[REDACTED]", "pin": "public"},
        "body": r#"{"account.pin":"[REDACTED]"}"#,
        "message": r#"account.pin=[REDACTED] {"Account..Pin", "[REDACTED]"} pin=public"#,
        "detail": r#"{\"account.pin\":\"[REDACTED]\"}"#
    }));
}

#[test]
fn extra_attribute_keys_apply_to_text_and_string_values() {
    let policy = RedactionPolicy::with_extra_keys(["account_pin"]);
    assert_eq!(
        policy.redact_text("lookup account_pin=4321 done"),
        "lookup account_pin=[REDACTED] done"
    );
    assert_eq!(
        policy.redact_text("lookup Account-Pin: 4321"),
        "lookup Account-Pin: [REDACTED]"
    );

    let mut rows = vec![json!({ "body": r#"payload {"account_pin":"4321"}"# })];
    policy.redact_results_for_entity(&Entity::Logs, &mut rows);
    assert_eq!(rows[0]["body"], r#"payload {"account_pin":"[REDACTED]"}"#);
}

#[test]
fn extra_attribute_keys_apply_to_text_without_builtin_patterns() {
    let policy = RedactionPolicy {
        use_builtin_patterns: false,
        ..RedactionPolicy::with_extra_keys(["account_pin"])
    };
    assert_eq!(
        policy.redact_text("account_pin=4321 password=example-pass"),
        "account_pin=[REDACTED] password=example-pass"
    );
    let mut rows = vec![json!({ "body": "account_pin=4321" })];
    policy.redact_results_for_entity(&Entity::Logs, &mut rows);
    assert_eq!(rows[0]["body"], "account_pin=[REDACTED]");
}

#[test]
fn escaped_json_quotes_are_masked() {
    let policy = RedactionPolicy::builtin_enabled();
    assert_eq!(
        policy.redact_text(r#"{\"password\":\"example-pass\"}"#),
        r#"{\"password\":\"[REDACTED]\"}"#
    );
    assert_eq!(
        policy.redact_text(r#"body={\"user\":\"u1\",\"api_key\": \"example-key\"}"#),
        r#"body={\"user\":\"u1\",\"api_key\": \"[REDACTED]\"}"#
    );
    let once = policy.redact_text(r#"{\"password\":\"example-pass\"}"#);
    assert_eq!(policy.redact_text(&once), once);
}

#[test]
fn hyphenated_keys_are_masked() {
    let policy = RedactionPolicy::builtin_enabled();
    assert_eq!(
        policy.redact_text("X-Api-Key: example-api-key"),
        "X-Api-Key: [REDACTED]"
    );
    assert_eq!(
        policy.redact_text("private-key=example-private"),
        "private-key=[REDACTED]"
    );
    assert_eq!(
        policy.redact_text("hdr x-auth-token: example-token ok"),
        "hdr x-auth-token: [REDACTED] ok"
    );
}

#[test]
fn quoted_auth_scheme_values_are_masked() {
    let policy = RedactionPolicy::builtin_enabled();
    assert_eq!(
        policy.redact_text(r#"authorization: Bearer "example-bearer""#),
        "authorization: [REDACTED]"
    );
    assert_eq!(
        policy.redact_text("authorization: Basic 'example-basic' next"),
        "authorization: [REDACTED] next"
    );
}

#[test]
fn leading_and_consecutive_underscores_are_masked() {
    let policy = RedactionPolicy::builtin_enabled();
    assert_eq!(
        policy.redact_text("_password=example-pass"),
        "_password=[REDACTED]"
    );
    assert_eq!(
        policy.redact_text("db__password=example-pass"),
        "db__password=[REDACTED]"
    );
    assert_eq!(
        policy.redact_text("--password=example-pass"),
        "--password=[REDACTED]"
    );
}

#[test]
fn unrelated_words_containing_fragments_are_untouched() {
    let policy = RedactionPolicy::builtin_enabled();
    let text = "monkey=banana keyboard: qwerty tokens_seen=3";
    assert!(matches!(policy.redact_text(text), Cow::Borrowed(_)));
}

#[test]
fn normalize_key_requires_an_alphanumeric_character() {
    assert_eq!(normalize_key("---"), None);
    assert_eq!(normalize_key("   "), None);
    assert_eq!(normalize_key("_"), None);
    assert_eq!(normalize_key("X-Api-Key").as_deref(), Some("x_api_key"));
    assert_eq!(normalize_key("_password").as_deref(), Some("_password"));
}

#[test]
fn non_telemetry_entities_are_not_modified() {
    let policy = RedactionPolicy::builtin_enabled();
    let mut rows = vec![json!({
        "body": "login failed password=example-not-a-secret",
        "attributes": { "token": "example-token" }
    })];
    policy.redact_results_for_entity(&Entity::Devices, &mut rows);
    assert_eq!(
        rows[0]["body"],
        "login failed password=example-not-a-secret"
    );
    assert_eq!(rows[0]["attributes"]["token"], "example-token");
}

#[test]
fn parses_setting_json_with_disabled_default() {
    assert_eq!(
        RedactionPolicy::from_setting_json(None).unwrap(),
        RedactionPolicy::disabled()
    );
    assert_eq!(
        RedactionPolicy::from_setting_json(Some("")).unwrap(),
        RedactionPolicy::disabled()
    );
    let parsed = RedactionPolicy::from_setting_json(Some(
        r#"{"enabled":true,"extra_attribute_keys":["custom_secret"]}"#,
    ))
    .unwrap();
    assert!(parsed.enabled);
    assert!(parsed.use_builtin_patterns);
    assert_eq!(parsed.extra_attribute_keys, vec!["custom_secret"]);
    assert_eq!(parsed.replacement, "[REDACTED]");
}

#[test]
fn redact_query_rows_json_follows_policy_and_entity() {
    let rows = r#"[{"body":"login password=example-pass","severity":"info"}]"#;
    let enabled = r#"{"enabled":true,"use_builtin_patterns":true,"extra_attribute_keys":[],"replacement":"[REDACTED]"}"#;
    let disabled = r#"{"enabled":false,"use_builtin_patterns":true,"extra_attribute_keys":[],"replacement":"[REDACTED]"}"#;

    let redacted: serde_json::Value = serde_json::from_str(
        &redact_query_rows_json("in:logs time:last_1h", rows, enabled)
            .unwrap()
            .expect("redacted rows"),
    )
    .unwrap();
    assert_eq!(redacted[0]["body"], "login password=[REDACTED]");
    assert_eq!(redacted[0]["severity"], "info");

    assert_eq!(
        redact_query_rows_json("in:logs time:last_1h", rows, disabled).unwrap(),
        None
    );
    assert_eq!(
        redact_query_rows_json("in:devices", rows, enabled).unwrap(),
        None
    );
    assert!(redact_query_rows_json("in:logs", "not json", enabled).is_err());
    assert!(redact_query_rows_json("in:logs", rows, "{").is_err());
}

#[test]
fn promoted_text_follows_the_same_policy_as_the_original_log() {
    let raw = "password=example-pass";
    let masked = "password=[REDACTED]";
    let rows = json!([{
        "body": raw, "title": raw, "description": raw, "message": raw,
        "metadata": {"event_summary": {"body": raw}, "event_id": "event-1"}
    }]).to_string();
    for query in ["in:logs", "in:events", "in:alerts"] {
        assert_eq!(redact_query_rows_json(query, &rows, r#"{"enabled":false}"#).unwrap(), None);
        let result = redact_query_rows_json(query, &rows, r#"{"enabled":true}"#).unwrap().unwrap();
        let page: serde_json::Value = serde_json::from_str(&result).unwrap();
        for key in ["body", "title", "description", "message"] {
            assert_eq!(page[0][key], masked);
        }
        assert_eq!(page[0]["metadata"]["event_summary"]["body"], masked);
        assert_eq!(page[0]["metadata"]["event_id"], "event-1");
    }
}

#[test]
fn sensitive_containers_are_masked_through_their_balanced_end() {
    let policy = RedactionPolicy::builtin_enabled();
    for value in [
        r#"{"login":{"value":"example"}}"#,
        r#"[["example"],{"value":[1,2]}]"#,
        r#"{"value":"\"}]", "more":"example"}"#,
        r#"["]",["example"]]"#,
        r#"{\"value\":\"}\",\"more\":\"example\"}"#,
    ] {
        assert_eq!(
            policy.redact_text(&format!("credentials={value} keep=yes")),
            "credentials=[REDACTED] keep=yes"
        );
        assert_eq!(
            policy.redact_text(&format!("{{:credentials, {value}}} keep=yes")),
            "{:credentials, [REDACTED]} keep=yes"
        );
    }
}

#[test]
fn configured_keys_keep_their_full_quoted_name() {
    for key in ["account/pin", "account pin"] {
        let policy = RedactionPolicy::with_extra_keys([key]);
        for (input, expected) in [
            (r#"{"KEY":"4321"}"#, r#"{"KEY":"[REDACTED]"}"#),
            (r#"\"KEY\"=\"4321\""#, r#"\"KEY\"=\"[REDACTED]\""#),
            (r#""KEY"=4321"#, r#""KEY"=[REDACTED]"#),
            ("{'KEY', 4321}", "{'KEY', [REDACTED]}"),
        ] {
            assert_eq!(policy.redact_text(&input.replace("KEY", key)), expected.replace("KEY", key));
        }
    }
}

#[test]
fn multipart_headers_hide_all_parameters_and_preserve_neighbors() {
    let policy = RedactionPolicy::builtin_enabled();
    for header in [
        "Cookie: theme=example; session=example-session",
        "Set-Cookie: id=example; Path=/; HttpOnly",
        r#"Authorization: Digest username="example", realm="example.com", response="example-response""#,
    ] {
        let input = format!("{header}\r\nAccept: text/plain");
        let expected = format!("{}: [REDACTED]\r\nAccept: text/plain", header.split_once(':').unwrap().0);
        assert_eq!(policy.redact_text(&input), expected);
    }
    assert_eq!(policy.redact_text(r#"{"body":"Cookie: a=b; session=example","ok":true}"#),
        r#"{"body":"Cookie: [REDACTED]","ok":true}"#);
    assert_eq!(policy.redact_text("{:cookie, a=b; session=example} next"), "{:cookie, [REDACTED]} next");
}
