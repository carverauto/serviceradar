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
    AST_PARSER_VERSION, AstParseErrorKind, AstParseLimits, ConfigNode, SyntaxFamily, parse_to_ast,
    parse_to_ast_with_limits, parse_v2,
};
use std::str::FromStr;

fn find_first<'a>(node: &'a ConfigNode, tag: &str) -> Option<&'a ConfigNode> {
    if node.tag == tag {
        return Some(node);
    }
    for child in &node.children {
        if let Some(found) = find_first(child, tag) {
            return Some(found);
        }
    }
    None
}

#[test]
fn indent_parses_ios_nxos_eos_aoscx_with_banners_and_exact_spans() {
    let ios_cfg = concat!(
        "hostname core01.example.net\n",
        "banner motd ^C\n",
        "Authorized access only!\n",
        "  indented banner text\n",
        "^C\n",
        "interface GigabitEthernet0/1\n",
        " description Uplink to transit\n",
        " ip address 192.0.2.1 255.255.255.252\n",
        " no shutdown\n",
        "!\n",
        "router bgp 64512\n",
        " address-family ipv4 unicast\n",
        "  neighbor 198.51.100.2 activate\n",
        " !\n",
        "!\n",
    );

    let out = parse_to_ast(ios_cfg, SyntaxFamily::Indent).expect("ios indent ast");
    assert_eq!(out.parser_version, AST_PARSER_VERSION);
    assert_eq!(out.syntax_family, SyntaxFamily::Indent);
    assert_eq!(out.root.tag, "root");
    assert_eq!(out.root.line_span.start_line, 1);
    assert_eq!(out.root.line_span.end_line, 15);

    let banner = find_first(&out.root, "banner").expect("banner node");
    assert_eq!(
        banner.attrs.get("banner_type").map(String::as_str),
        Some("motd")
    );
    assert_eq!(banner.line_span.start_line, 2);
    assert_eq!(banner.line_span.end_line, 5);
    assert!(banner.raw.contains("Authorized access only!"));
    assert!(banner.raw.ends_with("^C"));

    let iface = find_first(&out.root, "interface").expect("interface node");
    assert_eq!(iface.line_span.start_line, 6);
    assert_eq!(iface.line_span.end_line, 9);
    assert_eq!(iface.children.len(), 3);
    assert!(iface.raw.starts_with("interface GigabitEthernet0/1\n"));
    assert!(iface.raw.ends_with("no shutdown"));

    let bgp = find_first(&out.root, "router").expect("router bgp node");
    let af = find_first(bgp, "address-family").expect("nested address-family");
    assert_eq!(af.children.len(), 1);
    assert_eq!(af.children[0].tag, "neighbor");

    // NX-OS, EOS, and Aruba AOS-CX share indentation syntax cleanly.
    let aoscx_cfg = concat!(
        "hostname sw01.example.net\n",
        "vlan 100\n",
        "    name CORP-DATA\n",
        "interface 1/1/1\n",
        "    no shutdown\n",
        "    vlan access 100\n",
    );
    let aoscx = parse_to_ast(aoscx_cfg, SyntaxFamily::Indent).expect("aoscx ast");
    assert!(find_first(&aoscx.root, "vlan").is_some());
    assert!(find_first(&aoscx.root, "interface").is_some());

    // Existing V2 export remains intact alongside AST parsing.
    let v2 = parse_v2(ios_cfg, Some("cisco_ios"));
    assert_eq!(v2.vendor_syntax, "cisco_ios");
}

#[test]
fn brace_parses_junos_and_fortios_while_ignoring_delimiters_in_quotes_and_comments() {
    let junos_brace = concat!(
        "/* block comment { ignored } */\n",
        "interfaces {\n",
        "    ge-0/0/1 {\n",
        "        description \"link {with braces}; # not a comment\";\n",
        "        unit 0 {\n",
        "            family inet {\n",
        "                address 192.0.2.10/30; # trailing comment }\n",
        "            }\n",
        "        }\n",
        "    }\n",
        "}\n",
    );

    let jb = parse_to_ast(junos_brace, SyntaxFamily::Brace).expect("junos brace ast");
    let ifaces = find_first(&jb.root, "interfaces").expect("interfaces block");
    assert_eq!(ifaces.line_span.start_line, 2);
    assert_eq!(ifaces.line_span.end_line, 11);
    let ge = find_first(ifaces, "ge-0/0/1").expect("ge-0/0/1 block");
    let desc = find_first(ge, "description").expect("description leaf");
    assert!(
        desc.attrs
            .get("value")
            .is_some_and(|v| v.contains("{with braces}"))
    );

    let fortios_cfg = concat!(
        "# FortiOS synthetic config\n",
        "config system global\n",
        "    set hostname \"fg01-end-next.example.net\"\n",
        "    set banner \"line1\n",
        "end\n",
        "next\n",
        "line4\"\n",
        "end\n",
        "config system interface\n",
        "    edit \"port1\"\n",
        "        set ip 198.51.100.1 255.255.255.0\n",
        "        set alias \"next # ignored\"\n",
        "    next\n",
        "end\n",
    );

    let fg = parse_to_ast(fortios_cfg, SyntaxFamily::Brace).expect("fortios ast");
    assert_eq!(fg.root.children.len(), 2);
    let global = &fg.root.children[0];
    assert_eq!(global.tag, "config");
    assert_eq!(
        global.attrs.get("section").map(String::as_str),
        Some("system global")
    );
    assert_eq!(global.line_span.start_line, 2);
    assert_eq!(global.line_span.end_line, 8);
    assert_eq!(global.children.len(), 2);
    assert_eq!(global.children[1].line_span.start_line, 4);
    assert_eq!(global.children[1].line_span.end_line, 7);

    let if_cfg = &fg.root.children[1];
    let edit_port1 = &if_cfg.children[0];
    assert_eq!(edit_port1.tag, "edit");
    assert_eq!(
        edit_port1.attrs.get("key").map(String::as_str),
        Some("port1")
    );
    assert_eq!(edit_port1.children.len(), 2);
    assert_eq!(
        edit_port1.children[0].attrs.get("key").map(String::as_str),
        Some("ip")
    );

    // Unclosed FortiOS edit/config must fail closed.
    let bad_forti =
        "config system interface\n    edit \"port1\"\n        set ip 192.0.2.1/24\nend\n";
    let err = parse_to_ast(bad_forti, SyntaxFamily::Brace).expect_err("missing next must fail");
    assert!(matches!(
        err.kind(),
        AstParseErrorKind::MalformedSyntax { .. }
    ));
}

#[test]
fn set_format_builds_deterministic_trie_with_verbatim_leaves_and_ops() {
    let junos_set = concat!(
        "set interfaces ge-0/0/1 unit 0 description \"Transit Uplink\"\n",
        "set interfaces ge-0/0/1 unit 0 family inet address 192.0.2.10/30\n",
        "deactivate interfaces ge-0/0/1 unit 0 family inet address 192.0.2.10/30\n",
        "delete system services telnet\n",
    );

    let out = parse_to_ast(junos_set, SyntaxFamily::Set).expect("junos set ast");
    let ifaces = &out.root.children[0];
    assert_eq!(ifaces.tag, "interfaces");
    assert_eq!(ifaces.raw, "");
    assert_eq!(ifaces.line_span.start_line, 1);
    assert_eq!(ifaces.line_span.end_line, 3);

    let address = find_first(ifaces, "address").expect("address prefix node");
    assert_eq!(address.children.len(), 2);
    assert_eq!(
        address.children[0].attrs.get("op").map(String::as_str),
        Some("set")
    );
    assert_eq!(
        address.children[0].raw,
        "set interfaces ge-0/0/1 unit 0 family inet address 192.0.2.10/30"
    );
    assert_eq!(
        address.children[1].attrs.get("op").map(String::as_str),
        Some("deactivate")
    );

    let telnet = find_first(&out.root, "telnet").expect("delete leaf");
    assert_eq!(telnet.attrs.get("op").map(String::as_str), Some("delete"));
    assert_eq!(telnet.line_span.start_line, 4);

    let ancestor_ops = concat!(
        "set system services ssh\n",
        "set system services telnet\n",
        "deactivate system services\n",
        "activate system services\n",
    );
    let anc = parse_to_ast(ancestor_ops, SyntaxFamily::Set).expect("ancestor set ops");
    let sys = find_first(&anc.root, "system").expect("system node");
    let deact = sys
        .children
        .iter()
        .find(|c| {
            c.tag == "services" && c.attrs.get("op").map(String::as_str) == Some("deactivate")
        })
        .expect("deactivate services leaf");
    assert_eq!(deact.line_span.start_line, 3);
    assert_eq!(deact.line_span.end_line, 3);
    let act = sys
        .children
        .iter()
        .find(|c| c.tag == "services" && c.attrs.get("op").map(String::as_str) == Some("activate"))
        .expect("activate services leaf");
    assert_eq!(act.line_span.start_line, 4);
    assert_eq!(act.line_span.end_line, 4);
}

#[test]
fn brace_tokenizes_fortios_multi_value_quoted_members() {
    let cfg = concat!(
        "config firewall policy\n",
        "    edit 1\n",
        "        set srcaddr \"SITE A\" \"SITE-B\"\n",
        "        set service \"HTTP\" \"My Custom App\"\n",
        "    next\n",
        "end\n",
    );
    let out = parse_to_ast(cfg, SyntaxFamily::Brace).expect("fortios multi-value ast");
    let edit = find_first(&out.root, "edit").expect("edit node");
    let srcaddr = edit
        .children
        .iter()
        .find(|c| c.attrs.get("key").map(String::as_str) == Some("srcaddr"))
        .expect("srcaddr node");
    assert_eq!(
        srcaddr.attrs.get("values_json").map(String::as_str),
        Some("[\"SITE A\",\"SITE-B\"]")
    );
    let service = edit
        .children
        .iter()
        .find(|c| c.attrs.get("key").map(String::as_str) == Some("service"))
        .expect("service node");
    assert_eq!(
        service.attrs.get("values_json").map(String::as_str),
        Some("[\"HTTP\",\"My Custom App\"]")
    );
}

#[test]
fn xml_parses_panos_and_junos_and_rejects_doctype_and_entities() {
    let panos_xml = concat!(
        "<config version=\"11.0.0\">\n",
        "  <devices>\n",
        "    <entry name=\"localhost.localdomain\">\n",
        "      <network>\n",
        "        <interface>\n",
        "          <ethernet>\n",
        "            <entry name=\"ethernet1/1\">\n",
        "              <comment>Transit &amp; Peer</comment>\n",
        "            </entry>\n",
        "          </ethernet>\n",
        "        </interface>\n",
        "      </network>\n",
        "    </entry>\n",
        "  </devices>\n",
        "</config>\n",
    );

    let out = parse_to_ast(panos_xml, SyntaxFamily::Xml).expect("panos xml ast");
    let cfg = &out.root.children[0];
    assert_eq!(cfg.tag, "config");
    assert_eq!(cfg.attrs.get("version").map(String::as_str), Some("11.0.0"));
    assert_eq!(cfg.line_span.start_line, 1);
    assert_eq!(cfg.line_span.end_line, 15);
    assert!(cfg.raw.starts_with("<config version=\"11.0.0\">"));
    assert!(cfg.raw.ends_with("</config>"));

    let comment = find_first(cfg, "comment").expect("comment leaf");
    assert_eq!(
        comment.attrs.get("text").map(String::as_str),
        Some("Transit & Peer")
    );
    assert!(
        comment
            .path
            .iter()
            .any(|seg| seg == "entry[name=ethernet1/1]")
    );

    let xxe = "<!DOCTYPE config [<!ENTITY secret SYSTEM \"file:///etc/passwd\">]><config>&secret;</config>";
    let err = parse_to_ast(xxe, SyntaxFamily::Xml).expect_err("DOCTYPE must be rejected");
    assert!(matches!(
        err.kind(),
        AstParseErrorKind::MalformedSyntax { .. }
    ));

    let custom_entity = "<config><hostname>&custom;</hostname></config>";
    let entity_err =
        parse_to_ast(custom_entity, SyntaxFamily::Xml).expect_err("custom entity must be rejected");
    assert!(matches!(
        entity_err.kind(),
        AstParseErrorKind::MalformedSyntax { .. }
    ));
}

#[test]
fn json_ietf_preserves_key_order_line_spans_and_raw_slices() {
    let openconfig = concat!(
        "{\n",
        "  \"openconfig-system:system\": {\n",
        "    \"hostname\": \"leaf01.example.net\",\n",
        "    \"aaa\": {\n",
        "      \"authentication\": {\n",
        "        \"admin-user\": {\n",
        "          \"config\": {\n",
        "            \"admin-password-hashed\": \"$6$syntheticHash\"\n",
        "          }\n",
        "        }\n",
        "      }\n",
        "    }\n",
        "  },\n",
        "  \"openconfig-interfaces:interfaces\": {\n",
        "    \"interface\": [\n",
        "      {\n",
        "        \"name\": \"Ethernet1\",\n",
        "        \"config\": { \"mtu\": 9216, \"enabled\": true }\n",
        "      }\n",
        "    ]\n",
        "  }\n",
        "}\n",
    );

    let out = parse_to_ast(openconfig, SyntaxFamily::JsonIetf).expect("openconfig json_ietf");
    assert_eq!(out.root.children.len(), 2);
    // Preserves original document order ('system' before 'interfaces'), not BTreeMap alphabetical order.
    assert_eq!(out.root.children[0].tag, "openconfig-system:system");
    assert_eq!(out.root.children[1].tag, "openconfig-interfaces:interfaces");

    let ifaces_node = &out.root.children[1];
    assert_eq!(ifaces_node.line_span.start_line, 14);
    assert_eq!(ifaces_node.line_span.end_line, 21);

    let item = &ifaces_node.children[0].children[0];
    assert_eq!(item.tag, "item");
    assert!(item.raw.starts_with("{\n        \"name\": \"Ethernet1\""));

    let mtu = find_first(item, "mtu").expect("mtu leaf");
    assert_eq!(mtu.attrs.get("value").map(String::as_str), Some("9216"));
    assert_eq!(
        mtu.attrs.get("value_type").map(String::as_str),
        Some("number")
    );
    assert_eq!(mtu.line_span.start_line, 18);
    assert_eq!(mtu.raw, "9216");
}

#[test]
fn enforces_payload_depth_and_node_limits_and_syntax_family_parsing() {
    assert!(SyntaxFamily::from_str("unknown_syntax").is_err());
    assert_eq!(
        SyntaxFamily::from_str("JSON_IETF").unwrap(),
        SyntaxFamily::JsonIetf
    );

    let size_err = parse_to_ast_with_limits(
        "hostname core01.example.net\n",
        SyntaxFamily::Indent,
        AstParseLimits {
            max_bytes: 8,
            max_depth: 64,
            max_nodes: 100,
        },
    )
    .expect_err("payload too large");
    assert!(matches!(
        size_err.kind(),
        AstParseErrorKind::PayloadTooLarge { .. }
    ));

    let depth_err = parse_to_ast_with_limits(
        "a { b { c { d; } } }\n",
        SyntaxFamily::Brace,
        AstParseLimits {
            max_bytes: 1024,
            max_depth: 2,
            max_nodes: 100,
        },
    )
    .expect_err("max depth exceeded");
    assert!(matches!(
        depth_err.kind(),
        AstParseErrorKind::MaxDepthExceeded { max_depth: 2, .. }
    ));

    let nodes_err = parse_to_ast_with_limits(
        "{\"a\": 1, \"b\": 2, \"c\": 3}",
        SyntaxFamily::JsonIetf,
        AstParseLimits {
            max_bytes: 1024,
            max_depth: 16,
            max_nodes: 3,
        },
    )
    .expect_err("max nodes exceeded");
    assert!(matches!(
        nodes_err.kind(),
        AstParseErrorKind::MaxNodesExceeded { max_nodes: 3 }
    ));
}

#[test]
fn indent_banner_handles_lowercase_caret_c_and_trailing_tokens_on_closing_line() {
    let cfg = concat!(
        "hostname edge01.example.net\n",
        "banner motd ^c\n",
        "Synthetic notice\n",
        "^C!\n",
        "banner login #\n",
        "Login notice\n",
        "# end\n",
        "interface GigabitEthernet0/1\n",
        " ip address 192.0.2.10 255.255.255.252\n",
    );

    let out = parse_to_ast(cfg, SyntaxFamily::Indent).expect("banners with trailing tokens");
    assert_eq!(out.root.children.len(), 4);

    let motd = &out.root.children[1];
    assert_eq!(motd.tag, "banner");
    assert_eq!(
        motd.attrs.get("banner_type").map(String::as_str),
        Some("motd")
    );
    assert_eq!(motd.line_span.start_line, 2);
    assert_eq!(motd.line_span.end_line, 4);

    let login = &out.root.children[2];
    assert_eq!(login.tag, "banner");
    assert_eq!(
        login.attrs.get("banner_type").map(String::as_str),
        Some("login")
    );
    assert_eq!(login.line_span.start_line, 5);
    assert_eq!(login.line_span.end_line, 7);

    let iface = &out.root.children[3];
    assert_eq!(iface.tag, "interface");
    assert_eq!(iface.line_span.start_line, 8);
    assert_eq!(iface.line_span.end_line, 9);
}

#[test]
fn brace_preserves_block_header_across_multiline_block_comment() {
    let cfg = concat!(
        "interfaces /* start\n",
        "end */ {\n",
        "    ge-0/0/0 {\n",
        "        disable;\n",
        "    }\n",
        "}\n",
    );

    let out = parse_to_ast(cfg, SyntaxFamily::Brace).expect("multiline comment in brace header");
    assert_eq!(out.root.children.len(), 1);
    let ifaces = &out.root.children[0];
    assert_eq!(ifaces.tag, "interfaces");
    assert_eq!(ifaces.path, vec!["interfaces".to_string()]);
    assert_eq!(ifaces.line_span.start_line, 1);
    assert_eq!(ifaces.line_span.end_line, 6);
    assert_eq!(ifaces.children.len(), 1);
    assert_eq!(ifaces.children[0].tag, "ge-0/0/0");
}

#[test]
fn brace_slices_single_line_statements_and_blocks_without_sibling_leakage() {
    let cfg = "system { host-name r1; services { ssh; } }\n";
    let out = parse_to_ast(cfg, SyntaxFamily::Brace).expect("single-line brace");
    let sys = &out.root.children[0];
    assert_eq!(sys.raw, "system { host-name r1; services { ssh; } }");
    let host = find_first(sys, "host-name").expect("host-name leaf");
    assert_eq!(host.raw, "host-name r1;");
    assert!(!host.raw.contains("services"));
    let svcs = find_first(sys, "services").expect("services block");
    assert_eq!(svcs.raw, "services { ssh; }");
    let ssh = find_first(svcs, "ssh").expect("ssh leaf");
    assert_eq!(ssh.raw, "ssh;");
    assert!(!ssh.raw.contains("host-name"));
}

#[test]
fn enforces_aggregate_memory_budget_for_duplicated_ancestor_paths() {
    let long_parent = format!("interface {}", "A".repeat(250));
    let mut cfg = format!("{long_parent}\n");
    for i in 0..40 {
        cfg.push_str(&format!(" description d{i}\n"));
    }
    let err = parse_to_ast_with_limits(
        &cfg,
        SyntaxFamily::Indent,
        AstParseLimits {
            max_bytes: 2048,
            max_depth: 64,
            max_nodes: 1000,
        },
    )
    .expect_err("path duplication exceeding 4x max_bytes must fail closed");
    assert!(matches!(
        err.kind(),
        AstParseErrorKind::MemoryBudgetExceeded { .. }
    ));
}

#[test]
fn json_ietf_preserves_crlf_byte_offsets_and_multiline_raw_slices() {
    let crlf_json = "{\r\n  \"openconfig-system:system\": {\r\n    \"hostname\": \"edge01.example.net\"\r\n  }\r\n}\r\n";
    let out = parse_to_ast(crlf_json, SyntaxFamily::JsonIetf).expect("crlf json_ietf");
    let sys = &out.root.children[0];
    assert_eq!(sys.tag, "openconfig-system:system");
    assert_eq!(sys.line_span.start_line, 2);
    assert_eq!(sys.line_span.end_line, 4);
    assert!(
        sys.raw.contains("\r\n"),
        "expected raw JSON slice to preserve original CRLF, got {:?}",
        sys.raw
    );
    let host = find_first(sys, "hostname").expect("hostname leaf");
    assert_eq!(host.line_span.start_line, 3);
    assert_eq!(host.raw, "\"edge01.example.net\"");
}

#[test]
fn set_format_indexes_many_siblings_in_source_order_and_keeps_repeated_leaves() {
    use std::fmt::Write;
    let term_count = 5_000usize;
    let mut cfg = String::with_capacity(term_count * 72);
    for i in 0..term_count {
        let _ = writeln!(cfg, "set firewall family inet filter EDGE term t{i} then accept");
    }
    cfg.push_str("set firewall family inet filter EDGE term t0 then count c0\n");
    cfg.push_str("set firewall family inet filter EDGE term t0 then accept\n");

    let out = parse_to_ast(&cfg, SyntaxFamily::Set).expect("5000-term set ast");
    let term_root = find_first(&out.root, "term").expect("term container");
    assert_eq!(term_root.children.len(), term_count);
    assert_eq!(term_root.children[0].tag, "t0");
    assert_eq!(
        term_root.children[term_count - 1].tag,
        format!("t{}", term_count - 1)
    );

    let t0_then = find_first(&term_root.children[0], "then").expect("t0 then");
    assert_eq!(t0_then.children.len(), 3);
    assert_eq!(t0_then.children[0].tag, "accept");
    assert_eq!(t0_then.children[1].tag, "count");
    assert_eq!(t0_then.children[2].tag, "accept");
    assert_eq!(t0_then.children[0].line_span.start_line, 1);
    assert_eq!(
        t0_then.children[2].line_span.start_line,
        u32::try_from(term_count + 2).unwrap()
    );
}
