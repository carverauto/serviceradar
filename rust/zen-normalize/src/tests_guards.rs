//! Guard serialization, bundle digest coverage of guards, and native fast-path
//! parity with `zen-engine` for edge-case inputs.

use super::*;
use crate::tests_fast_paths::{
    CEF_SEVERITY_JDM, NETFLOW_TO_OCSF_JDM, PASSTHROUGH_JDM, try_eval_zen_only,
};
use serde_json::{Value, json};

fn nested_guard() -> RuleGuard {
    RuleGuard::AllOf {
        guards: vec![
            RuleGuard::Exists {
                field: "source".to_owned(),
            },
            RuleGuard::AnyOf {
                guards: vec![
                    RuleGuard::Prefix {
                        field: "source".to_owned(),
                        prefix: "app.".to_owned(),
                    },
                    RuleGuard::IsNumber {
                        field: "severity".to_owned(),
                    },
                ],
            },
        ],
    }
}

#[test]
fn composite_guards_round_trip_through_serde() {
    let guard = nested_guard();
    let encoded = serde_json::to_value(&guard).unwrap();
    assert_eq!(
        encoded,
        json!({
            "op": "all_of",
            "guards": [
                {"op": "exists", "field": "source"},
                {"op": "any_of", "guards": [
                    {"op": "prefix", "field": "source", "prefix": "app."},
                    {"op": "is_number", "field": "severity"}
                ]}
            ]
        })
    );
    let decoded: RuleGuard = serde_json::from_value(encoded).unwrap();
    assert_eq!(decoded, guard);
}

#[test]
fn composite_guards_evaluate_on_json_and_zen_variables() {
    let guard = nested_guard();
    for (record, expected) in [
        (json!({"source": "app.api"}), true),
        (json!({"source": "sys.kernel", "severity": 5}), true),
        (json!({"source": "sys.kernel", "severity": "5"}), false),
        (json!({"severity": 5}), false),
    ] {
        assert_eq!(guard.matches_value(&record), expected, "{record}");
        assert_eq!(
            guard.matches_variable(&record_from_json(record.clone())),
            expected,
            "{record}"
        );
    }
}

#[test]
fn unrelated_jdm_fields_do_not_install_guards() {
    let mut jdm: Value = serde_json::from_str(PASSTHROUGH_JDM).unwrap();
    jdm["guard"] = json!({"op": "exists", "field": "absent"});
    jdm["metadata"] = json!({"guard": {"op": "exists", "field": "absent"}});
    let set = RuleSet::compile(&[("plain", jdm.to_string().as_str())]).unwrap();
    assert_eq!(set.plan()[0].guard, None);
}

#[test]
fn a_composite_guard_embedded_in_jdm_metadata_is_honoured() {
    let mut jdm: Value = serde_json::from_str(NETFLOW_TO_OCSF_JDM).unwrap();
    jdm.as_object_mut().unwrap().insert(
        "serviceradar_guard".to_owned(),
        json!({"op": "any_of", "guards": [{"op": "exists", "field": "time_received_ns"}]}),
    );
    let set = RuleSet::compile(&[("guarded", jdm.to_string().as_str())]).unwrap();
    assert_eq!(
        set.plan()[0].guard,
        Some(RuleGuard::AnyOf {
            guards: vec![RuleGuard::Exists {
                field: "time_received_ns".to_owned()
            }]
        })
    );

    let mut skipped = json!({"src_addr": "192.0.2.10"});
    set.normalize_value(&mut skipped).unwrap();
    assert_eq!(skipped, json!({"src_addr": "192.0.2.10"}));
}

fn guarded_bundle(guard: Value, digest: &str) -> Vec<u8> {
    json!({
        "schema": BUNDLE_SCHEMA,
        "stream_name": "events",
        "subject": "logs.syslog",
        "rules": [{"key": "only", "jdm": PASSTHROUGH_JDM, "guard": guard}],
        "digest": digest,
    })
    .to_string()
    .into_bytes()
}

fn computed_digest(document: &[u8]) -> String {
    match RuleBundle::parse(document) {
        Err(BundleError::Digest { computed, .. }) => computed,
        Err(other) => panic!("unexpected error {other}"),
        Ok(_) => panic!("placeholder digest was accepted"),
    }
}

#[test]
fn the_bundle_digest_covers_each_rule_guard() {
    let guard = serde_json::to_value(nested_guard()).unwrap();
    let digest = computed_digest(&guarded_bundle(guard.clone(), "sha256:placeholder"));

    let accepted = RuleBundle::parse(&guarded_bundle(guard, &digest)).unwrap();
    assert_eq!(accepted.digest, digest);
    assert_eq!(accepted.rules.plan()[0].guard, Some(nested_guard()));

    let tampered = json!({"op": "exists", "field": "source"});
    assert!(matches!(
        RuleBundle::parse(&guarded_bundle(tampered, &digest)),
        Err(BundleError::Digest { .. })
    ));

    let unguarded = json!({
        "schema": BUNDLE_SCHEMA,
        "stream_name": "events",
        "subject": "logs.syslog",
        "rules": [{"key": "only", "jdm": PASSTHROUGH_JDM}],
        "digest": digest,
    })
    .to_string()
    .into_bytes();
    assert!(matches!(
        RuleBundle::parse(&unguarded),
        Err(BundleError::Digest { .. })
    ));
}

#[test]
fn the_guard_digest_ignores_object_key_order() {
    let ordered = json!({"op": "prefix", "field": "source", "prefix": "app."});
    let reordered: Value =
        serde_json::from_str(r#"{"prefix":"app.","field":"source","op":"prefix"}"#).unwrap();
    assert_eq!(
        computed_digest(&guarded_bundle(ordered, "sha256:placeholder")),
        computed_digest(&guarded_bundle(reordered, "sha256:placeholder"))
    );
}

fn assert_matches_zen(key: &str, jdm: &str, input: Value) {
    let set = RuleSet::compile(&[(key, jdm)]).unwrap();
    let expected = try_eval_zen_only(key, jdm, &input);

    let mut actual = input.clone();
    let via_value = set.normalize_value(&mut actual).map(|()| actual);
    let via_variable = set
        .normalize(record_from_json(input.clone()))
        .map(|record| record.to_value());

    match expected {
        Ok(expected) => {
            assert_eq!(via_value.unwrap(), expected, "input {input}");
            assert_eq!(via_variable.unwrap(), expected, "input {input}");
        }
        Err(_) => {
            assert!(via_value.is_err(), "fast path accepted {input}");
            assert!(via_variable.is_err(), "fast path accepted {input}");
        }
    }
}

fn netflow_record() -> Value {
    json!({
        "time_received_ns": 1_700_000_000_000_000_000i64,
        "time_flow_start_ns": 0,
        "time_flow_end_ns": 0,
        "src_addr": "198.51.100.10",
        "dst_addr": "203.0.113.20",
        "src_port": 44321,
        "dst_port": 443,
        "src_as": 0,
        "dst_as": 0,
        "in_if": 0,
        "out_if": 0,
        "proto": 17,
        "bytes": 512,
        "packets": 4,
        "sampler_address": "192.0.2.2"
    })
}

fn netflow_without(keys: &[&str]) -> Value {
    let mut record = netflow_record();
    for key in keys {
        record.as_object_mut().unwrap().remove(*key);
    }
    record
}

fn netflow_with(changes: Value) -> Value {
    let mut record = netflow_record();
    for (key, value) in changes.as_object().unwrap() {
        record
            .as_object_mut()
            .unwrap()
            .insert(key.clone(), value.clone());
    }
    record
}

#[test]
fn netflow_fast_path_matches_zen_without_flow_timestamps() {
    let zeroed = netflow_record();
    assert_matches_zen("netflow", NETFLOW_TO_OCSF_JDM, zeroed.clone());
    let normalized = try_eval_zen_only("netflow", NETFLOW_TO_OCSF_JDM, &zeroed).unwrap();
    assert!(normalized.get("start_time").is_none());
    assert!(normalized.get("end_time").is_none());

    assert_matches_zen(
        "netflow",
        NETFLOW_TO_OCSF_JDM,
        netflow_with(json!({"start_time": 1234, "end_time": 5678})),
    );
    assert_matches_zen(
        "netflow",
        NETFLOW_TO_OCSF_JDM,
        netflow_with(json!({"time_flow_start_ns": null, "time_flow_end_ns": null})),
    );
    assert_matches_zen(
        "netflow",
        NETFLOW_TO_OCSF_JDM,
        netflow_without(&["time_flow_start_ns", "time_flow_end_ns"]),
    );
}

#[test]
fn netflow_fast_path_matches_zen_for_missing_or_null_protocol_name() {
    for changes in [
        json!({}),
        json!({"protocol_name": null}),
        json!({"protocol_name": ""}),
        json!({"protocol_name": "QUIC"}),
        json!({"protocol_name": null, "proto": null}),
        json!({"protocol_name": "", "proto": null}),
        json!({"protocol_name": 6}),
    ] {
        assert_matches_zen("netflow", NETFLOW_TO_OCSF_JDM, netflow_with(changes));
    }
}

#[test]
fn netflow_fast_path_matches_zen_for_float_and_null_counters() {
    for changes in [
        json!({"bytes": 512.5}),
        json!({"bytes": null, "packets": null}),
        json!({"src_as": 64503.0}),
        json!({"in_if": null, "out_if": null}),
        json!({"src_as": null, "dst_as": 64507}),
        json!({"time_received_ns": 1_700_000_000_000_000_001i64}),
    ] {
        assert_matches_zen("netflow", NETFLOW_TO_OCSF_JDM, netflow_with(changes));
    }
}

#[test]
fn cef_guard_still_normalizes_numeric_severity_without_a_cef_header() {
    for input in [
        json!({"short_message": "plain text", "severity": 5}),
        json!({"body": "no header", "severity": 7.5}),
        json!({"severity": 3}),
        json!({"short_message": "plain text", "severity": "high"}),
        json!({"short_message": "CEF:0|v|p|1|sig|name|9|", "severity": 2}),
    ] {
        assert_matches_zen("cef", CEF_SEVERITY_JDM, input);
    }
}
