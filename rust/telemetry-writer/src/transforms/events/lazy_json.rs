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

use crate::transforms::logs::wire::push_json_str;

#[inline]
pub(super) fn lazy_non_empty_str<'a>(v: Option<&'a LazyValue<'_>>) -> Option<&'a str> {
    v.and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

#[inline]
pub(super) fn push_kv_str(out: &mut String, first: &mut bool, key: &str, val: &str) {
    if !*first {
        out.push(',');
    }
    *first = false;
    push_json_str(out, key);
    out.push(':');
    push_json_str(out, val);
}

/// Returns `true` when `raw` (validated JSON) is a top-level JSON object.
#[inline]
pub(super) fn is_json_object(raw: &[u8]) -> bool {
    raw.iter()
        .find(|b| !b.is_ascii_whitespace())
        .is_some_and(|&b| b == b'{')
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

pub(crate) fn optional_text<'de, D>(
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
