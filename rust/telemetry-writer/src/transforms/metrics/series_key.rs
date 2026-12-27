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

//! Metric resource scanning, volatile-tag filtering, `TimeseriesSeriesKey`
//! MD5 finalization, and merged tag JSON serialization (zero heap allocation).

use crate::transforms::ids::{Md5, encode_hex_lower};
use crate::transforms::logs::wire;

pub(super) const MAX_STACK_TAGS: usize = 128;

/// Fixed-capacity, insertion-ordered string map (last write wins per key)
/// mirroring Elixir `Map.merge/2` over `StringMapEntry` lists without heap use.
pub(super) struct TagSet<'a> {
    entries: [(&'a str, &'a str); MAX_STACK_TAGS],
    len: usize,
}

impl<'a> TagSet<'a> {
    pub(super) const fn new() -> Self {
        Self {
            entries: [("", ""); MAX_STACK_TAGS],
            len: 0,
        }
    }

    #[inline]
    pub(super) fn as_slice(&self) -> &[(&'a str, &'a str)] {
        &self.entries[..self.len]
    }

    /// Inserts or overrides `k`; returns `false` when a new key would exceed capacity.
    #[inline]
    pub(super) fn insert(&mut self, k: &'a str, v: &'a str) -> bool {
        if k.is_empty() {
            return true;
        }
        if let Some(slot) = self.entries[..self.len].iter_mut().find(|e| e.0 == k) {
            slot.1 = v;
            return true;
        }
        if self.len == MAX_STACK_TAGS {
            return false;
        }
        self.entries[self.len] = (k, v);
        self.len += 1;
        true
    }

    #[inline]
    pub(super) fn get(&self, name: &str) -> &'a str {
        self.as_slice()
            .iter()
            .find(|(k, _)| *k == name)
            .map_or("", |(_, v)| *v)
    }

    pub(super) fn add_default(&mut self, name: &'a str, value: &'a str) -> bool {
        value.is_empty()
            || self.as_slice().iter().any(|(k, _)| *k == name)
            || self.insert(name, value)
    }

    pub(super) fn clear(&mut self) {
        self.len = 0;
    }

    #[inline]
    pub(super) fn reset_from(&mut self, other: &TagSet<'a>) {
        self.entries[..other.len].copy_from_slice(other.as_slice());
        self.len = other.len;
    }
}

/// Volatile tag keys excluded from `TimeseriesSeriesKey` (matches Elixir
/// `ServiceRadar.Observability.TimeseriesSeriesKey.@volatile_tag_keys`).
#[inline]
fn is_volatile_tag_key(key: &str) -> bool {
    matches!(
        key,
        "available"
            | "available_bytes"
            | "cached_bytes"
            | "buffered_bytes"
            | "free_bytes"
            | "payload_kind"
            | "packet_loss"
            | "producer_id"
            | "producer_kind"
            | "source"
            | "status"
            | "sweep_group_id"
            | "execution_id"
            | "metric"
            | "total_bytes"
            | "swap_total_bytes"
            | "swap_used_bytes"
            | "used_bytes"
            | "value"
    )
}

#[derive(Default, Clone, Copy)]
pub(super) struct MetricResource<'a> {
    pub(super) agent_id: &'a str,
    pub(super) gateway_id: &'a str,
    pub(super) partition: &'a str,
    pub(super) service_name: &'a str,
    pub(super) host_id: &'a str,
    pub(super) host_ip: &'a str,
    pub(super) target_device_ip: &'a str,
    pub(super) device_id: &'a str,
}

pub(super) fn scan_resource<'a>(bytes: &'a [u8]) -> Result<MetricResource<'a>, wire::WireError> {
    let mut out = MetricResource::default();
    let mut r = wire::WireReader::new(bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (1, wire::WIRE_LEN_DELIM) => out.agent_id = r.read_str()?,
            (2, wire::WIRE_LEN_DELIM) => out.gateway_id = r.read_str()?,
            (3, wire::WIRE_LEN_DELIM) => out.partition = r.read_str()?,
            (4, wire::WIRE_LEN_DELIM) => out.service_name = r.read_str()?,
            (6, wire::WIRE_LEN_DELIM) => out.host_id = r.read_str()?,
            (7, wire::WIRE_LEN_DELIM) => out.host_ip = r.read_str()?,
            (8, wire::WIRE_LEN_DELIM) => out.target_device_ip = r.read_str()?,
            (9, wire::WIRE_LEN_DELIM) => out.device_id = r.read_str()?,
            _ => r.skip(wt)?,
        }
    }
    Ok(out)
}

#[inline]
pub(super) fn feed_md5_component(hasher: &mut Md5, first: &mut bool, name: &str, value: &str) {
    if value.is_empty() {
        return;
    }
    if !*first {
        hasher.update(b"|");
    }
    *first = false;
    let mut len_buf = wire::StackStr::<24>::new();
    let _ = len_buf.push_u64(name.len() as u64);
    hasher.update(len_buf.as_bytes());
    hasher.update(b":");
    hasher.update(name.as_bytes());
    hasher.update(b"=");
    let mut vlen_buf = wire::StackStr::<24>::new();
    let _ = vlen_buf.push_u64(value.len() as u64);
    hasher.update(vlen_buf.as_bytes());
    hasher.update(b":");
    hasher.update(value.as_bytes());
}

pub(crate) struct Series {
    prefix: Md5,
    first: bool,
    interface: Option<i32>,
    tags: wire::StackStr<128>,
    hex: [u8; 32],
}

/// Computes `TimeseriesSeriesKey` MD5 from a pre-hashed metric prefix plus
/// the merged metric/point tag map (point attributes already override metric
/// tags), excluding volatile keys and values that trim to empty.
#[allow(clippy::too_many_arguments)]
pub(super) fn finalize_series_key<'a>(
    prefix_hasher: Md5,
    prefix_first: bool,
    if_index: Option<i32>,
    merged_tags: &[(&'a str, &'a str)],
    tags: &mut [(&'a str, &'a str); MAX_STACK_TAGS],
    out_hex: &mut [u8; 32],
    json: &str,
    slot: &mut Option<Series>,
) {
    if let Some(previous) = slot.as_ref()
        && previous.prefix == prefix_hasher
        && previous.first == prefix_first
        && previous.interface == if_index
        && previous.tags.as_str() == json
    {
        *out_hex = previous.hex;
        return;
    }
    let mut hasher = prefix_hasher;
    let mut first = prefix_first;

    let mut idx_buf = wire::StackStr::<16>::new();
    if let Some(idx) = if_index
        && idx_buf.push_i64(i64::from(idx))
    {
        feed_md5_component(&mut hasher, &mut first, "if_index", idx_buf.as_str());
    }

    let mut tag_len = 0usize;
    for &(k, v) in merged_tags {
        let trimmed = v.trim();
        if k.is_empty() || trimmed.is_empty() || is_volatile_tag_key(k) {
            continue;
        }
        if let Some(slot) = tags.get_mut(tag_len) {
            *slot = (k, trimmed);
            tag_len += 1;
        }
    }

    tags[..tag_len].sort_unstable_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    for &(k, v) in &tags[..tag_len] {
        let mut header = wire::StackStr::<64>::new();
        if !first {
            header.push_byte(b'|');
        }
        first = false;
        header.push_u64((4 + k.len()) as u64);
        header.push_str(":tag:");
        if !header.push_str(k) {
            hasher.update(header.as_bytes());
            hasher.update(k.as_bytes());
            header.clear();
        }
        if header.as_bytes().len() > 42 {
            hasher.update(header.as_bytes());
            header.clear();
        }
        header.push_byte(b'=');
        header.push_u64(v.len() as u64);
        header.push_byte(b':');
        if header.push_str(v) {
            hasher.update(header.as_bytes());
        } else {
            hasher.update(header.as_bytes());
            hasher.update(v.as_bytes());
        }
    }

    let digest = hasher.finalize();
    encode_hex_lower(&digest, out_hex);
    let mut key = wire::StackStr::new();
    if key.push_str(json) {
        *slot = Some(Series {
            prefix: prefix_hasher,
            first: prefix_first,
            interface: if_index,
            tags: key,
            hex: *out_hex,
        });
    }
}

pub(super) fn write_merged_tags_json(merged_tags: &[(&str, &str)], dst: &mut String) {
    dst.clear();
    dst.push('{');
    append_tags(merged_tags, dst);
}

pub(super) fn point_json(
    base: &TagSet<'_>,
    merged: &TagSet<'_>,
    prefix: &mut usize,
    dst: &mut String,
) {
    let tags = merged.as_slice();
    let base = base.as_slice();
    if !tags.starts_with(base) {
        *prefix = 0;
        return write_merged_tags_json(tags, dst);
    }
    if *prefix == 0 {
        write_merged_tags_json(base, dst);
        *prefix = dst.len() - 1;
    }
    dst.truncate(*prefix);
    append_tags(&tags[base.len()..], dst);
}

fn append_tags(tags: &[(&str, &str)], dst: &mut String) {
    for &(k, v) in tags {
        if dst.len() > 1 {
            dst.push(',');
        }
        wire::push_json_str(dst, k);
        dst.push(':');
        wire::push_json_str(dst, v);
    }
    dst.push('}');
}
