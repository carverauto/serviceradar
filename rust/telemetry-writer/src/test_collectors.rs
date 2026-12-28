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

//! Synthetic protobuf inputs shared by the collector tests and parity oracle.
//! Objects describe logical fields. No JSON bytes are passed to the writer.
use prost::encoding::encode_varint;
use serde_json::Value;

pub fn bytes(out: &mut Vec<u8>, field: u64, value: &[u8]) {
    encode_varint(field * 8 + 2, out);
    encode_varint(value.len() as u64, out);
    out.extend_from_slice(value);
}

pub fn number(out: &mut Vec<u8>, field: u64, value: u64) {
    encode_varint(field * 8, out);
    encode_varint(value, out);
}

fn any(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    match value {
        Value::String(s) => bytes(&mut out, 1, s.as_bytes()),
        Value::Bool(b) => number(&mut out, 2, *b as u64),
        Value::Number(n) if n.is_i64() => number(&mut out, 3, n.as_i64().unwrap() as u64),
        Value::Number(n) => {
            out.push(33);
            out.extend_from_slice(&n.as_f64().unwrap().to_le_bytes());
        }
        Value::Object(_) => bytes(&mut out, 6, &fields(value)),
        Value::Array(rows) => {
            let mut array = Vec::new();
            for row in rows {
                bytes(&mut array, 1, &any(row))
            }
            bytes(&mut out, 5, &array);
        }
        Value::Null => {}
    }
    out
}

pub fn fields(v: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    let mut entries: Vec<_> = v.as_object().unwrap().iter().collect();
    entries.sort_unstable_by_key(|(name, _)| *name);
    for (name, value) in entries {
        let mut pair = Vec::new();
        bytes(&mut pair, 1, name.as_bytes());
        bytes(&mut pair, 2, &any(value));
        bytes(&mut out, 1, &pair);
    }
    out
}

fn string(out: &mut Vec<u8>, field: u64, v: &Value) {
    if let Some(s) = v.as_str() {
        bytes(out, field, s.as_bytes());
    }
}

pub fn nodes(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    bytes(&mut out, 1, b"serviceradar.k8s_nodes.v1");
    string(&mut out, 2, &value["cluster_id"]);
    string(&mut out, 3, &value["generated_at"]);
    let rows = value["nodes"].as_array().unwrap();
    for node in rows {
        let mut row = Vec::new();
        string(&mut row, 1, &node["cluster_id"]);
        string(&mut row, 2, &node["name"]);
        number(&mut row, 5, node["ready"].as_bool().unwrap_or(false) as u64);
        string(&mut row, 9, &node["internal_ip"]);
        bytes(&mut out, 4, &row);
    }
    number(&mut out, 5, rows.len() as u64);
    out
}

pub fn endpoints(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    bytes(&mut out, 1, b"serviceradar.k8s_public_endpoints.v1");
    string(&mut out, 3, &value["cluster_id"]);
    string(&mut out, 4, &value["generated_at"]);
    let rows = value["endpoints"].as_array().unwrap();
    for ep in rows {
        let mut row = Vec::new();
        string(&mut row, 1, &ep["cluster_id"]);
        string(&mut row, 2, &ep["ip"]);
        string(&mut row, 3, &ep["hostname"]);
        number(&mut row, 4, ep["port"].as_u64().unwrap());
        string(&mut row, 5, &ep["protocol"]);
        string(&mut row, 11, &ep["service_name"]);
        bytes(&mut out, 6, &row);
    }
    number(&mut out, 8, rows.len() as u64);
    out
}
