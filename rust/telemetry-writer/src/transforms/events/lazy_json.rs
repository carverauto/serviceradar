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

//! Typed guards for raw JSON fragments copied from event payloads into JSON
//! columns, plus MAC normalization shared by the event transforms.

use sonic_rs::{JsonValueTrait, LazyValue};

/// Returns `true` when `raw` (validated JSON) is a top-level JSON object.
#[inline]
pub(super) fn is_json_object(raw: &[u8]) -> bool {
    raw.iter()
        .find(|b| !b.is_ascii_whitespace())
        .is_some_and(|&b| b == b'{')
}

/// Mirrors Elixir `FieldParser.encode_jsonb/1 || default` for JSONB object and
/// array columns: objects and arrays pass through as validated raw JSON, a
/// string holding an encoded object/array is unwrapped, and every other value
/// (null, number, boolean, non-container string) falls back to `default`.
pub(super) fn json_container_or<'a>(v: Option<&'a LazyValue<'_>>, default: &'a str) -> &'a str {
    let Some(v) = v else {
        return default;
    };
    if v.is_object() || v.is_array() {
        return v.as_raw_str();
    }
    if let Some(s) = v.as_str()
        && let Ok(inner) = sonic_rs::from_str::<LazyValue<'_>>(s)
        && (inner.is_object() || inner.is_array())
    {
        return s;
    }
    default
}

/// Mirrors `PluginDeviceAttribution.normalize_mac/1`: strips `:`, `-` and `.`,
/// uppercases, and accepts exactly 12 hex digits.
pub(super) fn normalize_mac<'a>(raw: &str, out: &'a mut [u8; 12]) -> Option<&'a str> {
    let mut len = 0usize;
    for b in raw.trim().bytes() {
        if matches!(b, b':' | b'-' | b'.') {
            continue;
        }
        if !b.is_ascii_hexdigit() {
            return None;
        }
        *out.get_mut(len)? = b.to_ascii_uppercase();
        len += 1;
    }
    // Only ASCII hex digits were written.
    (len == 12).then(|| unsafe { std::str::from_utf8_unchecked(&out[..]) })
}

pub(super) fn optional_text<'de, D>(
    deserializer: D,
) -> Result<Option<std::borrow::Cow<'de, str>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    use serde::Deserialize;
    use std::borrow::Cow;

    #[derive(Deserialize)]
    #[serde(transparent)]
    struct Text<'a>(#[serde(borrow)] Cow<'a, str>);

    Option::<Text<'de>>::deserialize(deserializer).map(|text| text.map(|t| t.0))
}
