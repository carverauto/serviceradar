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
    let big_diff = diff_configs(&(big_a.join("\n") + "\n"), &(big_b.join("\n") + "\n"), 0);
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
    assert!(
        nl_diff
            .unified_patch
            .contains("\\ No newline at end of file")
    );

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
            yang_path: None,
            value: None,
            target_stanza_paths: None,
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
            yang_path: None,
            value: None,
            target_stanza_paths: None,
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
        yang_path: None,
        value: None,
        target_stanza_paths: None,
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
        yang_path: None,
        value: None,
        target_stanza_paths: None,
    };
    assert!(evaluate_compliance(compliant_cfg, &[], &[bad_match_kind]).is_err());
}

#[test]
fn interleaved_set_stanzas_remain_contiguous_and_verbatim() {
    let cfg = concat!(
        "set interfaces ge-0/0/1 unit 0 description \"Uplink\"\r\n",
        "set protocols bgp group CORE peer-as 64498\r\n",
        "set interfaces ge-0/0/1 unit 0 family inet address 192.0.2.10/30\r\n",
        "\r\n",
        "set interfaces ge-0/0/1 unit 0 family inet6 address 2001:db8:1::1/64\r\n",
        "set protocols bgp group CORE neighbor 198.51.100.2\r\n",
    );
    let raw_lines: Vec<&str> = cfg.trim_end_matches('\n').split('\n').collect();
    let parsed = parse_v2(cfg, Some("juniper_junos"));

    assert_eq!(parsed.stanzas.len(), 5);
    let mut identities = HashSet::new();
    for stanza in &parsed.stanzas {
        let id = (
            stanza.stanza_kind.clone(),
            stanza.parent_stanza_key.clone(),
            stanza.stanza_key.clone(),
        );
        assert!(
            identities.insert(id.clone()),
            "duplicate stanza identity emitted: {id:?}"
        );
        let start = (stanza.line_start - 1) as usize;
        let end = stanza.line_end as usize;
        let expected_body = raw_lines[start..end].join("\n");
        assert_eq!(
            stanza.body, expected_body,
            "stanza {:?} body must exactly match lines {}..={}",
            stanza.stanza_key, stanza.line_start, stanza.line_end
        );
    }

    assert_eq!(parsed.interface_facts.len(), 1);
    let fact = &parsed.interface_facts[0];
    assert_eq!(fact.if_name, "ge-0/0/1");
    assert_eq!(fact.description.as_deref(), Some("Uplink"));
    assert_eq!(fact.ipv4_prefix.as_deref(), Some("192.0.2.8/30"));
    assert_eq!(fact.ipv6_prefix.as_deref(), Some("2001:db8:1::/64"));
}

#[test]
fn junos_brace_interfaces_emit_child_stanzas_and_facts() {
    let cfg = concat!(
        "interfaces {\n",
        "    ge-0/0/1 {\n",
        "        description \"Transit uplink\";\n",
        "        unit 0 {\n",
        "            vlan-id 100;\n",
        "            family inet {\n",
        "                address 192.0.2.10/30 {\n",
        "                    primary;\n",
        "                }\n",
        "            }\n",
        "            family inet6 {\n",
        "                address 2001:db8:1::1/64;\n",
        "            }\n",
        "        }\n",
        "    }\n",
        "    lo0 {\n",
        "        description \"Router loopback\";\n",
        "        unit 0 {\n",
        "            family inet {\n",
        "                address 203.0.113.1/32;\n",
        "            }\n",
        "        }\n",
        "    }\n",
        "    ge-0/0/2 {\n",
        "        disable;\n",
        "    }\n",
        "}\n",
    );

    let parsed = parse_v2(cfg, None);
    assert_eq!(parsed.vendor_syntax, "juniper_junos");

    let ge1_stanza = parsed
        .stanzas
        .iter()
        .find(|s| {
            s.stanza_kind == "interface"
                && s.parent_stanza_key.as_deref() == Some("interface:interfaces")
                && s.stanza_key == "ge-0/0/1"
        })
        .expect("ge-0/0/1 child interface stanza");
    let ge1_facts: serde_json::Value =
        serde_json::from_str(&ge1_stanza.facts_json).expect("valid facts JSON");
    assert_eq!(ge1_facts["description"], "Transit uplink");
    assert_eq!(ge1_facts["ipv4_prefix"], "192.0.2.8/30");
    assert_eq!(ge1_facts["ipv6_prefix"], "2001:db8:1::/64");
    assert_eq!(ge1_facts["vlan"], 100);
    assert_eq!(ge1_facts["shutdown"], false);

    let container = parsed
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "interface" && s.stanza_key == "interfaces")
        .expect("interfaces container stanza");
    let container_facts: serde_json::Value =
        serde_json::from_str(&container.facts_json).expect("valid facts JSON");
    assert!(container_facts.get("ipv4_prefix").is_none());

    assert_eq!(parsed.interface_facts.len(), 3);
    let ge1 = parsed
        .interface_facts
        .iter()
        .find(|f| f.if_name == "ge-0/0/1")
        .expect("ge-0/0/1 fact");
    assert_eq!(ge1.description.as_deref(), Some("Transit uplink"));
    assert_eq!(ge1.ipv4_prefix.as_deref(), Some("192.0.2.8/30"));
    assert_eq!(ge1.ipv6_prefix.as_deref(), Some("2001:db8:1::/64"));
    assert_eq!(ge1.vlan, Some(100));
    assert!(!ge1.shutdown);

    let lo0 = parsed
        .interface_facts
        .iter()
        .find(|f| f.if_name == "lo0")
        .expect("lo0 fact");
    assert_eq!(lo0.description.as_deref(), Some("Router loopback"));
    assert_eq!(lo0.ipv4_prefix.as_deref(), Some("203.0.113.1/32"));

    let ge2 = parsed
        .interface_facts
        .iter()
        .find(|f| f.if_name == "ge-0/0/2")
        .expect("ge-0/0/2 fact");
    assert!(ge2.shutdown);
}

#[test]
fn diff_preserves_interior_anchors_above_myers_bound() {
    let mut old_lines: Vec<String> = Vec::with_capacity(4250);
    let mut new_lines: Vec<String> = Vec::with_capacity(4250);

    for i in 0..2100 {
        old_lines.push(format!(
            "set firewall filter OLD-PRE term t{i} then discard"
        ));
        new_lines.push(format!("set firewall filter NEW-PRE term t{i} then accept"));
    }
    for i in 0..50 {
        let anchor = format!("set interfaces ge-0/0/{i} unit 0 description \"anchor-{i}\"");
        old_lines.push(anchor.clone());
        new_lines.push(anchor);
    }
    for i in 0..2100 {
        old_lines.push(format!(
            "set firewall filter OLD-POST term t{i} then discard"
        ));
        new_lines.push(format!(
            "set firewall filter NEW-POST term t{i} then accept"
        ));
    }

    let diff = diff_configs(
        &(old_lines.join("\n") + "\n"),
        &(new_lines.join("\n") + "\n"),
        1,
    );
    assert_eq!(diff.lines_removed, 4200);
    assert_eq!(diff.lines_added, 4200);
    for hunk in &diff.hunks {
        for line in &hunk.lines {
            if line.text.contains("anchor-") {
                assert_eq!(
                    line.kind, "context",
                    "interior anchor line must not be marked added/removed: {line:?}"
                );
            }
        }
    }

    // Large file (5,000 lines) with only first and last lines changed reports +2 / -2.
    let mut big_a: Vec<String> = (1..=5000).map(|i| format!("rule-{i}")).collect();
    let mut big_b = big_a.clone();
    big_a[0] = "rule-1-old".to_string();
    big_b[0] = "rule-1-new".to_string();
    big_a[4999] = "rule-5000-old".to_string();
    big_b[4999] = "rule-5000-new".to_string();
    let big_diff = diff_configs(&(big_a.join("\n") + "\n"), &(big_b.join("\n") + "\n"), 0);
    assert_eq!(big_diff.lines_added, 2);
    assert_eq!(big_diff.lines_removed, 2);
}

#[test]
fn volatile_normalization_only_strips_leading_header_and_preserves_banner_content() {
    let base = concat!(
        "! Last configuration change at 12:00:00 UTC Mon Jan 1 2026\n",
        "hostname edge01.example.net\n",
        "banner motd ^C\n",
        "! Time: 2026-01-01 scheduled maintenance\n",
        "Authorized Access Only\n",
        "^C\n",
    );
    let banner_changed = base.replace(
        "! Time: 2026-01-01 scheduled maintenance",
        "! Time: 2026-02-01 scheduled maintenance",
    );
    let header_only_changed =
        base.replace("12:00:00 UTC Mon Jan 1 2026", "18:45:00 UTC Tue Jan 2 2026");

    let p_base = parse_v2(base, Some("cisco_ios"));
    let p_header = parse_v2(&header_only_changed, Some("cisco_ios"));
    let p_banner = parse_v2(&banner_changed, Some("cisco_ios"));

    assert_eq!(p_base.content_hash, p_header.content_hash);
    assert_ne!(
        p_base.content_hash, p_banner.content_hash,
        "banner line starting with '! Time: ' must affect revision content_hash"
    );

    assert_eq!(
        p_base.stanzas.len(),
        2,
        "unindented banner lines and closing delimiter must stay inside the banner stanza: {:?}",
        p_base.stanzas
    );
    let base_banner = p_base
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "banner")
        .expect("base banner stanza");
    let changed_banner = p_banner
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "banner")
        .expect("changed banner stanza");
    assert!(base_banner.body.contains("Authorized Access Only"));
    assert!(base_banner.body.contains("^C"));
    assert_ne!(
        base_banner.body_hash, changed_banner.body_hash,
        "banner stanza body_hash must change when unindented content or '! Time: ' inside banner changes"
    );
}

#[test]
fn iosxr_indented_separators_preserve_routing_parent_hierarchy() {
    let xr_cfg = concat!(
        "router bgp 64496\n",
        " address-family ipv4 unicast\n",
        "  network 192.0.2.0/24\n",
        " !\n",
        " vrf TENANT-A\n",
        "  address-family ipv4 unicast\n",
        "   redistribute connected\n",
        "  !\n",
        " !\n",
        "!\n",
    );

    let parsed = parse_v2(xr_cfg, Some("cisco_iosxr"));

    let vrf = parsed
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "vrf" && s.stanza_key == "TENANT-A")
        .expect("vrf TENANT-A stanza");
    assert_eq!(vrf.parent_stanza_key.as_deref(), Some("router_bgp:64496"));

    let vrf_af = parsed
        .stanzas
        .iter()
        .find(|s| {
            s.stanza_kind == "address_family"
                && s.parent_stanza_key.as_deref() == Some("router_bgp:64496/vrf:TENANT-A")
        })
        .expect("nested vrf address_family stanza under router_bgp:64496/vrf:TENANT-A");
    assert_eq!(vrf_af.stanza_key, "ipv4 unicast");

    let root_af = parsed
        .stanzas
        .iter()
        .find(|s| {
            s.stanza_kind == "address_family"
                && s.parent_stanza_key.as_deref() == Some("router_bgp:64496")
        })
        .expect("root address_family stanza");
    assert!(!root_af.body.contains("vrf TENANT-A"));
}

#[test]
fn diff_preserves_repeated_interior_common_runs_above_myers_bound() {
    // Construct a diff with >4,096 edit distance and ZERO unique common lines:
    // every common line appears multiple times, defeating patience_anchors.
    let mut old_lines: Vec<String> = Vec::with_capacity(4300);
    let mut new_lines: Vec<String> = Vec::with_capacity(4300);

    for i in 0..2100 {
        old_lines.push(format!(
            "access-list 101 deny ip host 192.0.2.1 host 198.51.100.{i}"
        ));
        new_lines.push(format!(
            "access-list 101 permit ip host 192.0.2.2 host 198.51.100.{i}"
        ));
    }
    for _ in 0..25 {
        for line in [
            "!",
            "permit tcp any any eq 443",
            "permit tcp any any eq 22",
            "!",
        ] {
            old_lines.push(line.to_string());
            new_lines.push(line.to_string());
        }
    }
    for i in 0..2100 {
        old_lines.push(format!(
            "access-list 102 deny ip host 203.0.113.1 host 198.51.100.{i}"
        ));
        new_lines.push(format!(
            "access-list 102 permit ip host 203.0.113.2 host 198.51.100.{i}"
        ));
    }

    let diff = diff_configs(
        &(old_lines.join("\n") + "\n"),
        &(new_lines.join("\n") + "\n"),
        0,
    );
    assert_eq!(diff.lines_removed, 4200);
    assert_eq!(diff.lines_added, 4200);
}

#[test]
fn vyos_and_junos_quoted_values_parse_into_facts_while_preserving_verbatim_stanzas() {
    let vyos_set = concat!(
        "set interfaces ethernet eth0 address '192.0.2.1/24'\n",
        "set interfaces ethernet eth0 address '2001:db8:10::1/64'\n",
        "set interfaces ethernet eth0 description 'Transit uplink'\n",
        "set interfaces ethernet eth0 vlan-id '120'\n",
    );
    let parsed_set = parse_v2(vyos_set, Some("vyos"));
    assert_eq!(parsed_set.interface_facts.len(), 1);
    let set_fact = &parsed_set.interface_facts[0];
    assert_eq!(set_fact.if_name, "ethernet eth0");
    assert_eq!(set_fact.ipv4_prefix.as_deref(), Some("192.0.2.0/24"));
    assert_eq!(set_fact.ipv6_prefix.as_deref(), Some("2001:db8:10::/64"));
    assert_eq!(set_fact.description.as_deref(), Some("Transit uplink"));
    assert_eq!(set_fact.vlan, Some(120));
    let set_stanza = parsed_set
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "interface" && s.stanza_key == "ethernet eth0")
        .expect("vyos set interface stanza");
    assert!(set_stanza.body.contains("'192.0.2.1/24'"));

    let vyos_brace = concat!(
        "interfaces {\n",
        "    ethernet eth1 {\n",
        "        address '198.51.100.5/24'\n",
        "        address '2001:db8:20::1/64'\n",
        "        description 'Core link'\n",
        "        vlan-id '240'\n",
        "    }\n",
        "}\n",
    );
    let parsed_brace = parse_v2(vyos_brace, Some("vyos"));
    assert_eq!(parsed_brace.interface_facts.len(), 1);
    let brace_fact = &parsed_brace.interface_facts[0];
    assert_eq!(brace_fact.if_name, "ethernet eth1");
    assert_eq!(brace_fact.ipv4_prefix.as_deref(), Some("198.51.100.0/24"));
    assert_eq!(brace_fact.ipv6_prefix.as_deref(), Some("2001:db8:20::/64"));
    assert_eq!(brace_fact.description.as_deref(), Some("Core link"));
    assert_eq!(brace_fact.vlan, Some(240));
    let brace_stanza = parsed_brace
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "interface" && s.stanza_key == "ethernet eth1")
        .expect("vyos brace interface stanza");
    assert!(brace_stanza.body.contains("'198.51.100.5/24'"));
}

#[test]
fn stanza_keys_exclude_secrets_across_vendors_while_bodies_stay_verbatim() {
    let ios = concat!(
        "hostname edge01.example.net\n",
        "enable secret 9 $9$syntheticEnableSecret\n",
        "username netops secret 9 $9$syntheticUserSecret\n",
        "snmp-server community syntheticSnmpComm RO\n",
        "snmp-server host 192.0.2.50 version 2c syntheticTrapComm\n",
        "ntp authentication-key 1 md5 syntheticNtpKey\n",
        "tacacs-server host 192.0.2.10 key syntheticTacacsKey\n",
        "radius-server host 192.0.2.11 key syntheticRadiusKey\n",
        "crypto isakmp key syntheticIkeKey address 192.0.2.20\n",
    );
    let ios_parsed = parse_v2(ios, Some("cisco_ios"));
    let ios_secrets = [
        "syntheticEnableSecret",
        "syntheticUserSecret",
        "syntheticSnmpComm",
        "syntheticTrapComm",
        "syntheticNtpKey",
        "syntheticTacacsKey",
        "syntheticRadiusKey",
        "syntheticIkeKey",
    ];
    for s in &ios_parsed.stanzas {
        for secret in ios_secrets {
            assert!(
                !s.stanza_key.contains(secret),
                "stanza_key leaked secret {secret}: {:?}",
                s.stanza_key
            );
            if let Some(parent) = &s.parent_stanza_key {
                assert!(
                    !parent.contains(secret),
                    "parent_stanza_key leaked secret {secret}: {parent:?}"
                );
            }
        }
    }
    for secret in ios_secrets {
        assert!(
            ios_parsed.stanzas.iter().any(|s| s.body.contains(secret)),
            "verbatim stanza body must retain {secret}"
        );
    }

    let junos = concat!(
        "snmp {\n",
        "    community syntheticJunosComm {\n",
        "        authorization read-only;\n",
        "    }\n",
        "}\n",
    );
    let junos_parsed = parse_v2(junos, Some("juniper_junos"));
    for s in &junos_parsed.stanzas {
        assert!(!s.stanza_key.contains("syntheticJunosComm"));
        if let Some(parent) = &s.parent_stanza_key {
            assert!(!parent.contains("syntheticJunosComm"));
        }
    }
    assert!(
        junos_parsed
            .stanzas
            .iter()
            .any(|s| s.body.contains("syntheticJunosComm"))
    );

    let ros = "/snmp community add name=syntheticRosComm\n/system identity\nset name=edge01\n";
    let ros_parsed = parse_v2(ros, Some("mikrotik_routeros"));
    for s in &ros_parsed.stanzas {
        assert!(!s.stanza_key.contains("syntheticRosComm"));
    }
    assert!(
        ros_parsed
            .stanzas
            .iter()
            .any(|s| s.body.contains("syntheticRosComm"))
    );
}

#[test]
fn vyos_service_ntp_and_snmp_classify_in_set_and_brace_formats() {
    let vyos_set = concat!(
        "set service ntp server '192.0.2.123'\n",
        "set service snmp community 'public' authorization ro\n",
    );
    let parsed_set = parse_v2(vyos_set, Some("vyos"));
    assert!(
        parsed_set
            .stanzas
            .iter()
            .any(|s| s.stanza_kind == "ntp" && s.body.contains("'192.0.2.123'"))
    );
    assert!(
        parsed_set
            .stanzas
            .iter()
            .any(|s| s.stanza_kind == "snmp" && s.body.contains("'public'"))
    );

    let vyos_brace = concat!(
        "service {\n",
        "    ntp {\n",
        "        server 192.0.2.123 {\n",
        "        }\n",
        "    }\n",
        "    snmp {\n",
        "        community 'public' {\n",
        "            authorization ro\n",
        "        }\n",
        "    }\n",
        "}\n",
    );
    let parsed_brace = parse_v2(vyos_brace, Some("vyos"));
    assert!(
        parsed_brace
            .stanzas
            .iter()
            .any(|s| s.stanza_kind == "ntp" && s.body.contains("192.0.2.123"))
    );
    assert!(
        parsed_brace
            .stanzas
            .iter()
            .any(|s| s.stanza_kind == "snmp" && s.body.contains("'public'"))
    );
    assert!(
        parsed_brace
            .stanzas
            .iter()
            .all(|s| !s.stanza_key.contains("public"))
    );
}

#[test]
fn junos_set_format_preserves_deactivate_and_activate_directives_in_stanzas_and_facts() {
    let active_cfg = concat!(
        "set interfaces ge-0/0/0 description Uplink\n",
        "set interfaces ge-0/0/0 unit 0 family inet address 192.0.2.1/30\n",
    );
    let deactivated_cfg = concat!(
        "set interfaces ge-0/0/0 description Uplink\n",
        "set interfaces ge-0/0/0 unit 0 family inet address 192.0.2.1/30\n",
        "deactivate interfaces ge-0/0/0\n",
    );
    let reactivated_cfg = concat!(
        "set interfaces ge-0/0/0 description Uplink\n",
        "set interfaces ge-0/0/0 unit 0 family inet address 192.0.2.1/30\n",
        "deactivate interfaces ge-0/0/0\n",
        "activate interfaces ge-0/0/0\n",
    );

    let active = parse_v2(active_cfg, Some("juniper_junos"));
    let deactivated = parse_v2(deactivated_cfg, Some("juniper_junos"));
    let reactivated = parse_v2(reactivated_cfg, Some("juniper_junos"));

    let active_stanza = active
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "interface" && s.stanza_key == "ge-0/0/0")
        .expect("active ge-0/0/0 stanza");
    let deactivated_stanza = deactivated
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "interface" && s.stanza_key == "ge-0/0/0")
        .expect("deactivated ge-0/0/0 stanza");

    assert!(
        deactivated_stanza
            .body
            .contains("deactivate interfaces ge-0/0/0")
    );
    assert_ne!(active_stanza.body_hash, deactivated_stanza.body_hash);
    assert!(!active.interface_facts[0].shutdown);
    assert!(deactivated.interface_facts[0].shutdown);
    assert!(!reactivated.interface_facts[0].shutdown);

    let interleaved_deactivated_cfg = concat!(
        "set interfaces ge-0/0/0 description Uplink\n",
        "set system host-name host01\n",
        "deactivate interfaces ge-0/0/0\n",
    );
    let interleaved_deactivated = parse_v2(interleaved_deactivated_cfg, Some("juniper_junos"));
    assert_eq!(interleaved_deactivated.interface_facts.len(), 1);
    assert_eq!(
        interleaved_deactivated.interface_facts[0].if_name,
        "ge-0/0/0"
    );
    assert_eq!(
        interleaved_deactivated.interface_facts[0]
            .description
            .as_deref(),
        Some("Uplink")
    );
    assert!(interleaved_deactivated.interface_facts[0].shutdown);

    let interleaved_reactivated_cfg = concat!(
        "set interfaces ge-0/0/0 description Uplink\n",
        "set system host-name host01\n",
        "deactivate interfaces ge-0/0/0\n",
        "set system ntp server 192.0.2.123\n",
        "activate interfaces ge-0/0/0\n",
        "set system domain-name example.net\n",
        "set interfaces ge-0/0/0 disable\n",
        "set system time-zone UTC\n",
        "delete interfaces ge-0/0/0 disable\n",
    );
    let interleaved_reactivated = parse_v2(interleaved_reactivated_cfg, Some("juniper_junos"));
    assert_eq!(interleaved_reactivated.interface_facts.len(), 1);
    assert_eq!(
        interleaved_reactivated.interface_facts[0].if_name,
        "ge-0/0/0"
    );
    assert!(!interleaved_reactivated.interface_facts[0].shutdown);

    let vyos_interleaved_cfg = concat!(
        "set interfaces ethernet eth0 description WAN\n",
        "set interfaces ethernet eth0 disable\n",
        "set system host-name vyos01\n",
        "delete interfaces ethernet eth0 disable\n",
    );
    let vyos_interleaved = parse_v2(vyos_interleaved_cfg, Some("vyos"));
    assert_eq!(vyos_interleaved.interface_facts.len(), 1);
    assert_eq!(vyos_interleaved.interface_facts[0].if_name, "ethernet eth0");
    assert!(!vyos_interleaved.interface_facts[0].shutdown);
}

#[test]
fn arista_eos_header_only_banner_motd_uses_eof_terminator() {
    let cfg = concat!(
        "hostname leaf01.example.net\n",
        "banner motd\n",
        "Authorized access only\n",
        "No unauthorized changes\n",
        "EOF\n",
        "interface Ethernet1\n",
        " description Uplink\n",
    );
    let parsed = parse_v2(cfg, Some("arista_eos"));
    let banners: Vec<_> = parsed
        .stanzas
        .iter()
        .filter(|s| s.stanza_kind == "banner")
        .collect();
    assert_eq!(
        banners.len(),
        1,
        "expected single banner stanza: {:?}",
        parsed.stanzas
    );
    assert!(banners[0].body.contains("Authorized access only"));
    assert!(banners[0].body.contains("No unauthorized changes"));
    assert!(banners[0].body.contains("EOF"));
    assert_eq!(banners[0].line_start, 2);
    assert_eq!(banners[0].line_end, 5);
    assert!(
        parsed
            .stanzas
            .iter()
            .any(|s| s.stanza_kind == "interface" && s.stanza_key == "Ethernet1")
    );

    // Non-motd Arista header-only banner and non-Arista header-only banner motd must not consume following stanzas.
    let eos_login = concat!(
        "banner login\n",
        "interface Ethernet2\n",
        " description KeepMe\n",
    );
    let parsed_eos_login = parse_v2(eos_login, Some("arista_eos"));
    assert!(
        parsed_eos_login
            .stanzas
            .iter()
            .any(|s| s.stanza_kind == "interface" && s.stanza_key == "Ethernet2")
    );

    let ios_motd = concat!(
        "banner motd\n",
        "interface Ethernet0/1\n",
        " description KeepIos\n",
    );
    let parsed_ios_motd = parse_v2(ios_motd, Some("cisco_ios"));
    assert!(
        parsed_ios_motd
            .stanzas
            .iter()
            .any(|s| s.stanza_kind == "interface" && s.stanza_key == "Ethernet0/1")
    );
}

#[test]
fn junos_delete_interfaces_directives_apply_in_source_order() {
    let cfg = concat!(
        "set interfaces ge-0/0/1 description OldDesc\n",
        "set interfaces ge-0/0/1 unit 0 family inet address 192.0.2.1/30\n",
        "set interfaces ge-0/0/1 unit 0 vlan-id 100\n",
        "set interfaces ge-0/0/1 disable\n",
        "delete interfaces ge-0/0/1 description\n",
        "delete interfaces ge-0/0/1 unit 0 vlan-id\n",
        "delete interfaces ge-0/0/1 unit 0 family inet address 192.0.2.1/30\n",
        "delete interfaces ge-0/0/1 disable\n",
        "set interfaces ge-0/0/2 description Removed\n",
        "delete interfaces ge-0/0/2\n",
        "set interfaces ge-0/0/3 description ReplacedOld\n",
        "set interfaces ge-0/0/3 unit 0 family inet address 198.51.100.1/30\n",
        "delete interfaces ge-0/0/3\n",
        "set interfaces ge-0/0/3 description ReplacedNew\n",
        "set interfaces ge-0/0/4 description PhysKeep\n",
        "set interfaces ge-0/0/4 disable\n",
        "set interfaces ge-0/0/4 unit 0 family inet address 192.0.2.5/30\n",
        "delete interfaces ge-0/0/4 unit 0\n",
        "set interfaces ge-0/0/5 unit 0 family inet address 192.0.2.9/30\n",
        "set interfaces ge-0/0/5 unit 0 family inet address 198.51.100.9/30\n",
        "delete interfaces ge-0/0/5 unit 0 family inet address 203.0.113.1/30\n",
        "delete interfaces ge-0/0/5 unit 0 family inet address 192.0.2.9/30 primary\n",
        "delete interfaces ge-0/0/5 unit 0 family inet address 192.0.2.9/30\n",
    );
    let parsed = parse_v2(cfg, Some("juniper_junos"));
    assert_eq!(parsed.interface_facts.len(), 4);

    let ge1 = parsed
        .interface_facts
        .iter()
        .find(|f| f.if_name == "ge-0/0/1")
        .expect("ge-0/0/1 kept");
    assert_eq!(ge1.description, None);
    assert_eq!(ge1.vlan, None);
    assert_eq!(ge1.ipv4_prefix, None);
    assert!(!ge1.shutdown);

    assert!(
        parsed
            .interface_facts
            .iter()
            .all(|f| f.if_name != "ge-0/0/2")
    );

    let ge3 = parsed
        .interface_facts
        .iter()
        .find(|f| f.if_name == "ge-0/0/3")
        .expect("ge-0/0/3 recreated");
    assert_eq!(ge3.description.as_deref(), Some("ReplacedNew"));
    assert_eq!(ge3.ipv4_prefix, None);

    let ge4 = parsed
        .interface_facts
        .iter()
        .find(|f| f.if_name == "ge-0/0/4")
        .expect("ge-0/0/4 keeps physical facts after unit delete");
    assert_eq!(ge4.description.as_deref(), Some("PhysKeep"));
    assert!(ge4.shutdown);
    assert_eq!(ge4.ipv4_prefix, None);

    let ge5 = parsed
        .interface_facts
        .iter()
        .find(|f| f.if_name == "ge-0/0/5")
        .expect("ge-0/0/5 preserves surviving address");
    assert_eq!(ge5.ipv4_prefix.as_deref(), Some("198.51.100.8/30"));
}

#[test]
fn routeros_compliance_joins_backslash_continuations_preserving_verbatim_body_and_lines() {
    let cfg = concat!(
        "/ip service\n",
        "set telnet address=192.0.2.0/24 \\\n",
        "    disabled=no\n",
    );
    let parsed = parse_v2(cfg, Some("mikrotik_routeros"));
    let svc = parsed
        .stanzas
        .iter()
        .find(|s| s.stanza_kind == "service")
        .expect("service stanza");
    assert!(
        svc.body
            .contains("address=192.0.2.0/24 \\\n    disabled=no")
    );
    assert_eq!(svc.line_start, 1);
    assert_eq!(svc.line_end, 3);

    let rules = vec![ComplianceRule {
        id: "ros-forbid-telnet".to_string(),
        title: "Forbid telnet".to_string(),
        severity: "high".to_string(),
        scope: "stanza".to_string(),
        stanza_kind: Some("service".to_string()),
        requirement: "forbidden".to_string(),
        mode: "any".to_string(),
        match_kind: "regex".to_string(),
        patterns: vec![
            r"^\s*(?:/ip\s+service\s+)?set\s+telnet\s+.*disabled=no(?:\s|$)".to_string(),
        ],
        remediation: None,
        yang_path: None,
        value: None,
        target_stanza_paths: None,
    }];
    let eval = evaluate_compliance(cfg, &parsed.stanzas, &rules).expect("eval");
    assert_eq!(eval.status, "non_compliant");
    assert_eq!(eval.findings[0].line_start, Some(2));
    assert_eq!(eval.findings[0].line_end, Some(3));
}
