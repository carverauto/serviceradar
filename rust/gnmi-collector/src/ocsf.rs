// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! OCSF v1.7.0 OTLP KeyValueList events published to `events.ocsf.gnmi.v1`.
//!
//! Emits:
//! - Class `6007` (`category_uid: 6`) for unary `Capabilities` probe results
//! - Class `1008` (`category_uid: 1`) for collector lifecycle, gap/fault events, and WJH hardware drops
//! - Class `4001` (`category_uid: 4`) for `ON_CHANGE` link and routing transitions.

use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Result, ensure};
use uuid::Uuid;

use crate::config::{CapabilitiesReport, OnChangeEventKind};

use fields::Fields;
mod fields;
mod json;
pub use json::{
    write_capabilities_probe_event, write_lifecycle_gap_event, write_notification_ocsf_event,
};
#[cfg(test)]
mod tests;

pub const MAX_EVENT_BYTES: usize = 64 * 1024;
pub const OCSF_EVENT_SUBJECT: &str = "events.ocsf.gnmi.v1";
pub const OCSF_VERSION: &str = "1.7.0";

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Per-worker UUIDv7 generator seeded once from the OS CSPRNG using RFC 9562
/// §6.2 Method 1 monotonic 12-bit sub-millisecond counter in `rand_a`.
pub struct OcsfIdGenerator {
    seed: u64,
    counter: u64,
    last_ms: u64,
    seq: u16,
}

impl Default for OcsfIdGenerator {
    fn default() -> Self {
        Self::new()
    }
}

impl OcsfIdGenerator {
    pub fn new() -> Self {
        let raw = *Uuid::new_v4().as_bytes();
        let seed = u64::from_le_bytes([
            raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
        ]);
        Self::from_seed(seed)
    }

    pub const fn from_seed(seed: u64) -> Self {
        Self {
            seed,
            counter: 0,
            last_ms: 0,
            seq: 0,
        }
    }

    #[inline]
    pub fn next_uuidv7(&mut self, unix_ms: u64) -> Uuid {
        let mut ts_ms = unix_ms;
        let rand_a = if ts_ms <= self.last_ms {
            ts_ms = self.last_ms;
            self.seq = self.seq.wrapping_add(1) & 0x0fff;
            if self.seq == 0 {
                ts_ms = ts_ms.saturating_add(1);
                self.last_ms = ts_ms;
                self.seq = (splitmix64(self.seed ^ ts_ms) as u16) & 0x07ff;
            }
            self.seq
        } else {
            self.last_ms = ts_ms;
            self.seq = (splitmix64(self.seed ^ ts_ms) as u16) & 0x07ff;
            self.seq
        };
        self.counter = self.counter.wrapping_add(1);
        let rand_b = splitmix64(
            self.seed ^ self.counter ^ (u64::from(rand_a) << 32) ^ ts_ms.rotate_left(17),
        );
        let ts = ts_ms.to_be_bytes();
        let ra = rand_a.to_be_bytes();
        let rb = rand_b.to_be_bytes();
        let mut bytes = [0u8; 16];
        bytes[0..6].copy_from_slice(&ts[2..8]);
        bytes[6] = (ra[0] & 0x0f) | 0x70;
        bytes[7] = ra[1];
        bytes[8] = (rb[0] & 0x3f) | 0x80;
        bytes[9..16].copy_from_slice(&rb[1..8]);
        Uuid::from_bytes(bytes)
    }

    #[inline]
    pub fn next_uuidv7_into<'a>(&mut self, unix_ms: u64, out: &'a mut [u8; 36]) -> &'a str {
        let id = self.next_uuidv7(unix_ms);
        format_uuid_lower(id.as_bytes(), out)
    }
}

#[inline]
fn splitmix64(mut x: u64) -> u64 {
    x = x.wrapping_add(0x9e37_79b9_7f4a_7c15);
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}

#[inline]
fn format_uuid_lower<'a>(bytes: &[u8; 16], out: &'a mut [u8; 36]) -> &'a str {
    let mut pos = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            out[pos] = b'-';
            pos += 1;
        }
        out[pos] = HEX_LOWER[(b >> 4) as usize];
        out[pos + 1] = HEX_LOWER[(b & 0x0f) as usize];
        pos += 2;
    }
    std::str::from_utf8(&out[..]).expect("UUID hex is ASCII")
}

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn ns_to_ms(ns: u64) -> u64 {
    if ns == 0 {
        now_unix_ms()
    } else {
        ns / 1_000_000
    }
}

fn severity_label(severity_id: i32) -> &'static str {
    match severity_id {
        1 => "Informational",
        2 => "Low",
        3 => "Medium",
        4 => "High",
        5 => "Critical",
        6 => "Fatal",
        _ => "Unknown",
    }
}

fn split_host_port(endpoint: &str) -> (Option<&str>, Option<u16>) {
    let trimmed = endpoint.trim();
    if trimmed.is_empty() {
        return (None, None);
    }
    if let Ok(sa) = trimmed.parse::<std::net::SocketAddr>() {
        if let Some(stripped) = trimmed.strip_prefix('[')
            && let Some((host, _)) = stripped.split_once(']')
        {
            return (Some(host), Some(sa.port()));
        }
        if let Some((host, _)) = trimmed.rsplit_once(':') {
            return (Some(host), Some(sa.port()));
        }
    }
    if let Some((host, port_str)) = trimmed.rsplit_once(':')
        && !host.contains(':')
        && let Ok(port) = port_str.parse::<u16>()
    {
        let h = host.trim_matches(|c| c == '[' || c == ']');
        return ((!h.is_empty()).then_some(h), Some(port));
    }
    (Some(trimmed), None)
}

enum ObservableValue<'a> {
    Text(&'a str),
    Port(u16),
}

fn for_each_observable<'a>(
    device_uid: Option<&str>,
    endpoint: Option<&str>,
    attrs: impl Iterator<Item = (&'a str, &'a str)>,
    mut emit: impl FnMut(&str, &'static str, i64, ObservableValue<'_>),
) {
    if let Some(uid) = device_uid.filter(|s| !s.is_empty()) {
        emit("device.uid", "Hostname", 1, ObservableValue::Text(uid));
    }
    if let Some(ep) = endpoint {
        let (host, port) = split_host_port(ep.strip_prefix("dialout://").unwrap_or(ep));
        if let Some(host) = host.filter(|s| !s.is_empty()) {
            if host.parse::<std::net::IpAddr>().is_ok() {
                emit(
                    "dst_endpoint.ip",
                    "IP Address",
                    2,
                    ObservableValue::Text(host),
                );
            } else {
                emit(
                    "dst_endpoint.hostname",
                    "Hostname",
                    1,
                    ObservableValue::Text(host),
                );
            }
        }
        if let Some(port) = port {
            emit("dst_endpoint.port", "Port", 8, ObservableValue::Port(port));
        }
    }
    for (k, v) in attrs {
        if v.is_empty() {
            continue;
        }
        match k {
            "neighbor" | "ip" | "src_ip" | "dst_ip" if v.parse::<std::net::IpAddr>().is_ok() => {
                emit(k, "IP Address", 2, ObservableValue::Text(v));
            }
            "mac" | "mac_address" => {
                emit(k, "MAC Address", 3, ObservableValue::Text(v));
            }
            "interface" | "component" => {
                emit(k, "Hostname", 1, ObservableValue::Text(v));
            }
            _ => {}
        }
    }
}

fn capabilities_probe_spec(report: &CapabilitiesReport) -> (i32, i32, i32, [&str; 4]) {
    if report.supported {
        (
            2,
            1,
            1,
            [
                "gNMI Capabilities verified on ",
                report.endpoint.as_str(),
                " (PROTO + openconfig-interfaces)",
                "",
            ],
        )
    } else {
        (
            6,
            3,
            2,
            [
                "gNMI Capabilities check failed on ",
                report.endpoint.as_str(),
                ": ",
                report
                    .error_detail
                    .as_deref()
                    .unwrap_or("incompatible target"),
            ],
        )
    }
}

fn notification_spec(kind: OnChangeEventKind, value: &str) -> (i32, i32, i32, i32, &'static str) {
    match kind {
        OnChangeEventKind::InterfaceOperStatus => {
            let down = value.eq_ignore_ascii_case("DOWN")
                || value.eq_ignore_ascii_case("LOWER_LAYER_DOWN")
                || value.eq_ignore_ascii_case("NOT_PRESENT");
            (
                4001,
                if down { 4 } else { 6 },
                if down { 3 } else { 1 },
                if down { 2 } else { 1 },
                "gNMI interface oper-status transition on ",
            )
        }
        OnChangeEventKind::BgpSessionState => {
            let est = value.eq_ignore_ascii_case("ESTABLISHED");
            (
                4001,
                if est { 6 } else { 3 },
                if est { 1 } else { 4 },
                if est { 1 } else { 2 },
                "gNMI BGP session-state transition on ",
            )
        }
        OnChangeEventKind::IsisAdjacencyState => {
            let up = value.eq_ignore_ascii_case("UP");
            (
                4001,
                if up { 6 } else { 3 },
                if up { 1 } else { 4 },
                if up { 1 } else { 2 },
                "gNMI IS-IS adjacency-state transition on ",
            )
        }
        OnChangeEventKind::OspfNeighborState => {
            let full = value.eq_ignore_ascii_case("FULL");
            (
                4001,
                if full { 6 } else { 3 },
                if full { 1 } else { 4 },
                if full { 1 } else { 2 },
                "gNMI OSPF neighbor-state transition on ",
            )
        }
        OnChangeEventKind::Ospfv3NeighborState => {
            let full = value.eq_ignore_ascii_case("FULL");
            (
                4001,
                if full { 6 } else { 3 },
                if full { 1 } else { 4 },
                if full { 1 } else { 2 },
                "gNMI OSPFv3 neighbor-state transition on ",
            )
        }
        OnChangeEventKind::BfdSessionState => {
            let up = value.eq_ignore_ascii_case("UP");
            (
                4001,
                if up { 6 } else { 3 },
                if up { 1 } else { 4 },
                if up { 1 } else { 2 },
                "gNMI BFD session-state transition on ",
            )
        }
        OnChangeEventKind::HardwareDropWjh => (1008, 2, 4, 2, "gNMI hardware drop (WJH) on "),
    }
}

struct Event<'a> {
    pool_id: &'a str,
    replica_id: &'a str,
    device_uid: Option<&'a str>,
    endpoint: Option<&'a str>,
    time_ms: u64,
    class_uid: i32,
    activity_id: i32,
    severity_id: i32,
    status_id: i32,
    detail: Option<&'a str>,
    message: &'a [&'a str],
}

impl<'e> Event<'e> {
    #[inline]
    fn category_uid(&self) -> i32 {
        self.class_uid / 1000
    }

    #[inline]
    fn type_uid(&self) -> i64 {
        i64::from(self.class_uid) * 100 + i64::from(self.activity_id)
    }

    #[inline]
    fn status_label(&self) -> &'static str {
        if self.status_id == 1 {
            "Success"
        } else {
            "Failure"
        }
    }

    #[inline]
    fn scan_endpoint(&self) -> Option<&'e str> {
        self.endpoint.filter(|_| self.class_uid == 6007)
    }

    #[inline]
    fn device_uid_value(&self) -> &'e str {
        self.device_uid
            .or_else(|| self.scan_endpoint())
            .unwrap_or_default()
    }

    #[inline]
    fn log_provider(&self) -> &'static str {
        if self.scan_endpoint().is_some() {
            "gnmi-capabilities"
        } else {
            "gnmi-collector"
        }
    }

    fn encode<'a>(
        &self,
        out: &mut Vec<u8>,
        id_gen: &mut OcsfIdGenerator,
        attrs: impl Iterator<Item = (&'a str, &'a str)> + Clone,
        unmapped: impl Fn(&mut Fields<'_>),
    ) -> Result<Uuid> {
        ensure!(
            self.time_ms != 0,
            "gNMI event timestamp below one millisecond"
        );
        ensure!(
            (1..100).contains(&self.activity_id),
            "invalid gNMI event activity"
        );
        let id = id_gen.next_uuidv7(self.time_ms);
        let mut id_buf = [0u8; 36];
        let id_text = format_uuid_lower(id.as_bytes(), &mut id_buf);
        let scan_endpoint = self.scan_endpoint();

        // The collector wire contract requires strictly increasing keys in every object.
        fields::encode(out, |event| {
            event.number("activity_id", self.activity_id.into());
            event.number("category_uid", self.category_uid().into());
            event.number("class_uid", self.class_uid.into());
            event.object("device", |device| {
                if let Some(endpoint) = scan_endpoint {
                    device.text("name", endpoint);
                }
                device.text("uid", self.device_uid_value());
            });
            if let Some(endpoint) = scan_endpoint {
                event.object("dst_endpoint", |dst| {
                    dst.text("hostname", endpoint);
                    dst.text("svc_name", "gnmi");
                });
            }
            event.text("id", id_text);
            event.text("log_name", OCSF_EVENT_SUBJECT);
            event.text("log_provider", self.log_provider());
            event.parts("message", self.message);
            event.object("metadata", |metadata| {
                metadata.array("extensions", |items| {
                    items.object_item(|extension| {
                        extension.text("name", "gnmi");
                        extension.text("uid", self.pool_id);
                    });
                });
                metadata.object("product", |product| {
                    product.text("name", "serviceradar-gnmi-collector");
                    product.text("uid", self.replica_id);
                    product.text("vendor_name", "Carver Automation Corporation");
                });
                metadata.text("version", OCSF_VERSION);
            });
            event.array("observables", |items| {
                for_each_observable(
                    self.device_uid,
                    self.endpoint,
                    attrs.clone(),
                    |name, kind, type_id, val| {
                        items.object_item(|item| {
                            item.text("name", name);
                            item.text("type", kind);
                            item.number("type_id", type_id);
                            match val {
                                ObservableValue::Text(s) => item.text("value", s),
                                ObservableValue::Port(p) => item.decimal("value", p.into()),
                            }
                        });
                    },
                );
            });
            event.text("severity", severity_label(self.severity_id));
            event.number("severity_id", self.severity_id.into());
            event.text("source", "gnmi");
            event.text("source_type", "gnmi-collector");
            event.text("status", self.status_label());
            event.optional("status_detail", self.detail);
            event.number("status_id", self.status_id.into());
            event.unsigned("time", self.time_ms);
            event.number("type_uid", self.type_uid());
            event.object("unmapped", &unmapped);
        })?;
        Ok(id)
    }
}

/// Append one 6007 scan event, returning its JetStream message ID.
pub fn build_capabilities_probe_event(
    out: &mut Vec<u8>,
    pool_id: &str,
    replica_id: &str,
    device_uid: Option<&str>,
    report: &CapabilitiesReport,
) -> Result<Uuid> {
    build_capabilities_probe_event_with_id_gen(
        out,
        &mut OcsfIdGenerator::new(),
        pool_id,
        replica_id,
        device_uid,
        report,
    )
}

/// Append one 6007 scan event using the supplied monotonic UUIDv7 generator.
pub fn build_capabilities_probe_event_with_id_gen(
    out: &mut Vec<u8>,
    id_gen: &mut OcsfIdGenerator,
    pool_id: &str,
    replica_id: &str,
    device_uid: Option<&str>,
    report: &CapabilitiesReport,
) -> Result<Uuid> {
    let (activity_id, severity_id, status_id, message) = capabilities_probe_spec(report);
    Event {
        pool_id,
        replica_id,
        device_uid,
        endpoint: Some(&report.endpoint),
        time_ms: now_unix_ms(),
        class_uid: 6007,
        activity_id,
        severity_id,
        status_id,
        detail: report.error_detail.as_deref(),
        message: &message,
    }
    .encode(out, id_gen, std::iter::empty(), |unmapped| {
        unmapped.optional("error_code", report.error_code.as_deref());
        unmapped.text("gnmi_version", &report.gnmi_version);
        unmapped.boolean("has_proto", report.has_proto);
        unmapped.unsigned("latency_ms", report.latency_ms);
        unmapped.boolean(
            "openconfig_interfaces_supported",
            report.openconfig_interfaces_supported,
        );
        unmapped.boolean(
            "openconfig_platform_transceiver",
            report.openconfig_platform_transceiver,
        );
        unmapped.boolean("openconfig_qos", report.openconfig_qos);
        unmapped.text("pool_id", pool_id);
        unmapped.text("replica_id", replica_id);
        unmapped.boolean("supported", report.supported);
        unmapped.array("supported_encodings", |items| {
            for encoding in &report.supported_encodings {
                items.text_item(encoding);
            }
        });
        unmapped.boolean("wjh_supported", report.wjh_supported);
    })
}

/// Append one 1008 lifecycle, gap or fault event, returning its JetStream message ID.
#[allow(clippy::too_many_arguments)]
pub fn build_lifecycle_gap_event(
    out: &mut Vec<u8>,
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    activity_id: i32,
    severity_id: i32,
    status_id: i32,
    message: &str,
    reason: &str,
    dropped_points: usize,
) -> Result<Uuid> {
    build_lifecycle_gap_event_with_id_gen(
        out,
        &mut OcsfIdGenerator::new(),
        pool_id,
        replica_id,
        device_uid,
        endpoint,
        activity_id,
        severity_id,
        status_id,
        message,
        reason,
        dropped_points,
    )
}

/// Append one 1008 lifecycle, gap or fault event using the supplied monotonic UUIDv7 generator.
#[allow(clippy::too_many_arguments)]
pub fn build_lifecycle_gap_event_with_id_gen(
    out: &mut Vec<u8>,
    id_gen: &mut OcsfIdGenerator,
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    activity_id: i32,
    severity_id: i32,
    status_id: i32,
    message: &str,
    reason: &str,
    dropped_points: usize,
) -> Result<Uuid> {
    Event {
        pool_id,
        replica_id,
        device_uid: Some(device_uid),
        endpoint,
        time_ms: now_unix_ms(),
        class_uid: 1008,
        activity_id,
        severity_id,
        status_id,
        detail: Some(reason),
        message: &[message],
    }
    .encode(out, id_gen, std::iter::empty(), |unmapped| {
        unmapped.unsigned("dropped_points", dropped_points as u64);
        unmapped.text("pool_id", pool_id);
        unmapped.text("reason", reason);
        unmapped.text("replica_id", replica_id);
    })
}

/// Append one 4001 transition or 1008 WJH event, returning its JetStream message ID.
#[allow(clippy::too_many_arguments)]
pub fn build_notification_ocsf_event(
    out: &mut Vec<u8>,
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    kind: OnChangeEventKind,
    timestamp_ns: u64,
    value: &str,
    attrs: &[(String, String)],
) -> Result<Uuid> {
    build_notification_ocsf_event_with_id_gen(
        out,
        &mut OcsfIdGenerator::new(),
        pool_id,
        replica_id,
        device_uid,
        endpoint,
        kind,
        timestamp_ns,
        value,
        attrs,
    )
}

/// Append one 4001 transition or 1008 WJH event using the supplied monotonic UUIDv7 generator.
#[allow(clippy::too_many_arguments)]
pub fn build_notification_ocsf_event_with_id_gen(
    out: &mut Vec<u8>,
    id_gen: &mut OcsfIdGenerator,
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    kind: OnChangeEventKind,
    timestamp_ns: u64,
    value: &str,
    attrs: &[(String, String)],
) -> Result<Uuid> {
    notification_from_attrs(
        out,
        id_gen,
        pool_id,
        replica_id,
        device_uid,
        endpoint,
        kind,
        timestamp_ns,
        value,
        attrs.iter().map(|(k, v)| (k.as_str(), v.as_str())),
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn notification_from_attrs<'a>(
    out: &mut Vec<u8>,
    id_gen: &mut OcsfIdGenerator,
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    kind: OnChangeEventKind,
    timestamp_ns: u64,
    value: &str,
    attrs: impl ExactSizeIterator<Item = (&'a str, &'a str)> + Clone,
) -> Result<Uuid> {
    let (class_uid, activity_id, severity_id, status_id, prefix) = notification_spec(kind, value);

    // Sort borrowed pairs for the map, preserving the original observable order.
    // Each encoded attribute costs at least nine bytes even with an empty value.
    ensure!(
        attrs.len() <= MAX_EVENT_BYTES / 9,
        "gNMI attributes exceed event size limit"
    );
    let mut inline = [("", ""); crate::projection::MAX_POINT_ATTRS];
    let mut spill;
    let sorted = if let Some(slots) = inline.get_mut(..attrs.len()) {
        slots
    } else {
        spill = vec![("", ""); attrs.len()];
        &mut spill[..]
    };
    for (dst, (key, value)) in sorted.iter_mut().zip(attrs.clone()) {
        ensure!(!key.is_empty(), "empty gNMI attribute key");
        *dst = (key, value);
    }
    sorted.sort_unstable_by_key(|(key, _)| *key);
    ensure!(
        sorted.windows(2).all(|p| p[0].0 != p[1].0),
        "duplicate gNMI attribute key"
    );

    Event {
        pool_id,
        replica_id,
        device_uid: Some(device_uid),
        endpoint,
        time_ms: ns_to_ms(timestamp_ns),
        class_uid,
        activity_id,
        severity_id,
        status_id,
        detail: Some(value),
        message: &[prefix, device_uid, ": ", value],
    }
    .encode(out, id_gen, attrs, |unmapped| {
        unmapped.object("attributes", |values| {
            for &(key, value) in sorted.iter() {
                values.text(key, value);
            }
        });
        unmapped.text("pool_id", pool_id);
        unmapped.text("replica_id", replica_id);
        unmapped.text("state", value);
    })
}
