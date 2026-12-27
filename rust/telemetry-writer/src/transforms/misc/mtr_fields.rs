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

//! Hop column encodings shared by the MTR writers.

use serde_json::{Map, Value};

pub(super) fn hop_asn(h: &Map<String, Value>) -> (Option<i32>, Option<&str>) {
    match h.get("asn") {
        Some(Value::Object(info)) => {
            let asn = match info.get("asn") {
                Some(Value::Number(n)) => n.as_i64(),
                Some(Value::String(s)) => s.parse::<i64>().ok(),
                _ => None,
            };
            let org = ["org", "as_org"]
                .iter()
                .find_map(|k| info.get(*k).and_then(Value::as_str));
            (
                asn.filter(|&a| a > 0).and_then(|a| i32::try_from(a).ok()),
                org,
            )
        }
        Some(Value::Number(n)) => (
            n.as_i64()
                .filter(|&a| a > 0)
                .and_then(|a| i32::try_from(a).ok()),
            h.get("asn_org").and_then(Value::as_str),
        ),
        _ => (None, h.get("asn_org").and_then(Value::as_str)),
    }
}

pub(super) fn ecmp_json(h: &Map<String, Value>) -> String {
    let addrs: Vec<&str> = h
        .get("ecmp_addrs")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    serde_json::to_string(&addrs).unwrap_or_else(|_| "[]".to_owned())
}

pub(super) fn mpls_json(h: &Map<String, Value>) -> Option<String> {
    let labels = h.get("mpls_labels").and_then(Value::as_array)?;
    if labels.is_empty() {
        return None;
    }
    serde_json::to_string(&serde_json::json!({ "labels": labels })).ok()
}
