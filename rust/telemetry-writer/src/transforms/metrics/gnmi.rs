// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-allocation writer boundary validation for gNMI `serviceradar.metric.v1`
//! batches (`openspec/changes/add-gnmi-collector/design.md` §5).

use serviceradar_telemetry_proto::partition::{BLOCK_COUNT, block_for_key};

use crate::transforms::TransformOutcome;
use crate::transforms::logs::wire;

const SCHEMA_V1: &str = "serviceradar.metric.v1";
const MAX_ID_BYTES: usize = 128;
const MAX_B64_TOKEN_LEN: usize = 171; // ceil(128 * 4 / 3)
const KIND_GAUGE: u64 = 1;
const KIND_SUM: u64 = 2;
const TEMPORALITY_CUMULATIVE: u64 = 2;
const VALUE_TYPE_UINT64: u64 = 3;

const fn err(reason: &'static str, detail: &'static str) -> GnmiError {
    GnmiError(reason, detail)
}

/// Stack-allocated decoded identities from `metrics.v1.bNNN.gnmi.<p>.<c>.<d>`.
pub(super) struct RouteBuf {
    parts: [[u8; MAX_ID_BYTES]; 3],
    lens: [usize; 3],
}

impl RouteBuf {
    pub(super) const fn new() -> Self {
        Self {
            parts: [[0; MAX_ID_BYTES]; 3],
            lens: [0; 3],
        }
    }

    #[inline]
    fn part(&self, i: usize) -> &str {
        simdutf8::basic::from_utf8(&self.parts[i][..self.lens[i]]).unwrap_or("")
    }

    #[inline]
    pub(super) fn partition(&self) -> &str {
        self.part(0)
    }
    #[inline]
    pub(super) fn collector(&self) -> &str {
        self.part(1)
    }
    #[inline]
    pub(super) fn device(&self) -> &str {
        self.part(2)
    }
}

#[derive(Clone, Copy)]
pub(super) struct GnmiError(&'static str, &'static str);

impl GnmiError {
    pub(super) fn into_outcome(self) -> TransformOutcome {
        TransformOutcome::DeadLetter {
            reason: self.0.into(),
            detail: self.1.into(),
        }
    }
}

impl From<wire::WireError> for GnmiError {
    fn from(_: wire::WireError) -> Self {
        err("invalid_metric_batch_protobuf", "malformed gNMI protobuf")
    }
}

#[inline]
pub(super) fn reject_edge_route() -> TransformOutcome {
    err(
        "invalid_gnmi_subject",
        "gnmi source is not allowed on edge-projected subjects",
    )
    .into_outcome()
}

/// Returns true when the physical subject claims a gNMI route or the payload
/// claims `ingest_identity.source == "gnmi"`.
#[inline]
pub(super) fn is_gnmi(subject: &str, payload_source: &str) -> bool {
    if payload_source == "gnmi" || subject == "metrics.gnmi" || subject.starts_with("metrics.gnmi.")
    {
        return true;
    }
    subject
        .strip_prefix("metrics.v1.b")
        .and_then(|rest| rest.split_once('.'))
        .is_some_and(|(_, tail)| tail == "gnmi" || tail.starts_with("gnmi."))
}

/// Validates physical subject authority, envelope identity/resource invariants,
/// and every metric/point in `payload` with zero heap allocation.
pub(super) fn validate(
    subject: &str,
    payload: &[u8],
    route: &mut RouteBuf,
) -> Result<(), GnmiError> {
    parse_subject(subject, route)?;
    validate_payload(payload, route)
}

fn parse_subject(subject: &str, route: &mut RouteBuf) -> Result<(), GnmiError> {
    let bad = err(
        "invalid_gnmi_subject",
        "expected metrics.v1.bNNN.gnmi.<p>.<c>.<d>",
    );
    let (block_str, after_block) = subject
        .strip_prefix("metrics.v1.b")
        .and_then(|r| r.split_once('.'))
        .ok_or(bad)?;
    let bb = block_str.as_bytes();
    if bb.len() != 3 || !bb.iter().all(u8::is_ascii_digit) {
        return Err(bad);
    }
    let block =
        u16::from(bb[0] - b'0') * 100 + u16::from(bb[1] - b'0') * 10 + u16::from(bb[2] - b'0');
    let (p, rest) = after_block
        .strip_prefix("gnmi.")
        .and_then(|t| t.split_once('.'))
        .ok_or(bad)?;
    let (c, d) = rest.split_once('.').ok_or(bad)?;
    if block >= u16::from(BLOCK_COUNT) || d.contains('.') {
        return Err(bad);
    }
    for (i, tok) in [p, c, d].into_iter().enumerate() {
        route.lens[i] = decode_id_token(tok, &mut route.parts[i])?;
    }
    if block != u16::from(block_for_key(route.device())) {
        return Err(err(
            "gnmi_block_mismatch",
            "subject block does not match device_id",
        ));
    }
    Ok(())
}

fn decode_id_token(input: &str, out: &mut [u8; MAX_ID_BYTES]) -> Result<usize, GnmiError> {
    let bad = err("invalid_gnmi_subject", "invalid unpadded base64url token");
    let bytes = input.as_bytes();
    if bytes.is_empty() || bytes.len() > MAX_B64_TOKEN_LEN || bytes.len() % 4 == 1 {
        return Err(bad);
    }
    let mut n = 0usize;
    for chunk in bytes.chunks(4) {
        let mut v = [0u8; 4];
        for (slot, &b) in v.iter_mut().zip(chunk) {
            *slot = b64(b, bad)?;
        }
        let out_n = chunk.len() - 1;
        if n + out_n > MAX_ID_BYTES
            || (chunk.len() == 2 && v[1] & 0x0f != 0)
            || (chunk.len() == 3 && v[2] & 0x03 != 0)
        {
            return Err(bad);
        }
        let triple = [
            (v[0] << 2) | (v[1] >> 4),
            (v[1] << 4) | (v[2] >> 2),
            (v[2] << 6) | v[3],
        ];
        out[n..n + out_n].copy_from_slice(&triple[..out_n]);
        n += out_n;
    }
    let decoded = simdutf8::basic::from_utf8(&out[..n]).map_err(|_| bad)?;
    is_valid_text(decoded).then_some(n).ok_or(bad)
}

#[inline]
fn b64(b: u8, bad: GnmiError) -> Result<u8, GnmiError> {
    match b {
        b'A'..=b'Z' => Ok(b - b'A'),
        b'a'..=b'z' => Ok(b - b'a' + 26),
        b'0'..=b'9' => Ok(b - b'0' + 52),
        b'-' => Ok(62),
        b'_' => Ok(63),
        _ => Err(bad),
    }
}

#[inline]
fn is_valid_text(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > MAX_ID_BYTES {
        return false;
    }
    for &b in bytes {
        if b >= 0x80 {
            return s.trim() == s && !s.chars().any(char::is_control);
        }
        if b < 0x20 || b == 0x7f {
            return false;
        }
    }
    bytes[0] != b' ' && bytes[bytes.len() - 1] != b' '
}

#[inline]
fn is_dup(seen: &mut u16, tag: u32) -> bool {
    let bit = 1u16 << tag;
    let dup = *seen & bit != 0;
    *seen |= bit;
    dup
}

#[inline]
fn is_reserved_key(key: &str) -> bool {
    matches!(
        key,
        "source"
            | "payload_kind"
            | "producer_id"
            | "producer_kind"
            | "partition"
            | "device_id"
            | "agent_id"
            | "gateway_id"
            | "target_device_ip"
            | "host"
            | "target"
            | "host_id"
            | "interface_uid"
            | "non_numeric"
            | "series_identity_hint"
            | "schema"
            | "kind"
            | "temporality"
            | "ingress_id"
            | "raw_value"
            | "raw_value_type"
            | "reset_anchor"
            | "is_monotonic"
            | "counter_width"
            | "ingress_timestamp_unix_nano"
            | "start_time_unix_nano"
    )
}

fn check_map_entry(bytes: &[u8]) -> Result<(&str, &str), GnmiError> {
    let (k, v) = wire::read_string_map_entry(bytes)?;
    if is_reserved_key(k) {
        return Err(err("gnmi_reserved_tag", "reserved key in gNMI map"));
    }
    Ok((k, v))
}

fn validate_payload(payload: &[u8], route: &RouteBuf) -> Result<(), GnmiError> {
    let mut batch = wire::WireReader::new(payload);
    let (mut seen, mut metrics) = (0u16, 0usize);
    while let Some((tag, wt)) = batch.next_tag()? {
        if matches!(tag, 1..=3) && (wt != wire::WIRE_LEN_DELIM || is_dup(&mut seen, tag)) {
            return Err(err("invalid_gnmi_envelope", "duplicate envelope field"));
        }
        match (tag, wt) {
            (1, wire::WIRE_LEN_DELIM) if batch.read_str()? != SCHEMA_V1 => {
                return Err(err("invalid_gnmi_envelope", "invalid schema"));
            }
            (2, wire::WIRE_LEN_DELIM) => validate_resource(batch.read_len_delimited()?, route)?,
            (3, wire::WIRE_LEN_DELIM) => validate_identity(batch.read_len_delimited()?, route)?,
            (20, wire::WIRE_LEN_DELIM) => {
                validate_metric(batch.read_len_delimited()?)?;
                metrics += 1;
            }
            (1, wire::WIRE_LEN_DELIM) => {}
            _ => batch.skip(wt)?,
        }
    }
    if seen & 0b1110 != 0b1110 || metrics == 0 {
        return Err(err("invalid_gnmi_envelope", "incomplete gNMI batch"));
    }
    Ok(())
}

fn validate_resource(bytes: &[u8], route: &RouteBuf) -> Result<(), GnmiError> {
    let mut r = wire::WireReader::new(bytes);
    let (mut partition, mut device_id) = ("", "");
    let mut seen = 0u16;
    while let Some((tag, wt)) = r.next_tag()? {
        if matches!(tag, 1..=10) && (wt != wire::WIRE_LEN_DELIM || is_dup(&mut seen, tag)) {
            return Err(err("gnmi_resource_conflict", "duplicate resource field"));
        }
        match (tag, wt) {
            (1 | 2 | 4..=8 | 10, wire::WIRE_LEN_DELIM) if !r.read_str()?.is_empty() => {
                return Err(err("gnmi_resource_conflict", "disallowed resource field"));
            }
            (1 | 2 | 4..=8 | 10, wire::WIRE_LEN_DELIM) => {}
            (3, wire::WIRE_LEN_DELIM) => partition = r.read_str()?,
            (9, wire::WIRE_LEN_DELIM) => device_id = r.read_str()?,
            (20, wire::WIRE_LEN_DELIM) => {
                check_map_entry(r.read_len_delimited()?)?;
            }
            _ => r.skip(wt)?,
        }
    }
    if partition != route.partition() || device_id != route.device() {
        return Err(err("gnmi_resource_conflict", "resource mismatch"));
    }
    Ok(())
}

fn validate_identity(bytes: &[u8], route: &RouteBuf) -> Result<(), GnmiError> {
    let mut r = wire::WireReader::new(bytes);
    let mut fields = [""; 5];
    let mut seen = 0u16;
    while let Some((tag, wt)) = r.next_tag()? {
        if matches!(tag, 1..=5) && is_dup(&mut seen, tag) {
            return Err(err("gnmi_identity_conflict", "duplicate identity field"));
        }
        match (tag, wt) {
            (1..=5, wire::WIRE_LEN_DELIM) => fields[tag as usize - 1] = r.read_str()?,
            (20, wire::WIRE_LEN_DELIM) => {
                check_map_entry(r.read_len_delimited()?)?;
            }
            _ => r.skip(wt)?,
        }
    }
    if fields != ["gnmi", SCHEMA_V1, route.collector(), "collector", ""] {
        return Err(err("gnmi_identity_conflict", "identity mismatch"));
    }
    Ok(())
}

#[derive(Clone, Copy)]
enum Profile {
    Counter,
    Mtu,
}

fn validate_metric(bytes: &[u8]) -> Result<(), GnmiError> {
    let mut r = wire::WireReader::new(bytes);
    let (mut name, mut mtype, mut unit) = ("", "", "");
    let (mut kind, mut temp, mut width, mut points) = (0u64, 0u64, 0u64, 0usize);
    let (mut mono, mut scale, mut seen) = (false, 0.0f64, 0u16);
    let (mut inline, mut header_after_point) = (None, false);
    let resolve = |name, mtype, unit, kind, temp, width, mono, scale| {
        let profile = match name {
            "gnmi.interface.in_octets" | "gnmi.interface.out_octets" => Profile::Counter,
            "gnmi.interface.mtu" => Profile::Mtu,
            _ => return Err(err("invalid_gnmi_profile", "unsupported gNMI metric name")),
        };
        let ok = mtype == "gnmi"
            && unit == "By"
            && scale == 0.0
            && match profile {
                Profile::Counter => {
                    kind == KIND_SUM && temp == TEMPORALITY_CUMULATIVE && mono && width == 64
                }
                Profile::Mtu => kind == KIND_GAUGE && temp == 0 && !mono && width == 0,
            };
        ok.then_some(profile)
            .ok_or(err("invalid_gnmi_profile", "metric semantics mismatch"))
    };
    while let Some((tag, wt)) = r.next_tag()? {
        if matches!(tag, 1..=8) {
            if is_dup(&mut seen, tag) {
                return Err(err("invalid_gnmi_profile", "duplicate metric field"));
            }
            header_after_point |= points > 0;
        }
        match (tag, wt) {
            (1, wire::WIRE_LEN_DELIM) => name = r.read_str()?,
            (2, wire::WIRE_LEN_DELIM) => mtype = r.read_str()?,
            (3, wire::WIRE_VARINT) => kind = r.read_varint()?,
            (4, wire::WIRE_VARINT) => temp = r.read_varint()?,
            (5, wire::WIRE_VARINT) => mono = r.read_varint()? != 0,
            (6, wire::WIRE_LEN_DELIM) => unit = r.read_str()?,
            (7, wire::WIRE_FIXED64) => scale = r.read_f64()?,
            (8, wire::WIRE_VARINT) => width = r.read_varint()?,
            (20, wire::WIRE_LEN_DELIM) => {
                if points == 0 {
                    inline = resolve(name, mtype, unit, kind, temp, width, mono, scale).ok();
                }
                points += 1;
                if let Some(p) = inline {
                    validate_point(r.read_len_delimited()?, p)?;
                } else {
                    r.skip(wt)?;
                }
            }
            (30 | 31, wire::WIRE_LEN_DELIM) => {
                let (k, _) = check_map_entry(r.read_len_delimited()?)?;
                if k == "interface" {
                    return Err(err(
                        "invalid_gnmi_interface",
                        "interface must be a point attribute",
                    ));
                }
            }
            _ => r.skip(wt)?,
        }
    }
    let profile = resolve(name, mtype, unit, kind, temp, width, mono, scale)?;
    if points == 0 {
        return Err(err("invalid_gnmi_profile", "metric semantics mismatch"));
    }
    if inline.is_none() || header_after_point {
        let mut pr = wire::WireReader::new(bytes);
        while let Some((tag, wt)) = pr.next_tag()? {
            if tag == 20 && wt == wire::WIRE_LEN_DELIM {
                validate_point(pr.read_len_delimited()?, profile)?;
            } else {
                pr.skip(wt)?;
            }
        }
    }
    Ok(())
}

fn validate_point(bytes: &[u8], profile: Profile) -> Result<(), GnmiError> {
    let mut r = wire::WireReader::new(bytes);
    let (mut value, mut raw, mut raw_type, mut obs_ns) = (0.0f64, "", 0u64, 0u64);
    let (mut seen, mut seen_interface) = (0u16, false);
    while let Some((tag, wt)) = r.next_tag()? {
        if matches!(tag, 1..=9) && is_dup(&mut seen, tag) {
            return Err(err("invalid_gnmi_value", "duplicate point field"));
        }
        match (tag, wt) {
            (1, wire::WIRE_FIXED64) => value = r.read_f64()?,
            (2, wire::WIRE_LEN_DELIM) => raw = r.read_str()?,
            (3, wire::WIRE_VARINT) => raw_type = r.read_varint()?,
            (4, wire::WIRE_VARINT) => obs_ns = r.read_varint()?,
            (5, wire::WIRE_VARINT) if r.read_varint()? != 0 => {
                return Err(err("invalid_gnmi_profile", "disallowed point field"));
            }
            (7, wire::WIRE_VARINT) if r.read_varint()? != 0 => {
                return Err(err("invalid_gnmi_profile", "if_index must be unset"));
            }
            (5 | 7, wire::WIRE_VARINT) => {}
            (6 | 8 | 9, wire::WIRE_LEN_DELIM) if !r.read_str()?.is_empty() => {
                return Err(err("invalid_gnmi_profile", "disallowed point field"));
            }
            (6 | 8 | 9, wire::WIRE_LEN_DELIM) => {}
            (5..=9, _) => {
                return Err(err("invalid_gnmi_profile", "disallowed point field"));
            }
            (20, wire::WIRE_LEN_DELIM) => {
                let (k, v) = check_map_entry(r.read_len_delimited()?)?;
                if k == "interface" {
                    if seen_interface || v == "*" || !is_valid_text(v) {
                        return Err(err(
                            "invalid_gnmi_interface",
                            "invalid or duplicate interface",
                        ));
                    }
                    seen_interface = true;
                }
            }
            (21, wire::WIRE_LEN_DELIM) => {
                check_map_entry(r.read_len_delimited()?)?;
            }
            _ => r.skip(wt)?,
        }
    }
    if raw_type != VALUE_TYPE_UINT64 {
        return Err(err("invalid_gnmi_value", "expected uint64 raw_value_type"));
    }
    let raw_u64 = parse_u64(raw).ok_or(err("invalid_gnmi_value", "invalid decimal raw_value"))?;
    if matches!(profile, Profile::Mtu) && raw_u64 > u64::from(u16::MAX) {
        return Err(err("invalid_gnmi_value", "MTU exceeds uint16 range"));
    }
    if !value.is_finite() || value.is_sign_negative() || value != (raw_u64 as f64) {
        return Err(err("invalid_gnmi_value", "value does not match raw_value"));
    }
    if !(1..=i64::MAX as u64).contains(&obs_ns) {
        return Err(err(
            "invalid_gnmi_timestamp",
            "invalid observed_at_unix_nano",
        ));
    }
    if !seen_interface {
        return Err(err("invalid_gnmi_interface", "missing interface attribute"));
    }
    Ok(())
}

#[inline]
fn parse_u64(s: &str) -> Option<u64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) || (s.len() > 1 && s.starts_with('0'))
    {
        return None;
    }
    s.parse::<u64>().ok()
}
