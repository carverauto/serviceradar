//! Minimal protobuf encoder for hand-built synthetic test payloads.

pub(crate) fn varint(mut v: u64, out: &mut Vec<u8>) {
    while v >= 0x80 {
        out.push((v as u8) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

pub(crate) fn tag(field: u32, wire_type: u8, out: &mut Vec<u8>) {
    varint((u64::from(field) << 3) | u64::from(wire_type), out);
}

pub(crate) fn bytes(field: u32, data: &[u8], out: &mut Vec<u8>) {
    tag(field, 2, out);
    varint(data.len() as u64, out);
    out.extend_from_slice(data);
}

pub(crate) fn str(field: u32, s: &str, out: &mut Vec<u8>) {
    bytes(field, s.as_bytes(), out);
}

pub(crate) fn uint(field: u32, v: u64, out: &mut Vec<u8>) {
    tag(field, 0, out);
    varint(v, out);
}

pub(crate) fn fixed64(field: u32, v: u64, out: &mut Vec<u8>) {
    tag(field, 1, out);
    out.extend_from_slice(&v.to_le_bytes());
}

pub(crate) fn any_str(s: &str) -> Vec<u8> {
    let mut v = Vec::new();
    str(1, s, &mut v);
    v
}

pub(crate) fn kv(key: &str, any_value: &[u8]) -> Vec<u8> {
    let mut v = Vec::new();
    str(1, key, &mut v);
    bytes(2, any_value, &mut v);
    v
}

pub(crate) fn kv_str(key: &str, value: &str) -> Vec<u8> {
    kv(key, &any_str(value))
}

pub(crate) fn string_entry(key: &str, value: &str) -> Vec<u8> {
    let mut v = Vec::new();
    str(1, key, &mut v);
    str(2, value, &mut v);
    v
}
