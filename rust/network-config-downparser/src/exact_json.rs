/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

//! Exact-decimal RFC 8259 JSON parser, canonical serializer, and leaf flattener
//! so high-precision YANG decimal64 values never round through IEEE-754 float64.

use crate::yang_path::{escape_key_value, split_mod};
use serde_json::{Map, Number, Value};
use std::collections::{BTreeMap, BTreeSet};

const MAX_EXP_EXPAND: i64 = 1024;
const IDENTITYREF_KEYS: [&str; 5] = ["identifier", "type", "protocol", "afi-safi-name", "address-family"];
const GENERIC_LIST_KEYS: [&str; 12] = [
    "name", "id", "index", "ip", "neighbor-address", "address",
    "sequence-id", "vlan-id", "afi-safi-name", "peer-group-name", "prefix", "key",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ExactJson {
    Null,
    Bool(bool),
    Number(String),
    String(String),
    Array(Vec<ExactJson>),
    Object(BTreeMap<String, ExactJson>),
}

impl ExactJson {
    #[must_use]
    pub(crate) fn to_canonical_string(&self) -> String {
        let mut out = String::new();
        self.write_canonical(&mut out);
        out
    }

    fn write_canonical(&self, out: &mut String) {
        match self {
            Self::Null => out.push_str("null"),
            Self::Bool(true) => out.push_str("true"),
            Self::Bool(false) => out.push_str("false"),
            Self::Number(n) => out.push_str(n),
            Self::String(s) => {
                if let Ok(enc) = serde_json::to_string(s) {
                    out.push_str(&enc);
                }
            }
            Self::Array(items) => {
                out.push('[');
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    item.write_canonical(out);
                }
                out.push(']');
            }
            Self::Object(map) => {
                out.push('{');
                for (i, (k, v)) in map.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    if let Ok(ek) = serde_json::to_string(k) {
                        out.push_str(&ek);
                    }
                    out.push(':');
                    v.write_canonical(out);
                }
                out.push('}');
            }
        }
    }

    #[must_use]
    pub(crate) fn to_serde_value(&self) -> Value {
        match self {
            Self::Null => Value::Null,
            Self::Bool(b) => Value::Bool(*b),
            Self::String(s) => Value::String(s.clone()),
            Self::Number(s) => exact_number_to_value(s),
            Self::Array(items) => Value::Array(items.iter().map(Self::to_serde_value).collect()),
            Self::Object(map) => {
                let mut out = Map::with_capacity(map.len());
                for (k, v) in map {
                    out.insert(k.clone(), v.to_serde_value());
                }
                Value::Object(out)
            }
        }
    }

    fn key_str(&self) -> Option<String> {
        match self {
            Self::String(s) => Some(s.clone()),
            Self::Number(n) => Some(n.clone()),
            Self::Bool(b) => Some(b.to_string()),
            _ => None,
        }
    }
}

fn exact_number_to_value(s: &str) -> Value {
    if !s.contains('.') && !s.contains('e') && !s.contains('E') {
        if let Ok(i) = s.parse::<i64>() {
            return Value::Number(Number::from(i));
        }
        if let Ok(u) = s.parse::<u64>() {
            return Value::Number(Number::from(u));
        }
        return Value::String(s.to_string());
    }
    let mantissa = s.split(['e', 'E']).next().unwrap_or(s);
    let sig_digits = mantissa
        .bytes()
        .filter(u8::is_ascii_digit)
        .skip_while(|&b| b == b'0')
        .count();
    if sig_digits <= 15
        && let Ok(f) = s.parse::<f64>()
        && f.is_finite()
        && let Some(num) = Number::from_f64(f)
        && let Ok(enc) = serde_json::to_string(&num)
        && let Ok(round_trip) = canonicalize_decimal(&enc)
        && round_trip == s
    {
        return Value::Number(num);
    }
    Value::String(s.to_string())
}

pub(crate) fn parse_exact_json(input: &str) -> Result<ExactJson, String> {
    let mut parser = Parser {
        bytes: input.as_bytes(),
        src: input,
        pos: 0,
    };
    parser.skip_ws();
    let val = parser.parse_value()?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err("trailing characters in JSON".to_string());
    }
    Ok(val)
}

pub(crate) fn canonicalize_decimal(raw: &str) -> Result<String, String> {
    let bytes = raw.as_bytes();
    if bytes.is_empty() {
        return Err("empty JSON number".to_string());
    }
    let mut i = 0;
    let neg = bytes[0] == b'-';
    if neg {
        i += 1;
    }
    let int_start = i;
    if i >= bytes.len() || !bytes[i].is_ascii_digit() {
        return Err(format!("invalid JSON number '{raw}'"));
    }
    if bytes[i] == b'0' {
        i += 1;
        if i < bytes.len() && bytes[i].is_ascii_digit() {
            return Err(format!("leading zero in JSON number '{raw}'"));
        }
    } else {
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
    }
    let int_part = &raw[int_start..i];
    let mut frac_part = "";
    if i < bytes.len() && bytes[i] == b'.' {
        i += 1;
        let frac_start = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        if i == frac_start {
            return Err(format!("invalid JSON fraction '{raw}'"));
        }
        frac_part = &raw[frac_start..i];
    }
    let mut exp: i64 = 0;
    if i < bytes.len() && matches!(bytes[i], b'e' | b'E') {
        i += 1;
        let exp_start = i;
        if i < bytes.len() && matches!(bytes[i], b'+' | b'-') {
            i += 1;
        }
        let d_start = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        if i == d_start {
            return Err(format!("invalid JSON exponent '{raw}'"));
        }
        exp = raw[exp_start..i].parse::<i64>().map_err(|_| format!("exponent out of range in '{raw}'"))?;
    }
    if i != bytes.len() {
        return Err(format!("invalid JSON number '{raw}'"));
    }
    let combined = format!("{int_part}{frac_part}");
    let digits = combined.trim_start_matches('0');
    if digits.is_empty() {
        return Ok("0".to_string());
    }
    let point = (int_part.len() as i64) - ((combined.len() - digits.len()) as i64) + exp;
    let prefix = if neg { "-" } else { "" };
    if point.abs() > MAX_EXP_EXPAND {
        let sig = digits.trim_end_matches('0');
        let mantissa = if sig.len() == 1 { sig.to_string() } else { format!("{}.{}", &sig[..1], &sig[1..]) };
        return Ok(format!("{prefix}{mantissa}e{}", point - 1));
    }
    let len = digits.len() as i64;
    let (int_s, frac_s) = if point <= 0 {
        ("0".to_string(), format!("{}{digits}", "0".repeat((-point) as usize)))
    } else if point >= len {
        (format!("{digits}{}", "0".repeat((point - len) as usize)), String::new())
    } else {
        (digits[..point as usize].to_string(), digits[point as usize..].to_string())
    };
    let frac_trimmed = frac_s.trim_end_matches('0');
    Ok(if frac_trimmed.is_empty() { format!("{prefix}{int_s}") } else { format!("{prefix}{int_s}.{frac_trimmed}") })
}

struct Parser<'a> {
    bytes: &'a [u8],
    src: &'a str,
    pos: usize,
}

impl<'a> Parser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len()
            && matches!(self.bytes[self.pos], b' ' | b'\t' | b'\n' | b'\r')
        {
            self.pos += 1;
        }
    }

    fn parse_value(&mut self) -> Result<ExactJson, String> {
        let Some(&b) = self.bytes.get(self.pos) else {
            return Err("unexpected end of JSON".to_string());
        };
        match b {
            b'{' => self.parse_object(),
            b'[' => self.parse_array(),
            b'"' => self.parse_string().map(ExactJson::String),
            b't' => self.expect_lit(b"true", ExactJson::Bool(true)),
            b'f' => self.expect_lit(b"false", ExactJson::Bool(false)),
            b'n' => self.expect_lit(b"null", ExactJson::Null),
            b'-' | b'0'..=b'9' => self.parse_number(),
            _ => Err(format!("unexpected JSON token at byte {}", self.pos)),
        }
    }

    fn expect_lit(&mut self, lit: &[u8], val: ExactJson) -> Result<ExactJson, String> {
        if self.bytes[self.pos..].starts_with(lit) {
            self.pos += lit.len();
            Ok(val)
        } else {
            Err(format!("invalid JSON literal at byte {}", self.pos))
        }
    }

    fn parse_object(&mut self) -> Result<ExactJson, String> {
        self.pos += 1;
        self.skip_ws();
        let mut map = BTreeMap::new();
        if self.bytes.get(self.pos) == Some(&b'}') {
            self.pos += 1;
            return Ok(ExactJson::Object(map));
        }
        loop {
            self.skip_ws();
            let k = self.parse_string()?;
            self.skip_ws();
            if self.bytes.get(self.pos) != Some(&b':') {
                return Err("expected ':' in JSON object".to_string());
            }
            self.pos += 1;
            self.skip_ws();
            let v = self.parse_value()?;
            map.insert(k, v);
            self.skip_ws();
            match self.bytes.get(self.pos) {
                Some(&b',') => self.pos += 1,
                Some(&b'}') => {
                    self.pos += 1;
                    return Ok(ExactJson::Object(map));
                }
                _ => return Err("expected ',' or '}' in JSON object".to_string()),
            }
        }
    }

    fn parse_array(&mut self) -> Result<ExactJson, String> {
        self.pos += 1;
        self.skip_ws();
        let mut items = Vec::new();
        if self.bytes.get(self.pos) == Some(&b']') {
            self.pos += 1;
            return Ok(ExactJson::Array(items));
        }
        loop {
            self.skip_ws();
            items.push(self.parse_value()?);
            self.skip_ws();
            match self.bytes.get(self.pos) {
                Some(&b',') => self.pos += 1,
                Some(&b']') => {
                    self.pos += 1;
                    return Ok(ExactJson::Array(items));
                }
                _ => return Err("expected ',' or ']' in JSON array".to_string()),
            }
        }
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.bytes.get(self.pos) != Some(&b'"') {
            return Err("expected JSON string".to_string());
        }
        let start = self.pos;
        self.pos += 1;
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b'"' => {
                    self.pos += 1;
                    return serde_json::from_str::<String>(&self.src[start..self.pos])
                        .map_err(|e| format!("invalid JSON string: {e}"));
                }
                b'\\' => self.pos += 2,
                c if c < 0x20 => return Err("unescaped control character in JSON string".to_string()),
                _ => self.pos += 1,
            }
        }
        Err("unterminated JSON string".to_string())
    }

    fn parse_number(&mut self) -> Result<ExactJson, String> {
        let start = self.pos;
        while self.pos < self.bytes.len()
            && matches!(
                self.bytes[self.pos],
                b'0'..=b'9' | b'-' | b'+' | b'.' | b'e' | b'E'
            )
        {
            self.pos += 1;
        }
        let raw = &self.src[start..self.pos];
        canonicalize_decimal(raw).map(ExactJson::Number)
    }
}

pub(crate) fn flatten_exact_leaves(
    value: &ExactJson,
    prefix: &str,
    list_name: &str,
    out: &mut BTreeMap<String, ExactJson>,
) -> Result<(), String> {
    match value {
        ExactJson::Object(m) if !m.is_empty() => {
            let mut local_counts: BTreeMap<&str, usize> = BTreeMap::new();
            for k in m.keys() {
                *local_counts.entry(split_mod(k).1).or_insert(0) += 1;
            }
            for (k, v) in m {
                let (module, local) = split_mod(k);
                let preserve_mod = local_counts.get(local).copied().unwrap_or(0) > 1
                    || module.is_some_and(|md| !md.starts_with("openconfig-"));
                let seg_name = if preserve_mod { k.as_str() } else { local };
                let next_prefix = if prefix == "/" {
                    format!("/{seg_name}")
                } else {
                    format!("{prefix}/{seg_name}")
                };
                flatten_exact_leaves(v, &next_prefix, local, out)?;
            }
        }
        ExactJson::Array(items) if !items.is_empty() => match keyed_selectors(list_name, items) {
            Some(sels) => {
                for (item, sel) in items.iter().zip(sels) {
                    flatten_exact_leaves(item, &format!("{prefix}{sel}"), list_name, out)?;
                }
            }
            None => {
                for (idx, item) in items.iter().enumerate() {
                    flatten_exact_leaves(item, &format!("{prefix}[{idx}]"), list_name, out)?;
                }
            }
        },
        leaf => {
            let key = if prefix.is_empty() {
                "/".to_string()
            } else if prefix.ends_with(':') {
                format!("{prefix}/")
            } else {
                prefix.to_string()
            };
            if let Some(existing) = out.get(&key) {
                if existing != leaf {
                    return Err(format!("conflicting duplicate leaf values at '{key}'"));
                }
            } else {
                out.insert(key, leaf.clone());
            }
        }
    }
    Ok(())
}

fn lookup_exact_field<'a>(
    map: &'a BTreeMap<String, ExactJson>,
    name: &str,
) -> Option<&'a ExactJson> {
    if let Some(exact) = map.get(name) {
        return Some(exact);
    }
    let (wanted_mod, target) = split_mod(name);
    if wanted_mod.is_some() {
        return map.get(target);
    }
    let mut matches = map.iter().filter(|(k, _)| split_mod(k).1 == target);
    let first = matches.next()?;
    if matches.next().is_some() {
        return None;
    }
    Some(first.1)
}

fn keyed_selectors(list_name: &str, items: &[ExactJson]) -> Option<Vec<String>> {
    let ExactJson::Object(first) = items.first()? else {
        return None;
    };
    let has = |k: &str| lookup_exact_field(first, k).and_then(ExactJson::key_str).is_some();
    let key_cols: Vec<&str> = match list_name {
        "protocol" if has("identifier") && has("name") => vec!["identifier", "name"],
        "acl-set" if has("name") && has("type") => vec!["name", "type"],
        "acl-set" if has("name") => vec!["name"],
        "subinterface" if has("index") => vec!["index"],
        "address" if has("ip") => vec!["ip"],
        "neighbor" if has("neighbor-address") => vec!["neighbor-address"],
        "afi-safi" if has("afi-safi-name") => vec!["afi-safi-name"],
        "peer-group" if has("peer-group-name") => vec!["peer-group-name"],
        "vlan" if has("vlan-id") => vec!["vlan-id"],
        "acl-entry" if has("sequence-id") => vec!["sequence-id"],
        _ if has("identifier") && has("name") => vec!["identifier", "name"],
        _ => {
            let primary = GENERIC_LIST_KEYS.iter().copied().find(|c| has(c))?;
            if primary == "name" && has("type") {
                vec!["name", "type"]
            } else {
                vec![primary]
            }
        }
    };
    let (mut sels, mut seen) = (Vec::with_capacity(items.len()), BTreeSet::new());
    for item in items {
        let ExactJson::Object(o) = item else {
            return None;
        };
        let mut sel = String::new();
        for col in &key_cols {
            let raw = lookup_exact_field(o, col).and_then(ExactJson::key_str)?;
            let val = if IDENTITYREF_KEYS.contains(col) { split_mod(&raw).1 } else { &raw };
            sel.push('[');
            sel.push_str(col);
            sel.push('=');
            sel.push_str(&escape_key_value(val));
            sel.push(']');
        }
        if !seen.insert(sel.clone()) {
            return None;
        }
        sels.push(sel);
    }
    Some(sels)
}
