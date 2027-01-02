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

//! OpenConfig/YANG path parsing, escaping, RFC 7951 module-prefix matching,
//! snapshot-envelope lookup, and keyed-list leaf flattening helpers shared by
//! `yang` and `compliance`.

use serde_json::{Map, Value};
use std::collections::BTreeSet;

const IDENTITYREF_KEYS: [&str; 5] = ["identifier", "type", "protocol", "afi-safi-name", "address-family"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PathSegment {
    pub name: String,
    pub keys: Vec<(String, String)>,
}

/// Escape a YANG/gNMI path selector key value consistently across stanzas and diffs.
#[must_use]
pub(crate) fn escape_key_value(v: &str) -> String {
    let mut out = String::with_capacity(v.len());
    for ch in v.chars() {
        if matches!(ch, '\\' | ']' | '[' | '/' | '=') {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

/// Strictly parse an OpenConfig/YANG path, rejecting malformed selectors,
/// control characters, trailing slashes, empty segments, and duplicate keys.
pub(crate) fn parse_yang_path(path: &str) -> Result<Vec<PathSegment>, String> {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return Err("yang path must not be empty".into());
    }
    if trimmed.chars().any(|c| matches!(c, '\0' | '\r' | '\n')) {
        return Err("yang path must not contain control characters".into());
    }
    if !trimmed.starts_with('/') {
        return Err(format!("yang path '{trimmed}' must start with '/'"));
    }
    if trimmed == "/" {
        return Ok(Vec::new());
    }
    if trimmed.ends_with('/') {
        return Err(format!("yang path '{trimmed}' must not end with '/'"));
    }
    let body = &trimmed[1..];
    let raw_segs = split_segments_strict(body)?;
    let mut out = Vec::with_capacity(raw_segs.len());
    for seg in raw_segs {
        out.push(parse_segment_strict(seg)?);
    }
    Ok(out)
}

pub(crate) fn format_segments(segs: &[PathSegment]) -> String {
    if segs.is_empty() {
        return "/".into();
    }
    let mut out = String::new();
    for seg in segs {
        out.push('/');
        out.push_str(&seg.name);
        let mut keys = seg.keys.clone();
        keys.sort_by(|a, b| a.0.cmp(&b.0));
        for (k, v) in keys {
            out.push('[');
            out.push_str(&k);
            out.push('=');
            out.push_str(&escape_key_value(&v));
            out.push(']');
        }
    }
    out
}

pub(crate) fn join_yang_paths(prefix: &str, rel: &str) -> Result<String, String> {
    let p_segs = if prefix.trim().is_empty() || prefix.trim() == "/" {
        Vec::new()
    } else {
        parse_yang_path(prefix.trim())?
    };
    let r_segs = if rel.trim().is_empty() || rel.trim() == "/" {
        Vec::new()
    } else {
        parse_yang_path(rel.trim())?
    };
    let mut combined = p_segs;
    combined.extend(r_segs);
    Ok(format_segments(&combined))
}

/// Resolve an OpenConfig/YANG path such as `/interfaces/interface[name=Ethernet1]/config/mtu`.
/// Optional RFC 7951 module prefixes match unambiguous field names and identityref keys only.
#[must_use]
pub fn resolve_yang_path<'a>(root: &'a Value, path: &str) -> Option<&'a Value> {
    let segs = parse_yang_path(path).ok()?;
    resolve_segments(root, &segs)
}

pub(crate) fn resolve_segments<'a>(root: &'a Value, segs: &[PathSegment]) -> Option<&'a Value> {
    let mut cur = root;
    for seg in segs {
        cur = lookup_field(cur.as_object()?, &seg.name)?;
        if !seg.keys.is_empty() {
            cur = cur.as_array()?.iter().find(|it| {
                it.as_object().is_some_and(|o| {
                    seg.keys.iter().all(|(k, w)| {
                        lookup_field(o, k)
                            .and_then(key_str)
                            .is_some_and(|g| key_value_matches(k, &g, w))
                    })
                })
            })?;
        }
    }
    Some(cur)
}

pub(crate) fn key_value_matches(key_name: &str, got: &str, want: &str) -> bool {
    if got == want {
        return true;
    }
    let local_key = split_mod(key_name).1;
    if !IDENTITYREF_KEYS.contains(&local_key) {
        return false;
    }
    let (gm, gl) = split_mod(got);
    let (wm, wl) = split_mod(want);
    gl == wl && (gm.is_none() || wm.is_none() || gm == wm)
}

pub(crate) fn is_yang_module_prefix(prefix: &str) -> bool {
    let mut chars = prefix.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
}

pub(crate) fn split_mod(name: &str) -> (Option<&str>, &str) {
    match name.split_once(':') {
        Some((m, l)) if is_yang_module_prefix(m) && !l.is_empty() && !l.contains(':') => {
            (Some(m), l)
        }
        _ => (None, name),
    }
}

pub(crate) fn val_either<'a>(v: &'a Value, a: &str, b: &str) -> Option<&'a Value> {
    resolve_yang_path(v, a).or_else(|| resolve_yang_path(v, b))
}

pub(crate) fn i32_p(v: &Value, path: &str) -> Option<i32> {
    resolve_yang_path(v, path)
        .and_then(Value::as_i64)
        .and_then(|n| i32::try_from(n).ok())
}

pub(crate) fn arr_p<'a>(v: &'a Value, path: &str) -> Option<&'a Vec<Value>> {
    resolve_yang_path(v, path).and_then(Value::as_array)
}

pub(crate) fn str_p<'a>(v: &'a Value, path: &str) -> Option<&'a str> {
    resolve_yang_path(v, path).and_then(Value::as_str)
}

fn lookup_field<'a>(map: &'a Map<String, Value>, name: &str) -> Option<&'a Value> {
    if let Some(exact) = map.get(name) {
        return Some(exact);
    }
    let (wanted_mod, target) = split_mod(name);
    if wanted_mod.is_some() {
        return map.get(target);
    }
    let mut matches = map.iter().filter(|(k, _)| split_mod(k).1 == target);
    let first = matches.next()?;
    if matches.next().is_some() {
        return None;
    }
    Some(first.1)
}

fn key_str(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}

fn split_segments_strict(body: &str) -> Result<Vec<&str>, String> {
    let (mut out, mut start, mut br, mut esc) = (Vec::new(), 0, false, false);
    for (i, ch) in body.char_indices() {
        if esc {
            esc = false;
            continue;
        }
        if br && ch == '\\' {
            esc = true;
            continue;
        }
        if ch == '[' {
            if br {
                return Err(format!("nested '[' in yang path '/{body}'"));
            }
            br = true;
        } else if ch == ']' {
            if !br {
                return Err(format!("unmatched ']' in yang path '/{body}'"));
            }
            br = false;
        } else if ch == '/' && !br {
            if i == start {
                return Err(format!("empty segment in yang path '/{body}'"));
            }
            out.push(&body[start..i]);
            start = i + 1;
        }
    }
    if esc {
        return Err(format!("trailing escape in yang path '/{body}'"));
    }
    if br {
        return Err(format!("unclosed '[' in yang path '/{body}'"));
    }
    if start >= body.len() {
        return Err(format!("empty trailing segment in yang path '/{body}'"));
    }
    out.push(&body[start..]);
    Ok(out)
}

fn parse_segment_strict(seg: &str) -> Result<PathSegment, String> {
    let Some(br) = seg.find('[') else {
        validate_elem_name(seg)?;
        return Ok(PathSegment {
            name: seg.into(),
            keys: Vec::new(),
        });
    };
    let name = &seg[..br];
    validate_elem_name(name)?;
    let mut rest = &seg[br..];
    let mut keys = Vec::new();
    let mut seen = BTreeSet::new();
    while let Some(tail) = rest.strip_prefix('[') {
        let mut esc = false;
        let close = tail
            .char_indices()
            .find_map(|(i, c)| {
                if esc {
                    esc = false;
                    return None;
                }
                if c == '\\' {
                    esc = true;
                    return None;
                }
                (c == ']').then_some(i)
            })
            .ok_or_else(|| format!("unclosed '[' in segment '{seg}'"))?;
        let inner = &tail[..close];
        let (k, raw_v) = inner
            .split_once('=')
            .ok_or_else(|| format!("missing '=' in selector '{seg}'"))?;
        let key_name = k.trim();
        validate_key_name(key_name)?;
        if !seen.insert(key_name.to_string()) {
            return Err(format!("duplicate key '{key_name}' in segment '{seg}'"));
        }
        keys.push((key_name.to_string(), unescape_key_value(raw_v)?));
        rest = &tail[close + 1..];
    }
    if !rest.is_empty() {
        return Err(format!("unexpected trailing syntax '{rest}' in '{seg}'"));
    }
    Ok(PathSegment {
        name: name.into(),
        keys,
    })
}

fn validate_elem_name(name: &str) -> Result<(), String> {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return Err("empty yang path element name".into());
    };
    let valid = (first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | ':' | '-'));
    if valid {
        Ok(())
    } else {
        Err(format!("invalid yang path element name '{name}'"))
    }
}

fn validate_key_name(name: &str) -> Result<(), String> {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return Err("empty yang path key name".into());
    };
    let valid = (first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-'));
    if valid {
        Ok(())
    } else {
        Err(format!("invalid yang path key name '{name}'"))
    }
}

fn unescape_key_value(raw: &str) -> Result<String, String> {
    let mut out = String::with_capacity(raw.len());
    let mut chars = raw.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            let next = chars
                .next()
                .ok_or_else(|| "trailing escape in selector value".to_string())?;
            out.push(next);
        } else {
            out.push(c);
        }
    }
    Ok(out)
}
