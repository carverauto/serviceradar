// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Strict OTLP `common.v1.KeyValueList` protobuf encoder for `serde_json` maps.
//!
//! `telemetry-writer`'s collector wire decoder (`otlp_maps.rs`) requires every
//! object/map at every nesting depth to contain non-empty, unique keys emitted
//! in strictly ascending UTF-8 byte order.

use prost::encoding::{WireType, encode_key, encode_varint, encoded_len_varint};
use serde_json::{Map, Number, Value};

/// Encodes a JSON object map as an OTLP `common.v1.KeyValueList` protobuf.
pub fn encode_json_object(map: &Map<String, Value>) -> Vec<u8> {
    let mut out = Vec::with_capacity(map.len().saturating_mul(32));
    encode_kv_entries(map, &mut out);
    out
}

/// Encodes a JSON object map into `out`, clearing `out` first.
pub fn encode_json_object_into(map: &Map<String, Value>, out: &mut Vec<u8>) {
    out.clear();
    encode_kv_entries(map, out);
}

fn encode_kv_entries(map: &Map<String, Value>, out: &mut Vec<u8>) {
    let mut entries: Vec<(&str, &Value)> = map
        .iter()
        .filter(|(k, _)| !k.is_empty())
        .map(|(k, v)| (k.as_str(), v))
        .collect();
    // Enforce strict UTF-8 byte order required by telemetry-writer's collector codec.
    entries.sort_unstable_by(|(a, _), (b, _)| a.as_bytes().cmp(b.as_bytes()));
    entries.dedup_by(|(a, _), (b, _)| a == b);

    for (key, value) in entries {
        let val_len = encoded_any_value_len(value);
        let kv_len = delimited_len(key.len()) + delimited_len(val_len);
        write_len_delimited_header(1, kv_len, out);
        write_len_delimited_header(1, key.len(), out);
        out.extend_from_slice(key.as_bytes());
        write_len_delimited_header(2, val_len, out);
        encode_any_value(value, out);
    }
}

fn encoded_any_value_len(value: &Value) -> usize {
    match value {
        // Null is represented as an empty AnyValue message.
        Value::Null => 0,
        Value::Bool(_) => 1 + 1, // tag(2, varint) + 0/1 byte
        Value::Number(n) => encoded_number_len(n),
        Value::String(s) => delimited_len(s.len()),
        Value::Array(items) => {
            let inner: usize = items
                .iter()
                .map(|item| delimited_len(encoded_any_value_len(item)))
                .sum();
            delimited_len(inner)
        }
        Value::Object(map) => {
            let inner = encoded_kvlist_inner_len(map);
            delimited_len(inner)
        }
    }
}

fn encoded_number_len(n: &Number) -> usize {
    if let Some(i) = n.as_i64() {
        1 + encoded_len_varint(i as u64)
    } else if let Some(u) = n.as_u64() {
        // Values > i64::MAX are encoded as decimal strings to avoid sign truncation.
        let mut buf = [0u8; 20];
        let len = format_u64_len(u, &mut buf);
        delimited_len(len)
    } else if let Some(f) = n.as_f64() {
        if f.is_finite() { 1 + 8 } else { 0 }
    } else {
        0
    }
}

fn encoded_kvlist_inner_len(map: &Map<String, Value>) -> usize {
    let mut entries: Vec<(&str, &Value)> = map
        .iter()
        .filter(|(k, _)| !k.is_empty())
        .map(|(k, v)| (k.as_str(), v))
        .collect();
    entries.sort_unstable_by(|(a, _), (b, _)| a.as_bytes().cmp(b.as_bytes()));
    entries.dedup_by(|(a, _), (b, _)| a == b);

    entries
        .into_iter()
        .map(|(key, value)| {
            let val_len = encoded_any_value_len(value);
            delimited_len(delimited_len(key.len()) + delimited_len(val_len))
        })
        .sum()
}

fn encode_any_value(value: &Value, out: &mut Vec<u8>) {
    match value {
        Value::Null => {}
        Value::Bool(b) => {
            encode_key(2, WireType::Varint, out);
            encode_varint(u64::from(*b), out);
        }
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                encode_key(3, WireType::Varint, out);
                encode_varint(i as u64, out);
            } else if let Some(u) = n.as_u64() {
                let mut buf = [0u8; 20];
                let s = format_u64(u, &mut buf);
                write_len_delimited_header(1, s.len(), out);
                out.extend_from_slice(s);
            } else if let Some(f) = n.as_f64()
                && f.is_finite()
            {
                encode_key(4, WireType::SixtyFourBit, out);
                out.extend_from_slice(&f.to_le_bytes());
            }
        }
        Value::String(s) => {
            write_len_delimited_header(1, s.len(), out);
            out.extend_from_slice(s.as_bytes());
        }
        Value::Array(items) => {
            let inner: usize = items
                .iter()
                .map(|item| delimited_len(encoded_any_value_len(item)))
                .sum();
            write_len_delimited_header(5, inner, out);
            for item in items {
                let item_len = encoded_any_value_len(item);
                write_len_delimited_header(1, item_len, out);
                encode_any_value(item, out);
            }
        }
        Value::Object(map) => {
            let inner = encoded_kvlist_inner_len(map);
            write_len_delimited_header(6, inner, out);
            encode_kv_entries(map, out);
        }
    }
}

#[inline]
fn delimited_len(len: usize) -> usize {
    1 + encoded_len_varint(len as u64) + len
}

#[inline]
fn write_len_delimited_header(tag: u32, len: usize, out: &mut Vec<u8>) {
    encode_key(tag, WireType::LengthDelimited, out);
    encode_varint(len as u64, out);
}

fn format_u64(mut value: u64, buf: &mut [u8; 20]) -> &[u8] {
    if value == 0 {
        buf[19] = b'0';
        return &buf[19..];
    }
    let mut pos = buf.len();
    while value > 0 {
        pos -= 1;
        buf[pos] = b'0' + (value % 10) as u8;
        value /= 10;
    }
    &buf[pos..]
}

fn format_u64_len(value: u64, buf: &mut [u8; 20]) -> usize {
    format_u64(value, buf).len()
}
