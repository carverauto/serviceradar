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

//! Conflict-aware YANG subtree reconstruction from descendant gNMI updates.

use crate::yang::canonicalize_json_value;
use crate::yang_path::{PathSegment, key_value_matches, split_mod};
use serde_json::{Map, Number, Value};

const NUMERIC_LIST_KEYS: &[&str] = &["index", "vlan-id", "sequence-id"];

pub(crate) fn json_key_str(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}

pub(crate) fn seed_key_value(key_name: &str, raw: &str) -> Value {
    let local = split_mod(key_name).1;
    if NUMERIC_LIST_KEYS.contains(&local)
        && (raw == "0" || (raw.starts_with(|c: char| c.is_ascii_digit() && c != '0') && raw.bytes().all(|b| b.is_ascii_digit())))
        && let Ok(n) = raw.parse::<u64>()
    {
        return Value::Number(Number::from(n));
    }
    Value::String(raw.to_string())
}

fn find_matching_obj_key(obj: &Map<String, Value>, name: &str) -> Option<String> {
    if obj.contains_key(name) {
        return Some(name.to_string());
    }
    let (want_mod, local) = split_mod(name);
    if want_mod.is_some() {
        return obj.contains_key(local).then(|| local.to_string());
    }
    let mut matches = obj.keys().filter(|k| split_mod(k).1 == local);
    let first = matches.next()?;
    if matches.next().is_some() {
        return None;
    }
    Some(first.clone())
}

fn reconcile_key_leaf(
    prev: &mut Value,
    key_name: &str,
    key_want: &str,
    incoming: &Value,
) -> Result<(), String> {
    let Some(got) = json_key_str(incoming) else {
        return Err("conflicting list key value in snapshot".to_string());
    };
    if !key_value_matches(key_name, &got, key_want) {
        return Err("conflicting list key value in snapshot".to_string());
    }
    if canonicalize_json_value(prev) == canonicalize_json_value(incoming) {
        return Ok(());
    }
    let seeded = seed_key_value(key_name, key_want);
    if canonicalize_json_value(prev) == canonicalize_json_value(&seeded) {
        *prev = incoming.clone();
        return Ok(());
    }
    Err("conflicting updates in snapshot".to_string())
}

pub(crate) fn merge_json_values(dst: &mut Value, src: &Value) -> Result<(), String> {
    match (dst, src) {
        (Value::Object(dmap), Value::Object(smap)) => {
            for (k, v) in smap {
                if let Some(existing_key) = find_matching_obj_key(dmap, k) {
                    if let Some(prev) = dmap.get_mut(&existing_key) {
                        merge_json_values(prev, v)?;
                    }
                } else {
                    dmap.insert(k.clone(), v.clone());
                }
            }
            Ok(())
        }
        (d, s) if canonicalize_json_value(d) == canonicalize_json_value(s) => Ok(()),
        _ => Err("conflicting updates in snapshot".to_string()),
    }
}

pub(crate) fn insert_list_item(
    arr: &mut Vec<Value>,
    keys: &[(String, String)],
    rel_segs: &[PathSegment],
    val: &Value,
) -> Result<(), String> {
    let existing_idx = arr.iter().position(|item| {
        item.as_object().is_some_and(|o| {
            keys.iter().all(|(k, w)| {
                find_matching_obj_key(o, k)
                    .and_then(|actual_k| o.get(&actual_k))
                    .and_then(json_key_str)
                    .is_some_and(|v| key_value_matches(k, &v, w))
            })
        })
    });
    let target_item = if let Some(idx) = existing_idx {
        &mut arr[idx]
    } else {
        let mut m = Map::new();
        for (k, w) in keys {
            m.insert(k.clone(), seed_key_value(k, w));
        }
        arr.push(Value::Object(m));
        arr.last_mut().expect("pushed")
    };
    if rel_segs.is_empty() {
        let Some(src) = val.as_object() else {
            return Err("conflicting list item value in snapshot".to_string());
        };
        let dst = target_item
            .as_object_mut()
            .ok_or_else(|| "conflicting list item in snapshot".to_string())?;
        for (k, v) in src {
            let selector = keys
                .iter()
                .find(|(kn, _)| split_mod(kn).1 == split_mod(k).1);
            if let Some(existing_key) = find_matching_obj_key(dst, k) {
                if let Some(prev) = dst.get_mut(&existing_key) {
                    if let Some((kn, kv)) = selector {
                        reconcile_key_leaf(prev, kn, kv, v)?;
                    } else {
                        merge_json_values(prev, v)?;
                    }
                }
            } else {
                dst.insert(k.clone(), v.clone());
            }
        }
        Ok(())
    } else if rel_segs.len() == 1
        && rel_segs[0].keys.is_empty()
        && let Some((kn, kv)) = keys
            .iter()
            .find(|(kn, _)| split_mod(kn).1 == split_mod(&rel_segs[0].name).1)
    {
        let dst = target_item
            .as_object_mut()
            .ok_or_else(|| "conflicting list item in snapshot".to_string())?;
        if let Some(existing_key) = find_matching_obj_key(dst, &rel_segs[0].name)
            && let Some(prev) = dst.get_mut(&existing_key)
        {
            reconcile_key_leaf(prev, kn, kv, val)
        } else {
            let Some(got) = json_key_str(val) else {
                return Err("conflicting list key value in snapshot".to_string());
            };
            if !key_value_matches(kn, &got, kv) {
                return Err("conflicting list key value in snapshot".to_string());
            }
            dst.insert(rel_segs[0].name.clone(), val.clone());
            Ok(())
        }
    } else {
        insert_reconstructed(target_item, rel_segs, val)
    }
}

pub(crate) fn insert_reconstructed(
    node: &mut Value,
    segs: &[PathSegment],
    val: &Value,
) -> Result<(), String> {
    let Some((first, rest)) = segs.split_first() else {
        return merge_json_values(node, val);
    };
    let obj = node
        .as_object_mut()
        .ok_or_else(|| "conflicting container and leaf in snapshot".to_string())?;
    let target_key = find_matching_obj_key(obj, &first.name).unwrap_or_else(|| first.name.clone());
    if first.keys.is_empty() {
        if rest.is_empty() {
            if let Some(existing) = obj.get_mut(&target_key) {
                merge_json_values(existing, val)
            } else {
                obj.insert(target_key, val.clone());
                Ok(())
            }
        } else {
            let entry = obj
                .entry(target_key)
                .or_insert_with(|| Value::Object(Map::new()));
            insert_reconstructed(entry, rest, val)
        }
    } else {
        let entry = obj
            .entry(target_key)
            .or_insert_with(|| Value::Array(Vec::new()));
        let arr = entry
            .as_array_mut()
            .ok_or_else(|| "conflicting list and object in snapshot".to_string())?;
        insert_list_item(arr, &first.keys, rest, val)
    }
}
