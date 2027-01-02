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

//! V3 JSON_IETF / OpenConfig YANG canonicalizer, path-aware snapshot envelope
//! parser, stanza decomposer, path resolver, and semantic path diff engine.

use crate::exact_json::parse_exact_json;
use crate::normalize::sha256_hex;
use crate::stanzas::{ConfigStanza, ensure_unique_identities};
use crate::yang_path::{
    arr_p, escape_key_value, i32_p, parse_yang_path, split_mod, str_p, val_either,
};
use crate::yang_snapshot::{
    SnapshotUpdate, canonical_snapshot_str, extract_snapshot_updates, flatten_doc_exact_leaves,
    format_origin_path, insert_reconstructed, is_snapshot_envelope, merge_json_values,
};
use crate::{InterfaceFact, ParseV2Output, parse_ipv4_prefix, parse_ipv6_prefix, parse_v2};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, BTreeSet};

pub use crate::yang_path::resolve_yang_path;

/// Parser version written onto revisions parsed with `parse_v3` for YANG payloads.
pub const PARSER_VERSION_V3: &str = "network_config_v3";

/// One semantic leaf-path difference between two YANG JSON revisions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct YangDiffEntry {
    pub path: String,
    pub change_type: String,
    pub old_value: Option<Value>,
    pub new_value: Option<Value>,
}

/// Deterministic sorted semantic path diff summary across two YANG JSON bodies.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct YangDiffResult {
    pub added_count: u32,
    pub removed_count: u32,
    pub changed_count: u32,
    pub entries: Vec<YangDiffEntry>,
}

struct StanzaBuf<'a> {
    out: &'a mut Vec<ConfigStanza>,
    fmt: &'a str,
}

impl<'a> StanzaBuf<'a> {
    fn push(
        &mut self,
        kind: &str,
        key: &str,
        parent: Option<&str>,
        yp: &str,
        node: &Value,
        facts: Value,
    ) -> Result<(), String> {
        let body = serde_json::to_string_pretty(node).map_err(|e| e.to_string())?;
        let hash = sha256_hex(&canonical_val_str(node)?);
        self.push_raw(kind, key, parent, yp, body, hash, facts);
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn push_raw(
        &mut self,
        kind: &str,
        key: &str,
        parent: Option<&str>,
        yp: &str,
        body: String,
        body_hash: String,
        facts: Value,
    ) {
        let ordinal = self.out.len() as i32;
        let line_end = body.lines().count().max(1) as i32;
        let facts_json = serde_json::to_string(&facts).unwrap_or_else(|_| "{}".into());
        self.out.push(ConfigStanza {
            stanza_kind: kind.into(),
            stanza_key: key.into(),
            parent_stanza_key: parent.map(Into::into),
            ordinal,
            line_start: 1,
            line_end,
            body_hash,
            body,
            facts_json,
            yang_path: Some(yp.into()),
            config_format: Some(self.fmt.into()),
        });
    }

    fn fallback(&mut self, kind: &str, key: &str, mod_name: &str, v: &Value) -> Result<(), String> {
        let yp = format!("/{key}");
        let f = json!({ "yang_path": yp, "config_format": self.fmt });
        self.push(kind, key, Some(mod_name), &yp, v, f)
    }
}

/// Recursively sort JSON object keys while preserving array element order.
#[must_use]
pub fn canonicalize_json_value(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let sorted: BTreeMap<&String, &Value> = map.iter().collect();
            Value::Object(
                sorted
                    .into_iter()
                    .map(|(k, v)| (k.clone(), canonicalize_json_value(v)))
                    .collect(),
            )
        }
        Value::Array(items) => Value::Array(items.iter().map(canonicalize_json_value).collect()),
        other => other.clone(),
    }
}

/// Parse JSON and serialize canonical sorted-key form for deterministic hashing.
pub fn canonical_json_str(body: &str) -> Result<String, String> {
    let parsed: Value = parse_exact_json(body)
        .map_err(|e| format!("invalid JSON: {e}"))?
        .to_serde_value();
    if is_snapshot_envelope(&parsed) {
        return canonical_snapshot_str(&parsed);
    }
    Ok(parse_exact_json(body)?.to_canonical_string())
}

pub(crate) fn canonical_val_str(value: &Value) -> Result<String, String> {
    serde_json::to_string(&canonicalize_json_value(value))
        .map_err(|e| format!("failed to serialize canonical JSON: {e}"))
}

/// Parse CLI text (delegating to `parse_v2`), JSON_IETF/JSON YANG, or XML YANG.
pub fn parse_v3(
    body: &str,
    config_format: &str,
    vendor_hint: Option<&str>,
) -> Result<ParseV2Output, String> {
    let fmt = config_format.trim().to_ascii_lowercase();
    if fmt.is_empty() || fmt == "cli_text" {
        return Ok(parse_v2(body, vendor_hint));
    }
    let vendor_syntax = vendor_hint
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map_or_else(|| "openconfig".into(), str::to_string);
    let (mut stanzas, mut if_facts) = (Vec::new(), Vec::new());
    let mut buf = StanzaBuf {
        out: &mut stanzas,
        fmt: &fmt,
    };
    let content_hash = match fmt.as_str() {
        "yang_xml" => {
            let hash = sha256_hex(body.trim());
            let f = json!({ "config_format": "yang_xml", "yang_path": "/" });
            buf.push_raw(
                "yang_subtree",
                "xml_document",
                None,
                "/",
                body.into(),
                hash.clone(),
                f,
            );
            hash
        }
        "yang_json_ietf" | "yang_json" => {
            let exact_root = parse_exact_json(body).map_err(|e| format!("invalid JSON: {e}"))?;
            let root = exact_root.to_serde_value();
            let hash = if is_snapshot_envelope(&root) {
                let (_, updates) = extract_snapshot_updates(&root)?;
                decompose_snapshot_updates(&updates, &mut buf, &mut if_facts)?;
                sha256_hex(&canonical_snapshot_str(&root)?)
            } else {
                decompose_root(&root, &mut buf, &mut if_facts)?;
                sha256_hex(&exact_root.to_canonical_string())
            };
            ensure_unique_identities(buf.out);
            hash
        }
        _ => return Err(format!("unsupported config_format '{config_format}'")),
    };
    Ok(ParseV2Output {
        parser_version: PARSER_VERSION_V3.into(),
        vendor_syntax,
        content_hash,
        interface_facts: if_facts,
        stanzas,
    })
}

fn decompose_snapshot_updates(
    updates: &[SnapshotUpdate],
    buf: &mut StanzaBuf<'_>,
    if_facts: &mut Vec<InterfaceFact>,
) -> Result<(), String> {
    let mut oc_root = Value::Object(Map::new());
    let mut non_oc: Vec<&SnapshotUpdate> = Vec::new();

    for upd in updates {
        let is_openconfig = upd.origin == "openconfig";
        if is_openconfig && upd.resolved_path == "/" {
            if upd.value.is_object() {
                merge_json_values(&mut oc_root, &upd.value)?;
            } else {
                decompose_root(&upd.value, buf, if_facts)?;
            }
            continue;
        }
        let mut segs = parse_yang_path(&upd.resolved_path)?;
        let is_oc_root = is_openconfig
            && segs.first().is_some_and(|s| {
                let (m, l) = split_mod(&s.name);
                m.is_none_or(|md| md.starts_with("openconfig-"))
                    && matches!(l, "interfaces" | "network-instances" | "acl" | "system")
            });
        if is_oc_root {
            segs[0].name = split_mod(&segs[0].name).1.to_string();
            insert_reconstructed(&mut oc_root, &segs, &upd.value)?;
        } else {
            non_oc.push(upd);
        }
    }

    if oc_root.as_object().is_some_and(|m| !m.is_empty()) {
        decompose_root(&oc_root, buf, if_facts)?;
    }

    for upd in non_oc {
        let parent = (!upd.origin.is_empty()).then_some(upd.origin.as_str());
        let yp = format_origin_path(&upd.origin, &upd.resolved_path);
        let f = json!({ "origin": upd.origin, "yang_path": yp, "config_format": buf.fmt });
        buf.push("yang_subtree", &yp, parent, &yp, &upd.value, f)?;
    }
    Ok(())
}

fn decompose_root(
    root: &Value,
    buf: &mut StanzaBuf<'_>,
    if_facts: &mut Vec<InterfaceFact>,
) -> Result<(), String> {
    let Some(map) = root.as_object() else {
        let f = json!({ "yang_path": "/", "config_format": buf.fmt });
        return buf.push("yang_subtree", "root", None, "/", root, f);
    };
    for (raw_key, val) in map {
        let (module, local) = split_mod(raw_key);
        let oc_or_unqualified = module.is_none_or(|m| m.starts_with("openconfig-"));
        match local {
            "interfaces" if oc_or_unqualified => decompose_interfaces(val, buf, if_facts)?,
            "network-instances" if oc_or_unqualified => decompose_net_instances(val, buf)?,
            "acl" if oc_or_unqualified => decompose_acl(val, buf)?,
            "system" if oc_or_unqualified => decompose_system(val, buf)?,
            _ => {
                let seg = if oc_or_unqualified {
                    local
                } else {
                    raw_key.as_str()
                };
                let yp = format!("/{seg}");
                let f = json!({ "yang_path": yp, "config_format": buf.fmt });
                buf.push("yang_subtree", seg, module, &yp, val, f)?;
            }
        }
    }
    Ok(())
}

/// Compute a deterministic sorted leaf-path diff between two JSON_IETF/JSON bodies
/// or `serviceradar.gnmi_config_snapshot.v1` envelopes.
pub fn diff_yang_json(from_body: &str, to_body: &str) -> Result<YangDiffResult, String> {
    let (mut fm, mut tm) = (BTreeMap::new(), BTreeMap::new());
    flatten_doc_exact_leaves(from_body, &mut fm)?;
    flatten_doc_exact_leaves(to_body, &mut tm)?;
    let paths: BTreeSet<&String> = fm.keys().chain(tm.keys()).collect();
    let (mut added_count, mut removed_count, mut changed_count) = (0, 0, 0);
    let mut entries = Vec::new();
    for path in paths {
        let (ct, old_v, new_v) = match (fm.get(path), tm.get(path)) {
            (None, Some(n)) => {
                added_count += 1;
                ("added", None, Some(n.to_serde_value()))
            }
            (Some(o), None) => {
                removed_count += 1;
                ("removed", Some(o.to_serde_value()), None)
            }
            (Some(o), Some(n)) => {
                if o == n {
                    continue;
                }
                changed_count += 1;
                (
                    "changed",
                    Some(o.to_serde_value()),
                    Some(n.to_serde_value()),
                )
            }
            (None, None) => continue,
        };
        entries.push(YangDiffEntry {
            path: path.clone(),
            change_type: ct.into(),
            old_value: old_v,
            new_value: new_v,
        });
    }
    Ok(YangDiffResult {
        added_count,
        removed_count,
        changed_count,
        entries,
    })
}

fn decompose_interfaces(
    val: &Value,
    buf: &mut StanzaBuf<'_>,
    if_facts: &mut Vec<InterfaceFact>,
) -> Result<(), String> {
    let Some(items) = arr_p(val, "/interface") else {
        return buf.fallback("interface", "interfaces", "openconfig-interfaces", val);
    };
    for (idx, item) in items.iter().enumerate() {
        let fb = idx.to_string();
        let name = str_p(item, "/name").unwrap_or(&fb);
        let desc = str_p(item, "/config/description")
            .or_else(|| str_p(item, "/state/description"))
            .map(str::to_string);
        let enabled = val_either(item, "/config/enabled", "/state/enabled")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        let mtu = val_either(item, "/config/mtu", "/state/mtu").and_then(Value::as_u64);
        let vrf = str_p(item, "/config/vrf").map(str::to_string);
        let (mut v4, mut v6, mut vlan) = (None, None, None);
        for sub in arr_p(item, "/subinterfaces/subinterface")
            .into_iter()
            .flatten()
        {
            v4 = v4.or_else(|| ip_prefix_at(sub, "ipv4", true));
            v6 = v6.or_else(|| ip_prefix_at(sub, "ipv6", false));
            vlan = vlan.or_else(|| {
                i32_p(sub, "/vlan/match/single-tagged/config/vlan-id")
                    .or_else(|| i32_p(sub, "/vlan/config/vlan-id"))
            });
        }
        vlan = vlan.or_else(|| i32_p(item, "/ethernet/switched-vlan/config/access-vlan"));
        let yp = format!("/interfaces/interface[name={}]", escape_key_value(name));
        if_facts.push(InterfaceFact {
            if_name: name.into(),
            ipv4_prefix: v4.clone(),
            ipv6_prefix: v6.clone(),
            vlan,
            description: desc.clone(),
            shutdown: !enabled,
            vrf: vrf.clone(),
        });
        let f = json!({
            "if_name": name, "description": desc, "enabled": enabled, "shutdown": !enabled,
            "mtu": mtu, "ipv4_prefix": v4, "ipv6_prefix": v6, "vlan": vlan, "vrf": vrf, "yang_path": yp,
        });
        buf.push(
            "interface",
            name,
            Some("openconfig-interfaces"),
            &yp,
            item,
            f,
        )?;
    }
    Ok(())
}

fn ip_prefix_at(sub: &Value, family: &str, is_v4: bool) -> Option<String> {
    for e in arr_p(sub, &format!("/{family}/addresses/address"))? {
        let ip = str_p(e, "/config/ip").or_else(|| str_p(e, "/ip"))?;
        let len = resolve_yang_path(e, "/config/prefix-length").and_then(Value::as_u64)?;
        let raw = format!("{ip}/{len}");
        let parsed = if is_v4 {
            parse_ipv4_prefix(&raw)
        } else {
            parse_ipv6_prefix(&raw)
        };
        if parsed.is_some() {
            return parsed;
        }
    }
    None
}

fn decompose_net_instances(val: &Value, buf: &mut StanzaBuf<'_>) -> Result<(), String> {
    let Some(items) = arr_p(val, "/network-instance") else {
        return buf.fallback(
            "network_instance",
            "network-instances",
            "openconfig-network-instance",
            val,
        );
    };
    for (idx, ni) in items.iter().enumerate() {
        let fb = idx.to_string();
        let name = str_p(ni, "/name").unwrap_or(&fb);
        let esc_ni = escape_key_value(name);
        let ni_p = format!("/network-instances/network-instance[name={esc_ni}]");
        let nf = json!({ "name": name, "type": str_p(ni, "/config/type"), "router_id": str_p(ni, "/config/router-id"), "yang_path": ni_p });
        buf.push(
            "network_instance",
            name,
            Some("openconfig-network-instance"),
            &ni_p,
            ni,
            nf,
        )?;
        for proto in arr_p(ni, "/protocols/protocol").into_iter().flatten() {
            let Some(bgp) = resolve_yang_path(proto, "/bgp") else {
                continue;
            };
            let ident = str_p(proto, "/identifier")
                .map(|s| split_mod(s).1)
                .unwrap_or("BGP");
            let pname = str_p(proto, "/name").unwrap_or("BGP");
            let asn = resolve_yang_path(bgp, "/global/config/as").and_then(Value::as_u64);
            let ncount = arr_p(bgp, "/neighbors/neighbor").map_or(0, Vec::len);
            let key = asn.map_or_else(|| format!("{ident}:{pname}"), |a| a.to_string());
            let bp = format!(
                "{ni_p}/protocols/protocol[identifier={}][name={}]/bgp",
                escape_key_value(ident),
                escape_key_value(pname)
            );
            let bf = json!({ "local_asn": asn, "router_id": str_p(bgp, "/global/config/router-id"), "neighbor_count": ncount, "network_instance": name, "identifier": ident, "protocol_name": pname, "yang_path": bp });
            buf.push(
                "router_bgp",
                &key,
                Some(&format!("network-instance[name={esc_ni}]")),
                &bp,
                bgp,
                bf,
            )?;
        }
    }
    Ok(())
}

fn decompose_acl(val: &Value, buf: &mut StanzaBuf<'_>) -> Result<(), String> {
    let Some(sets) = arr_p(val, "/acl-sets/acl-set") else {
        return buf.fallback("acl", "acl", "openconfig-acl", val);
    };
    for (idx, set) in sets.iter().enumerate() {
        let fb = idx.to_string();
        let name = str_p(set, "/name").unwrap_or(&fb);
        let esc_name = escape_key_value(name);
        let atype = str_p(set, "/type");
        let count = arr_p(set, "/acl-entries/acl-entry").map_or(0, Vec::len);
        let (key, yp) = match atype {
            Some(t) => (
                format!("{name}:{t}"),
                format!(
                    "/acl/acl-sets/acl-set[name={esc_name}][type={}]",
                    escape_key_value(t)
                ),
            ),
            None => (
                name.into(),
                format!("/acl/acl-sets/acl-set[name={esc_name}]"),
            ),
        };
        buf.push(
            "acl",
            &key,
            Some("openconfig-acl"),
            &yp,
            set,
            json!({ "name": name, "type": atype, "rule_count": count, "yang_path": yp }),
        )?;
    }
    Ok(())
}

fn decompose_system(val: &Value, buf: &mut StanzaBuf<'_>) -> Result<(), String> {
    let Some(obj) = val.as_object() else {
        return buf.fallback("system", "system", "openconfig-system", val);
    };
    for (raw_key, child) in obj {
        let local = split_mod(raw_key).1;
        let yp = format!("/system/{local}");
        let mut f = json!({ "yang_path": yp });
        if local == "config"
            && let Some(h) = str_p(child, "/hostname")
        {
            f["hostname"] = Value::String(h.into());
        }
        buf.push("system", local, Some("openconfig-system"), &yp, child, f)?;
    }
    Ok(())
}
