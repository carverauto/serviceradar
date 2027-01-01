// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Low-level protobuf wire formatting and decimal encoding for MetricBatch.

use std::fmt::{self, Write as _};

use bytes::{BufMut, BytesMut};
use prost::Message;
use serviceradar_metric_proto::{Metric, MetricKind, MetricTemporality};

use crate::{
    config::MetricId,
    projection::{Leaf, MappedSample, Sample, SampleValue},
};

/// Worst-case encoded size of one MetricPoint (128B interface, u64::MAX, i64::MAX timestamp).
pub(crate) const MAX_POINT_WIRE_BYTES: usize = 200;
/// Worst-case encoded size of a multi-attribute MetricPoint (up to 6 attributes).
pub(crate) const MAX_MULTI_ATTR_POINT_WIRE_BYTES: usize = 1152;

const TAG_INGRESS_ID: u8 = 0x22; // MetricBatch.ingress_id (field 4, LD)
const TAG_INGRESS_TS: u8 = 0x28; // MetricBatch.ingress_timestamp_unix_nano (field 5, varint)
const TAG_EMITTED_TS: u8 = 0x30; // MetricBatch.emitted_at_unix_nano (field 6, varint)
pub(crate) const TAG_REPEATED_20: [u8; 2] = [0xa2, 0x01]; // field 20, LD (metrics/points/attributes)
const TAG_POINT_VALUE: u8 = 0x09; // MetricPoint.value (field 1, fixed64)
const TAG_POINT_RAW_VALUE: u8 = 0x12; // MetricPoint.raw_value (field 2, LD)
const FIELD_RAW_VALUE_TYPE_DOUBLE: [u8; 2] = [0x18, 0x01]; // raw_value_type = DOUBLE (1)
const FIELD_RAW_VALUE_TYPE_UINT64: [u8; 2] = [0x18, 0x03]; // raw_value_type = UINT64 (3)
const FIELD_RAW_VALUE_TYPE_STRING: [u8; 2] = [0x18, 0x05]; // raw_value_type = STRING (5)
const TAG_POINT_OBSERVED_AT: u8 = 0x20; // MetricPoint.observed_at_unix_nano (field 4, varint)
const INTERFACE_KEY_FIELD: [u8; 11] = *b"\x0a\x09interface"; // StringMapEntry.key = "interface"
const TAG_ENTRY_KEY: u8 = 0x0a; // StringMapEntry.key (field 1, LD)
const TAG_ENTRY_VALUE: u8 = 0x12; // StringMapEntry.value (field 2, LD)

const DIGITS_200: &[u8; 200] = b"\
0001020304050607080910111213141516171819\
2021222324252627282930313233343536373839\
4041424344454647484950515253545556575859\
6061626364656667686970717273747576777879\
8081828384858687888990919293949596979899";

#[inline]
pub(crate) fn leaf_index(leaf: Leaf) -> usize {
    match leaf {
        Leaf::InOctets => 0,
        Leaf::OutOctets => 1,
        Leaf::Mtu => 2,
    }
}

#[inline]
pub(crate) fn format_u64(mut value: u64, out: &mut [u8; 20]) -> &[u8] {
    let mut i = 20;
    while value >= 100 {
        let rem = (value % 100) as usize * 2;
        value /= 100;
        i -= 2;
        out[i] = DIGITS_200[rem];
        out[i + 1] = DIGITS_200[rem + 1];
    }
    if value >= 10 {
        let rem = value as usize * 2;
        i -= 2;
        out[i] = DIGITS_200[rem];
        out[i + 1] = DIGITS_200[rem + 1];
    } else {
        i -= 1;
        out[i] = b'0' + value as u8;
    }
    &out[i..]
}

struct StackWrite<'a> {
    buf: &'a mut [u8],
    len: usize,
}

impl fmt::Write for StackWrite<'_> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        let bytes = s.as_bytes();
        if self.len + bytes.len() > self.buf.len() {
            return Err(fmt::Error);
        }
        self.buf[self.len..self.len + bytes.len()].copy_from_slice(bytes);
        self.len += bytes.len();
        Ok(())
    }
}

#[inline]
pub(crate) fn format_f64(value: f64, out: &mut [u8; 64]) -> Result<&[u8], &'static str> {
    if !value.is_finite() {
        return Err("non-finite f64");
    }
    let norm = if value == 0.0 { 0.0 } else { value };
    let mut w = StackWrite { buf: out, len: 0 };
    if write!(w, "{norm}").is_ok() {
        let len = w.len;
        return Ok(&out[..len]);
    }
    w.len = 0;
    write!(w, "{norm:e}").map_err(|_| "f64 formatted output exceeds 64 bytes")?;
    let len = w.len;
    Ok(&out[..len])
}

#[inline]
pub(crate) fn point_sizes(sample: Sample<'_>, digits_len: usize) -> (usize, usize) {
    let iface_len = sample.interface.len();
    let attr_len = INTERFACE_KEY_FIELD.len() + 1 + varint_len(iface_len as u64) + iface_len;
    let value_len = if sample.value != 0 { 9 } else { 0 };
    let point_len = value_len
        + 2
        + digits_len
        + FIELD_RAW_VALUE_TYPE_UINT64.len()
        + 1
        + varint_len(sample.timestamp_ns)
        + 2
        + varint_len(attr_len as u64)
        + attr_len;
    (point_len, attr_len)
}

#[inline]
pub(crate) fn mapped_point_size(sample: &MappedSample<'_>, raw_len: usize) -> usize {
    let f64_val = match sample.value {
        SampleValue::Uint64(v) => v as f64,
        SampleValue::Double(v) => {
            if v == 0.0 {
                0.0
            } else {
                v
            }
        }
        SampleValue::Text(_) => 0.0,
    };
    let value_len = if f64_val != 0.0 || f64_val.to_bits() != 0 {
        9
    } else {
        0
    };
    let mut attrs_wire_len = 0usize;
    for &(k, v) in sample.attrs() {
        let entry_len =
            1 + varint_len(k.len() as u64) + k.len() + 1 + varint_len(v.len() as u64) + v.len();
        attrs_wire_len += 2 + varint_len(entry_len as u64) + entry_len;
    }
    value_len
        + 1
        + varint_len(raw_len as u64)
        + raw_len
        + 2
        + 1
        + varint_len(sample.timestamp_ns)
        + attrs_wire_len
}

#[inline]
pub(crate) fn write_batch_header(
    out: &mut BytesMut,
    batch_prefix: &[u8],
    ingress_id: &str,
    received_ns: u64,
    emitted_ns: u64,
) {
    out.put_slice(batch_prefix);
    out.put_u8(TAG_INGRESS_ID);
    put_varint(out, ingress_id.len() as u64);
    out.put_slice(ingress_id.as_bytes());
    if received_ns != 0 {
        out.put_u8(TAG_INGRESS_TS);
        put_varint(out, received_ns);
    }
    if emitted_ns != 0 {
        out.put_u8(TAG_EMITTED_TS);
        put_varint(out, emitted_ns);
    }
}

#[inline]
pub(crate) fn write_point(
    out: &mut BytesMut,
    sample: Sample<'_>,
    digits: &[u8],
    point_len: usize,
    attr_len: usize,
) {
    out.put_slice(&TAG_REPEATED_20);
    put_varint(out, point_len as u64);
    if sample.value != 0 {
        out.put_u8(TAG_POINT_VALUE);
        out.put_slice(&(sample.value as f64).to_le_bytes());
    }
    out.put_u8(TAG_POINT_RAW_VALUE);
    out.put_u8(digits.len() as u8);
    out.put_slice(digits);
    out.put_slice(&FIELD_RAW_VALUE_TYPE_UINT64);
    out.put_u8(TAG_POINT_OBSERVED_AT);
    put_varint(out, sample.timestamp_ns);
    out.put_slice(&TAG_REPEATED_20);
    put_varint(out, attr_len as u64);
    out.put_slice(&INTERFACE_KEY_FIELD);
    out.put_u8(TAG_ENTRY_VALUE);
    put_varint(out, sample.interface.len() as u64);
    out.put_slice(sample.interface.as_bytes());
}

#[inline]
pub(crate) fn write_mapped_point(
    out: &mut BytesMut,
    sample: &MappedSample<'_>,
    raw_bytes: &[u8],
    point_len: usize,
) {
    out.put_slice(&TAG_REPEATED_20);
    put_varint(out, point_len as u64);
    let (f64_val, type_bytes) = match sample.value {
        SampleValue::Uint64(v) => (v as f64, &FIELD_RAW_VALUE_TYPE_UINT64),
        SampleValue::Double(v) => (if v == 0.0 { 0.0 } else { v }, &FIELD_RAW_VALUE_TYPE_DOUBLE),
        SampleValue::Text(_) => (0.0, &FIELD_RAW_VALUE_TYPE_STRING),
    };
    if f64_val != 0.0 || f64_val.to_bits() != 0 {
        out.put_u8(TAG_POINT_VALUE);
        out.put_slice(&f64_val.to_le_bytes());
    }
    out.put_u8(TAG_POINT_RAW_VALUE);
    put_varint(out, raw_bytes.len() as u64);
    out.put_slice(raw_bytes);
    out.put_slice(type_bytes);
    out.put_u8(TAG_POINT_OBSERVED_AT);
    put_varint(out, sample.timestamp_ns);
    for &(k, v) in sample.attrs() {
        let entry_len =
            1 + varint_len(k.len() as u64) + k.len() + 1 + varint_len(v.len() as u64) + v.len();
        out.put_slice(&TAG_REPEATED_20);
        put_varint(out, entry_len as u64);
        out.put_u8(TAG_ENTRY_KEY);
        put_varint(out, k.len() as u64);
        out.put_slice(k.as_bytes());
        out.put_u8(TAG_ENTRY_VALUE);
        put_varint(out, v.len() as u64);
        out.put_slice(v.as_bytes());
    }
}

#[inline]
pub(crate) fn ts_field_len(ts: u64) -> usize {
    if ts == 0 { 0 } else { 1 + varint_len(ts) }
}

#[inline]
pub(crate) fn varint_len(mut value: u64) -> usize {
    let mut len = 1;
    while value >= 0x80 {
        value >>= 7;
        len += 1;
    }
    len
}

#[inline]
pub(crate) fn put_varint(out: &mut BytesMut, mut value: u64) {
    let mut buf = [0u8; 10];
    let mut n = 0usize;
    while value >= 0x80 {
        buf[n] = (value as u8 & 0x7f) | 0x80;
        value >>= 7;
        n += 1;
    }
    buf[n] = value as u8;
    out.put_slice(&buf[..=n]);
}

pub(crate) fn metric_prefix_for(id: MetricId) -> Vec<u8> {
    let def = id.def();
    let kind = if def.is_counter {
        MetricKind::Sum
    } else {
        MetricKind::Gauge
    };
    let mut metric = Metric {
        name: def.name.into(),
        metric_type: "gnmi".into(),
        kind: kind as i32,
        unit: def.unit.into(),
        ..Default::default()
    };
    if def.is_counter {
        metric.temporality = MetricTemporality::Cumulative as i32;
        metric.is_monotonic = true;
        metric.counter_width = 64;
    }
    metric.encode_to_vec()
}
