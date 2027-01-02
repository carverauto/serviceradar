/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

use network_config_downparser::{
    ComplianceRule, ConfigStanza, PARSER_VERSION_V2, PARSER_VERSION_V3, canonical_json_str,
    diff_yang_json, evaluate_compliance, parse_v3, resolve_yang_path,
};
use serde_json::{Value, json};

const SYNTHETIC_OC_A: &str = r#"{
  "openconfig-interfaces:interfaces": {
    "interface": [
      {
        "name": "Ethernet1",
        "config": {
          "enabled": true,
          "mtu": 9216,
          "description": "Uplink to spine01.example.net"
        },
        "subinterfaces": {
          "subinterface": [
            {
              "index": 0,
              "openconfig-if-ip:ipv4": {
                "addresses": {
                  "address": [
                    { "ip": "192.0.2.1", "config": { "ip": "192.0.2.1", "prefix-length": 30 } }
                  ]
                }
              },
              "openconfig-if-ip:ipv6": {
                "addresses": {
                  "address": [
                    { "ip": "2001:db8:1::1", "config": { "ip": "2001:db8:1::1", "prefix-length": 64 } }
                  ]
                }
              }
            }
          ]
        }
      },
      {
        "name": "Ethernet2",
        "config": {
          "enabled": false,
          "description": "Access port"
        },
        "ethernet": {
          "switched-vlan": { "config": { "access-vlan": 20 } }
        }
      }
    ]
  },
  "openconfig-network-instance:network-instances": {
    "network-instance": [
      {
        "name": "default",
        "config": { "type": "DEFAULT_INSTANCE", "router-id": "192.0.2.254" },
        "protocols": {
          "protocol": [
            {
              "identifier": "openconfig-policy-types:BGP",
              "name": "BGP",
              "bgp": {
                "global": { "config": { "as": 64496, "router-id": "192.0.2.254" } },
                "neighbors": {
                  "neighbor": [
                    { "neighbor-address": "192.0.2.2", "config": { "peer-as": 64497 } }
                  ]
                }
              }
            }
          ]
        }
      }
    ]
  },
  "openconfig-acl:acl": {
    "acl-sets": {
      "acl-set": [
        {
          "name": "MGMT-V4",
          "type": "ACL_IPV4",
          "acl-entries": {
            "acl-entry": [{ "sequence-id": 10 }, { "sequence-id": 20 }]
          }
        }
      ]
    }
  },
  "openconfig-system:system": {
    "config": { "hostname": "edge01.example.net" },
    "ntp": { "servers": { "server": [{ "address": "192.0.2.123" }] } }
  },
  "vendor-custom:feature": {
    "enabled": true
  }
}"#;

#[test]
fn canonical_json_hash_ignores_key_order_jitter() {
    let a = r#"{"b": 2, "a": {"z": true, "y": [3, 1]}}"#;
    let b = r#"{"a": {"y": [3, 1], "z": true}, "b": 2}"#;
    assert_eq!(
        canonical_json_str(a).expect("canonical a"),
        canonical_json_str(b).expect("canonical b")
    );
    let parsed_a = parse_v3(a, "yang_json_ietf", None).expect("parse a");
    let parsed_b = parse_v3(b, "yang_json_ietf", None).expect("parse b");
    assert_eq!(parsed_a.parser_version, PARSER_VERSION_V3);
    assert_eq!(parsed_a.content_hash, parsed_b.content_hash);
    assert_eq!(parsed_a.stanzas[0].body_hash, parsed_b.stanzas[0].body_hash);

    // Array order remains significant.
    let reordered_arr = r#"{"a": {"y": [1, 3], "z": true}, "b": 2}"#;
    assert_ne!(
        canonical_json_str(a).expect("a"),
        canonical_json_str(reordered_arr).expect("reordered")
    );
}

#[test]
fn parse_v3_decomposes_openconfig_and_extracts_facts() {
    let out = parse_v3(SYNTHETIC_OC_A, "yang_json_ietf", Some("arista_eos")).expect("parse v3");
    assert_eq!(out.parser_version, PARSER_VERSION_V3);
    assert_eq!(out.vendor_syntax, "arista_eos");
    assert_eq!(out.interface_facts.len(), 2);

    let eth1 = &out.interface_facts[0];
    assert_eq!(eth1.if_name, "Ethernet1");
    assert_eq!(
        eth1.description.as_deref(),
        Some("Uplink to spine01.example.net")
    );
    assert!(!eth1.shutdown);
    assert_eq!(eth1.ipv4_prefix.as_deref(), Some("192.0.2.0/30"));
    assert_eq!(eth1.ipv6_prefix.as_deref(), Some("2001:db8:1::/64"));

    let eth2 = &out.interface_facts[1];
    assert!(eth2.shutdown);
    assert_eq!(eth2.vlan, Some(20));

    assert!(out.stanzas.iter().any(|s| {
        s.stanza_kind == "interface"
            && s.yang_path.as_deref() == Some("/interfaces/interface[name=Ethernet1]")
            && s.config_format.as_deref() == Some("yang_json_ietf")
    }));
    let bgp = out
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "router_bgp")
        .expect("router_bgp stanza");
    let bgp_facts: Value = serde_json::from_str(&bgp.facts_json).expect("bgp facts json");
    assert_eq!(bgp_facts["local_asn"], 64496);
    assert_eq!(bgp_facts["neighbor_count"], 1);
    assert_eq!(bgp_facts["router_id"], "192.0.2.254");

    assert!(out.stanzas.iter().any(|s| {
        s.stanza_kind == "acl"
            && s.yang_path.as_deref() == Some("/acl/acl-sets/acl-set[name=MGMT-V4][type=ACL_IPV4]")
    }));
    assert!(out.stanzas.iter().any(|s| {
        s.stanza_kind == "system" && s.yang_path.as_deref() == Some("/system/config")
    }));
    assert!(out.stanzas.iter().any(|s| {
        s.stanza_kind == "yang_subtree" && s.yang_path.as_deref() == Some("/vendor-custom:feature")
    }));
}

#[test]
fn parse_v3_delegates_cli_and_handles_xml_verbatim() {
    let cli =
        "hostname edge01.example.net\ninterface Ethernet1/1\n ip address 192.0.2.1 255.255.255.0\n";
    let cli_out = parse_v3(cli, "cli_text", Some("cisco_ios")).expect("cli parse");
    assert_eq!(cli_out.parser_version, PARSER_VERSION_V2);
    assert!(cli_out.stanzas.iter().all(|s| s.yang_path.is_none()));
    assert!(
        cli_out
            .stanzas
            .iter()
            .all(|s| s.config_format.as_deref() == Some("cli_text"))
    );

    // Backward-compatible deserialization of v2 JSON lacking yang_path / config_format.
    let legacy_json = r#"{
      "stanza_kind": "interface",
      "stanza_key": "Ethernet1/1",
      "parent_stanza_key": null,
      "ordinal": 0,
      "line_start": 1,
      "line_end": 2,
      "body_hash": "abc",
      "body": "interface Ethernet1/1",
      "facts_json": "{}"
    }"#;
    let decoded: ConfigStanza = serde_json::from_str(legacy_json).expect("v2 stanza json decodes");
    assert_eq!(decoded.yang_path, None);
    assert_eq!(decoded.config_format, None);

    let xml = "<config><system><host-name>edge01.example.net</host-name></system></config>";
    let xml_out = parse_v3(xml, "yang_xml", None).expect("xml parse");
    assert_eq!(xml_out.parser_version, PARSER_VERSION_V3);
    assert_eq!(xml_out.stanzas.len(), 1);
    assert_eq!(xml_out.stanzas[0].stanza_kind, "yang_subtree");
    assert_eq!(xml_out.stanzas[0].body, xml);
    assert_eq!(
        xml_out.stanzas[0].config_format.as_deref(),
        Some("yang_xml")
    );
}

#[test]
fn resolve_yang_path_handles_module_prefixes_and_keys() {
    let root: Value = serde_json::from_str(SYNTHETIC_OC_A).expect("parse oc");
    assert_eq!(
        resolve_yang_path(&root, "/interfaces/interface[name=Ethernet1]/config/mtu"),
        Some(&json!(9216))
    );
    assert_eq!(
        resolve_yang_path(
            &root,
            "/openconfig-interfaces:interfaces/interface[name=Ethernet2]/ethernet/switched-vlan/config/access-vlan"
        ),
        Some(&json!(20))
    );
    assert_eq!(
        resolve_yang_path(
            &root,
            "/network-instances/network-instance[name=default]/protocols/protocol[identifier=BGP][name=BGP]/bgp/global/config/as"
        ),
        Some(&json!(64496))
    );
    assert_eq!(
        resolve_yang_path(&root, "/interfaces/interface[name=Missing]/config/mtu"),
        None
    );
}

#[test]
fn diff_yang_json_uses_keyed_paths_and_ignores_list_reordering() {
    let from = r#"{
      "openconfig-interfaces:interfaces": {
        "interface": [
          { "name": "Ethernet1", "config": { "mtu": 1500, "description": "Old uplink" } },
          { "name": "Ethernet2", "config": { "enabled": false } }
        ]
      }
    }"#;
    let to = r#"{
      "interfaces": {
        "interface": [
          { "name": "Ethernet2", "config": { "enabled": false } },
          { "name": "Ethernet1", "config": { "mtu": 9216, "description": "Old uplink" } },
          { "name": "Ethernet3", "config": { "enabled": true } }
        ]
      }
    }"#;
    let diff = diff_yang_json(from, to).expect("yang diff");
    assert_eq!(diff.changed_count, 1);
    assert_eq!(diff.added_count, 2);
    assert_eq!(diff.removed_count, 0);
    assert!(diff.entries.iter().any(|e| {
        e.path == "/interfaces/interface[name=Ethernet1]/config/mtu"
            && e.change_type == "changed"
            && e.old_value == Some(json!(1500))
            && e.new_value == Some(json!(9216))
    }));
    assert!(diff.entries.iter().any(|e| {
        e.path == "/interfaces/interface[name=Ethernet3]/name" && e.change_type == "added"
    }));
}

fn yang_rule(
    id: &str,
    match_kind: &str,
    yang_path: &str,
    value: Option<Value>,
    patterns: Vec<&str>,
) -> ComplianceRule {
    ComplianceRule {
        id: id.to_string(),
        title: id.to_string(),
        severity: "high".to_string(),
        scope: "full".to_string(),
        stanza_kind: None,
        requirement: "required".to_string(),
        mode: "all".to_string(),
        match_kind: match_kind.to_string(),
        patterns: patterns.into_iter().map(str::to_string).collect(),
        remediation: None,
        yang_path: Some(yang_path.to_string()),
        value,
        target_stanza_paths: None,
    }
}

#[test]
fn compliance_evaluates_all_yang_path_match_kinds() {
    let body = r#"{
      "system": {
        "config": { "hostname": "edge01.example.net" },
        "ntp": { "servers": { "server": [{ "address": "192.0.2.123" }] } }
      },
      "interfaces": {
        "interface": [
          {
            "name": "Ethernet1",
            "config": { "enabled": true, "mtu": 9216, "prefix": "192.0.2.1/30" }
          }
        ]
      }
    }"#;

    let rules = vec![
        yang_rule(
            "host-exists",
            "yang_path_exists",
            "/system/config/hostname",
            None,
            vec![],
        ),
        yang_rule(
            "telnet-absent",
            "yang_path_absent",
            "/system/telnet-server",
            None,
            vec![],
        ),
        yang_rule(
            "mtu-9216",
            "yang_path_equals",
            "/interfaces/interface[name=Ethernet1]/config/mtu",
            Some(json!(9216)),
            vec![],
        ),
        yang_rule(
            "host-regex",
            "yang_path_regex",
            "/system/config/hostname",
            None,
            vec![r"^edge\d+\.example\.net$"],
        ),
        yang_rule(
            "prefix-cidr",
            "yang_path_cidr",
            "/interfaces/interface[name=Ethernet1]/config/prefix",
            None,
            vec!["192.0.2.0/24"],
        ),
    ];

    let eval = evaluate_compliance(body, &[], &rules).expect("yang compliance eval");
    assert_eq!(eval.status, "compliant");
    assert_eq!(eval.passed_count, 5);
    assert_eq!(eval.failed_count, 0);
    let mtu_finding = eval
        .findings
        .iter()
        .find(|f| f.rule_id == "mtu-9216")
        .expect("mtu finding");
    assert_eq!(
        mtu_finding.yang_path.as_deref(),
        Some("/interfaces/interface[name=Ethernet1]/config/mtu")
    );
    assert_eq!(mtu_finding.actual_value, Some(json!(9216)));

    // Fails when CIDR prefix does not match and invalid regex/missing value/malformed path fail validation.
    let bad_cidr = yang_rule(
        "bad-cidr",
        "yang_path_cidr",
        "/interfaces/interface[name=Ethernet1]/config/prefix",
        Some(json!("192.0.2.128/25")),
        vec![],
    );
    let bad_eval = evaluate_compliance(body, &[], &[bad_cidr]).expect("eval runs");
    assert_eq!(bad_eval.failed_count, 1);

    let malformed_absent = yang_rule(
        "malformed-absent",
        "yang_path_absent",
        "/interfaces/interface[name=Ethernet1",
        None,
        vec![],
    );
    assert!(evaluate_compliance(body, &[], &[malformed_absent]).is_err());

    let mut forbidden_none_pass = yang_rule(
        "forbid-none-pass",
        "yang_path_regex",
        "/system/config/hostname",
        None,
        vec![r"^badhost"],
    );
    forbidden_none_pass.requirement = "forbidden".to_string();
    forbidden_none_pass.mode = "none".to_string();
    let fn_pass =
        evaluate_compliance(body, &[], &[forbidden_none_pass]).expect("forbidden none pass");
    assert_eq!(fn_pass.passed_count, 1);
    assert_eq!(fn_pass.failed_count, 0);

    let mut forbidden_none_fail = yang_rule(
        "forbid-none-fail",
        "yang_path_regex",
        "/system/config/hostname",
        None,
        vec![r"^edge01"],
    );
    forbidden_none_fail.requirement = "forbidden".to_string();
    forbidden_none_fail.mode = "none".to_string();
    let fn_fail =
        evaluate_compliance(body, &[], &[forbidden_none_fail]).expect("forbidden none fail");
    assert_eq!(fn_fail.failed_count, 1);

    let missing_eq_val = yang_rule(
        "missing-val",
        "yang_path_equals",
        "/system/config/hostname",
        None,
        vec![],
    );
    assert!(evaluate_compliance(body, &[], &[missing_eq_val]).is_err());

    let empty_regex_pat = yang_rule(
        "empty-pat",
        "yang_path_regex",
        "/system/config/hostname",
        None,
        vec![],
    );
    assert!(evaluate_compliance(body, &[], &[empty_regex_pat]).is_err());
}

#[test]
fn snapshot_envelope_preserves_distinct_paths_and_compliance() {
    let env_a = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/interfaces/interface[name=Ethernet1]/config"}],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/config", "val_json_ietf": "{\"mtu\":9216,\"enabled\":true}"}
      ]
    }"#;
    let env_b = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/interfaces/interface[name=Ethernet2]/config"}],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet2]/config", "val_json_ietf": "{\"enabled\":true,\"mtu\":9216}"}
      ]
    }"#;
    let env_a_reordered = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/interfaces/interface[name=Ethernet1]/config"}],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/config", "val_json_ietf": "{\"enabled\":true,\"mtu\":9216}"}
      ]
    }"#;

    let pa = parse_v3(env_a, "yang_json_ietf", None).expect("parse env_a");
    let pb = parse_v3(env_b, "yang_json_ietf", None).expect("parse env_b");
    let pa2 = parse_v3(env_a_reordered, "yang_json_ietf", None).expect("parse env_a_reordered");
    assert_ne!(pa.content_hash, pb.content_hash);
    assert_eq!(pa.content_hash, pa2.content_hash);
    assert_eq!(
        pa.stanzas[0].yang_path.as_deref(),
        Some("/interfaces/interface[name=Ethernet1]")
    );
    assert_eq!(pa.interface_facts.len(), 1);
    assert_eq!(pa.interface_facts[0].if_name, "Ethernet1");

    let d_same = diff_yang_json(env_a, env_a_reordered).expect("diff same");
    assert_eq!(
        d_same.added_count + d_same.removed_count + d_same.changed_count,
        0
    );

    let d_diff = diff_yang_json(env_a, env_b).expect("diff distinct paths");
    assert!(d_diff.added_count > 0 && d_diff.removed_count > 0);

    let rule = yang_rule(
        "snap-mtu",
        "yang_path_equals",
        "/interfaces/interface[name=Ethernet1]/config/mtu",
        Some(json!(9216)),
        vec![],
    );
    let ev = evaluate_compliance(env_a, &[], &[rule]).expect("snapshot compliance");
    assert_eq!(ev.status, "compliant");
}

#[test]
fn colon_keys_qualified_siblings_and_openconfig_list_reordering() {
    let ipv6_doc = json!({
        "addresses": {
            "address": [
                { "ip": "2001:db8:1::1", "config": { "prefix-length": 64 } },
                { "ip": "2001:db8:2::1", "config": { "prefix-length": 128 } }
            ]
        },
        "mod-a:leaf": 1,
        "mod-b:leaf": 2
    });
    assert_eq!(
        resolve_yang_path(
            &ipv6_doc,
            "/addresses/address[ip=2001:db8:2::1]/config/prefix-length"
        ),
        Some(&json!(128))
    );
    assert_eq!(resolve_yang_path(&ipv6_doc, "/mod-a:leaf"), Some(&json!(1)));
    assert_eq!(resolve_yang_path(&ipv6_doc, "/mod-b:leaf"), Some(&json!(2)));

    let oc_a = r#"{
      "openconfig-interfaces:interfaces": {
        "interface": [{
          "name": "Ethernet1",
          "subinterfaces": {
            "subinterface": [
              { "index": 0, "ipv4": { "addresses": { "address": [
                { "ip": "192.0.2.1", "config": { "prefix-length": 30 } },
                { "ip": "192.0.2.5", "config": { "prefix-length": 30 } }
              ]}}},
              { "index": 10, "config": { "description": "sub10" } }
            ]
          }
        }]
      },
      "openconfig-network-instance:network-instances": {
        "network-instance": [{
          "name": "default",
          "protocols": {
            "protocol": [
              {
                "identifier": "openconfig-policy-types:BGP",
                "name": "BGP",
                "bgp": {
                  "neighbors": {
                    "neighbor": [
                      { "neighbor-address": "192.0.2.10", "config": { "peer-as": 64497 } },
                      { "neighbor-address": "192.0.2.11", "config": { "peer-as": 64498 } }
                    ]
                  }
                }
              },
              { "identifier": "openconfig-policy-types:OSPF", "name": "OSPF" }
            ]
          }
        }]
      }
    }"#;
    let oc_reordered = r#"{
      "openconfig-interfaces:interfaces": {
        "interface": [{
          "name": "Ethernet1",
          "subinterfaces": {
            "subinterface": [
              { "index": 10, "config": { "description": "sub10" } },
              { "index": 0, "ipv4": { "addresses": { "address": [
                { "ip": "192.0.2.5", "config": { "prefix-length": 30 } },
                { "ip": "192.0.2.1", "config": { "prefix-length": 30 } }
              ]}}}
            ]
          }
        }]
      },
      "openconfig-network-instance:network-instances": {
        "network-instance": [{
          "name": "default",
          "protocols": {
            "protocol": [
              { "identifier": "openconfig-policy-types:OSPF", "name": "OSPF" },
              {
                "identifier": "openconfig-policy-types:BGP",
                "name": "BGP",
                "bgp": {
                  "neighbors": {
                    "neighbor": [
                      { "neighbor-address": "192.0.2.11", "config": { "peer-as": 64498 } },
                      { "neighbor-address": "192.0.2.10", "config": { "peer-as": 64497 } }
                    ]
                  }
                }
              }
            ]
          }
        }]
      }
    }"#;
    let diff = diff_yang_json(oc_a, oc_reordered).expect("reordered openconfig diff");
    assert_eq!(
        diff.added_count + diff.removed_count + diff.changed_count,
        0,
        "reordering keyed OpenConfig lists produced spurious diff: {:?}",
        diff.entries
    );

    // Replacing mod-a:leaf with mod-b:leaf at the same value MUST produce removed + added.
    let mod_diff =
        diff_yang_json(r#"{"mod-a:leaf": 1}"#, r#"{"mod-b:leaf": 1}"#).expect("mod diff");
    assert_eq!(mod_diff.removed_count, 1);
    assert_eq!(mod_diff.added_count, 1);

    // Adding a non-openconfig origin update must NOT rename unchanged openconfig diff paths.
    let snap_oc_only = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""}
      ]
    }"#;
    let snap_with_vendor = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""},
        {"origin": "vendor-x", "prefix": "", "path": "/custom/flag", "val_json_ietf": "true"}
      ]
    }"#;
    let origin_diff = diff_yang_json(snap_oc_only, snap_with_vendor).expect("origin diff");
    assert_eq!(origin_diff.added_count, 1);
    assert_eq!(origin_diff.removed_count, 0);
    assert_eq!(origin_diff.changed_count, 0);
    assert_eq!(origin_diff.entries[0].path, "vendor-x:/custom/flag");
}

#[test]
fn snapshot_compliance_reconstructs_parents_and_rejects_multi_origin_ambiguity() {
    let descendant_snap = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""},
        {"origin": "openconfig", "prefix": "", "path": "/system/config/domain-name", "val_json_ietf": "\"example.net\""}
      ]
    }"#;
    let parent_exists = yang_rule(
        "sys-cfg",
        "yang_path_exists",
        "/system/config",
        None,
        vec![],
    );
    let ev = evaluate_compliance(descendant_snap, &[], &[parent_exists]).expect("parent exists");
    assert_eq!(ev.status, "compliant");

    let conflict_ab = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""},
        {"origin": "vendor-x", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge99.example.net\""}
      ]
    }"#;
    let conflict_ba = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "vendor-x", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge99.example.net\""},
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""}
      ]
    }"#;
    let eq_rule = yang_rule(
        "host-eq",
        "yang_path_equals",
        "/system/config/hostname",
        Some(json!("edge01.example.net")),
        vec![],
    );
    let abs_rule = yang_rule(
        "host-abs",
        "yang_path_absent",
        "/system/config/hostname",
        None,
        vec![],
    );
    let ev_ab =
        evaluate_compliance(conflict_ab, &[], &[eq_rule.clone(), abs_rule.clone()]).expect("ab");
    let ev_ba = evaluate_compliance(conflict_ba, &[], &[eq_rule, abs_rule]).expect("ba");
    assert_eq!(ev_ab.failed_count, 2);
    assert_eq!(ev_ba.failed_count, 2);

    let scoped_rule = yang_rule(
        "host-oc-only",
        "yang_path_equals",
        "openconfig:/system/config/hostname",
        Some(json!("edge01.example.net")),
        vec![],
    );
    let ev_scoped = evaluate_compliance(conflict_ba, &[], &[scoped_rule]).expect("origin scoped");
    assert_eq!(ev_scoped.status, "compliant");
}

#[test]
fn snapshot_omitted_origin_unkeyed_list_and_encoding_hash_contracts() {
    // Omitted update origin resolves against sole requested_paths origin for both unqualified and qualified rules.
    let omitted_origin_snap = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/system"}],
      "updates": [
        {"origin": "", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""}
      ]
    }"#;
    let rules = vec![
        yang_rule(
            "host-unqual",
            "yang_path_equals",
            "/system/config/hostname",
            Some(json!("edge01.example.net")),
            vec![],
        ),
        yang_rule(
            "host-qual",
            "yang_path_equals",
            "openconfig:/system/config/hostname",
            Some(json!("edge01.example.net")),
            vec![],
        ),
    ];
    let ev = evaluate_compliance(omitted_origin_snap, &[], &rules).expect("omitted origin eval");
    assert_eq!(ev.status, "compliant");
    assert_eq!(ev.passed_count, 2);

    // Keyed updates at /interfaces/interface[name=...] reconstruct unkeyed list /interfaces/interface.
    let keyed_list_snap = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/interfaces/interface"}],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]", "val_json_ietf": "{\"config\":{\"mtu\":9216}}"},
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet2]", "val_json_ietf": "{\"config\":{\"mtu\":1500}}"}
      ]
    }"#;
    let list_exists = yang_rule(
        "if-list-exists",
        "yang_path_exists",
        "/interfaces/interface",
        None,
        vec![],
    );
    let list_absent = yang_rule(
        "if-list-absent",
        "yang_path_absent",
        "/interfaces/interface",
        None,
        vec![],
    );
    let ev_list =
        evaluate_compliance(keyed_list_snap, &[], &[list_exists, list_absent]).expect("list eval");
    assert_eq!(ev_list.passed_count, 1);
    assert_eq!(ev_list.failed_count, 1);

    // JSON vs JSON_IETF snapshots with identical updates produce distinct canonical hashes.
    let snap_ietf = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/system/config"}],
      "updates": [{"origin": "openconfig", "prefix": "", "path": "/system/config", "val_json_ietf": "{\"hostname\":\"edge01.example.net\"}"}]
    }"#;
    let snap_json = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/system/config"}],
      "updates": [{"origin": "openconfig", "prefix": "", "path": "/system/config", "val_json": "{\"hostname\":\"edge01.example.net\"}"}]
    }"#;
    let p_ietf = parse_v3(snap_ietf, "yang_json_ietf", None).expect("parse ietf");
    let p_json = parse_v3(snap_json, "yang_json", None).expect("parse json");
    assert_ne!(p_ietf.content_hash, p_json.content_hash);
}

#[test]
fn yang_compliance_mode_none_conflict_detection_and_scoped_fact_extraction() {
    // Mode "none" applies consistently to exists, absent, and equals predicates.
    let doc = r#"{"system":{"config":{"hostname":"edge01.example.net"}}}"#;
    let mut eq_none = yang_rule(
        "eq-none",
        "yang_path_equals",
        "/system/config/hostname",
        Some(json!("edge01.example.net")),
        vec![],
    );
    eq_none.mode = "none".to_string();
    let mut exists_none = yang_rule(
        "exists-none",
        "yang_path_exists",
        "/system/config/hostname",
        None,
        vec![],
    );
    exists_none.mode = "none".to_string();
    let mut absent_none = yang_rule(
        "absent-none",
        "yang_path_absent",
        "/system/telnet-server",
        None,
        vec![],
    );
    absent_none.mode = "none".to_string();
    let ev = evaluate_compliance(doc, &[], &[eq_none, exists_none, absent_none])
        .expect("mode none eval");
    assert_eq!(ev.failed_count, 3);

    // Conflicting overlapping leaves in a snapshot fail regardless of notification order.
    let conflict_1 = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/config", "val_json_ietf": "{\"mtu\":1500}"},
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/config/mtu", "val_json_ietf": "9216"}
      ]
    }"#;
    let conflict_2 = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/config/mtu", "val_json_ietf": "9216"},
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/config", "val_json_ietf": "{\"mtu\":1500}"}
      ]
    }"#;
    assert!(diff_yang_json(conflict_1, doc).is_err());
    assert!(diff_yang_json(conflict_2, doc).is_err());

    // Scoped updates below list items extract InterfaceFact, BGP, ACL, and system facts.
    let scoped_snap = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/config", "val_json_ietf": "{\"description\":\"Uplink\",\"mtu\":9216,\"enabled\":false}"},
        {"origin": "openconfig", "prefix": "", "path": "/network-instances/network-instance[name=default]/protocols/protocol[identifier=BGP][name=BGP]/bgp/global/config", "val_json_ietf": "{\"as\":64496,\"router-id\":\"192.0.2.254\"}"},
        {"origin": "openconfig", "prefix": "", "path": "/acl/acl-sets/acl-set[name=MGMT-V4][type=ACL_IPV4]/acl-entries", "val_json_ietf": "{\"acl-entry\":[{\"sequence-id\":10}]}"},
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""}
      ]
    }"#;
    let parsed = parse_v3(scoped_snap, "yang_json_ietf", Some("arista_eos")).expect("scoped parse");
    assert_eq!(parsed.interface_facts.len(), 1);
    assert_eq!(parsed.interface_facts[0].if_name, "Ethernet1");
    assert_eq!(
        parsed.interface_facts[0].description.as_deref(),
        Some("Uplink")
    );
    assert!(parsed.interface_facts[0].shutdown);

    let bgp = parsed
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "router_bgp")
        .expect("router_bgp");
    let bgp_facts: Value = serde_json::from_str(&bgp.facts_json).expect("bgp facts");
    assert_eq!(bgp_facts["local_asn"], 64496);

    let acl = parsed
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "acl")
        .expect("acl");
    let acl_facts: Value = serde_json::from_str(&acl.facts_json).expect("acl facts");
    assert_eq!(acl_facts["rule_count"], 1);

    let sys = parsed
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "system")
        .expect("system");
    let sys_facts: Value = serde_json::from_str(&sys.facts_json).expect("sys facts");
    assert_eq!(sys_facts["hostname"], "edge01.example.net");
}

#[test]
fn scoped_stanza_targets_numeric_keys_and_ancestor_descendant_merge() {
    let parsed = parse_v3(
        r#"{
          "schema": "serviceradar.gnmi_config_snapshot.v1",
          "encoding": "JSON_IETF",
          "data_type": "CONFIG",
          "updates": [
            {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/config/mtu", "val_json_ietf": "9216"},
            {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet2]/config/description", "val_json_ietf": "\"uplink\""}
          ]
        }"#,
        "yang_json_ietf",
        None,
    )
    .expect("scoped parse");

    let mut rule = yang_rule(
        "if-mtu",
        "yang_path_equals",
        "/config/mtu",
        Some(json!(9216)),
        vec![],
    );
    rule.scope = "stanza".to_string();
    rule.stanza_kind = Some("interface".to_string());
    rule.target_stanza_paths = Some(vec!["/interfaces/interface[name=Ethernet1]".to_string()]);
    let ev = evaluate_compliance("{}", &parsed.stanzas, &[rule]).expect("targeted stanza eval");
    assert_eq!(ev.status, "compliant");

    let numeric_snap = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/subinterfaces/subinterface[index=0]/index", "val_json_ietf": "0"},
        {"origin": "openconfig", "prefix": "", "path": "/interfaces/interface[name=Ethernet1]/subinterfaces/subinterface[index=0]/config/description", "val_json_ietf": "\"sub0\""}
      ]
    }"#;
    let sub_rule = yang_rule(
        "sub-index",
        "yang_path_equals",
        "/interfaces/interface[name=Ethernet1]/subinterfaces/subinterface[index=0]/index",
        Some(json!(0)),
        vec![],
    );
    let sub_ev = evaluate_compliance(numeric_snap, &[], &[sub_rule]).expect("numeric key eval");
    assert_eq!(sub_ev.status, "compliant");

    let merged_snap = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config", "val_json_ietf": "{\"hostname\":\"edge01.example.net\"}"},
        {"origin": "openconfig", "prefix": "", "path": "/system/config/domain-name", "val_json_ietf": "\"example.net\""}
      ]
    }"#;
    let merged_rule = yang_rule(
        "sys-merged",
        "yang_path_equals",
        "/system/config",
        Some(json!({"hostname": "edge01.example.net", "domain-name": "example.net"})),
        vec![],
    );
    let merged_ev = evaluate_compliance(merged_snap, &[], &[merged_rule]).expect("merged eval");
    assert_eq!(merged_ev.status, "compliant");

    let conflict_snap = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config", "val_json_ietf": "{\"hostname\":\"edge01.example.net\"}"},
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"other.example.net\""}
      ]
    }"#;
    let conflict_rule = yang_rule(
        "sys-conflict",
        "yang_path_exists",
        "/system/config",
        None,
        vec![],
    );
    let conflict_ev =
        evaluate_compliance(conflict_snap, &[], &[conflict_rule]).expect("conflict eval");
    assert_eq!(conflict_ev.status, "non_compliant");
}

#[test]
fn explicit_empty_origin_distinct_from_openconfig_and_exact_decimal_precision() {
    let oc_env = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/system/config/hostname"}],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""}
      ]
    }"#;
    let empty_env = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "", "path": "/system/config/hostname"}],
      "updates": [
        {"origin": "", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"edge01.example.net\""}
      ]
    }"#;
    let origin_diff = diff_yang_json(oc_env, empty_env).expect("distinct origin diff");
    assert_eq!(origin_diff.removed_count, 1);
    assert_eq!(origin_diff.added_count, 1);
    assert!(
        origin_diff
            .entries
            .iter()
            .any(|e| e.path == "/system/config/hostname" && e.change_type == "removed")
    );
    assert!(
        origin_diff
            .entries
            .iter()
            .any(|e| e.path == ":/system/config/hostname" && e.change_type == "added")
    );

    let parsed_empty = parse_v3(empty_env, "yang_json_ietf", None).expect("empty origin parses");
    assert!(
        parsed_empty
            .stanzas
            .iter()
            .any(|s| s.yang_path.as_deref() == Some(":/system/config/hostname"))
    );
    assert!(
        !parsed_empty
            .stanzas
            .iter()
            .any(|s| s.yang_path.as_deref() == Some("/system/config"))
    );

    let both_disjoint = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [
        {"origin": "openconfig", "path": "/system/config/hostname"},
        {"origin": "", "path": "/vendor-sys/config/hostname"}
      ],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"oc.example.net\""},
        {"origin": "", "prefix": "", "path": "/vendor-sys/config/hostname", "val_json_ietf": "\"empty.example.net\""}
      ]
    }"#;
    let parsed_both = parse_v3(both_disjoint, "yang_json_ietf", None)
        .expect("disjoint origins parse without conflict");
    assert!(
        parsed_both
            .stanzas
            .iter()
            .any(|s| s.yang_path.as_deref() == Some("/system/config"))
    );
    assert!(
        parsed_both
            .stanzas
            .iter()
            .any(|s| s.yang_path.as_deref() == Some(":/vendor-sys/config/hostname"))
    );
    let self_diff =
        diff_yang_json(both_disjoint, both_disjoint).expect("self diff with both origins");
    assert_eq!(
        self_diff.added_count + self_diff.removed_count + self_diff.changed_count,
        0
    );

    let overlapping_ambiguous = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [
        {"origin": "openconfig", "path": "/system/config/hostname"},
        {"origin": "", "path": "/system/config/hostname"}
      ],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"oc.example.net\""},
        {"origin": "", "prefix": "", "path": "/system/config/hostname", "val_json_ietf": "\"empty.example.net\""}
      ]
    }"#;
    assert!(parse_v3(overlapping_ambiguous, "yang_json_ietf", None).is_err());

    // High-precision decimals remain distinct across canonicalization, hashing, and semantic diff.
    let dec_a = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/system/config/metric"}],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/metric", "val_json_ietf": "900719925474099.30"}
      ]
    }"#;
    let dec_a_equiv = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/system/config/metric"}],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/metric", "val_json_ietf": "900719925474099.3"}
      ]
    }"#;
    let dec_b = r#"{
      "schema": "serviceradar.gnmi_config_snapshot.v1",
      "encoding": "JSON_IETF",
      "data_type": "CONFIG",
      "requested_paths": [{"origin": "openconfig", "path": "/system/config/metric"}],
      "updates": [
        {"origin": "openconfig", "prefix": "", "path": "/system/config/metric", "val_json_ietf": "900719925474099.31"}
      ]
    }"#;
    assert_eq!(
        canonical_json_str(dec_a).unwrap(),
        canonical_json_str(dec_a_equiv).unwrap()
    );
    assert_ne!(
        canonical_json_str(dec_a).unwrap(),
        canonical_json_str(dec_b).unwrap()
    );
    assert_ne!(
        parse_v3(dec_a, "yang_json_ietf", None)
            .unwrap()
            .content_hash,
        parse_v3(dec_b, "yang_json_ietf", None)
            .unwrap()
            .content_hash
    );
    let dec_diff = diff_yang_json(dec_a, dec_b).expect("high-precision decimal diff");
    assert_eq!(dec_diff.changed_count, 1);
    assert_ne!(dec_diff.entries[0].old_value, dec_diff.entries[0].new_value);
    assert_eq!(
        dec_diff.entries[0].old_value,
        Some(json!("900719925474099.3"))
    );
    assert_eq!(
        dec_diff.entries[0].new_value,
        Some(json!("900719925474099.31"))
    );

    // Stanza bodies, stanza hashes, stanza semantic diff, and YANG compliance preserve exact decimals.
    let parsed_a = parse_v3(dec_a, "yang_json_ietf", None).expect("parse dec_a");
    let parsed_a_equiv = parse_v3(dec_a_equiv, "yang_json_ietf", None).expect("parse dec_a_equiv");
    let parsed_b = parse_v3(dec_b, "yang_json_ietf", None).expect("parse dec_b");
    let st_a = parsed_a
        .stanzas
        .iter()
        .find(|s| s.yang_path.as_deref() == Some("/system/config"))
        .expect("stanza a");
    let st_a_eq = parsed_a_equiv
        .stanzas
        .iter()
        .find(|s| s.yang_path.as_deref() == Some("/system/config"))
        .expect("stanza a equiv");
    let st_b = parsed_b
        .stanzas
        .iter()
        .find(|s| s.yang_path.as_deref() == Some("/system/config"))
        .expect("stanza b");
    assert_eq!(st_a.body, st_a_eq.body);
    assert_eq!(st_a.body_hash, st_a_eq.body_hash);
    assert_ne!(st_a.body, st_b.body);
    assert_ne!(st_a.body_hash, st_b.body_hash);

    let st_diff = diff_yang_json(&st_a.body, &st_b.body).expect("stanza exact decimal diff");
    assert_eq!(st_diff.changed_count, 1);
    assert_eq!(
        st_diff.entries[0].old_value,
        Some(json!("900719925474099.3"))
    );
    assert_eq!(
        st_diff.entries[0].new_value,
        Some(json!("900719925474099.31"))
    );

    let eq_rule = yang_rule(
        "metric-exact",
        "yang_path_equals",
        "/system/config/metric",
        Some(json!("900719925474099.3")),
        vec![],
    );
    assert_eq!(
        evaluate_compliance(dec_a, &[], std::slice::from_ref(&eq_rule))
            .unwrap()
            .status,
        "compliant"
    );
    assert_eq!(
        evaluate_compliance(dec_b, &[], &[eq_rule]).unwrap().status,
        "non_compliant"
    );
}
