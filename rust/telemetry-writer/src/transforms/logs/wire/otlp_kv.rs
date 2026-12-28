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

//! Zero-copy OTLP `KeyValue` and `AnyValue` decoders and encoders.

use std::fmt::Write as _;

use crate::transforms::ids::encode_hex_lower;

use super::otlp_maps::{
    visit_map, write_kv_fields_mode, write_sorted_kv_slices_json, write_sorted_kvs_canonical,
};
use super::{
    StackStr, WIRE_FIXED64, WIRE_LEN_DELIM, WIRE_VARINT, WireError, WireReader, push_base64_bytes,
    push_base64_str, push_canonical_str, push_json_str,
};

/// Reads an OTLP `KeyValue` message into `(key, Option<any_value_bytes>)`.
#[inline]
pub(crate) fn read_otlp_kv(bytes: &[u8]) -> Result<(&str, Option<&[u8]>), WireError> {
    let mut r = WireReader::new(bytes);
    let mut key = "";
    let mut val: Option<&[u8]> = None;
    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (1, WIRE_LEN_DELIM) => key = r.read_str()?,
            (2, WIRE_LEN_DELIM) => val = Some(r.read_len_delimited()?),
            _ => r.skip(wt)?,
        }
    }
    Ok((key, val))
}

#[derive(Clone, Copy)]
pub(crate) enum AnyValueField<'a> {
    Str(&'a str),
    Bool(bool),
    Int(i64),
    Double(f64),
    Array(&'a [u8]),
    KvList(&'a [u8]),
    Bytes(&'a [u8]),
}

/// Decodes the effective `AnyValue` oneof member: when the field appears
/// more than once on the wire, the last occurrence wins (protobuf semantics).
pub(crate) fn last_any_value(bytes: &[u8]) -> Result<Option<AnyValueField<'_>>, WireError> {
    let mut r = WireReader::new(bytes);
    let mut last = None;
    while let Some((tag, wt)) = r.next_tag()? {
        last = match (tag, wt) {
            (1, WIRE_LEN_DELIM) => Some(AnyValueField::Str(r.read_str()?)),
            (2, WIRE_VARINT) => Some(AnyValueField::Bool(r.read_varint()? != 0)),
            (3, WIRE_VARINT) => Some(AnyValueField::Int(r.read_varint()? as i64)),
            (4, WIRE_FIXED64) => Some(AnyValueField::Double(r.read_f64()?)),
            (5, WIRE_LEN_DELIM) => Some(AnyValueField::Array(r.read_len_delimited()?)),
            (6, WIRE_LEN_DELIM) => Some(AnyValueField::KvList(r.read_len_delimited()?)),
            (7, WIRE_LEN_DELIM) => Some(AnyValueField::Bytes(r.read_len_delimited()?)),
            _ => {
                r.skip(wt)?;
                last
            }
        };
    }
    Ok(last)
}

/// Extracts a string value directly from an OTLP `AnyValue` without allocating.
#[inline]
pub(crate) fn any_value_as_str(bytes: &[u8]) -> Option<&str> {
    match last_any_value(bytes) {
        Ok(Some(AnyValueField::Str(s))) => Some(s),
        _ => None,
    }
}

/// Appends an `AnyValue` as a log body string to `dst`.
/// Returns `true` if a non-null body was written.
pub(crate) fn write_any_value_body(bytes: &[u8], dst: &mut String) -> Result<bool, WireError> {
    let Some(field) = last_any_value(bytes)? else {
        return Ok(false);
    };
    write_body_field(field, dst, DisplayMode::Ordinary)?;
    Ok(true)
}

pub(super) fn write_body_field(
    field: AnyValueField<'_>,
    dst: &mut String,
    mode: DisplayMode,
) -> Result<(), WireError> {
    // Ordinary log bodies have historically counted depth from the first
    // child. Collector envelopes count the root value, like their attributes.
    let depth = u8::from(mode == DisplayMode::Collector);
    match field {
        AnyValueField::Str(s) => dst.push_str(s),
        AnyValueField::Bool(b) => dst.push_str(if b { "true" } else { "false" }),
        AnyValueField::Int(v) => {
            let _ = write!(dst, "{v}");
        }
        AnyValueField::Double(f) => push_json_f64(dst, f, mode),
        AnyValueField::Array(arr) => write_otlp_array_json(arr, dst, depth, mode)?,
        AnyValueField::KvList(kvl) => write_otlp_kvlist_json(kvl, dst, mode, depth)?,
        AnyValueField::Bytes(raw) => push_base64_str(dst, raw),
    }
    Ok(())
}

#[inline]
fn push_json_f64(dst: &mut String, f: f64, mode: DisplayMode) {
    if !f.is_finite() {
        dst.push_str("null");
    } else if mode == DisplayMode::Collector {
        struct Ascii<'a>(&'a mut String);
        impl std::io::Write for Ascii<'_> {
            fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
                self.0
                    .push_str(std::str::from_utf8(bytes).map_err(std::io::Error::other)?);
                Ok(bytes.len())
            }

            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        let _ = serde_json::to_writer(Ascii(dst), &f);
    } else {
        let _ = write!(dst, "{f}");
    }
}

/// Collector reports share their input depth limit with Go and Core. Other
/// OTLP rows retain the existing truncation and canonical hashing rules.
#[derive(Clone, Copy, Eq, PartialEq)]
pub(super) enum DisplayMode {
    Ordinary,
    Sorted,
    Collector,
}

pub(super) fn write_any_value_json(
    bytes: &[u8],
    dst: &mut String,
    depth: u8,
    mode: DisplayMode,
) -> Result<(), WireError> {
    let mut noop = |_, _, _, _| {};
    write_field_json(bytes, dst, depth, mode, None, &mut noop).map(drop)
}

/// Return the same borrowed oneof that supplied the storage projection.
pub(super) fn write_field_json<'a, F>(
    bytes: &'a [u8],
    dst: &mut String,
    depth: u8,
    mode: DisplayMode,
    parent: Option<&'a str>,
    visit: &mut F,
) -> Result<Option<AnyValueField<'a>>, WireError>
where
    F: FnMut(Option<&'a str>, &'a str, Option<AnyValueField<'a>>, std::ops::Range<usize>),
{
    if mode == DisplayMode::Collector {
        if depth >= 32 {
            return Err(WireError::new("collector nesting limit exceeded"));
        }
    } else if depth >= 16 {
        dst.push_str("null");
        return Ok(None);
    }
    let field = last_any_value(bytes)?;
    match field {
        None => dst.push_str("null"),
        Some(AnyValueField::Str(s)) => push_json_str(dst, s),
        Some(AnyValueField::Bool(b)) => dst.push_str(if b { "true" } else { "false" }),
        Some(AnyValueField::Int(v)) => {
            let _ = write!(dst, "{v}");
        }
        Some(AnyValueField::Double(f)) => push_json_f64(dst, f, mode),
        Some(AnyValueField::Array(arr)) => write_otlp_array_json(arr, dst, depth + 1, mode)?,
        Some(AnyValueField::KvList(kvl)) => {
            if parent.is_some() && mode != DisplayMode::Sorted {
                visit_map(kvl, 1, (None, None), dst, depth + 1, mode, (parent, visit))?;
            } else {
                write_otlp_kvlist_json(kvl, dst, mode, depth + 1)?;
            }
        }
        Some(AnyValueField::Bytes(raw)) => {
            dst.push('"');
            push_base64_str(dst, raw);
            dst.push('"');
        }
    }
    Ok(field)
}

/// Writes an OTLP `AnyValue` in `OtlpAttributes.canonical_bytes/1` v2 format.
pub(crate) fn write_any_value_canonical(
    bytes: &[u8],
    dst: &mut Vec<u8>,
    depth: u8,
) -> Result<(), WireError> {
    if depth >= 16 {
        dst.extend_from_slice(b"null");
        return Ok(());
    }
    match last_any_value(bytes)? {
        None => dst.extend_from_slice(b"null"),
        Some(AnyValueField::Str(s)) => push_canonical_str(dst, s),
        Some(AnyValueField::Bool(b)) => {
            dst.extend_from_slice(if b { b"true" } else { b"false" });
        }
        Some(AnyValueField::Int(v)) => {
            let mut tmp = StackStr::<24>::new();
            let _ = tmp.push_i64(v);
            dst.extend_from_slice(tmp.as_bytes());
        }
        Some(AnyValueField::Double(f)) => {
            let mut hex = [0u8; 16];
            encode_hex_lower(&f.to_bits().to_be_bytes(), &mut hex);
            dst.push(b'f');
            dst.extend_from_slice(&hex);
        }
        Some(AnyValueField::Array(arr)) => write_otlp_array_canonical(arr, dst, depth + 1)?,
        Some(AnyValueField::KvList(kvl)) => {
            let mut kr = WireReader::new(kvl);
            write_sorted_kvs_canonical(&mut kr, dst, depth + 1)?;
        }
        Some(AnyValueField::Bytes(raw)) => {
            dst.push(b'b');
            push_base64_bytes(dst, raw);
        }
    }
    Ok(())
}

fn write_otlp_array_json(
    bytes: &[u8],
    dst: &mut String,
    depth: u8,
    mode: DisplayMode,
) -> Result<(), WireError> {
    dst.push('[');
    let mut r = WireReader::new(bytes);
    let mut first = true;
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == 1 && wt == WIRE_LEN_DELIM {
            if !first {
                dst.push(',');
            }
            first = false;
            write_any_value_json(r.read_len_delimited()?, dst, depth, mode)?;
        } else {
            r.skip(wt)?;
        }
    }
    dst.push(']');
    Ok(())
}

fn write_otlp_array_canonical(bytes: &[u8], dst: &mut Vec<u8>, depth: u8) -> Result<(), WireError> {
    dst.push(b'[');
    let mut r = WireReader::new(bytes);
    let mut first = true;
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == 1 && wt == WIRE_LEN_DELIM {
            if !first {
                dst.push(b',');
            }
            first = false;
            write_any_value_canonical(r.read_len_delimited()?, dst, depth)?;
        } else {
            r.skip(wt)?;
        }
    }
    dst.push(b']');
    Ok(())
}

fn write_otlp_kvlist_json(
    bytes: &[u8],
    dst: &mut String,
    mode: DisplayMode,
    depth: u8,
) -> Result<(), WireError> {
    if mode == DisplayMode::Sorted {
        write_sorted_kv_slices_json(bytes, 1, dst, depth)
    } else {
        write_kv_fields_mode(bytes, 1, None, None, dst, depth, mode).map(drop)
    }
}
