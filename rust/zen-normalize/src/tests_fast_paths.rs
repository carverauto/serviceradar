//! Equivalence, guard, passthrough, digest-gating, and `normalize_value` tests.

use super::*;
use proptest::prelude::*;
use serde_json::{Value, json};
use std::sync::Arc;
use zen_engine::DecisionEngine;
use zen_engine::loader::MemoryLoader;
use zen_engine::model::DecisionContent;
use zen_engine::nodes::custom::NoopCustomNode;

pub(super) const PASSTHROUGH_JDM: &str = r#"{
  "nodes": [
    { "id": "inputNode", "type": "inputNode", "name": "Request", "position": { "x": 80, "y": 150 } },
    { "id": "outputNode", "type": "outputNode", "name": "Response", "position": { "x": 300, "y": 150 } }
  ],
  "edges": [
    { "id": "edge_1", "sourceId": "inputNode", "targetId": "outputNode", "type": "edge" }
  ]
}"#;

const STRIP_FULL_MESSAGE_JDM: &str = r#"{
  "nodes": [
    { "id": "inputNode", "type": "inputNode", "name": "Request", "position": { "x": 80, "y": 150 } },
    {
      "id": "stripFullMessage",
      "type": "expressionNode",
      "name": "Strip Full Message",
      "position": { "x": 300, "y": 150 },
      "content": {
        "expressions": [
          { "id": "expr1", "key": "serviceradar_remove_fields", "value": "['full_message']" }
        ]
      }
    },
    { "id": "outputNode", "type": "outputNode", "name": "Response", "position": { "x": 560, "y": 150 } }
  ],
  "edges": [
    { "id": "e1", "sourceId": "inputNode", "targetId": "stripFullMessage", "type": "edge" },
    { "id": "e2", "sourceId": "stripFullMessage", "targetId": "outputNode", "type": "edge" },
    { "id": "e3", "sourceId": "inputNode", "targetId": "outputNode", "type": "edge" }
  ]
}"#;

pub(super) const CEF_SEVERITY_JDM: &str = r#"{
  "nodes": [
    { "id": "inputNode", "type": "inputNode", "name": "Request", "position": {"x": 80, "y": 150} },
    {
      "id": "setCefSeverity",
      "type": "expressionNode",
      "name": "Set CEF Severity",
      "position": {"x": 300, "y": 150},
      "content": {
        "expressions": [
          {
            "id": "expr1",
            "key": "severity",
            "value": "contains((short_message ?? body ?? ''), '|9|') or contains((short_message ?? body ?? ''), '|10|') ? 'Very High' : contains((short_message ?? body ?? ''), '|7|') or contains((short_message ?? body ?? ''), '|8|') ? 'High' : contains((short_message ?? body ?? ''), '|4|') or contains((short_message ?? body ?? ''), '|5|') or contains((short_message ?? body ?? ''), '|6|') ? 'Medium' : contains((short_message ?? body ?? ''), '|0|') or contains((short_message ?? body ?? ''), '|1|') or contains((short_message ?? body ?? ''), '|2|') or contains((short_message ?? body ?? ''), '|3|') ? 'Low' : severity"
          }
        ]
      }
    },
    { "id": "outputNode", "type": "outputNode", "name": "Response", "position": {"x": 560, "y": 150} }
  ],
  "edges": [
    {"id": "e1", "sourceId": "inputNode", "targetId": "setCefSeverity", "type": "edge"},
    {"id": "e2", "sourceId": "setCefSeverity", "targetId": "outputNode", "type": "edge"}
  ]
}"#;

const SYSLOG_SEVERITY_JDM: &str = r#"{
  "nodes": [
    { "id": "inputNode", "type": "inputNode", "name": "Request", "position": { "x": 80, "y": 150 } },
    {
      "id": "setSyslogSeverity",
      "type": "expressionNode",
      "name": "Set Syslog Severity",
      "position": { "x": 300, "y": 150 },
      "content": {
        "expressions": [
          {
            "id": "expr1",
            "key": "severity_text",
            "value": "len(severity_text ?? '') > 0 ? severity_text : ((level ?? -1) == 0 or (level ?? -1) == 1 or (level ?? -1) == 2 ? 'FATAL' : (level ?? -1) == 3 ? 'ERROR' : (level ?? -1) == 4 ? 'WARN' : (level ?? -1) == 5 or (level ?? -1) == 6 ? 'INFO' : (level ?? -1) == 7 ? 'DEBUG' : severity_text)"
          },
          {
            "id": "expr2",
            "key": "severity_number",
            "value": "len(severity_text ?? '') > 0 ? severity_number : ((level ?? -1) == 0 or (level ?? -1) == 1 or (level ?? -1) == 2 ? 21 : (level ?? -1) == 3 ? 19 : (level ?? -1) == 4 ? 15 : (level ?? -1) == 5 or (level ?? -1) == 6 ? 9 : (level ?? -1) == 7 ? 5 : severity_number)"
          }
        ]
      }
    },
    { "id": "outputNode", "type": "outputNode", "name": "Response", "position": { "x": 560, "y": 150 } }
  ],
  "edges": [
    { "id": "e1", "sourceId": "inputNode", "targetId": "setSyslogSeverity", "type": "edge" },
    { "id": "e2", "sourceId": "setSyslogSeverity", "targetId": "outputNode", "type": "edge" },
    { "id": "e3", "sourceId": "inputNode", "targetId": "outputNode", "type": "edge" }
  ]
}"#;

const FALCO_NORMALIZE_JDM: &str = r#"{
  "nodes": [
    { "id": "inputNode", "type": "inputNode", "name": "Request", "position": { "x": 80, "y": 150 } },
    {
      "id": "normalizeFalco",
      "type": "expressionNode",
      "name": "Normalize Falco Log",
      "position": { "x": 300, "y": 150 },
      "content": {
        "expressions": [
          { "id": "expr1", "key": "source", "value": "\"falco\"" },
          { "id": "expr2", "key": "service_name", "value": "\"falco\"" },
          { "id": "expr3", "key": "body", "value": "output ?? body ?? message ?? \"\"" },
          { "id": "expr4", "key": "event_name", "value": "rule ?? event_name ?? \"Falco Event\"" },
          { "id": "expr5", "key": "severity_text", "value": "priority ?? severity_text ?? severity ?? \"INFO\"" },
          { "id": "expr6", "key": "severity", "value": "priority ?? severity ?? severity_text ?? \"INFO\"" }
        ]
      }
    },
    { "id": "outputNode", "type": "outputNode", "name": "Response", "position": { "x": 560, "y": 150 } }
  ],
  "edges": [
    { "id": "e1", "sourceId": "inputNode", "targetId": "normalizeFalco", "type": "edge" },
    { "id": "e2", "sourceId": "normalizeFalco", "targetId": "outputNode", "type": "edge" }
  ]
}"#;

pub(super) const NETFLOW_TO_OCSF_JDM: &str = r#"{
  "nodes": [
    { "id": "inputNode", "type": "inputNode", "name": "Flow Input", "position": { "x": 80, "y": 150 } },
    {
      "id": "transformToOCSF",
      "type": "expressionNode",
      "name": "Transform to OCSF Network Activity",
      "position": { "x": 300, "y": 150 },
      "content": {
        "expressions": [
          { "id": "class_uid", "key": "class_uid", "value": "4001" },
          { "id": "category_uid", "key": "category_uid", "value": "4" },
          { "id": "activity_id", "key": "activity_id", "value": "6" },
          { "id": "type_uid", "key": "type_uid", "value": "400106" },
          { "id": "severity_id", "key": "severity_id", "value": "1" },
          { "id": "time", "key": "time", "value": "time_flow_end_ns > 0 ? time_flow_end_ns / 1000000 : time_received_ns / 1000000" },
          { "id": "start_time", "key": "start_time", "value": "time_flow_start_ns > 0 ? time_flow_start_ns / 1000000 : null" },
          { "id": "end_time", "key": "end_time", "value": "time_flow_end_ns > 0 ? time_flow_end_ns / 1000000 : null" },
          { "id": "src_endpoint", "key": "src_endpoint", "value": "{ ip: src_addr, port: src_port, autonomous_system: src_as > 0 ? { number: src_as } : null, interface_uid: in_if > 0 ? string(in_if) : null }" },
          { "id": "dst_endpoint", "key": "dst_endpoint", "value": "{ ip: dst_addr, port: dst_port, autonomous_system: dst_as > 0 ? { number: dst_as } : null, interface_uid: out_if > 0 ? string(out_if) : null }" },
          { "id": "connection_info", "key": "connection_info", "value": "{ protocol_num: proto, protocol_name: protocol_name != '' ? protocol_name : (proto == 1 ? 'ICMP' : proto == 6 ? 'TCP' : proto == 17 ? 'UDP' : proto == 47 ? 'GRE' : proto == 50 ? 'ESP' : proto == 58 ? 'ICMPv6' : 'Unknown'), tcp_flags: tcp_flags, direction_id: 0, boundary_id: 0 }" },
          { "id": "traffic", "key": "traffic", "value": "{ bytes: bytes, packets: packets, bytes_in: bytes, bytes_out: 0 }" },
          { "id": "network_endpoint", "key": "network_endpoint", "value": "{ ip: next_hop }" },
          { "id": "observables", "key": "observables", "value": "[{ name: 'sampler_address', type_id: 2, value: sampler_address }]" },
          { "id": "cloud", "key": "cloud", "value": "{ provider: 'on_prem' }" },
          { "id": "metadata", "key": "metadata", "value": "{ product: { name: 'ServiceRadar', vendor_name: 'Carver Automation', version: '1.0.0' }, version: '1.7.0', original_time: string(time_received_ns) }" },
          { "id": "unmapped", "key": "unmapped", "value": "{ flow_type: flow_type, sampling_rate: sampling_rate, ip_tos: ip_tos, vlan_id: vlan_id, observation_domain_id: observation_domain_id, sequence_num: sequence_num, src_vlan: src_vlan, dst_vlan: dst_vlan, src_mac: src_mac, dst_mac: dst_mac, forwarding_status: forwarding_status, icmp_type: icmp_type, icmp_code: icmp_code, ipv6_flow_label: ipv6_flow_label, fragment_id: fragment_id, fragment_offset: fragment_offset, src_net: src_net, dst_net: dst_net, bgp_next_hop: bgp_next_hop, bgp_communities: bgp_communities, as_path: as_path, mpls_label: mpls_label, mpls_ttl: mpls_ttl, etype: etype, ip_ttl: ip_ttl, ip_flags: ip_flags, next_hop_as: next_hop_as }" },
          { "id": "osint", "key": "osint", "value": "[]" }
        ]
      }
    },
    { "id": "outputNode", "type": "outputNode", "name": "OCSF Output", "position": { "x": 560, "y": 150 } }
  ],
  "edges": [
    { "id": "e1", "sourceId": "inputNode", "targetId": "transformToOCSF", "type": "edge" },
    { "id": "e2", "sourceId": "transformToOCSF", "targetId": "outputNode", "type": "edge" }
  ]
}"#;

const CORAZA_WAF_JDM: &str = r#"{
  "nodes": [
    { "id": "inputNode", "type": "inputNode", "name": "Request", "position": { "x": 80, "y": 150 } },
    {
      "id": "normalizeCorazaWaf",
      "type": "expressionNode",
      "name": "Normalize Coraza WAF",
      "position": { "x": 300, "y": 150 },
      "content": {
        "expressions": [
          { "id": "expr1", "key": "event_name", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? 'waf.finding' : event_name" },
          { "id": "expr2", "key": "source", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? 'waf' : source" },
          { "id": "expr3", "key": "service_name", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? 'envoy-coraza-waf' : service_name" },
          { "id": "expr4", "key": "severity_text", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"rule_severity\"\\s*:\\s*\"([^\"]+)\"')[1] ?? severity_text ?? severity ?? 'WARN') : severity_text" },
          { "id": "expr5", "key": "body", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"summary\"\\s*:\\s*\"([^\"]+)\"')[1] ?? body ?? short_message) : body" },
          { "id": "expr6", "key": "attributes.event_type", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? 'waf.finding' : attributes.event_type" },
          { "id": "expr7", "key": "attributes.security.signal.kind", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? 'waf' : attributes.security.signal.kind" },
          { "id": "expr8", "key": "attributes.security.signal.source", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? 'coraza-proxy-wasm' : attributes.security.signal.source" },
          { "id": "expr9", "key": "attributes.waf.source", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"source\"\\s*:\\s*\"([^\"]+)\"')[1] ?? 'coraza-proxy-wasm') : attributes.waf.source" },
          { "id": "expr10", "key": "attributes.waf.rule_id", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"rule_id\"\\s*:\\s*\"([^\"]+)\"')[1] ?? 'unknown') : attributes.waf.rule_id" },
          { "id": "expr11", "key": "attributes.waf.rule_message", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"rule_message\"\\s*:\\s*\"([^\"]+)\"')[1] ?? 'Coraza WAF finding') : attributes.waf.rule_message" },
          { "id": "expr12", "key": "attributes.waf.rule_severity", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"rule_severity\"\\s*:\\s*\"([^\"]+)\"')[1] ?? 'unknown') : attributes.waf.rule_severity" },
          { "id": "expr13", "key": "attributes.waf.client_ip", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"client_ip\"\\s*:\\s*\"?([^\",}]+)\"?')[1] ?? null) : attributes.waf.client_ip" },
          { "id": "expr14", "key": "attributes.waf.request_path", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"request_path\"\\s*:\\s*\"([^\"]+)\"')[1] ?? null) : attributes.waf.request_path" },
          { "id": "expr15", "key": "attributes.waf.request_query", "value": "contains((short_message ?? body ?? ''), '\"request_query\"') ? (extract((short_message ?? body ?? ''), '\"request_query\"\\s*:\\s*\"([^\"]+)\"')[1] ?? null) : attributes.waf.request_query" },
          { "id": "expr16", "key": "attributes.waf.request_id", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"request_id\"\\s*:\\s*\"([^\"]+)\"')[1] ?? null) : attributes.waf.request_id" },
          { "id": "expr17", "key": "attributes.waf.waf_policy", "value": "contains((short_message ?? body ?? ''), 'envoy-coraza-waf:') ? (extract((short_message ?? body ?? ''), '\"waf_policy\"\\s*:\\s*\"([^\"]+)\"')[1] ?? null) : attributes.waf.waf_policy" }
        ]
      }
    },
    { "id": "outputNode", "type": "outputNode", "name": "Response", "position": { "x": 560, "y": 150 } }
  ],
  "edges": [
    { "id": "e1", "sourceId": "inputNode", "targetId": "normalizeCorazaWaf", "type": "edge" },
    { "id": "e2", "sourceId": "normalizeCorazaWaf", "targetId": "outputNode", "type": "edge" }
  ]
}"#;

/// Runs a single rule straight through `zen-engine`, bypassing all guards and fast paths.
pub(super) fn eval_zen_only(key: &str, jdm: &str, input: &Value) -> Value {
    try_eval_zen_only(key, jdm, input).unwrap()
}

/// [`eval_zen_only`] that reports a `zen-engine` evaluation failure instead of panicking.
pub(super) fn try_eval_zen_only(key: &str, jdm: &str, input: &Value) -> Result<Value, String> {
    let loader = MemoryLoader::default();
    let content: DecisionContent = serde_json::from_str(jdm).unwrap();
    loader.add(key, content);
    let engine = DecisionEngine::new(Arc::new(loader), Arc::new(NoopCustomNode));
    engine.compile();

    let mut record = record_from_json(input.clone());
    let result = futures::executor::block_on(engine.evaluate(key, rule_context(&record)))
        .map_err(|err| err.to_string())?
        .result;
    let removed = take_removed_fields(&result).unwrap();
    record = overlay(record, result);
    if let Variable::Object(fields) = &record {
        let mut fields = fields.borrow_mut();
        for field in &removed {
            fields.remove_str(field);
        }
    }
    Ok(record.to_value())
}

#[test]
fn bundled_rule_plans_match_digests_and_inferred_guards() {
    let set = RuleSet::compile(&[
        ("passthrough", PASSTHROUGH_JDM),
        ("strip_full_message", STRIP_FULL_MESSAGE_JDM),
        ("cef_severity", CEF_SEVERITY_JDM),
        ("syslog_severity", SYSLOG_SEVERITY_JDM),
        ("falco_normalize", FALCO_NORMALIZE_JDM),
        ("netflow_to_ocsf", NETFLOW_TO_OCSF_JDM),
        ("coraza_waf", CORAZA_WAF_JDM),
    ])
    .unwrap();

    let plan = set.plan();
    assert_eq!(plan[0].kind, RuleExecutionKind::Passthrough);
    assert_eq!(plan[0].guard, None);

    assert_eq!(
        plan[1].kind,
        RuleExecutionKind::NativeFastPath(NativeFastPath::StripFullMessage)
    );
    assert_eq!(plan[1].digest, DIGEST_STRIP_FULL_MESSAGE);
    assert_eq!(plan[1].guard, None);

    assert_eq!(
        plan[2].kind,
        RuleExecutionKind::NativeFastPath(NativeFastPath::CefSeverity)
    );
    assert_eq!(plan[2].digest, DIGEST_CEF_SEVERITY);
    assert!(plan[2].guard.is_some());

    assert_eq!(
        plan[3].kind,
        RuleExecutionKind::NativeFastPath(NativeFastPath::SyslogSeverity)
    );
    assert_eq!(plan[3].digest, DIGEST_SYSLOG_SEVERITY);
    assert!(plan[3].guard.is_some());

    assert_eq!(
        plan[4].kind,
        RuleExecutionKind::NativeFastPath(NativeFastPath::FalcoNormalize)
    );
    assert_eq!(plan[4].digest, DIGEST_FALCO_NORMALIZE);

    assert_eq!(
        plan[5].kind,
        RuleExecutionKind::NativeFastPath(NativeFastPath::NetflowToOcsf)
    );
    assert_eq!(plan[5].digest, DIGEST_NETFLOW_TO_OCSF);

    assert_eq!(plan[6].kind, RuleExecutionKind::ZenEngine);
    assert_eq!(plan[6].digest, DIGEST_CORAZA_WAF);
    assert!(plan[6].guard.is_some());
}

#[test]
fn editing_a_bundled_rule_disables_fast_path_and_falls_back_to_zen() {
    let edited = STRIP_FULL_MESSAGE_JDM.replace("full_message", "other_field");
    let set = RuleSet::compile(&[("edited_strip", edited.as_str())]).unwrap();
    let plan = set.plan();
    assert_eq!(plan[0].kind, RuleExecutionKind::ZenEngine);
    assert_eq!(plan[0].guard, None);

    let mut value = json!({"full_message": "keep", "other_field": "drop"});
    set.normalize_value(&mut value).unwrap();
    assert_eq!(value, json!({"full_message": "keep"}));
}

#[test]
fn explicit_and_jdm_metadata_guards_skip_non_matching_records() {
    let jdm = json!({
        "serviceradar_guard": {"op": "prefix", "field": "source", "prefix": "app."},
        "nodes": [
            { "id": "in", "type": "inputNode", "name": "Request" },
            {
                "id": "step", "type": "expressionNode", "name": "Tag",
                "content": { "expressions": [{ "id": "e1", "key": "tagged", "value": "true" }] }
            },
            { "id": "out", "type": "outputNode", "name": "Response" }
        ],
        "edges": [
            { "id": "a", "sourceId": "in", "targetId": "step", "type": "edge" },
            { "id": "b", "sourceId": "step", "targetId": "out", "type": "edge" }
        ]
    })
    .to_string();

    let set = RuleSet::compile(&[("tag_app", jdm.as_str())]).unwrap();

    let mut non_matching = json!({"source": "sys.kernel"});
    set.normalize_value(&mut non_matching).unwrap();
    assert_eq!(non_matching, json!({"source": "sys.kernel"}));

    let mut matching = json!({"source": "app.api"});
    set.normalize_value(&mut matching).unwrap();
    assert_eq!(matching, json!({"source": "app.api", "tagged": true}));
}

#[test]
fn netflow_fast_path_matches_zen_engine_exactly() {
    let set = RuleSet::compile(&[("netflow", NETFLOW_TO_OCSF_JDM)]).unwrap();
    let sample = json!({
        "time_received_ns": 1_700_000_000_000_000_000i64,
        "time_flow_start_ns": 1_699_999_990_000_000_000i64,
        "time_flow_end_ns": 1_699_999_999_000_000_000i64,
        "src_addr": "198.51.100.10",
        "dst_addr": "203.0.113.20",
        "src_port": 44321,
        "dst_port": 443,
        "src_as": 64503,
        "dst_as": 64507,
        "in_if": 7,
        "out_if": 8,
        "proto": 6,
        "protocol_name": "",
        "tcp_flags": 24,
        "bytes": 1024,
        "packets": 10,
        "next_hop": "192.0.2.1",
        "sampler_address": "192.0.2.2",
        "flow_type": "sflow"
    });

    let expected = eval_zen_only("netflow", NETFLOW_TO_OCSF_JDM, &sample);
    let mut actual = sample.clone();
    set.normalize_value(&mut actual).unwrap();
    assert_eq!(actual, expected);
}

proptest! {
    #[test]
    fn strip_full_message_matches_zen(
        body in "[a-z0-9 ]{0,20}",
    ) {
        let set = RuleSet::compile(&[("strip", STRIP_FULL_MESSAGE_JDM)]).unwrap();
        for input in [
            json!({"body": body}),
            json!({"body": body, "full_message": null}),
            json!({"body": body, "full_message": "raw"}),
        ] {
            let expected = eval_zen_only("strip", STRIP_FULL_MESSAGE_JDM, &input);
            let mut actual = input.clone();
            set.normalize_value(&mut actual).unwrap();
            prop_assert_eq!(&actual, &expected);
            prop_assert_eq!(set.normalize(record_from_json(input)).unwrap().to_value(), expected);
        }
    }

    #[test]
    fn cef_severity_matches_zen(
        short_message in proptest::option::of("(CEF\\|[0-9]{1,2}\\|x|plain text)"),
        body in proptest::option::of("(CEF\\|[0-9]{1,2}\\|y|other)"),
        severity in proptest::option::of("[a-z]{1,8}"),
    ) {
        let set = RuleSet::compile(&[("cef", CEF_SEVERITY_JDM)]).unwrap();
        let mut map = serde_json::Map::new();
        if let Some(s) = short_message { map.insert("short_message".to_owned(), json!(s)); }
        if let Some(b) = body { map.insert("body".to_owned(), json!(b)); }
        if let Some(v) = severity { map.insert("severity".to_owned(), json!(v)); }
        let input = Value::Object(map);

        let expected = eval_zen_only("cef", CEF_SEVERITY_JDM, &input);
        let mut actual = input.clone();
        set.normalize_value(&mut actual).unwrap();
        prop_assert_eq!(actual, expected);
    }

    #[test]
    fn syslog_severity_matches_zen(
        level in proptest::option::of(-1i64..10),
        severity_text in proptest::option::of("(|INFO|WARN)"),
    ) {
        let set = RuleSet::compile(&[("syslog", SYSLOG_SEVERITY_JDM)]).unwrap();
        let mut map = serde_json::Map::new();
        if let Some(l) = level { map.insert("level".to_owned(), json!(l)); }
        if let Some(t) = severity_text { map.insert("severity_text".to_owned(), json!(t)); }
        let input = Value::Object(map);

        let expected = eval_zen_only("syslog", SYSLOG_SEVERITY_JDM, &input);
        let mut actual = input.clone();
        set.normalize_value(&mut actual).unwrap();
        prop_assert_eq!(actual, expected);
    }

    #[test]
    fn falco_normalize_matches_zen(
        output in proptest::option::of("[a-z ]{0,12}"),
        body in proptest::option::of("[a-z ]{0,12}"),
        rule in proptest::option::of("[a-z ]{0,12}"),
        priority in proptest::option::of("[A-Z]{2,8}"),
        severity_text in proptest::option::of("[A-Z]{2,8}"),
        severity in proptest::option::of("[A-Z]{2,8}"),
    ) {
        let set = RuleSet::compile(&[("falco", FALCO_NORMALIZE_JDM)]).unwrap();
        let mut map = serde_json::Map::new();
        if let Some(v) = output { map.insert("output".to_owned(), json!(v)); }
        if let Some(v) = body { map.insert("body".to_owned(), json!(v)); }
        if let Some(v) = rule { map.insert("rule".to_owned(), json!(v)); }
        if let Some(v) = priority { map.insert("priority".to_owned(), json!(v)); }
        if let Some(v) = severity_text { map.insert("severity_text".to_owned(), json!(v)); }
        if let Some(v) = severity { map.insert("severity".to_owned(), json!(v)); }
        let input = Value::Object(map);

        let expected = eval_zen_only("falco", FALCO_NORMALIZE_JDM, &input);
        let mut actual = input.clone();
        set.normalize_value(&mut actual).unwrap();
        prop_assert_eq!(actual, expected);
    }

    #[test]
    fn coraza_waf_guard_matches_zen_when_triggered_and_skips_ordinary_logs(
        msg in "(ordinary log|envoy-coraza-waf: \\{\"rule_id\":\"941100\",\"rule_severity\":\"HIGH\"\\}|has \"request_query\" here)",
        has_in_body in any::<bool>(),
    ) {
        let set = RuleSet::compile(&[("coraza", CORAZA_WAF_JDM)]).unwrap();
        let input = if has_in_body {
            json!({"body": msg})
        } else {
            json!({"short_message": msg})
        };

        let mut actual = input.clone();
        set.normalize_value(&mut actual).unwrap();

        if msg.contains("envoy-coraza-waf:") || msg.contains("\"request_query\"") {
            let expected = eval_zen_only("coraza", CORAZA_WAF_JDM, &input);
            prop_assert_eq!(actual, expected);
        } else {
            // Non-matching logs are skipped by the guard before zen-engine runs,
            // avoiding both evaluation cost and nested null-key creation.
            prop_assert_eq!(actual, input);
        }
    }
}
