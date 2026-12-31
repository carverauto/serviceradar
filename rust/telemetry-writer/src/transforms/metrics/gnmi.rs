// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-allocation writer boundary validation for gNMI `serviceradar.metric.v1`
//! batches (`openspec/changes/add-gnmi-collector/design.md` §5 and AI Fabric /
//! Optics DOM / Collector Self-Telemetry extensions).

use serviceradar_telemetry_proto::partition::{block_for_key, BLOCK_COUNT};

use crate::transforms::logs::wire;
use crate::transforms::TransformOutcome;

const SCHEMA_V1: &str = "serviceradar.metric.v1";
const MAX_ID_BYTES: usize = 128;
const MAX_B64_TOKEN_LEN: usize = 171; // ceil(128 * 4 / 3)
const KIND_GAUGE: u64 = 1;
const KIND_SUM: u64 = 2;
const TEMPORALITY_CUMULATIVE: u64 = 2;
const VALUE_TYPE_DOUBLE: u64 = 1;
const VALUE_TYPE_UINT64: u64 = 3;
const VALUE_TYPE_STRING: u64 = 5;

const fn err(reason: &'static str, detail: &'static str) -> GnmiError {
    GnmiError(reason, detail)
}

/// Stack-allocated storage for decoded identities from `metrics.v1.bNNN.gnmi.<p>.<c>.<d>`.
pub(super) struct RouteBuf {
    parts: [[u8; MAX_ID_BYTES]; 3],
}

impl RouteBuf {
    pub(super) const fn new() -> Self {
        Self {
            parts: [[0; MAX_ID_BYTES]; 3],
        }
    }
}

/// Borrowed UTF-8-validated route identities pointing into [`RouteBuf`].
#[derive(Clone, Copy)]
pub(super) struct GnmiRoute<'a> {
    pub(super) partition: &'a str,
    pub(super) collector: &'a str,
    pub(super) device: &'a str,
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
pub(super) fn validate<'a>(
    subject: &str,
    payload: &[u8],
    route: &'a mut RouteBuf,
) -> Result<GnmiRoute<'a>, GnmiError> {
    let gnmi_route = parse_subject(subject, route)?;
    validate_payload(payload, gnmi_route)?;
    Ok(gnmi_route)
}

fn parse_subject<'a>(subject: &str, route: &'a mut RouteBuf) -> Result<GnmiRoute<'a>, GnmiError> {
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
    let [p_buf, c_buf, d_buf] = &mut route.parts;
    let partition = decode_id_token(p, p_buf)?;
    let collector = decode_id_token(c, c_buf)?;
    let device = decode_id_token(d, d_buf)?;
    if block != u16::from(block_for_key(device)) {
        return Err(err(
            "gnmi_block_mismatch",
            "subject block does not match device_id",
        ));
    }
    Ok(GnmiRoute {
        partition,
        collector,
        device,
    })
}

fn decode_id_token<'a>(input: &str, out: &'a mut [u8; MAX_ID_BYTES]) -> Result<&'a str, GnmiError> {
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
    is_valid_text(decoded).then_some(decoded).ok_or(bad)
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
fn is_dimension_key(key: &str) -> bool {
    matches!(
        key,
        "interface"
            | "component"
            | "queue"
            | "channel"
            | "severity"
            | "priority"
            | "traffic_class"
            | "worker"
    )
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
    let mut r = wire::WireReader::new(bytes);
    let (mut k, mut v) = ("", "");
    while let Some((tag, wt)) = r.next_tag()? {
        match (tag, wt) {
            (1, wire::WIRE_LEN_DELIM) => k = r.read_str()?,
            (2, wire::WIRE_LEN_DELIM) => v = r.read_str()?,
            (1 | 2, _) => {
                return Err(err(
                    "invalid_metric_batch_protobuf",
                    "wrong wire type for StringMapEntry field",
                ));
            }
            _ => r.skip(wt)?,
        }
    }
    if is_reserved_key(k) {
        return Err(err("gnmi_reserved_tag", "reserved key in gNMI map"));
    }
    Ok((k, v))
}

fn validate_payload(payload: &[u8], route: GnmiRoute<'_>) -> Result<(), GnmiError> {
    let mut batch = wire::WireReader::new(payload);
    let (mut seen, mut metrics) = (0u16, 0usize);
    while let Some((tag, wt)) = batch.next_tag()? {
        if matches!(tag, 1..=3) && (wt != wire::WIRE_LEN_DELIM || is_dup(&mut seen, tag)) {
            return Err(err("invalid_gnmi_envelope", "duplicate envelope field"));
        }
        if matches!(tag, 4..=6) && is_dup(&mut seen, tag) {
            return Err(err("invalid_gnmi_envelope", "duplicate envelope field"));
        }
        match (tag, wt) {
            (1, wire::WIRE_LEN_DELIM) if batch.read_str()? != SCHEMA_V1 => {
                return Err(err("invalid_gnmi_envelope", "invalid schema"));
            }
            (2, wire::WIRE_LEN_DELIM) => validate_resource(batch.read_len_delimited()?, route)?,
            (3, wire::WIRE_LEN_DELIM) => validate_identity(batch.read_len_delimited()?, route)?,
            (4, wire::WIRE_LEN_DELIM) => {
                let _ = batch.read_str()?;
            }
            (5 | 6, wire::WIRE_VARINT) => {
                let _ = batch.read_varint()?;
            }
            (20, wire::WIRE_LEN_DELIM) => {
                validate_metric(batch.read_len_delimited()?)?;
                metrics += 1;
            }
            (1, wire::WIRE_LEN_DELIM) => {}
            (4..=6 | 20, _) => {
                return Err(err(
                    "invalid_gnmi_envelope",
                    "wrong wire type for batch field",
                ));
            }
            _ => batch.skip(wt)?,
        }
    }
    if seen & 0b1110 != 0b1110 || metrics == 0 {
        return Err(err("invalid_gnmi_envelope", "incomplete gNMI batch"));
    }
    Ok(())
}

fn validate_resource(bytes: &[u8], route: GnmiRoute<'_>) -> Result<(), GnmiError> {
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
            (20, _) => {
                return Err(err(
                    "gnmi_resource_conflict",
                    "wrong wire type for resource attributes",
                ));
            }
            _ => r.skip(wt)?,
        }
    }
    if partition != route.partition || device_id != route.device {
        return Err(err("gnmi_resource_conflict", "resource mismatch"));
    }
    Ok(())
}

fn validate_identity(bytes: &[u8], route: GnmiRoute<'_>) -> Result<(), GnmiError> {
    let mut r = wire::WireReader::new(bytes);
    let mut fields = [""; 5];
    let mut seen = 0u16;
    while let Some((tag, wt)) = r.next_tag()? {
        if matches!(tag, 1..=5) && (wt != wire::WIRE_LEN_DELIM || is_dup(&mut seen, tag)) {
            return Err(err(
                "gnmi_identity_conflict",
                "duplicate or invalid identity field",
            ));
        }
        match (tag, wt) {
            (1..=5, wire::WIRE_LEN_DELIM) => fields[tag as usize - 1] = r.read_str()?,
            (20, wire::WIRE_LEN_DELIM) => {
                check_map_entry(r.read_len_delimited()?)?;
            }
            (20, _) => {
                return Err(err(
                    "gnmi_identity_conflict",
                    "wrong wire type for identity attributes",
                ));
            }
            _ => r.skip(wt)?,
        }
    }
    if fields != ["gnmi", SCHEMA_V1, route.collector, "collector", ""] {
        return Err(err("gnmi_identity_conflict", "identity mismatch"));
    }
    Ok(())
}

#[derive(Clone, Copy)]
enum ValueSpec {
    Uint64,
    Uint16,
    Double,
    NonNegDouble,
    Text,
}

#[derive(Clone, Copy)]
enum RequiredAttr {
    Interface,
    ComponentOrInterface,
    Optional,
}

#[derive(Clone, Copy)]
struct Profile {
    is_counter: bool,
    unit: &'static str,
    value_spec: ValueSpec,
    required_attr: RequiredAttr,
}

const fn counter(unit: &'static str, required_attr: RequiredAttr) -> Profile {
    Profile {
        is_counter: true,
        unit,
        value_spec: ValueSpec::Uint64,
        required_attr,
    }
}

const fn gauge(unit: &'static str, value_spec: ValueSpec, required_attr: RequiredAttr) -> Profile {
    Profile {
        is_counter: false,
        unit,
        value_spec,
        required_attr,
    }
}

fn lookup_profile(name: &str) -> Option<Profile> {
    use RequiredAttr::{ComponentOrInterface, Interface, Optional};
    use ValueSpec::{Double, NonNegDouble, Text, Uint16, Uint64};
    Some(match name {
        // Interface metrics
        "gnmi.interface.in_octets" | "gnmi.interface.out_octets" => counter("By", Interface),
        "gnmi.interface.mtu" => gauge("By", Uint16, Interface),
        "gnmi.interface.in_errors"
        | "gnmi.interface.out_errors"
        | "gnmi.interface.in_discards"
        | "gnmi.interface.out_discards"
        | "gnmi.interface.fcs_errors" => counter("1", Interface),
        // AI Fabric RoCEv2 QoS metrics
        "gnmi.qos.ecn_marked"
        | "gnmi.qos.pfc_rx"
        | "gnmi.qos.pfc_tx"
        | "gnmi.qos.cnp_rx"
        | "gnmi.qos.cnp_tx"
        | "gnmi.qos.queue_drops" => counter("1", Interface),
        "gnmi.qos.buffer_watermark" => gauge("By", Uint64, Interface),
        // Optics / Transceiver DOM metrics
        "gnmi.transceiver.tx_power"
        | "gnmi.transceiver.rx_power"
        | "gnmi.transceiver.rx_power_threshold_high"
        | "gnmi.transceiver.rx_power_threshold_low"
        | "gnmi.transceiver.tx_power_threshold_high"
        | "gnmi.transceiver.tx_power_threshold_low" => {
            gauge("dBm", Double, ComponentOrInterface)
        }
        "gnmi.transceiver.temperature" | "gnmi.transceiver.temp_threshold_high" => {
            gauge("Cel", Double, ComponentOrInterface)
        }
        "gnmi.transceiver.voltage" => gauge("V", Double, ComponentOrInterface),
        "gnmi.transceiver.bias_current" => gauge("mA", NonNegDouble, ComponentOrInterface),
        "gnmi.transceiver.pre_fec_ber" => gauge("1", NonNegDouble, ComponentOrInterface),
        "gnmi.transceiver.post_fec_uncorrectable" => counter("1", ComponentOrInterface),
        "gnmi.transceiver.form_factor"
        | "gnmi.transceiver.vendor"
        | "gnmi.transceiver.part_number"
        | "gnmi.transceiver.serial_number"
        | "gnmi.platform.component.type"
        | "gnmi.platform.component.part_no"
        | "gnmi.platform.component.serial_no"
        | "gnmi.platform.component.mfg_name"
        | "gnmi.platform.component.description"
        | "gnmi.platform.component.parent" => gauge("", Text, ComponentOrInterface),
        "gnmi.platform.component.temperature" => gauge("Cel", Double, ComponentOrInterface),
        "gnmi.platform.fan.speed" => gauge("rpm", NonNegDouble, ComponentOrInterface),
        "gnmi.platform.power_supply.input_voltage" => gauge("V", Double, ComponentOrInterface),
        "gnmi.platform.power_supply.output_power" => gauge("W", Double, ComponentOrInterface),
        "gnmi.platform.cpu.utilization" => gauge("%", NonNegDouble, ComponentOrInterface),
        "gnmi.platform.memory.used" | "gnmi.platform.memory.available" => {
            gauge("By", Uint64, ComponentOrInterface)
        }
        // Collector self-telemetry
        "gnmi.collector.active_sessions" | "gnmi.collector.publish_queue_depth" => {
            gauge("1", Uint64, Optional)
        }
        "gnmi.collector.reconnects"
        | "gnmi.collector.dropped_points"
        | "gnmi.collector.gap_events" => counter("1", Optional),
        "gnmi.collector.puback_latency_ns" => gauge("ns", Uint64, Optional),
        // Control-plane routing telemetry (openconfig-network-instance)
        "gnmi.routing.bgp.prefixes_received"
        | "gnmi.routing.bgp.prefixes_sent"
        | "gnmi.routing.isis.adjacency_count"
        | "gnmi.routing.ospf.neighbor_count"
        | "gnmi.routing.bfd.session_up" => gauge("1", Uint64, Optional),
        "gnmi.routing.bgp.updates_received" | "gnmi.routing.bgp.updates_sent" => {
            counter("1", Optional)
        }
        _ => return None,
    })
}

fn validate_metric(bytes: &[u8]) -> Result<(), GnmiError> {
    let mut r = wire::WireReader::new(bytes);
    let (mut name, mut mtype, mut unit) = ("", "", "");
    let (mut kind, mut temp, mut width, mut points) = (0u64, 0u64, 0u64, 0usize);
    let (mut mono, mut scale, mut seen) = (false, 0.0f64, 0u16);
    let (mut inline, mut header_after_point) = (None, false);
    let resolve = |name, mtype, unit, kind, temp, width, mono, scale| {
        let profile = lookup_profile(name)
            .ok_or(err("invalid_gnmi_profile", "unsupported gNMI metric name"))?;
        let ok = mtype == "gnmi"
            && unit == profile.unit
            && scale == 0.0
            && if profile.is_counter {
                kind == KIND_SUM && temp == TEMPORALITY_CUMULATIVE && mono && width == 64
            } else {
                kind == KIND_GAUGE && temp == 0 && !mono && width == 0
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
                let (k, v) = check_map_entry(r.read_len_delimited()?)?;
                if is_dimension_key(k) {
                    return Err(err(
                        "invalid_gnmi_interface",
                        "gNMI dimension keys must be point attributes",
                    ));
                }
                if tag == 30 && (!is_valid_text(k) || !is_valid_text(v)) {
                    return Err(err(
                        "invalid_gnmi_interface",
                        "invalid metric tag key or value",
                    ));
                }
            }
            (32, wire::WIRE_LEN_DELIM) => {
                check_map_entry(r.read_len_delimited()?)?;
            }
            (1..=8 | 20 | 30..=32, _) => {
                return Err(err(
                    "invalid_gnmi_profile",
                    "wrong wire type for metric field",
                ));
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
    let (mut seen, mut seen_interface, mut seen_component) = (0u16, false, false);
    let (
        mut seen_queue,
        mut seen_channel,
        mut seen_severity,
        mut seen_priority,
        mut seen_traffic_class,
        mut seen_worker,
    ) = (false, false, false, false, false, false);
    while let Some((tag, wt)) = r.next_tag()? {
        if matches!(tag, 1..=9) && is_dup(&mut seen, tag) {
            return Err(err("invalid_gnmi_value", "duplicate point field"));
        }
        match (tag, wt) {
            (1, wire::WIRE_FIXED64) => value = r.read_f64()?,
            (2, wire::WIRE_LEN_DELIM) => raw = r.read_str()?,
            (3, wire::WIRE_VARINT) => raw_type = r.read_varint()?,
            (4, wire::WIRE_VARINT) => obs_ns = r.read_varint()?,
            (1..=4, _) => {
                return Err(err("invalid_gnmi_value", "wrong wire type for point field"));
            }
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
                match k {
                    "interface" => {
                        if seen_interface || v == "*" || !is_valid_text(v) {
                            return Err(err(
                                "invalid_gnmi_interface",
                                "invalid or duplicate interface",
                            ));
                        }
                        seen_interface = true;
                    }
                    "component" => {
                        if seen_component || v == "*" || !is_valid_text(v) {
                            return Err(err(
                                "invalid_gnmi_interface",
                                "invalid or duplicate component",
                            ));
                        }
                        seen_component = true;
                    }
                    "queue" | "channel" | "severity" | "priority" | "traffic_class" | "worker" => {
                        let slot = match k {
                            "queue" => &mut seen_queue,
                            "channel" => &mut seen_channel,
                            "severity" => &mut seen_severity,
                            "priority" => &mut seen_priority,
                            "traffic_class" => &mut seen_traffic_class,
                            _ => &mut seen_worker,
                        };
                        if *slot || v == "*" || !is_valid_text(v) {
                            return Err(err(
                                "invalid_gnmi_interface",
                                "invalid or duplicate point attribute",
                            ));
                        }
                        *slot = true;
                    }
                    _ => {
                        if v == "*" || !is_valid_text(k) || !is_valid_text(v) {
                            return Err(err(
                                "invalid_gnmi_interface",
                                "invalid point attribute key or value",
                            ));
                        }
                    }
                }
            }
            (21, wire::WIRE_LEN_DELIM) => {
                let (k, _) = check_map_entry(r.read_len_delimited()?)?;
                if is_dimension_key(k) {
                    return Err(err(
                        "invalid_gnmi_interface",
                        "gNMI dimension keys must be point attributes",
                    ));
                }
            }
            (20 | 21, _) => {
                return Err(err(
                    "invalid_gnmi_interface",
                    "wrong wire type for point map field",
                ));
            }
            _ => r.skip(wt)?,
        }
    }

    match profile.value_spec {
        ValueSpec::Uint64 | ValueSpec::Uint16 => {
            if raw_type != VALUE_TYPE_UINT64 {
                return Err(err("invalid_gnmi_value", "expected uint64 raw_value_type"));
            }
            let raw_u64 =
                parse_u64(raw).ok_or(err("invalid_gnmi_value", "invalid decimal raw_value"))?;
            if matches!(profile.value_spec, ValueSpec::Uint16) && raw_u64 > u64::from(u16::MAX) {
                return Err(err("invalid_gnmi_value", "MTU exceeds uint16 range"));
            }
            if !value.is_finite() || value.is_sign_negative() || value != (raw_u64 as f64) {
                return Err(err("invalid_gnmi_value", "value does not match raw_value"));
            }
        }
        ValueSpec::Double | ValueSpec::NonNegDouble => {
            if raw_type != VALUE_TYPE_DOUBLE {
                return Err(err("invalid_gnmi_value", "expected double raw_value_type"));
            }
            if !value.is_finite() || !is_valid_text(raw) {
                return Err(err("invalid_gnmi_value", "non-finite or invalid double"));
            }
            if matches!(profile.value_spec, ValueSpec::NonNegDouble) && value.is_sign_negative() {
                return Err(err(
                    "invalid_gnmi_value",
                    "negative value disallowed for non-negative metric",
                ));
            }
            let parsed = raw
                .parse::<f64>()
                .ok()
                .filter(|v| v.is_finite())
                .ok_or(err("invalid_gnmi_value", "invalid float raw_value"))?;
            if parsed != value
                || (matches!(profile.value_spec, ValueSpec::NonNegDouble)
                    && parsed.is_sign_negative())
            {
                return Err(err("invalid_gnmi_value", "value does not match raw_value"));
            }
        }
        ValueSpec::Text => {
            if raw_type != VALUE_TYPE_STRING {
                return Err(err("invalid_gnmi_value", "expected string raw_value_type"));
            }
            if value != 0.0 || !is_valid_text(raw) {
                return Err(err("invalid_gnmi_value", "invalid string metric value"));
            }
        }
    }

    if !(1..=i64::MAX as u64).contains(&obs_ns) {
        return Err(err(
            "invalid_gnmi_timestamp",
            "invalid observed_at_unix_nano",
        ));
    }

    match profile.required_attr {
        RequiredAttr::Interface => {
            if !seen_interface {
                return Err(err("invalid_gnmi_interface", "missing interface attribute"));
            }
        }
        RequiredAttr::ComponentOrInterface => {
            if !seen_component && !seen_interface {
                return Err(err(
                    "invalid_gnmi_interface",
                    "missing component or interface attribute",
                ));
            }
        }
        RequiredAttr::Optional => {}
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
