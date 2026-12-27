pub fn encode_varint(mut v: u64, out: &mut Vec<u8>) {
    while v >= 0x80 {
        out.push(((v as u8) & 0x7f) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

pub fn encode_tag(field: u32, wire_type: u8, out: &mut Vec<u8>) {
    encode_varint((u64::from(field) << 3) | u64::from(wire_type), out);
}

pub fn encode_bytes_field(field: u32, data: &[u8], out: &mut Vec<u8>) {
    encode_tag(field, 2, out);
    encode_varint(data.len() as u64, out);
    out.extend_from_slice(data);
}

pub fn encode_str_field(field: u32, s: &str, out: &mut Vec<u8>) {
    encode_bytes_field(field, s.as_bytes(), out);
}

pub fn encode_varint_field(field: u32, v: u64, out: &mut Vec<u8>) {
    encode_tag(field, 0, out);
    encode_varint(v, out);
}

pub fn encode_fixed64_field(field: u32, v: u64, out: &mut Vec<u8>) {
    encode_tag(field, 1, out);
    out.extend_from_slice(&v.to_le_bytes());
}

pub fn encode_f64_field(field: u32, v: f64, out: &mut Vec<u8>) {
    encode_tag(field, 1, out);
    out.extend_from_slice(&v.to_bits().to_le_bytes());
}

pub fn encode_kv_string(key: &str, value: &str) -> Vec<u8> {
    let mut any_val = Vec::new();
    encode_str_field(1, value, &mut any_val);
    let mut kv = Vec::new();
    encode_str_field(1, key, &mut kv);
    encode_bytes_field(2, &any_val, &mut kv);
    kv
}

pub fn encode_string_map_entry(key: &str, value: &str) -> Vec<u8> {
    let mut entry = Vec::new();
    encode_str_field(1, key, &mut entry);
    encode_str_field(2, value, &mut entry);
    entry
}

