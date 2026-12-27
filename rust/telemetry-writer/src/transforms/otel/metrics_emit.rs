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

//! Row emitters and histogram array serializers for `otel_metric_points`.

use std::fmt::Write as _;

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::ids::{metric_row_id, otlp_attributes_hash_v2};
use crate::transforms::logs::wire;
use crate::transforms::{MessageView, TransformContext};

use super::saturating_i64;

/// Resource/scope/metric identity shared by every data point of a `Metric`.
pub(super) struct PointIdentity<'a> {
    pub(super) metric_name: &'a str,
    pub(super) unit: Option<&'a str>,
    pub(super) service_name: &'a str,
    pub(super) service_instance_id: &'a str,
    pub(super) scope_name: &'a str,
}

/// Writes `attributes_hash` (hex) and the row `id` (UUIDv7) for a data point
/// whose attributes live at `attr_field` inside `dp`.
fn point_keys(
    dp: &[u8],
    attr_field: u32,
    timestamp_us: i64,
    ident: &PointIdentity<'_>,
    arena: &mut ScratchArena,
    attr_hash_hex: &mut [u8; 32],
    id_hex: &mut [u8; 36],
) -> Result<(), wire::WireError> {
    arena.scratch_bytes.clear();
    wire::write_sorted_kv_fields_canonical(dp, attr_field, &mut arena.scratch_bytes)?;
    otlp_attributes_hash_v2(
        &arena.scratch_bytes,
        ident.service_instance_id,
        ident.scope_name,
        attr_hash_hex,
    );
    metric_row_id(
        timestamp_us,
        &[
            Some(ident.metric_name.as_bytes()),
            Some(ident.service_name.as_bytes()),
            Some(&attr_hash_hex[..]),
        ],
        id_hex,
    );
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(super) fn emit_number_point(
    dp: &[u8],
    ident: &PointIdentity<'_>,
    metric_type: &str,
    temporality: Option<&str>,
    is_monotonic: Option<bool>,
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
) -> Result<(), wire::WireError> {
    let mut r = wire::WireReader::new(dp);
    let mut start_ns: u64 = 0;
    let mut time_ns: u64 = 0;
    let mut value: Option<f64> = None;

    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (2, wire::WIRE_FIXED64) => start_ns = r.read_fixed64()?,
            (3, wire::WIRE_FIXED64) => time_ns = r.read_fixed64()?,
            (4, wire::WIRE_FIXED64) => value = Some(r.read_f64()?),
            (6, wire::WIRE_FIXED64) => value = Some((r.read_fixed64()? as i64) as f64),
            _ => r.skip(wt)?,
        }
    }

    let timestamp_us = if time_ns > 0 {
        (time_ns / 1_000) as i64
    } else {
        msg.received_at_us
    };

    let mut attr_hash_hex = [0u8; 32];
    let mut id_hex = [0u8; 36];
    point_keys(
        dp,
        7,
        timestamp_us,
        ident,
        arena,
        &mut attr_hash_hex,
        &mut id_hex,
    )?;
    let attr_hash = unsafe { std::str::from_utf8_unchecked(&attr_hash_hex[..]) };
    let id = unsafe { std::str::from_utf8_unchecked(&id_hex[..]) };

    arena.scratch_str.clear();
    wire::write_sorted_kv_slices_json(dp, 7, &mut arena.scratch_str, 0)?;

    if let Some(sink) = wire::find_sink(sinks, TableId::OtelMetricPoints) {
        use crate::transforms::logs::nul;
        let metric_name = nul::replace_nul_cow(ident.metric_name);
        let unit = nul::replace_nul_opt(ident.unit);
        let service_name = nul::replace_nul_cow(ident.service_name);
        let scope_name = nul::replace_nul_cow(ident.scope_name);
        let service_instance_id = nul::replace_nul_cow(ident.service_instance_id);
        sink.begin_row(ctx.msg_idx);
        sink.push_str(id); // 0: id
        sink.push_timestamp_micros(timestamp_us); // 1: timestamp
        sink.push_str(&metric_name); // 2: metric_name
        sink.push_str(metric_type); // 3: metric_type
        sink.push_opt_str(unit.as_deref()); // 4: unit
        sink.push_opt_str(temporality); // 5: temporality
        sink.push_opt_bool(is_monotonic); // 6: is_monotonic
        sink.push_str(&service_name); // 7: service_name
        sink.push_json_raw(&arena.scratch_str); // 8: attributes
        sink.push_str(attr_hash); // 9: attributes_hash
        sink.push_opt_f64(value); // 10: value
        sink.push_null(); // 11: count
        sink.push_null(); // 12: sum
        sink.push_null(); // 13: bucket_counts
        sink.push_null(); // 14: explicit_bounds
        sink.push_opt_i64((start_ns > 0).then(|| saturating_i64(start_ns))); // 15: start_time_unix_nano
        sink.push_str(&scope_name); // 16: scope_name
        sink.push_str(&service_instance_id); // 17: service_instance_id
        sink.push_str(msg.ingest_identity); // 18: ingest_identity
        sink.push_str(msg.ingest_agent_id); // 19: ingest_agent_id
        sink.push_str(msg.ingest_partition); // 20: ingest_partition
        sink.push_timestamp_micros(msg.received_at_us); // 21: created_at
        sink.end_row()?;
    }
    Ok(())
}

pub(super) fn emit_histogram_point(
    dp: &[u8],
    ident: &PointIdentity<'_>,
    temporality: &str,
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
) -> Result<(), wire::WireError> {
    let mut r = wire::WireReader::new(dp);
    let mut start_ns: u64 = 0;
    let mut time_ns: u64 = 0;
    let mut count: u64 = 0;
    let mut sum: Option<f64> = None;

    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (2, wire::WIRE_FIXED64) => start_ns = r.read_fixed64()?,
            (3, wire::WIRE_FIXED64) => time_ns = r.read_fixed64()?,
            (4, wire::WIRE_FIXED64) => count = r.read_fixed64()?,
            (5, wire::WIRE_FIXED64) => sum = Some(r.read_f64()?),
            _ => r.skip(wt)?,
        }
    }

    let timestamp_us = if time_ns > 0 {
        (time_ns / 1_000) as i64
    } else {
        msg.received_at_us
    };

    let mut attr_hash_hex = [0u8; 32];
    let mut id_hex = [0u8; 36];
    point_keys(
        dp,
        9,
        timestamp_us,
        ident,
        arena,
        &mut attr_hash_hex,
        &mut id_hex,
    )?;
    let attr_hash = unsafe { std::str::from_utf8_unchecked(&attr_hash_hex[..]) };
    let id = unsafe { std::str::from_utf8_unchecked(&id_hex[..]) };

    let s = &mut arena.scratch_str;
    s.clear();
    wire::write_sorted_kv_slices_json(dp, 9, s, 0)?;
    let attrs_end = s.len();
    write_histogram_array(dp, 6, s, |dst, bits| {
        let _ = write!(dst, "{bits}");
    })?;
    let buckets_end = s.len();
    write_histogram_array(dp, 7, s, |dst, bits| {
        let v = f64::from_bits(bits);
        if v.is_finite() {
            let _ = write!(dst, "{v}");
        } else {
            dst.push_str("null");
        }
    })?;

    if let Some(sink) = wire::find_sink(sinks, TableId::OtelMetricPoints) {
        use crate::transforms::logs::nul;
        let metric_name = nul::replace_nul_cow(ident.metric_name);
        let unit = nul::replace_nul_opt(ident.unit);
        let service_name = nul::replace_nul_cow(ident.service_name);
        let scope_name = nul::replace_nul_cow(ident.scope_name);
        let service_instance_id = nul::replace_nul_cow(ident.service_instance_id);
        sink.begin_row(ctx.msg_idx);
        sink.push_str(id); // 0: id
        sink.push_timestamp_micros(timestamp_us); // 1: timestamp
        sink.push_str(&metric_name); // 2: metric_name
        sink.push_str("histogram"); // 3: metric_type
        sink.push_opt_str(unit.as_deref()); // 4: unit
        sink.push_str(temporality); // 5: temporality
        sink.push_null(); // 6: is_monotonic
        sink.push_str(&service_name); // 7: service_name
        sink.push_json_raw(&s[..attrs_end]); // 8: attributes
        sink.push_str(attr_hash); // 9: attributes_hash
        sink.push_null(); // 10: value
        sink.push_i64(saturating_i64(count)); // 11: count
        sink.push_opt_f64(sum); // 12: sum
        sink.push_str(&s[attrs_end..buckets_end]); // 13: bucket_counts
        sink.push_str(&s[buckets_end..]); // 14: explicit_bounds
        sink.push_opt_i64((start_ns > 0).then(|| saturating_i64(start_ns))); // 15: start_time_unix_nano
        sink.push_str(&scope_name); // 16: scope_name
        sink.push_str(&service_instance_id); // 17: service_instance_id
        sink.push_str(msg.ingest_identity); // 18: ingest_identity
        sink.push_str(msg.ingest_agent_id); // 19: ingest_agent_id
        sink.push_str(msg.ingest_partition); // 20: ingest_partition
        sink.push_timestamp_micros(msg.received_at_us); // 21: created_at
        sink.end_row()?;
    }
    Ok(())
}

/// Appends repeated fixed64 field `field_num` (packed or unpacked) as a JSON array.
fn write_histogram_array(
    dp: &[u8],
    field_num: u32,
    dst: &mut String,
    mut push: impl FnMut(&mut String, u64),
) -> Result<(), wire::WireError> {
    dst.push('[');
    let mut r = wire::WireReader::new(dp);
    let mut first = true;
    let mut emit = |dst: &mut String, bits: u64| {
        if !first {
            dst.push(',');
        }
        first = false;
        push(dst, bits);
    };
    while let Some((tag, wt)) = r.next_tag()? {
        if tag == field_num && wt == wire::WIRE_FIXED64 {
            emit(dst, r.read_fixed64()?);
        } else if tag == field_num && wt == wire::WIRE_LEN_DELIM {
            let packed = r.read_len_delimited()?;
            let (chunks, rest) = packed.as_chunks::<8>();
            if !rest.is_empty() {
                return Err(wire::WireError::new("truncated packed fixed64 field"));
            }
            for chunk in chunks {
                emit(dst, u64::from_le_bytes(*chunk));
            }
        } else {
            r.skip(wt)?;
        }
    }
    dst.push(']');
    Ok(())
}
