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
    ComplianceRule, PARSER_VERSION_V2, VendorSyntax, detect_vendor, diff_configs, diff_stanzas,
    evaluate_compliance, parse_v2, redact_secrets_for_trace,
};

const SYNTHETIC_IOS_CONFIG: &str = r#"! Last configuration change at 12:00:00 UTC Mon Jan 1 2026
hostname edge01.example.net
!
no ip http server
enable secret 9 $9$syntheticPlaceholderOnly
snmp-server community synthetic-comm RO
!
interface Ethernet1/1
 description Transit uplink
 ip address 192.0.2.1 255.255.255.252
 no shutdown
!
router bgp 64496
 neighbor 198.51.100.1 remote-as 64497
 address-family ipv4 unicast
  neighbor 198.51.100.1 activate
!
ip access-list standard VTY-ACL
 10 permit 192.0.2.0 0.0.0.255
 20 deny any log
!
ntp server 203.0.113.123
"#;

#[test]
fn v2_preserves_verbatim_body_and_normalizes_volatile_headers_for_hash() {
    let updated_ts =
        SYNTHETIC_IOS_CONFIG.replace("12:00:00 UTC Mon Jan 1 2026", "14:35:19 UTC Tue Jan 2 2026");
    let a = parse_v2(SYNTHETIC_IOS_CONFIG, Some("cisco_ios"));
    let b = parse_v2(&updated_ts, Some("cisco_ios"));

    assert_eq!(a.parser_version, PARSER_VERSION_V2);
    assert_eq!(a.vendor_syntax, "cisco_ios");
    assert_eq!(a.content_hash, b.content_hash);

    // Stored stanza bodies keep secrets verbatim (no scrubbing on stored backups).
    let secret_stanza = a
        .stanzas
        .iter()
        .find(|s| s.body.contains("enable secret"))
        .expect("secret stanza present");
    assert!(secret_stanza.body.contains("$9$syntheticPlaceholderOnly"));
}

#[test]
fn trace_redaction_masks_secrets_without_changing_parser_output() {
    let redacted = redact_secrets_for_trace(SYNTHETIC_IOS_CONFIG);
    assert!(!redacted.contains("$9$syntheticPlaceholderOnly"));
    assert!(!redacted.contains("synthetic-comm"));
    assert!(redacted.contains("[REDACTED]"));
}

#[test]
fn v2_decomposes_nested_stanzas_and_multi_vendor_syntaxes() {
    let ios = parse_v2(SYNTHETIC_IOS_CONFIG, None);
    let kinds: Vec<&str> = ios.stanzas.iter().map(|s| s.stanza_kind.as_str()).collect();
    assert!(kinds.contains(&"interface"));
    assert!(kinds.contains(&"router_bgp"));
    assert!(kinds.contains(&"address_family"));
    assert!(kinds.contains(&"acl"));
    assert!(kinds.contains(&"ntp"));
    let af = ios
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "address_family")
        .expect("nested address_family stanza");
    assert_eq!(af.parent_stanza_key.as_deref(), Some("router_bgp:64496"));

    let junos_set = "set interfaces ge-0/0/1 unit 0 description \"Uplink\"\nset interfaces ge-0/0/1 unit 0 family inet address 192.0.2.10/30\nset protocols bgp group CORE peer-as 64498\n";
    let junos = parse_v2(junos_set, None);
    assert_eq!(junos.vendor_syntax, "juniper_junos");
    assert!(junos.stanzas.iter().any(|s| s.stanza_kind == "router_bgp"));
    assert_eq!(junos.interface_facts.len(), 1);
    assert_eq!(
        junos.interface_facts[0].ipv4_prefix.as_deref(),
        Some("192.0.2.8/30")
    );

    let routeros = "# jan/01/2026 00:00:00 by RouterOS 7.16\n/interface ethernet\nset [ find default-name=ether1 ] comment=uplink\n/routing bgp connection\nadd local.as=64499 remote.address=198.51.100.2\n";
    assert_eq!(
        detect_vendor(routeros, None),
        VendorSyntax::MikrotikRouteros
    );
    let ros = parse_v2(routeros, None);
    assert!(ros.stanzas.iter().any(|s| s.stanza_kind == "router_bgp"));

    let srl = "interface ethernet-1/1 {\n    admin-state enable\n    description \"fabric\"\n}\nnetwork-instance default {\n    type default\n}\n";
    let srl_out = parse_v2(srl, Some("nokia_srl"));
    assert_eq!(srl_out.vendor_syntax, "nokia_srl");
    assert!(srl_out.stanzas.iter().any(|s| s.stanza_kind == "interface"));
    assert!(srl_out.stanzas.iter().any(|s| s.stanza_kind == "vrf"));
}

#[test]
fn diff_computes_line_numbers_inline_word_spans_and_stanza_drift() {
    let rev1 = "no ip http server\ninterface Ethernet1/1\n description Old\nip access-list standard VTY-ACL\n 20 deny any log\n";
    let rev2 = "ip http server\ninterface Ethernet1/1\n description New\nip access-list standard VTY-ACL\n 20 permit any\n";

    let diff = diff_configs(rev1, rev2, 2);
    assert_eq!(diff.lines_added, 3);
    assert_eq!(diff.lines_removed, 3);
    assert!(diff.unified_patch.contains("@@ "));
    assert!(diff.unified_patch.contains("-no ip http server"));
    assert!(diff.unified_patch.contains("+ip http server"));
    let first_removed = diff.hunks[0]
        .lines
        .iter()
        .find(|l| l.kind == "removed")
        .expect("removed line");
    assert!(!first_removed.word_spans.is_empty());

    let s1 = parse_v2(rev1, Some("cisco_ios")).stanzas;
    let s2 = parse_v2(
        "ip http server\ninterface Ethernet1/1\n description Old\n",
        Some("cisco_ios"),
    )
    .stanzas;
    let drift = diff_stanzas(&s1, &s2);
    let acl_drift = drift
        .iter()
        .find(|d| d.stanza_kind == "acl" && d.stanza_key == "VTY-ACL")
        .expect("removed ACL drift");
    assert_eq!(acl_drift.change_type, "removed");
    assert!(acl_drift.changed);
    assert!(acl_drift.body_hash.is_none());
    assert!(acl_drift.previous_body_hash.is_some());
}

#[test]
fn compliance_whole_line_distinguishes_negated_http_server() {
    let rules = vec![
        ComplianceRule {
            id: "mgmt-no-http".to_string(),
            title: "Disable plain HTTP server".to_string(),
            severity: "high".to_string(),
            scope: "full".to_string(),
            stanza_kind: None,
            requirement: "required".to_string(),
            mode: "all".to_string(),
            match_kind: "whole_line".to_string(),
            patterns: vec!["no ip http server".to_string()],
            remediation: Some("Configure 'no ip http server'".to_string()),
        },
        ComplianceRule {
            id: "mgmt-forbid-http".to_string(),
            title: "Forbid plain HTTP server".to_string(),
            severity: "high".to_string(),
            scope: "full".to_string(),
            stanza_kind: None,
            requirement: "forbidden".to_string(),
            mode: "any".to_string(),
            match_kind: "whole_line".to_string(),
            patterns: vec!["ip http server".to_string()],
            remediation: Some("Remove 'ip http server'".to_string()),
        },
    ];

    let compliant_cfg = "hostname sw01.example.net\n no ip http server\n";
    let ok = evaluate_compliance(
        compliant_cfg,
        &parse_v2(compliant_cfg, Some("cisco_ios")).stanzas,
        &rules,
    );
    assert_eq!(ok.status, "compliant");
    assert_eq!(ok.failed_count, 0);

    let bad_cfg = "hostname sw01.example.net\n ip http server\n";
    let bad = evaluate_compliance(
        bad_cfg,
        &parse_v2(bad_cfg, Some("cisco_ios")).stanzas,
        &rules,
    );
    assert_eq!(bad.status, "non_compliant");
    assert_eq!(bad.failed_count, 2);
}
