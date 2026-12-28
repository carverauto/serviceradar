// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Repeated OTLP `KeyValue` field serializers (unsorted JSON, sorted stable
//! JSON, and canonical v2 bytes) using stack storage up to [`MAX_STACK_KV`].

use super::otlp_kv::{
    AnyValueField, DisplayMode, read_otlp_kv, write_any_value_canonical, write_any_value_json,
    write_field_json,
};
use super::{
    MAX_STACK_KV, WIRE_LEN_DELIM, WireError, WireReader, push_canonical_str, push_json_str,
};

/// Writes repeated `KeyValue` entries at `field_num` inside `parent_bytes` as
/// a JSON object, optionally skipping keys starting with `skip_prefix` and
/// optionally injecting an extra `(key, str_value)` pair (e.g. `device_uid`).
pub(crate) fn write_kv_fields_json(
    parent_bytes: &[u8],
    field_num: u32,
    skip_prefix: Option<&str>,
    extra_str: Option<(&str, &str)>,
    dst: &mut String,
) -> Result<usize, WireError> {
    write_kv_fields_mode(
        parent_bytes,
        field_num,
        skip_prefix,
        extra_str,
        dst,
        0,
        DisplayMode::Ordinary,
    )
}

pub(crate) fn write_collector_fields_json(
    bytes: &[u8],
    dst: &mut String,
) -> Result<usize, WireError> {
    write_kv_fields_mode(bytes, 1, None, None, dst, 0, DisplayMode::Collector)
}

pub(super) fn write_kv_fields_mode(
    parent_bytes: &[u8],
    field_num: u32,
    skip_prefix: Option<&str>,
    extra_str: Option<(&str, &str)>,
    dst: &mut String,
    depth: u8,
    mode: DisplayMode,
) -> Result<usize, WireError> {
    let mut noop = |_, _, _, _| {};
    visit_map(
        parent_bytes,
        field_num,
        (skip_prefix, extra_str),
        dst,
        depth,
        mode,
        None,
        &mut noop,
    )
}

/// Visit strictly ordered collector fields during the raw_data write.
/// Spans index the output buffer, so nested columns need no copy.
pub(crate) fn project_collector_fields<'a>(
    bytes: &'a [u8],
    dst: &mut String,
    mut visit: impl FnMut(
        Option<&'a str>,
        &'a str,
        Option<AnyValueField<'a>>,
        std::ops::Range<usize>,
    ),
) -> Result<usize, WireError> {
    visit_map(
        bytes,
        1,
        (None, None),
        dst,
        0,
        DisplayMode::Collector,
        None,
        &mut visit,
    )
}

pub(super) fn visit_map<'a, F>(
    parent_bytes: &'a [u8],
    field_num: u32,
    (skip_prefix, extra_str): (Option<&str>, Option<(&str, &str)>),
    dst: &mut String,
    depth: u8,
    mode: DisplayMode,
    parent: Option<&'a str>,
    visit: &mut F,
) -> Result<usize, WireError>
where
    F: FnMut(Option<&'a str>, &'a str, Option<AnyValueField<'a>>, std::ops::Range<usize>),
{
    let mut r = WireReader::new(parent_bytes);
    let mut count = 0usize;
    let mut prev_key: Option<&str> = None;
    dst.push('{');
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == field_num && wt == WIRE_LEN_DELIM {
            let kv_bytes = r.read_len_delimited()?;
            let (k, v) = read_otlp_kv(kv_bytes)?;
            if mode == DisplayMode::Collector {
                if k.is_empty() || prev_key.is_some_and(|prev| k <= prev) {
                    return Err(WireError::new(
                        "duplicate, empty, or unsorted collector field",
                    ));
                }
                prev_key = Some(k);
            } else if k.is_empty() {
                continue;
            }
            if let Some(prefix) = skip_prefix
                && k.starts_with(prefix)
            {
                continue;
            }
            if let Some((ek, _)) = extra_str
                && k == ek
            {
                continue;
            }
            if count > 0 {
                dst.push(',');
            }
            push_json_str(dst, k);
            dst.push(':');
            let start = dst.len();
            let child_parent = (depth == 0 && mode == DisplayMode::Collector).then_some(k);
            let field = match v {
                Some(vb) => write_field_json(vb, dst, depth, mode, child_parent, visit)?,
                None => {
                    dst.push_str("null");
                    None
                }
            };
            visit(parent, k, field, start..dst.len());
            count += 1;
        } else {
            r.skip(wt)?;
        }
    }
    if let Some((ek, ev)) = extra_str
        && !ek.is_empty()
    {
        if count > 0 {
            dst.push(',');
        }
        push_json_str(dst, ek);
        dst.push(':');
        push_json_str(dst, ev);
        count += 1;
    }
    dst.push('}');
    Ok(count)
}

/// Writes repeated `KeyValue` entries at `field_num` inside `parent_bytes` as
/// sorted-key JSON (`OtlpAttributes.stable_json/1`). Uses stack storage up to
/// [`MAX_STACK_KV`] entries for zero-allocation steady-state execution.
pub(crate) fn write_sorted_kv_slices_json(
    parent_bytes: &[u8],
    field_num: u32,
    dst: &mut String,
    depth: u8,
) -> Result<(), WireError> {
    let mut stack = [("", None::<&[u8]>); MAX_STACK_KV];
    let mut len = 0usize;
    let mut overflow = false;
    let mut r = WireReader::new(parent_bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == field_num && wt == WIRE_LEN_DELIM {
            let (k, v) = read_otlp_kv(r.read_len_delimited()?)?;
            if k.is_empty() {
                continue;
            }
            // Deduplicate in-place (last wins, matching Elixir Map.put).
            let mut replaced = false;
            for slot in &mut stack[..len] {
                if slot.0 == k {
                    slot.1 = v;
                    replaced = true;
                    break;
                }
            }
            if !replaced {
                if len < MAX_STACK_KV {
                    stack[len] = (k, v);
                    len += 1;
                } else {
                    overflow = true;
                    break;
                }
            }
        } else {
            r.skip(wt)?;
        }
    }
    if !overflow {
        stack[..len].sort_unstable_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
        dst.push('{');
        for (i, &(k, v)) in stack[..len].iter().enumerate() {
            if i > 0 {
                dst.push(',');
            }
            push_json_str(dst, k);
            dst.push(':');
            match v {
                Some(vb) => write_any_value_json(vb, dst, depth, DisplayMode::Sorted)?,
                None => dst.push_str("null"),
            }
        }
        dst.push('}');
        return Ok(());
    }
    // Cold fallback for unusually large attribute maps (> 64 distinct keys).
    let mut map = std::collections::BTreeMap::<&str, Option<&[u8]>>::new();
    let mut r = WireReader::new(parent_bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == field_num && wt == WIRE_LEN_DELIM {
            let (k, v) = read_otlp_kv(r.read_len_delimited()?)?;
            if !k.is_empty() {
                map.insert(k, v);
            }
        } else {
            r.skip(wt)?;
        }
    }
    dst.push('{');
    for (i, (k, v)) in map.into_iter().enumerate() {
        if i > 0 {
            dst.push(',');
        }
        push_json_str(dst, k);
        dst.push(':');
        match v {
            Some(vb) => write_any_value_json(vb, dst, depth, DisplayMode::Sorted)?,
            None => dst.push_str("null"),
        }
    }
    dst.push('}');
    Ok(())
}

/// Writes repeated `KeyValue` entries at `field_num` inside `parent_bytes` in
/// `OtlpAttributes.canonical_bytes/1` v2 format into `dst` (zero alloc <= 64 keys).
pub(crate) fn write_sorted_kv_fields_canonical(
    parent_bytes: &[u8],
    field_num: u32,
    dst: &mut Vec<u8>,
) -> Result<(), WireError> {
    let mut stack = [("", None::<&[u8]>); MAX_STACK_KV];
    let mut len = 0usize;
    let mut overflow = false;
    let mut r = WireReader::new(parent_bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == field_num && wt == WIRE_LEN_DELIM {
            let (k, v) = read_otlp_kv(r.read_len_delimited()?)?;
            if k.is_empty() {
                continue;
            }
            let mut replaced = false;
            for slot in &mut stack[..len] {
                if slot.0 == k {
                    slot.1 = v;
                    replaced = true;
                    break;
                }
            }
            if !replaced {
                if len < MAX_STACK_KV {
                    stack[len] = (k, v);
                    len += 1;
                } else {
                    overflow = true;
                    break;
                }
            }
        } else {
            r.skip(wt)?;
        }
    }
    if !overflow {
        stack[..len].sort_unstable_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
        dst.push(b'{');
        for (i, &(k, v)) in stack[..len].iter().enumerate() {
            if i > 0 {
                dst.push(b',');
            }
            push_canonical_str(dst, k);
            dst.push(b':');
            match v {
                Some(vb) => write_any_value_canonical(vb, dst, 0)?,
                None => dst.extend_from_slice(b"null"),
            }
        }
        dst.push(b'}');
        return Ok(());
    }
    let mut map = std::collections::BTreeMap::<&str, Option<&[u8]>>::new();
    let mut r = WireReader::new(parent_bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == field_num && wt == WIRE_LEN_DELIM {
            let (k, v) = read_otlp_kv(r.read_len_delimited()?)?;
            if !k.is_empty() {
                map.insert(k, v);
            }
        } else {
            r.skip(wt)?;
        }
    }
    dst.push(b'{');
    for (i, (k, v)) in map.into_iter().enumerate() {
        if i > 0 {
            dst.push(b',');
        }
        push_canonical_str(dst, k);
        dst.push(b':');
        match v {
            Some(vb) => write_any_value_canonical(vb, dst, 0)?,
            None => dst.extend_from_slice(b"null"),
        }
    }
    dst.push(b'}');
    Ok(())
}

pub(super) fn write_sorted_kvs_canonical(
    r: &mut WireReader<'_>,
    dst: &mut Vec<u8>,
    depth: u8,
) -> Result<(), WireError> {
    let mut stack = [("", None::<&[u8]>); MAX_STACK_KV];
    let mut len = 0usize;
    let mut overflow = false;
    let start_slice = r.buf;
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == 1 && wt == WIRE_LEN_DELIM {
            let (k, v) = read_otlp_kv(r.read_len_delimited()?)?;
            if k.is_empty() {
                continue;
            }
            let mut replaced = false;
            for slot in &mut stack[..len] {
                if slot.0 == k {
                    slot.1 = v;
                    replaced = true;
                    break;
                }
            }
            if !replaced {
                if len < MAX_STACK_KV {
                    stack[len] = (k, v);
                    len += 1;
                } else {
                    overflow = true;
                    break;
                }
            }
        } else {
            r.skip(wt)?;
        }
    }
    if !overflow {
        stack[..len].sort_unstable_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
        dst.push(b'{');
        for (i, &(k, v)) in stack[..len].iter().enumerate() {
            if i > 0 {
                dst.push(b',');
            }
            push_canonical_str(dst, k);
            dst.push(b':');
            match v {
                Some(vb) => write_any_value_canonical(vb, dst, depth)?,
                None => dst.extend_from_slice(b"null"),
            }
        }
        dst.push(b'}');
        return Ok(());
    }
    let mut map = std::collections::BTreeMap::<&str, Option<&[u8]>>::new();
    let mut r2 = WireReader::new(start_slice);
    while let Some((tag, wt)) = r2.next_tag()? {
        if tag == 1 && wt == WIRE_LEN_DELIM {
            let (k, v) = read_otlp_kv(r2.read_len_delimited()?)?;
            if !k.is_empty() {
                map.insert(k, v);
            }
        } else {
            r2.skip(wt)?;
        }
    }
    dst.push(b'{');
    for (i, (k, v)) in map.into_iter().enumerate() {
        if i > 0 {
            dst.push(b',');
        }
        push_canonical_str(dst, k);
        dst.push(b':');
        match v {
            Some(vb) => write_any_value_canonical(vb, dst, depth)?,
            None => dst.extend_from_slice(b"null"),
        }
    }
    dst.push(b'}');
    Ok(())
}
