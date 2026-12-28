use crate::update_capnp;
use capnp::{message::ReaderOptions, serialize};
use chrono::{TimeZone, Utc};
use serde_json::{Map, Value};
use std::io::Cursor;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

pub(crate) fn decode_capnp_payload(bytes: &[u8]) -> anyhow::Result<Value> {
    let mut cursor = Cursor::new(bytes);
    let reader = serialize::read_message(&mut cursor, ReaderOptions::new())
        .map_err(|err| anyhow::anyhow!("failed to read Cap'n Proto message: {err}"))?;
    let update = reader
        .get_root::<update_capnp::update::Reader>()
        .map_err(|err| anyhow::anyhow!("failed to read Cap'n Proto update root: {err}"))?;

    let router_addr = decode_ip(update.get_router_addr().unwrap_or_default())
        .map(|ip| ip.to_string())
        .ok_or_else(|| anyhow::anyhow!("missing or invalid routerAddr"))?;
    let peer_addr = decode_ip(update.get_peer_addr().unwrap_or_default())
        .map(|ip| ip.to_string())
        .ok_or_else(|| anyhow::anyhow!("missing or invalid peerAddr"))?;
    let prefix_addr = decode_ip(update.get_prefix_addr().unwrap_or_default())
        .map(|ip| ip.to_string())
        .ok_or_else(|| anyhow::anyhow!("missing or invalid prefixAddr"))?;

    let mut payload = Map::new();
    payload.insert(
        "time_received_ns".to_string(),
        Value::String(nanos_to_iso8601(update.get_time_received_ns())),
    );
    payload.insert(
        "time_bmp_header_ns".to_string(),
        Value::String(nanos_to_iso8601(update.get_time_bmp_header_ns())),
    );
    payload.insert("router_addr".to_string(), Value::String(router_addr));
    payload.insert("peer_addr".to_string(), Value::String(peer_addr));
    payload.insert(
        "peer_asn".to_string(),
        Value::Number(serde_json::Number::from(update.get_peer_asn() as u64)),
    );
    payload.insert("prefix_addr".to_string(), Value::String(prefix_addr));
    payload.insert(
        "prefix_len".to_string(),
        Value::Number(serde_json::Number::from(update.get_prefix_len() as u64)),
    );
    payload.insert(
        "path_id".to_string(),
        if update.get_has_path_id() {
            Value::Number(serde_json::Number::from(update.get_path_id() as u64))
        } else {
            Value::Null
        },
    );
    payload.insert("announced".to_string(), Value::Bool(update.get_announced()));
    payload.insert("synthetic".to_string(), Value::Bool(update.get_synthetic()));

    Ok(Value::Object(payload))
}

fn decode_ip(bytes: &[u8]) -> Option<IpAddr> {
    match bytes.len() {
        4 => Some(IpAddr::V4(Ipv4Addr::new(
            bytes[0], bytes[1], bytes[2], bytes[3],
        ))),
        16 => {
            let mut octets = [0u8; 16];
            octets.copy_from_slice(bytes);
            let v6 = Ipv6Addr::from(octets);
            Some(
                v6.to_ipv4_mapped()
                    .map(IpAddr::V4)
                    .unwrap_or(IpAddr::V6(v6)),
            )
        }
        _ => None,
    }
}

fn nanos_to_iso8601(ns: u64) -> String {
    let secs = (ns / 1_000_000_000) as i64;
    let nanos = (ns % 1_000_000_000) as u32;
    Utc.timestamp_opt(secs, nanos)
        .single()
        .map(|dt| dt.to_rfc3339_opts(chrono::SecondsFormat::Nanos, true))
        .unwrap_or_else(|| "1970-01-01T00:00:00Z".to_string())
}

