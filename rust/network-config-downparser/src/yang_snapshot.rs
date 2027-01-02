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

//! Path-aware `serviceradar.gnmi_config_snapshot.v1` envelope handling shared by
//! canonicalization, decomposition, semantic diff, and compliance evaluation.

use crate::exact_json::{ExactJson, flatten_exact_leaves, parse_exact_json};
use crate::yang::canonicalize_json_value;
use crate::yang_path::{
    PathSegment, join_yang_paths, key_value_matches, parse_yang_path, resolve_segments, split_mod,
};
pub(crate) use crate::yang_reconstruct::{
    insert_list_item, insert_reconstructed, json_key_str, merge_json_values,
};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;

pub(crate) const SNAPSHOT_SCHEMA: &str = "serviceradar.gnmi_config_snapshot.v1";

pub(crate) struct SnapshotUpdate {
    pub origin: String,
    pub resolved_path: String,
    pub raw_val: String,
    pub value: Value,
}

pub(crate) enum PathLookup {
    Found(Value),
    Absent,
    Ambiguous(String),
}

#[must_use]
pub(crate) fn is_snapshot_envelope(val: &Value) -> bool {
    val.as_object().is_some_and(|o| {
        o.get("schema").and_then(Value::as_str) == Some(SNAPSHOT_SCHEMA)
            && o.get("updates").and_then(Value::as_array).is_some()
    })
}

pub(crate) type RequestedPaths = Vec<(String, String)>;
type ListItemContribution<'a> = (Vec<(String, String)>, Vec<PathSegment>, &'a Value);

pub(crate) fn extract_snapshot_updates(
    root: &Value,
) -> Result<(RequestedPaths, Vec<SnapshotUpdate>), String> {
    let mut req_paths: Vec<(String, String)> = root
        .get("requested_paths")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|item| {
                    let origin = item
                        .get("origin")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let path = item.get("path").and_then(Value::as_str)?;
                    let canonical = join_yang_paths("", path).ok()?;
                    Some((origin, canonical))
                })
                .collect()
        })
        .unwrap_or_default();
    req_paths.sort();

    let raw_updates = root
        .get("updates")
        .and_then(Value::as_array)
        .ok_or_else(|| "snapshot envelope missing updates array".to_string())?;
    let parsed_req_paths: Vec<(String, Vec<PathSegment>)> = req_paths
        .iter()
        .filter_map(|(o, p)| parse_yang_path(p).ok().map(|segs| (o.clone(), segs)))
        .collect();
    let mut updates = Vec::with_capacity(raw_updates.len());
    for upd in raw_updates {
        let raw_origin = upd.get("origin").and_then(Value::as_str).unwrap_or("");
        let prefix = upd.get("prefix").and_then(Value::as_str).unwrap_or("");
        let rel = upd.get("path").and_then(Value::as_str).unwrap_or("/");
        let resolved_path = join_yang_paths(prefix, rel)?;
        let upd_segs = parse_yang_path(&resolved_path)?;
        let origin = resolve_update_origin(raw_origin, &upd_segs, &parsed_req_paths)?;
        let raw_val = upd
            .get("val_json_ietf")
            .or_else(|| upd.get("val_json"))
            .and_then(Value::as_str)
            .ok_or_else(|| format!("snapshot update at '{resolved_path}' missing JSON value"))?;
        let value: Value = parse_exact_json(raw_val)
            .map_err(|e| format!("invalid JSON in snapshot update '{resolved_path}': {e}"))?
            .to_serde_value();
        updates.push(SnapshotUpdate {
            origin,
            resolved_path,
            raw_val: raw_val.to_string(),
            value,
        });
    }
    Ok((req_paths, updates))
}

fn resolve_update_origin(
    raw_origin: &str,
    upd_segs: &[PathSegment],
    req_paths: &[(String, Vec<PathSegment>)],
) -> Result<String, String> {
    if !raw_origin.is_empty() {
        return Ok(raw_origin.to_string());
    }
    let mut matching: Vec<&str> = req_paths
        .iter()
        .filter(|(_, r_segs)| {
            (upd_segs.len() >= r_segs.len()
                && segments_prefix_match(r_segs, &upd_segs[..r_segs.len()]))
                || (r_segs.len() >= upd_segs.len()
                    && segments_prefix_match(upd_segs, &r_segs[..upd_segs.len()]))
        })
        .map(|(o, _)| o.as_str())
        .collect();
    matching.sort_unstable();
    matching.dedup();
    match matching.as_slice() {
        [single] => Ok((*single).to_string()),
        [] => {
            let mut all_origins: Vec<&str> = req_paths.iter().map(|(o, _)| o.as_str()).collect();
            all_origins.sort_unstable();
            all_origins.dedup();
            match all_origins.as_slice() {
                [single] => Ok((*single).to_string()),
                [] => Ok(String::new()),
                _ => Err("ambiguous omitted origin in snapshot".to_string()),
            }
        }
        _ => Err("ambiguous omitted origin in snapshot".to_string()),
    }
}

pub(crate) fn canonical_snapshot_str(root: &Value) -> Result<String, String> {
    let (req_paths, updates) = extract_snapshot_updates(root)?;
    let encoding = root
        .get("encoding")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_ascii_uppercase();
    let mut tuples: Vec<(String, String, String)> = Vec::with_capacity(updates.len());
    for u in &updates {
        let exact = parse_exact_json(&u.raw_val)?;
        tuples.push((
            u.origin.clone(),
            u.resolved_path.clone(),
            exact.to_canonical_string(),
        ));
    }
    tuples.sort();
    let canonical = json!({
        "schema": SNAPSHOT_SCHEMA,
        "encoding": encoding,
        "requested_paths": req_paths,
        "updates": tuples,
    });
    serde_json::to_string(&canonical).map_err(|e| e.to_string())
}

pub(crate) fn format_origin_path(origin: &str, resolved_path: &str) -> String {
    if origin == "openconfig" {
        resolved_path.to_string()
    } else if origin.is_empty() {
        format!(":{resolved_path}")
    } else {
        format!("{origin}:{resolved_path}")
    }
}

pub(crate) fn flatten_doc_exact_leaves(
    raw_body: &str,
    out: &mut BTreeMap<String, ExactJson>,
) -> Result<(), String> {
    let doc: Value = parse_exact_json(raw_body)
        .map_err(|e| format!("invalid JSON: {e}"))?
        .to_serde_value();
    if is_snapshot_envelope(&doc) {
        let (_, mut updates) = extract_snapshot_updates(&doc)?;
        updates.sort_by(|a, b| {
            a.origin
                .cmp(&b.origin)
                .then(a.resolved_path.cmp(&b.resolved_path))
        });
        for upd in &updates {
            let base = format_origin_path(&upd.origin, &upd.resolved_path);
            let list_hint = parse_yang_path(&upd.resolved_path)
                .ok()
                .and_then(|segs| segs.last().map(|s| split_mod(&s.name).1.to_string()))
                .unwrap_or_default();
            let prefix = if base == "/" {
                ""
            } else if let Some(stripped) = base.strip_suffix('/') {
                stripped
            } else {
                &base
            };
            let exact_val = parse_exact_json(&upd.raw_val)?;
            flatten_exact_leaves(&exact_val, prefix, &list_hint, out)?;
        }
        return check_leaf_prefix_conflicts(out);
    }
    let exact_doc = parse_exact_json(raw_body)?;
    flatten_exact_leaves(&exact_doc, "", "", out)?;
    check_leaf_prefix_conflicts(out)
}

fn check_leaf_prefix_conflicts<T>(out: &BTreeMap<String, T>) -> Result<(), String> {
    let mut stack: Vec<&str> = Vec::new();
    for key in out.keys() {
        while let Some(&top) = stack.last() {
            if is_strict_path_prefix(top, key) {
                return Err(format!("conflicting container and leaf at '{top}'"));
            }
            if key.starts_with(top) {
                break;
            }
            stack.pop();
        }
        stack.push(key.as_str());
    }
    Ok(())
}

fn is_strict_path_prefix(prefix: &str, candidate: &str) -> bool {
    if prefix == "/" || prefix.ends_with(":/") {
        return candidate.len() > prefix.len() && candidate.starts_with(prefix);
    }
    candidate
        .strip_prefix(prefix)
        .is_some_and(|rest| rest.starts_with('/') || rest.starts_with('['))
}

pub(crate) fn split_optional_origin(path: &str) -> (Option<&str>, &str) {
    let trimmed = path.trim();
    if trimmed.starts_with(":/") {
        return (Some(""), &trimmed[1..]);
    }
    if let Some(idx) = trimmed.find(":/") {
        let origin = &trimmed[..idx];
        if !origin.is_empty()
            && origin
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return (Some(origin), &trimmed[idx + 1..]);
        }
    }
    (None, trimmed)
}

/// Resolve a YANG path against either a raw JSON_IETF document or a
/// `serviceradar.gnmi_config_snapshot.v1` envelope deterministically across origins.
#[must_use]
pub(crate) fn resolve_yang_path_in_doc(root: &Value, path: &str) -> PathLookup {
    let (req_origin, rel_path) = split_optional_origin(path);
    let Ok(target_segs) = parse_yang_path(rel_path) else {
        return PathLookup::Absent;
    };
    if is_snapshot_envelope(root) {
        return resolve_in_snapshot(root, req_origin, &target_segs, rel_path);
    }
    match resolve_segments(root, &target_segs) {
        Some(v) => PathLookup::Found(v.clone()),
        None => PathLookup::Absent,
    }
}

fn resolve_in_snapshot(
    root: &Value,
    req_origin: Option<&str>,
    target_segs: &[PathSegment],
    rel_path: &str,
) -> PathLookup {
    let Ok((req_paths, mut updates)) = extract_snapshot_updates(root) else {
        return PathLookup::Ambiguous("malformed snapshot envelope".into());
    };
    updates.sort_by(|a, b| {
        a.origin
            .cmp(&b.origin)
            .then(a.resolved_path.cmp(&b.resolved_path))
    });

    let mut by_origin: BTreeMap<String, Vec<&SnapshotUpdate>> = BTreeMap::new();
    for upd in &updates {
        if let Some(want) = req_origin
            && upd.origin != want
        {
            continue;
        }
        by_origin.entry(upd.origin.clone()).or_default().push(upd);
    }

    let mut found_values: Vec<(String, Value)> = Vec::new();
    for (origin, orig_updates) in &by_origin {
        match resolve_origin_updates(orig_updates, target_segs) {
            PathLookup::Found(v) => found_values.push((origin.clone(), v)),
            PathLookup::Absent => {}
            PathLookup::Ambiguous(msg) => return PathLookup::Ambiguous(msg),
        }
    }

    if found_values.is_empty() {
        return PathLookup::Absent;
    }
    let first_canon = canonicalize_json_value(&found_values[0].1);
    if found_values
        .iter()
        .skip(1)
        .any(|(_, v)| canonicalize_json_value(v) != first_canon)
    {
        return PathLookup::Ambiguous(format!(
            "ambiguous snapshot values for '{rel_path}' across multiple origins"
        ));
    }
    if req_origin.is_none() && found_values.len() == 1 {
        let found_origin = &found_values[0].0;
        let other_origin_covers = req_paths.iter().any(|(o, p)| {
            o != found_origin
                && parse_yang_path(p).ok().is_some_and(|s| {
                    target_segs.len() >= s.len()
                        && segments_prefix_match(&s, &target_segs[..s.len()])
                })
        });
        if other_origin_covers {
            return PathLookup::Ambiguous(format!(
                "ambiguous snapshot presence for '{rel_path}' across multiple origins"
            ));
        }
    }
    PathLookup::Found(found_values.remove(0).1)
}

fn resolve_origin_updates(updates: &[&SnapshotUpdate], target_segs: &[PathSegment]) -> PathLookup {
    let mut acc: Option<Value> = None;
    let mut descendants: Vec<(Vec<PathSegment>, &Value)> = Vec::new();
    let mut list_items: Vec<ListItemContribution<'_>> = Vec::new();
    let target_ends_unkeyed = target_segs.last().is_some_and(|s| s.keys.is_empty());

    for upd in updates {
        let Ok(upd_segs) = parse_yang_path(&upd.resolved_path) else {
            continue;
        };
        if let Some(val) = resolve_ancestor_update(&upd_segs, &upd.value, target_segs) {
            if let Some(prev) = &mut acc {
                if let Err(msg) = merge_json_values(prev, &val) {
                    return PathLookup::Ambiguous(msg);
                }
            } else {
                acc = Some(val);
            }
        } else if !target_segs.is_empty()
            && target_ends_unkeyed
            && upd_segs.len() >= target_segs.len()
            && segments_prefix_match(target_segs, &upd_segs[..target_segs.len()])
            && !upd_segs[target_segs.len() - 1].keys.is_empty()
        {
            list_items.push((
                upd_segs[target_segs.len() - 1].keys.clone(),
                upd_segs[target_segs.len()..].to_vec(),
                &upd.value,
            ));
        } else if upd_segs.len() > target_segs.len()
            && segments_prefix_match(target_segs, &upd_segs[..target_segs.len()])
        {
            descendants.push((upd_segs[target_segs.len()..].to_vec(), &upd.value));
        }
    }
    if !list_items.is_empty() {
        let arr_val = acc.get_or_insert_with(|| Value::Array(Vec::new()));
        let Some(arr) = arr_val.as_array_mut() else {
            return PathLookup::Ambiguous("conflicting list and object in snapshot".into());
        };
        for (keys, rel_segs, val) in list_items {
            if let Err(msg) = insert_list_item(arr, &keys, &rel_segs, val) {
                return PathLookup::Ambiguous(msg);
            }
        }
    }
    if !descendants.is_empty() {
        let obj_val = acc.get_or_insert_with(|| Value::Object(Map::new()));
        for (rel_segs, val) in descendants {
            if let Err(msg) = insert_reconstructed(obj_val, &rel_segs, val) {
                return PathLookup::Ambiguous(msg);
            }
        }
    }
    match acc {
        Some(v) => PathLookup::Found(v),
        None => PathLookup::Absent,
    }
}

fn resolve_ancestor_update(
    upd_segs: &[PathSegment],
    upd_val: &Value,
    target_segs: &[PathSegment],
) -> Option<Value> {
    if target_segs.len() < upd_segs.len() {
        return None;
    }
    if upd_segs.is_empty() {
        return resolve_segments(upd_val, target_segs).cloned();
    }
    let prefix_len = upd_segs.len() - 1;
    if !exact_segments_match(&upd_segs[..prefix_len], &target_segs[..prefix_len]) {
        return None;
    }
    let u_last = &upd_segs[prefix_len];
    let t_last = &target_segs[prefix_len];
    if !segment_name_matches(&u_last.name, &t_last.name) {
        return None;
    }
    let rem = &target_segs[upd_segs.len()..];
    if exact_keys_match(&u_last.keys, &t_last.keys) {
        if rem.is_empty() {
            Some(upd_val.clone())
        } else {
            resolve_segments(upd_val, rem).cloned()
        }
    } else if u_last.keys.is_empty() && !t_last.keys.is_empty() {
        let item = upd_val.as_array()?.iter().find(|entry| {
            entry.as_object().is_some_and(|o| {
                t_last.keys.iter().all(|(k, w)| {
                    o.get(k)
                        .and_then(json_key_str)
                        .is_some_and(|v| key_value_matches(k, &v, w))
                })
            })
        })?;
        if rem.is_empty() {
            Some(item.clone())
        } else {
            resolve_segments(item, rem).cloned()
        }
    } else {
        None
    }
}

fn exact_keys_match(a: &[(String, String)], b: &[(String, String)]) -> bool {
    a.len() == b.len()
        && a.iter().all(|(ka, va)| {
            b.iter()
                .any(|(kb, vb)| ka == kb && key_value_matches(ka, va, vb))
        })
}

fn exact_segments_match(a: &[PathSegment], b: &[PathSegment]) -> bool {
    a.len() == b.len()
        && a.iter().zip(b.iter()).all(|(sa, sb)| {
            segment_name_matches(&sa.name, &sb.name) && exact_keys_match(&sa.keys, &sb.keys)
        })
}

fn segments_prefix_match(a: &[PathSegment], b: &[PathSegment]) -> bool {
    a.len() == b.len()
        && a.iter().zip(b.iter()).all(|(sa, sb)| {
            segment_name_matches(&sa.name, &sb.name)
                && (sa.keys.is_empty() || exact_keys_match(&sa.keys, &sb.keys))
        })
}

fn segment_name_matches(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    let (ma, la) = split_mod(a);
    let (mb, lb) = split_mod(b);
    la == lb && (ma.is_none() || mb.is_none() || ma == mb)
}
