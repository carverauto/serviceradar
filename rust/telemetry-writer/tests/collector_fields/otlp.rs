// Licensed under the Apache License, Version 2.0

use super::frame;
use serde_json::{Value, json};

pub(super) fn nested_object(levels: usize, leaf: Value) -> Value {
    (0..levels).fold(leaf, |acc, idx| json!({ format!("l{idx}"): acc }))
}

pub(super) fn nested_leaf(mut value: &Value, levels: usize) -> &Value {
    for idx in (0..levels).rev() {
        value = &value[format!("l{idx}")];
    }
    value
}

pub(super) fn otlp_log_with_fields(body: &Value, attrs: &Value) -> Vec<u8> {
    fn encode_varint(mut v: u64, out: &mut Vec<u8>) {
        while v >= 0x80 {
            out.push((v as u8) | 0x80);
            v >>= 7;
        }
        out.push(v as u8);
    }
    fn encode_len(field: u32, data: &[u8], out: &mut Vec<u8>) {
        encode_varint((u64::from(field) << 3) | 2, out);
        encode_varint(data.len() as u64, out);
        out.extend_from_slice(data);
    }
    fn decode_len_field(buf: &[u8]) -> (&[u8], &[u8]) {
        let mut pos = 1usize;
        let mut len = 0usize;
        let mut shift = 0u32;
        loop {
            let b = buf[pos];
            pos += 1;
            len |= usize::from(b & 0x7f) << shift;
            if b & 0x80 == 0 {
                break;
            }
            shift += 7;
        }
        (&buf[pos..pos + len], &buf[pos + len..])
    }
    let body_kvlist = frame(&json!({ "body": body }));
    let (body_kv, _) = decode_len_field(&body_kvlist);
    let (_, body_val_tag) = decode_len_field(body_kv);
    let (body_av, _) = decode_len_field(body_val_tag);

    let attrs_kvlist = frame(attrs);
    let mut lr = Vec::new();
    lr.push(0x09);
    lr.extend_from_slice(&1_750_000_000_123_000_000_u64.to_le_bytes());
    encode_len(5, body_av, &mut lr);
    let mut rest = attrs_kvlist.as_slice();
    while !rest.is_empty() {
        let (kv, next) = decode_len_field(rest);
        encode_len(6, kv, &mut lr);
        rest = next;
    }
    let mut scope_logs = Vec::new();
    encode_len(2, &lr, &mut scope_logs);
    let mut resource_logs = Vec::new();
    encode_len(2, &scope_logs, &mut resource_logs);
    let mut req = Vec::new();
    encode_len(1, &resource_logs, &mut req);
    req
}

pub(super) fn otlp_log_with_nested_attr(levels: usize) -> Vec<u8> {
    otlp_log_with_fields(
        &json!("nested log"),
        &json!({ "nested": nested_object(levels, json!("leaf")) }),
    )
}
