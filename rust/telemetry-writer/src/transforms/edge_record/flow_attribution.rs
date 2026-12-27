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

//! Contract `serviceradar.netprobe.flow_attribution` (`FlowAttributionEventBatch`),
//! matching Elixir `ServiceRadar.FlowAttribution.EventRows.from_event/3` and the
//! column caps applied by `ServiceRadar.FlowAttribution.Observations`.

use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

use crate::arena::{RowError, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::sink_for;
use crate::transforms::ids::{encode_hex_lower, md5_digest};
use crate::transforms::logs::wire::{
    WIRE_LEN_DELIM, WIRE_VARINT, WireReader, read_string_map_entry,
};

use super::envelope::{DecodeResult, read_i64, read_u32, wire_err};

const WORKLOAD_IDENTITY_MAX_BYTES: usize = 1_048_576;
const EXECUTABLE_OWNERSHIP_MAX_BYTES: usize = 65_533;
const PACKAGE_IDENTITY_DOMAIN: &[u8] = b"serviceradar.endpoint-package-identity.v1";

/// One validated observation row for `flow_process_attribution_observations`.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct AttributionRow {
    pub(super) observed_us: i64,
    pub(super) proto: i32,
    pub(super) local_ip: String,
    pub(super) local_port: i32,
    pub(super) remote_ip: String,
    pub(super) remote_port: i32,
    pub(super) attribution_key: String,
    pub(super) pid: Option<i32>,
    pub(super) comm: Option<String>,
    pub(super) cmdline: Option<String>,
    pub(super) uid: Option<i64>,
    pub(super) container_id: Option<String>,
    pub(super) workload_identity: Option<String>,
    pub(super) executable_ownership: Option<String>,
}

/// IANA protocol number for a transport name (`EventRows.transport_to_proto/1`).
pub(super) fn transport_to_proto(transport: &str) -> Option<i32> {
    match transport.to_lowercase().as_str() {
        "tcp" => Some(6),
        "udp" => Some(17),
        "icmp" => Some(1),
        "icmp6" | "icmpv6" | "ipv6-icmp" => Some(58),
        _ => None,
    }
}

/// Lowercase hex MD5 of the socket identity joined with `0x1f`
/// (`EventRows.put_attribution_key/1`).
pub(super) fn attribution_key(
    agent_id: &str,
    proto: i32,
    local_ip: &str,
    local_port: i32,
    remote_ip: &str,
    remote_port: i32,
) -> String {
    let joined = format!(
        "{agent_id}\x1f{proto}\x1f{local_ip}\x1f{local_port}\x1f{remote_ip}\x1f{remote_port}"
    );
    let digest = md5_digest(joined.as_bytes());
    let mut hex = [0u8; 32];
    encode_hex_lower(&digest, &mut hex);
    String::from_utf8_lossy(&hex).into_owned()
}

fn truncate_utf8(s: &str, max: usize) -> &str {
    if s.len() <= max {
        return s;
    }
    let mut end = max;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

fn blank_to_none(s: &str, max: usize) -> Option<String> {
    (!s.is_empty()).then(|| truncate_utf8(s, max).to_owned())
}

fn put_str(m: &mut Map<String, Value>, key: &str, v: &str) {
    if !v.is_empty() {
        m.insert(key.to_owned(), json!(v));
    }
}

fn put_pos(m: &mut Map<String, Value>, key: &str, v: u64) {
    if v > 0 {
        m.insert(key.to_owned(), json!(v));
    }
}

fn encode_object(m: Map<String, Value>, max: usize) -> DecodeResult<Option<String>> {
    if m.is_empty() {
        return Ok(None);
    }
    let encoded = serde_json::to_string(&Value::Object(m)).map_err(|_| "json encode failed")?;
    if encoded.len() > max {
        return Err("observation_exceeds_max_payload");
    }
    Ok(Some(encoded))
}

fn decode_workload_identity(bytes: &[u8]) -> DecodeResult<Option<String>> {
    let mut m = Map::new();
    let mut labels = Map::new();
    let mut annotations = Map::new();
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1..=8 | 10..=13, WIRE_LEN_DELIM) => {
                let key = match f {
                    1 => "pod_sandbox_id",
                    2 => "pod_name",
                    3 => "pod_namespace",
                    4 => "pod_uid",
                    5 => "container_id",
                    6 => "container_name",
                    7 => "image",
                    8 => "image_ref",
                    10 => "cgroup_path",
                    11 => "runtime_source",
                    12 => "confidence",
                    _ => "degradation_reason",
                };
                put_str(&mut m, key, r.read_str().map_err(wire_err)?);
            }
            (9, WIRE_VARINT) => put_pos(&mut m, "runtime_pid", u64::from(read_u32(&mut r)?)),
            (14 | 15, WIRE_LEN_DELIM) => {
                let (k, v) = read_string_map_entry(r.read_len_delimited().map_err(wire_err)?)
                    .map_err(wire_err)?;
                let target = if f == 14 {
                    &mut labels
                } else {
                    &mut annotations
                };
                target.insert(k.to_owned(), json!(v));
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    if !labels.is_empty() {
        m.insert("labels".into(), Value::Object(labels));
    }
    if !annotations.is_empty() {
        m.insert("annotations".into(), Value::Object(annotations));
    }
    encode_object(m, WORKLOAD_IDENTITY_MAX_BYTES)
}

fn normalized(v: Option<&str>) -> Option<String> {
    v.map(|s| s.trim().to_lowercase())
}

fn base64url_nopad(input: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let n = chunk
            .iter()
            .enumerate()
            .fold(0u32, |acc, (i, &b)| acc | (u32::from(b) << (16 - 8 * i)));
        for i in 0..=chunk.len() {
            out.push(T[((n >> (18 - 6 * i)) & 0x3f) as usize] as char);
        }
    }
    out
}

/// `EndpointPackageAssessmentIdentity.key/1` over the package fields of an
/// executable ownership reference (absent values are `None`).
pub(super) fn package_identity_key(fields: &[Option<&str>; 9]) -> String {
    let [
        scope,
        ptype,
        manager,
        namespace,
        release,
        ecosystem,
        binary,
        source,
        arch,
    ] = fields;
    let binary_n = normalized(*binary);
    let values = [
        Some(normalized(*scope).unwrap_or_else(|| "host".to_owned())),
        normalized(*ptype),
        normalized(*manager),
        normalized(*namespace),
        normalized(*release),
        normalized(*ecosystem),
        binary_n.clone(),
        source.map_or(binary_n, |s| Some(s.trim().to_lowercase())),
        normalized(*arch),
    ];
    let mut hasher = Sha256::new();
    hasher.update(PACKAGE_IDENTITY_DOMAIN);
    hasher.update([0u8]);
    for v in &values {
        match v {
            None => hasher.update([0u8]),
            Some(s) => {
                hasher.update([1u8]);
                hasher.update((s.len() as u32).to_be_bytes());
                hasher.update(s.as_bytes());
            }
        }
    }
    format!("pkgid:v1:{}", base64url_nopad(&hasher.finalize()))
}

fn enum_suffix(v: u64, names: &[&'static str]) -> Option<&'static str> {
    usize::try_from(v)
        .ok()
        .and_then(|i| names.get(i).copied())
        .filter(|s| !s.is_empty())
}

const PACKAGE_FIELDS: [&str; 9] = [
    "package_type",
    "package_manager",
    "namespace",
    "release",
    "ecosystem",
    "binary_package",
    "source_package",
    "architecture",
    "installed_version",
];

fn decode_executable_ownership(bytes: &[u8]) -> DecodeResult<Option<String>> {
    let (mut state, mut resolver) = (0u64, 0u64);
    let mut strs: [&str; 12] = [""; 12];
    let (mut path, mut dev, mut inode) = ("", 0u64, 0u64);
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_VARINT) => state = r.read_varint().map_err(wire_err)?,
            (2..=12, WIRE_LEN_DELIM) => strs[(f - 1) as usize] = r.read_str().map_err(wire_err)?,
            (13, WIRE_VARINT) => resolver = r.read_varint().map_err(wire_err)?,
            (14, WIRE_LEN_DELIM) => path = r.read_str().map_err(wire_err)?,
            (15, WIRE_VARINT) => dev = r.read_varint().map_err(wire_err)?,
            (16, WIRE_VARINT) => inode = r.read_varint().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    let state = enum_suffix(
        state,
        &[
            "",
            "resolved",
            "unknown",
            "not_permitted",
            "not_found",
            "unsupported_db",
        ],
    );
    let mut m = Map::new();
    if let Some(s) = state {
        m.insert("resolution_state".into(), json!(s));
    }
    put_str(&mut m, "detail", strs[1]);
    put_str(&mut m, "source_scope", strs[2]);
    if let Some(res) = enum_suffix(resolver, &["", "dpkg", "rpm", "apk"]) {
        m.insert("resolver".into(), json!(res));
    }
    put_str(&mut m, "executable_path", path);
    put_pos(&mut m, "executable_dev", dev);
    put_pos(&mut m, "executable_inode", inode);
    if state == Some("resolved") {
        let pkg: Vec<Option<&str>> = strs[3..12]
            .iter()
            .map(|s| (!s.is_empty()).then_some(*s))
            .collect();
        for (name, v) in PACKAGE_FIELDS.iter().zip(&pkg) {
            if let Some(v) = v {
                m.insert((*name).to_owned(), json!(v));
            }
        }
        let scope = (!strs[2].is_empty()).then_some(strs[2]);
        let key = package_identity_key(&[
            scope, pkg[0], pkg[1], pkg[2], pkg[3], pkg[4], pkg[5], pkg[6], pkg[7],
        ]);
        m.insert("package_identity_key".into(), json!(key));
    }
    encode_object(m, EXECUTABLE_OWNERSHIP_MAX_BYTES)
}

fn decode_event(
    bytes: &[u8],
    agent_id: &str,
    received_at_us: i64,
) -> DecodeResult<Option<AttributionRow>> {
    let (mut local_ip, mut remote_ip, mut transport, mut comm, mut container) =
        ("", "", "", "", "");
    let (mut local_port, mut remote_port, mut pid, mut uid) = (0u32, 0u32, 0u32, 0u32);
    let mut cmdline: Vec<&str> = Vec::new();
    let mut observed_ns = 0i64;
    let (mut workload, mut ownership) = (None, None);
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_LEN_DELIM) => local_ip = r.read_str().map_err(wire_err)?,
            (2, WIRE_VARINT) => local_port = read_u32(&mut r)?,
            (3, WIRE_LEN_DELIM) => remote_ip = r.read_str().map_err(wire_err)?,
            (4, WIRE_VARINT) => remote_port = read_u32(&mut r)?,
            (5, WIRE_LEN_DELIM) => transport = r.read_str().map_err(wire_err)?,
            (6, WIRE_VARINT) => pid = read_u32(&mut r)?,
            (8, WIRE_VARINT) => uid = read_u32(&mut r)?,
            (10, WIRE_LEN_DELIM) => comm = r.read_str().map_err(wire_err)?,
            (11, WIRE_LEN_DELIM) => cmdline.push(r.read_str().map_err(wire_err)?),
            (12, WIRE_LEN_DELIM) => container = r.read_str().map_err(wire_err)?,
            (13, WIRE_VARINT) => observed_ns = read_i64(&mut r)?,
            (20, WIRE_LEN_DELIM) => {
                workload = decode_workload_identity(r.read_len_delimited().map_err(wire_err)?)?
            }
            (21, WIRE_LEN_DELIM) => {
                ownership = decode_executable_ownership(r.read_len_delimited().map_err(wire_err)?)?
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    let Some(proto) = transport_to_proto(transport) else {
        return Ok(None);
    };
    if local_ip.is_empty() || remote_ip.is_empty() {
        return Ok(None);
    }
    let local_port = i32::try_from(local_port).map_err(|_| "local_port out of range")?;
    let remote_port = i32::try_from(remote_port).map_err(|_| "remote_port out of range")?;
    let observed_us = if observed_ns > 0 {
        observed_ns / 1_000
    } else {
        received_at_us
    };
    let joined = cmdline.join(" ");
    Ok(Some(AttributionRow {
        observed_us,
        proto,
        local_ip: truncate_utf8(local_ip, 64).to_owned(),
        local_port,
        remote_ip: truncate_utf8(remote_ip, 64).to_owned(),
        remote_port,
        attribution_key: attribution_key(
            agent_id,
            proto,
            local_ip,
            local_port,
            remote_ip,
            remote_port,
        ),
        pid: (pid > 0).then(|| i32::try_from(pid).ok()).flatten(),
        comm: blank_to_none(comm, 256),
        cmdline: blank_to_none(&joined, 65_533),
        uid: (uid > 0).then_some(i64::from(uid)),
        container_id: blank_to_none(container, 256),
        workload_identity: workload,
        executable_ownership: ownership,
    }))
}

/// Decodes and validates the whole batch; events without a known transport
/// or both endpoint addresses carry no socket identity and are skipped, as
/// `EventRows.from_event/3` does.
pub(super) fn decode_flow_attribution_batch(
    bytes: &[u8],
    agent_id: &str,
    received_at_us: i64,
) -> DecodeResult<Vec<AttributionRow>> {
    let mut rows = Vec::new();
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        if (f, wt) == (1, WIRE_LEN_DELIM) {
            let ev = r.read_len_delimited().map_err(wire_err)?;
            if let Some(row) = decode_event(ev, agent_id, received_at_us)? {
                rows.push(row);
            }
        } else {
            r.skip(wt).map_err(wire_err)?;
        }
    }
    Ok(rows)
}

pub(super) fn store_flow_attribution(
    rows: &[AttributionRow],
    agent_id: &str,
    partition: &str,
    msg_idx: u32,
    sinks: &mut [TableRowSink],
) -> Result<(), RowError> {
    let Some(sink) = sink_for(sinks, TableId::FlowProcessAttributionObservations) else {
        return Ok(());
    };
    let partition = truncate_utf8(partition, 128);
    let agent = (!agent_id.is_empty()).then(|| truncate_utf8(agent_id, 256));
    for row in rows {
        sink.begin_row(msg_idx);
        sink.push_timestamp_micros(row.observed_us);
        sink.push_str(partition);
        sink.push_i32(row.proto);
        sink.push_str(&row.local_ip);
        sink.push_i32(row.local_port);
        sink.push_str(&row.remote_ip);
        sink.push_i32(row.remote_port);
        sink.push_opt_str(agent);
        sink.push_str(&row.attribution_key);
        sink.push_opt_i32(row.pid);
        sink.push_opt_str(row.comm.as_deref());
        sink.push_opt_str(row.cmdline.as_deref());
        sink.push_opt_i64(row.uid);
        sink.push_opt_str(row.container_id.as_deref());
        sink.push_opt_json_raw(row.workload_identity.as_deref());
        sink.push_opt_json_raw(row.executable_ownership.as_deref());
        sink.end_row()?;
    }
    Ok(())
}
