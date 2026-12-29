// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Independent prost-backed oracle and synthetic OpenConfig generators for Hegel properties.

use std::collections::HashMap;

use hegel::{TestCase, generators as gs};
use prost::{
    Message,
    encoding::{WireType, encode_key, encode_varint},
};
use serviceradar_gnmi_collector::{
    gnmi::{
        Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
        subscribe_response::Response as Body, typed_value::Value,
    },
    projection::{Leaf, Response},
};

const SPEC_MAX_FRAME_BYTES: usize = 64 * 1024;
const SPEC_MAX_INTERFACE_BYTES: usize = 128;

#[derive(Debug, PartialEq, Eq)]
pub enum OracleResponse {
    Sync,
    Sample {
        interface: String,
        leaf: Leaf,
        value: u64,
        timestamp_ns: u64,
    },
}

#[allow(deprecated)]
pub fn oracle_parse(frame: &[u8]) -> Result<OracleResponse, &'static str> {
    if frame.len() > SPEC_MAX_FRAME_BYTES {
        return Err("oversized");
    }
    let decoded = SubscribeResponse::decode(frame).map_err(|_| "decode")?;
    if !decoded.extension.is_empty() {
        return Err("extension");
    }
    let notif = match decoded.response {
        Some(Body::SyncResponse(true)) => return Ok(OracleResponse::Sync),
        Some(Body::Update(notif)) => notif,
        _ => return Err("unsupported response"),
    };
    let timestamp_ns = u64::try_from(notif.timestamp)
        .ok()
        .filter(|&ns| ns > 0)
        .ok_or("timestamp")?;
    if !notif.delete.is_empty() || notif.update.len() != 1 {
        return Err("delete or multi-update");
    }
    let mut elems = Vec::new();
    if let Some(prefix) = &notif.prefix {
        validate_oracle_path(prefix)?;
        elems.extend(prefix.elem.iter());
    }
    let upd = &notif.update[0];
    if upd.value.is_some() {
        return Err("legacy value");
    }
    let rel = upd.path.as_ref().ok_or("missing path")?;
    validate_oracle_path(rel)?;
    elems.extend(rel.elem.iter());

    let (interface, leaf) = match elems.as_slice() {
        [e0, e1, e2, e3]
            if e0.name == "interfaces"
                && e0.key.is_empty()
                && e1.name == "interface"
                && e2.name == "state"
                && e2.key.is_empty()
                && e3.name == "mtu"
                && e3.key.is_empty() =>
        {
            (oracle_iface_key(&e1.key)?, Leaf::Mtu)
        }
        [e0, e1, e2, e3, e4]
            if e0.name == "interfaces"
                && e0.key.is_empty()
                && e1.name == "interface"
                && e2.name == "state"
                && e2.key.is_empty()
                && e3.name == "counters"
                && e3.key.is_empty()
                && e4.key.is_empty() =>
        {
            let leaf = match e4.name.as_str() {
                "in-octets" => Leaf::InOctets,
                "out-octets" => Leaf::OutOctets,
                _ => return Err("unsupported leaf"),
            };
            (oracle_iface_key(&e1.key)?, leaf)
        }
        _ => return Err("unsupported path"),
    };

    let Some(TypedValue {
        value: Some(Value::UintVal(value)),
    }) = upd.val
    else {
        return Err("unsupported value");
    };
    if leaf == Leaf::Mtu && value > u64::from(u16::MAX) {
        return Err("mtu range");
    }
    Ok(OracleResponse::Sample {
        interface,
        leaf,
        value,
        timestamp_ns,
    })
}

#[allow(deprecated)]
fn validate_oracle_path(path: &GnmiPath) -> Result<(), &'static str> {
    if !path.element.is_empty() {
        return Err("legacy element");
    }
    if !(path.origin.is_empty() || path.origin == "openconfig") {
        return Err("origin");
    }
    if !path.target.is_empty() {
        return Err("target");
    }
    Ok(())
}

fn oracle_iface_key(keys: &HashMap<String, String>) -> Result<String, &'static str> {
    if keys.len() != 1 {
        return Err("key count");
    }
    Ok(keys.get("name").ok_or("missing name")?.clone())
}

pub fn to_oracle(response: Response<'_>) -> OracleResponse {
    match response {
        Response::Sync => OracleResponse::Sync,
        Response::Sample(sample) => OracleResponse::Sample {
            interface: sample.interface.to_owned(),
            leaf: sample.leaf,
            value: sample.value,
            timestamp_ns: sample.timestamp_ns,
        },
    }
}

pub fn draw_valid_interface(tc: &TestCase) -> String {
    match tc.draw(gs::integers::<u8>().max_value(5)) {
        0 => {
            let slot = tc.draw(gs::integers::<u8>().max_value(32));
            let port = tc.draw(gs::integers::<u8>().max_value(64));
            let sub = tc.draw(gs::integers::<u8>().max_value(16));
            format!("Ethernet{slot}/{port}.{sub}")
        }
        1 => {
            let a = tc.draw(gs::integers::<u8>().max_value(15));
            let b = tc.draw(gs::integers::<u8>().max_value(15));
            let c = tc.draw(gs::integers::<u8>().max_value(63));
            format!("et-{a}/{b}/{c}")
        }
        2 => {
            let port = tc.draw(gs::integers::<u16>().max_value(4095));
            format!("Port {port}/0")
        }
        3 => {
            let ch = [b'a', b'Z', b'0', b'9', b'/', b'-', b'_'][usize::from(
                tc.draw(gs::integers::<u8>().max_value(6)),
            )];
            String::from(ch as char)
        }
        4 => {
            let mut key = String::with_capacity(SPEC_MAX_INTERFACE_BYTES);
            key.push_str("port/1/");
            while key.len() < SPEC_MAX_INTERFACE_BYTES {
                key.push('a');
            }
            key
        }
        _ => {
            let suffix = tc.draw(gs::integers::<u16>());
            format!("uplink/é-界/{suffix}")
        }
    }
}

pub fn draw_distinct_slash_interfaces(tc: &TestCase) -> (String, String) {
    let slot = tc.draw(gs::integers::<u8>().max_value(31));
    let port = tc.draw(gs::integers::<u8>().max_value(63));
    match tc.draw(gs::integers::<u8>().max_value(2)) {
        0 => (
            format!("Ethernet{slot}/{port}"),
            format!("Ethernet{slot}/{port}/0"),
        ),
        1 => (
            format!("et-0/{slot}/{port}"),
            format!("et-0/{slot}/{}", u16::from(port) + 1),
        ),
        _ => (
            format!("port/{slot}/{port}"),
            format!("port/{slot}{port}"),
        ),
    }
}

pub fn draw_invalid_interface(tc: &TestCase) -> String {
    let valid = draw_valid_interface(tc);
    match tc.draw(gs::integers::<u8>().max_value(9)) {
        0 => String::new(),
        1 => "*".into(),
        2 => format!(" {valid}"),
        3 => format!("{valid} "),
        4 => format!("\u{2003}{valid}"),
        5 => format!("{valid}\u{00a0}"),
        6 => "   ".into(),
        7 => format!("{valid}\t"),
        8 => format!("{valid}\u{0000}"),
        _ => "z".repeat(SPEC_MAX_INTERFACE_BYTES + 1),
    }
}

pub fn draw_u64_boundary(tc: &TestCase, leaf: Leaf) -> u64 {
    if leaf == Leaf::Mtu {
        return match tc.draw(gs::integers::<u8>().max_value(4)) {
            0 => 0,
            1 => 1,
            2 => 1500,
            3 => u64::from(u16::MAX),
            _ => u64::from(tc.draw(gs::integers::<u16>())),
        };
    }
    match tc.draw(gs::integers::<u8>().max_value(9)) {
        0 => 0,
        1 => 1,
        2 => u64::from(u16::MAX),
        3 => (1u64 << 53) - 1,
        4 => 1u64 << 53,
        5 => (1u64 << 53) + 1,
        6 => i64::MAX as u64,
        7 => (i64::MAX as u64) + 1,
        8 => u64::MAX,
        _ => tc.draw(gs::integers::<u64>()),
    }
}

pub fn draw_timestamp(tc: &TestCase) -> i64 {
    match tc.draw(gs::integers::<u8>().max_value(4)) {
        0 => 1,
        1 => 1_700_000_000_000_000_000,
        2 => i64::MAX - 1,
        3 => i64::MAX,
        _ => tc.draw(gs::integers::<i64>().min_value(1).max_value(i64::MAX)),
    }
}

pub fn draw_leaf(tc: &TestCase) -> (Leaf, &'static str, usize) {
    match tc.draw(gs::integers::<u8>().max_value(2)) {
        0 => (Leaf::InOctets, "in-octets", 5),
        1 => (Leaf::OutOctets, "out-octets", 5),
        _ => (Leaf::Mtu, "mtu", 4),
    }
}

pub fn build_elems(interface: &str, leaf_name: &str) -> Vec<PathElem> {
    let mut names = vec!["interfaces", "interface", "state"];
    if leaf_name != "mtu" {
        names.push("counters");
    }
    names.push(leaf_name);
    let mut elems: Vec<_> = names
        .into_iter()
        .map(|name| PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    elems[1].key.insert("name".into(), interface.into());
    elems
}

pub fn wrap_notification(notif_bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(notif_bytes.len() + 8);
    encode_key(1, WireType::LengthDelimited, &mut out);
    encode_varint(notif_bytes.len() as u64, &mut out);
    out.extend_from_slice(notif_bytes);
    out
}

pub fn encode_unknown_field(tag: u32, payload: &[u8], out: &mut Vec<u8>) {
    encode_key(tag, WireType::LengthDelimited, out);
    encode_varint(payload.len() as u64, out);
    out.extend_from_slice(payload);
}

pub fn frame_for(notif: Notification) -> Vec<u8> {
    SubscribeResponse {
        response: Some(Body::Update(notif)),
        ..Default::default()
    }
    .encode_to_vec()
}

pub fn single_update(timestamp: i64, elems: Vec<PathElem>, value: u64) -> Vec<u8> {
    frame_for(Notification {
        timestamp,
        update: vec![Update {
            path: Some(GnmiPath {
                origin: "openconfig".into(),
                elem: elems,
                ..Default::default()
            }),
            val: Some(TypedValue {
                value: Some(Value::UintVal(value)),
            }),
            ..Default::default()
        }],
        ..Default::default()
    })
}
