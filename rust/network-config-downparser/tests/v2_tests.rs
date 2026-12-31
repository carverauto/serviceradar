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
    evaluate_compliance, parse_v2,
};
use std::collections::HashSet;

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
 vrf TENANT-A
  address-family ipv4 unicast
   neighbor 198.51.100.9 activate
!
access-list 10 permit 192.0.2.0 0.0.0.255
access-list 10 deny any
ip prefix-list UPLINK seq 10 permit 192.0.2.0/24
ip prefix-list UPLINK seq 20 deny 0.0.0.0/0 le 32
route-map INBOUND permit 10
 match ip address prefix-list UPLINK
route-map INBOUND permit 20
 set local-preference 200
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

    let secret_stanza = a
        .stanzas
        .iter()
        .find(|s| s.body.contains("enable secret"))
        .expect("secret stanza present");
    assert!(secret_stanza.body.contains("$9$syntheticPlaceholderOnly"));
}

#[test]
fn v2_decomposes_unique_stanzas_full_ancestry_and_supported_vendors() {
    let ios = parse_v2(SYNTHETIC_IOS_CONFIG, None);

    let mut identities = HashSet::new();
    for s in &ios.stanzas {
        let id = (
            s.stanza_kind.clone(),
            s.parent_stanza_key.clone(),
            s.stanza_key.clone(),
        );
        assert!(
            identities.insert(id.clone()),
            "duplicate stanza identity emitted: {id:?}"
        );
    }

    let root_af = ios
        .stanzas
        .iter()
        .find(|s| {
            s.stanza_kind == "address_family"
                && s.parent_stanza_key.as_deref() == Some("router_bgp:64496")
        })
        .expect("root address_family stanza");
    assert_eq!(root_af.stanza_key, "ipv4 unicast");

    let vrf_af = ios
        .stanzas
        .iter()
        .find(|s| {
            s.stanza_kind == "address_family"
                && s.parent_stanza_key.as_deref() == Some("router_bgp:64496/vrf:TENANT-A")
        })
        .expect("nested vrf address_family stanza with full ancestry");
    assert_eq!(vrf_af.stanza_key, "ipv4 unicast");

    let acl10 = ios
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "acl" && s.stanza_key == "10")
        .expect("grouped access-list 10");
    assert!(acl10.body.contains("permit 192.0.2.0"));
    assert!(acl10.body.contains("deny any"));

    assert!(
        ios.stanzas
            .iter()
            .any(|s| s.stanza_kind == "route_map" && s.stanza_key == "INBOUND permit 10")
    );
    assert!(
        ios.stanzas
            .iter()
            .any(|s| s.stanza_kind == "route_map" && s.stanza_key == "INBOUND permit 20")
    );

    let junos_brace = "routing-instances {\n  CUST-A {\n    protocols {\n      bgp {\n        group PEERS {\n          peer-as 64498;\n        }\n      }\n    }\n  }\n}\n";
    let jb = parse_v2(junos_brace, Some("juniper_junos"));
    let bgp = jb
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "router_bgp")
        .expect("junos nested bgp stanza");
    assert_eq!(
        bgp.parent_stanza_key.as_deref(),
        Some("vrf:routing-instances/cust-a:CUST-A/routing:protocols")
    );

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

    // Non-canonical aliases and unsupported vendors do not map silently.
    assert_eq!(VendorSyntax::from_hint("ios"), None);
    assert_eq!(VendorSyntax::from_hint("nokia_srl"), None);
    assert_eq!(
        detect_vendor("hostname r1\n", Some("nokia_srl")),
        VendorSyntax::Unknown
    );
}

#[test]
fn diff_handles_large_files_zero_context_anchors_and_trailing_newlines() {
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

    // Large file (2,001 lines) with only first and last lines changed reports +2 / -2.
    let mut big_a: Vec<String> = (1..=2001).map(|i| format!("line-{i}")).collect();
    let mut big_b = big_a.clone();
    big_a[0] = "line-1-old".to_string();
    big_b[0] = "line-1-new".to_string();
    big_a[2000] = "line-2001-old".to_string();
    big_b[2000] = "line-2001-new".to_string();
    let big_diff = diff_configs(
        &(big_a.join("\n") + "\n"),
        &(big_b.join("\n") + "\n"),
        0,
    );
    assert_eq!(big_diff.lines_added, 2);
    assert_eq!(big_diff.lines_removed, 2);

    // Zero-context pure insertion after line 3 anchors old_start at 3 (not 0).
    let ins_diff = diff_configs("a\nb\nc\nd\n", "a\nb\nc\ninserted\nd\n", 0);
    assert_eq!(ins_diff.hunks.len(), 1);
    assert_eq!(ins_diff.hunks[0].old_start, 3);
    assert_eq!(ins_diff.hunks[0].old_count, 0);
    assert_eq!(ins_diff.hunks[0].new_start, 4);
    assert_eq!(ins_diff.hunks[0].new_count, 1);

    // Final-newline difference is detected instead of treated as equal.
    let nl_diff = diff_configs("hostname sw01\n", "hostname sw01", 0);
    assert_eq!(nl_diff.lines_added, 1);
    assert_eq!(nl_diff.lines_removed, 1);
    assert!(nl_diff.unified_patch.contains("\\ No newline at end of file"));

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
fn compliance_validates_rules_and_distinguishes_negated_directives() {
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
    )
    .expect("valid rules evaluate");
    assert_eq!(ok.status, "compliant");
    assert_eq!(ok.failed_count, 0);

    let bad_cfg = "hostname sw01.example.net\n ip http server\n";
    let bad = evaluate_compliance(
        bad_cfg,
        &parse_v2(bad_cfg, Some("cisco_ios")).stanzas,
        &rules,
    )
    .expect("valid rules evaluate");
    assert_eq!(bad.status, "non_compliant");
    assert_eq!(bad.failed_count, 2);

    // Invalid regex or unknown match_kind must fail closed rather than silently pass.
    let bad_regex_rule = ComplianceRule {
        id: "broken-regex".to_string(),
        title: "Broken".to_string(),
        severity: "high".to_string(),
        scope: "full".to_string(),
        stanza_kind: None,
        requirement: "forbidden".to_string(),
        mode: "any".to_string(),
        match_kind: "regex".to_string(),
        patterns: vec!["[unclosed".to_string()],
        remediation: None,
    };
    assert!(evaluate_compliance(compliant_cfg, &[], &[bad_regex_rule]).is_err());

    let bad_match_kind = ComplianceRule {
        id: "unknown-kind".to_string(),
        title: "Unknown".to_string(),
        severity: "high".to_string(),
        scope: "full".to_string(),
        stanza_kind: None,
        requirement: "forbidden".to_string(),
        mode: "any".to_string(),
        match_kind: "fuzzy".to_string(),
        patterns: vec!["ip http server".to_string()],
        remediation: None,
    };
    assert!(evaluate_compliance(compliant_cfg, &[], &[bad_match_kind]).is_err());
}
