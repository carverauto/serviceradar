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

//! Zero-allocation-fast-path NUL (`0x00`) replacement matching
//! `ServiceRadar.EventWriter.FieldParser.replace_nul/1` (`\0` -> U+FFFD).

use std::borrow::Cow;

use serde_json::{Map, Value};

pub(crate) const UTF8_REPLACEMENT: &str = "\u{FFFD}";

/// Returns `Cow::Borrowed(s)` with zero allocation when `s` contains no NUL byte.
#[inline]
pub(crate) fn replace_nul_cow<'a>(s: &'a str) -> Cow<'a, str> {
    if !s.as_bytes().contains(&0) {
        Cow::Borrowed(s)
    } else {
        Cow::Owned(s.replace('\0', UTF8_REPLACEMENT))
    }
}

/// Option wrapper around [`replace_nul_cow`].
#[inline]
pub(crate) fn replace_nul_opt<'a>(s: Option<&'a str>) -> Option<Cow<'a, str>> {
    s.map(replace_nul_cow)
}

/// Replaces NUL bytes in `s` in-place; no-op when no NUL byte is present.
#[inline]
pub(crate) fn replace_nul_in_place(s: &mut String) {
    if s.as_bytes().contains(&0) {
        *s = s.replace('\0', UTF8_REPLACEMENT);
    }
}

/// Replaces NUL bytes in `s[start..]`; no-op when no NUL byte is present.
#[inline]
pub(crate) fn replace_nul_in_range(s: &mut String, start: usize) {
    if s.as_bytes()[start..].contains(&0) {
        let cleaned = s[start..].replace('\0', UTF8_REPLACEMENT);
        s.truncate(start);
        s.push_str(&cleaned);
    }
}

/// Recursively replaces NUL bytes in JSON string values and object keys,
/// rebuilding an object map only when at least one of its keys contains NUL.
pub(crate) fn replace_nul_in_value(value: &mut Value) {
    match value {
        Value::String(s) => replace_nul_in_place(s),
        Value::Array(items) => {
            for item in items {
                replace_nul_in_value(item);
            }
        }
        Value::Object(map) => {
            if map.keys().any(|k| k.as_bytes().contains(&0)) {
                let mut rebuilt = Map::with_capacity(map.len());
                for (key, mut val) in std::mem::take(map) {
                    replace_nul_in_value(&mut val);
                    let clean_key = if key.as_bytes().contains(&0) {
                        key.replace('\0', UTF8_REPLACEMENT)
                    } else {
                        key
                    };
                    rebuilt.insert(clean_key, val);
                }
                *map = rebuilt;
            } else {
                for val in map.values_mut() {
                    replace_nul_in_value(val);
                }
            }
        }
        _ => {}
    }
}

/// Fast byte scan detecting raw `0x00` or any `\u0000` substring in JSON text.
#[inline]
pub(crate) fn json_may_contain_nul(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    bytes.contains(&0) || bytes.windows(6).any(|w| w == b"\\u0000")
}

/// Replaces raw `0x00` bytes and JSON-escaped `\u0000` sequences with U+FFFD,
/// leaving literal `\\u0000` intact and borrowing `raw` with zero allocation
/// when clean.
#[inline]
pub(crate) fn replace_json_nul_cow<'a>(raw: &'a str) -> Cow<'a, str> {
    if !json_may_contain_nul(raw) {
        return Cow::Borrowed(raw);
    }
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(bytes.len());
    let mut start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            0 => {
                if i > start {
                    out.push_str(&raw[start..i]);
                }
                out.push_str(UTF8_REPLACEMENT);
                i += 1;
                start = i;
            }
            b'\\' => {
                if bytes[i..].starts_with(b"\\u0000") {
                    if i > start {
                        out.push_str(&raw[start..i]);
                    }
                    out.push_str(UTF8_REPLACEMENT);
                    i += 6;
                    start = i;
                } else if i + 1 < bytes.len() {
                    i += 2;
                } else {
                    i += 1;
                }
            }
            _ => i += 1,
        }
    }
    if start < bytes.len() {
        out.push_str(&raw[start..]);
    }
    Cow::Owned(out)
}
