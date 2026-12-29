// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-DOM OCSF v1.7.0 JSON event encoders published to `events.ocsf.gnmi.v1`.
//!
//! Emits:
//! - Class `6007` (`category_uid: 6`) for unary `Capabilities` probe results
//! - Class `1008` (`category_uid: 1`) for collector lifecycle, gap/fault events, and WJH hardware drops
//! - Class `4001` (`category_uid: 4`) for `ON_CHANGE` link (`oper-status`) and BGP (`session-state`) transitions.

use std::time::{SystemTime, UNIX_EPOCH};

use bytes::{BufMut, Bytes, BytesMut};
use uuid::Uuid;

use crate::config::{CapabilitiesReport, OnChangeEventKind};

use fields::Fields;
mod fields;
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
    pub fn next_uuidv7_into<'a>(&mut self, unix_ms: u64, out: &'a mut [u8; 36]) -> &'a str {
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
            // Clear the MSB so at least 2048 sequential IDs fit in one millisecond before rollover.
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
        format_uuid_lower(&bytes, out)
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

#[inline]
fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

#[inline]
fn ns_to_ms(ns: u64) -> u64 {
    if ns == 0 {
        now_unix_ms()
    } else {
        ns / 1_000_000
    }
}

#[inline]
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

struct JsonWriter<'a> {
    out: &'a mut BytesMut,
    first: bool,
}

impl<'a> JsonWriter<'a> {
    #[inline]
    fn new(out: &'a mut BytesMut) -> Self {
        Self { out, first: true }
    }

    #[inline]
    fn begin_obj(&mut self) {
        self.out.put_u8(b'{');
        self.first = true;
    }

    #[inline]
    fn end_obj(&mut self) {
        self.out.put_u8(b'}');
        self.first = false;
    }

    #[inline]
    fn begin_arr(&mut self) {
        self.out.put_u8(b'[');
        self.first = true;
    }

    #[inline]
    fn end_arr(&mut self) {
        self.out.put_u8(b']');
        self.first = false;
    }

    #[inline]
    fn comma(&mut self) {
        if self.first {
            self.first = false;
        } else {
            self.out.put_u8(b',');
        }
    }

    #[inline]
    fn key(&mut self, k: &str) {
        self.comma();
        write_json_str(self.out, k);
        self.out.put_u8(b':');
    }

    #[inline]
    fn kv_str(&mut self, k: &str, v: &str) {
        self.key(k);
        write_json_str(self.out, v);
    }

    #[inline]
    fn kv_opt_str(&mut self, k: &str, v: Option<&str>) {
        self.key(k);
        match v {
            Some(s) => write_json_str(self.out, s),
            None => self.out.put_slice(b"null"),
        }
    }

    #[inline]
    fn kv_u64(&mut self, k: &str, v: u64) {
        self.key(k);
        write_u64_dec(self.out, v);
    }

    #[inline]
    fn kv_i32(&mut self, k: &str, v: i32) {
        self.key(k);
        write_i32_dec(self.out, v);
    }

    #[inline]
    fn kv_i64(&mut self, k: &str, v: i64) {
        self.key(k);
        write_i64_dec(self.out, v);
    }

    #[inline]
    fn kv_bool(&mut self, k: &str, v: bool) {
        self.key(k);
        self.out.put_slice(if v { b"true" } else { b"false" });
    }

    #[inline]
    fn write_str_item(&mut self, s: &str) {
        self.comma();
        write_json_str(self.out, s);
    }
}

#[inline]
fn write_json_str(out: &mut BytesMut, s: &str) {
    out.put_u8(b'"');
    write_json_str_inner(out, s);
    out.put_u8(b'"');
}

#[inline]
fn write_u64_dec(out: &mut BytesMut, mut v: u64) {
    let mut buf = [0u8; 20];
    let mut i = 20usize;
    loop {
        i -= 1;
        buf[i] = b'0' + (v % 10) as u8;
        v /= 10;
        if v == 0 {
            break;
        }
    }
    out.put_slice(&buf[i..]);
}

#[inline]
fn write_i32_dec(out: &mut BytesMut, v: i32) {
    if v < 0 {
        out.put_u8(b'-');
        write_u64_dec(out, v.unsigned_abs() as u64);
    } else {
        write_u64_dec(out, v as u64);
    }
}

#[inline]
fn write_i64_dec(out: &mut BytesMut, v: i64) {
    if v < 0 {
        out.put_u8(b'-');
        write_u64_dec(out, v.unsigned_abs());
    } else {
        write_u64_dec(out, v as u64);
    }
}

fn write_observable(
    w: &mut JsonWriter<'_>,
    name: &str,
    type_name: &str,
    type_id: i32,
    value: &str,
) {
    if value.is_empty() {
        return;
    }
    w.comma();
    w.begin_obj();
    w.kv_str("name", name);
    w.kv_str("type", type_name);
    w.kv_i32("type_id", type_id);
    w.kv_str("value", value);
    w.end_obj();
}

fn write_observables(
    w: &mut JsonWriter<'_>,
    device_uid: Option<&str>,
    endpoint: Option<&str>,
    attrs: &[(&str, &str)],
) {
    w.key("observables");
    w.begin_arr();
    if let Some(uid) = device_uid.filter(|s| !s.is_empty()) {
        write_observable(w, "device.uid", "Hostname", 1, uid);
    }
    if let Some(ep) = endpoint.and_then(|s| s.strip_prefix("dialout://").or(Some(s))) {
        let (host_opt, port_opt) = split_host_port(ep);
        if let Some(host) = host_opt {
            if host.parse::<std::net::IpAddr>().is_ok() {
                write_observable(w, "dst_endpoint.ip", "IP Address", 2, host);
            } else {
                write_observable(w, "dst_endpoint.hostname", "Hostname", 1, host);
            }
        }
        if let Some(port) = port_opt {
            let mut pbuf = [0u8; 5];
            let mut i = 5usize;
            let mut p = port;
            loop {
                i -= 1;
                pbuf[i] = b'0' + (p % 10) as u8;
                p /= 10;
                if p == 0 {
                    break;
                }
            }
            let pstr = std::str::from_utf8(&pbuf[i..]).expect("ASCII port");
            write_observable(w, "dst_endpoint.port", "Port", 8, pstr);
        }
    }
    for &(k, v) in attrs {
        match k {
            "neighbor" | "ip" | "src_ip" | "dst_ip" if v.parse::<std::net::IpAddr>().is_ok() => {
                write_observable(w, k, "IP Address", 2, v);
            }
            "mac" | "mac_address" => {
                write_observable(w, k, "MAC Address", 3, v);
            }
            "interface" | "component" => {
                write_observable(w, k, "Hostname", 1, v);
            }
            _ => {}
        }
    }
    w.end_arr();
}

fn write_metadata(w: &mut JsonWriter<'_>, pool_id: &str, replica_id: &str) {
    w.key("metadata");
    w.begin_obj();
    w.kv_str("version", OCSF_VERSION);
    w.key("product");
    w.begin_obj();
    w.kv_str("name", "serviceradar-gnmi-collector");
    w.kv_str("vendor_name", "Carver Automation Corporation");
    w.kv_str("uid", replica_id);
    w.end_obj();
    w.key("extensions");
    w.begin_arr();
    w.comma();
    w.begin_obj();
    w.kv_str("name", "gnmi");
    w.kv_str("uid", pool_id);
    w.end_obj();
    w.end_arr();
    w.end_obj();
}

#[allow(clippy::too_many_arguments)]
fn write_envelope_head(
    w: &mut JsonWriter<'_>,
    id_gen: &mut OcsfIdGenerator,
    time_ms: u64,
    class_uid: i32,
    category_uid: i32,
    activity_id: i32,
    severity_id: i32,
    status_id: i32,
    status_detail: Option<&str>,
    log_provider: &str,
) {
    let mut id_buf = [0u8; 36];
    let id = id_gen.next_uuidv7_into(time_ms, &mut id_buf);
    w.begin_obj();
    w.kv_str("id", id);
    w.kv_u64("time", time_ms);
    w.kv_i32("class_uid", class_uid);
    w.kv_i32("category_uid", category_uid);
    w.kv_i32("activity_id", activity_id);
    w.kv_i64(
        "type_uid",
        i64::from(class_uid) * 100 + i64::from(activity_id),
    );
    w.kv_i32("severity_id", severity_id);
    w.kv_str("severity", severity_label(severity_id));
    w.kv_i32("status_id", status_id);
    w.kv_str("status", if status_id == 1 { "Success" } else { "Failure" });
    w.kv_opt_str("status_detail", status_detail);
    w.kv_str("source", "gnmi");
    w.kv_str("source_type", "gnmi-collector");
    w.kv_str("log_provider", log_provider);
    w.kv_str("log_name", OCSF_EVENT_SUBJECT);
}

/// Serialize an OCSF v1.7.0 `6007` (`category_uid: 6`) event directly into `out`.
pub fn write_capabilities_probe_event(
    out: &mut BytesMut,
    id_gen: &mut OcsfIdGenerator,
    pool_id: &str,
    replica_id: &str,
    device_uid: Option<&str>,
    report: &CapabilitiesReport,
) {
    let time_ms = now_unix_ms();
    let (activity_id, severity_id, status_id) = if report.supported {
        (2, 1, 1)
    } else {
        (6, 3, 2)
    };
    let mut w = JsonWriter::new(out);
    write_envelope_head(
        &mut w,
        id_gen,
        time_ms,
        6007,
        6,
        activity_id,
        severity_id,
        status_id,
        report.error_detail.as_deref(),
        "gnmi-capabilities",
    );
    w.key("message");
    w.out.put_u8(b'"');
    if report.supported {
        w.out.put_slice(b"gNMI Capabilities verified on ");
        write_json_str_inner(w.out, &report.endpoint);
        w.out.put_slice(b" (PROTO + openconfig-interfaces)");
    } else {
        w.out.put_slice(b"gNMI Capabilities check failed on ");
        write_json_str_inner(w.out, &report.endpoint);
        w.out.put_slice(b": ");
        write_json_str_inner(
            w.out,
            report
                .error_detail
                .as_deref()
                .unwrap_or("incompatible target"),
        );
    }
    w.out.put_u8(b'"');
    write_metadata(&mut w, pool_id, replica_id);
    w.key("device");
    w.begin_obj();
    w.kv_str("uid", device_uid.unwrap_or(&report.endpoint));
    w.kv_str("name", &report.endpoint);
    w.end_obj();
    w.key("dst_endpoint");
    w.begin_obj();
    w.kv_str("svc_name", "gnmi");
    w.kv_str("hostname", &report.endpoint);
    w.end_obj();
    write_observables(&mut w, device_uid, Some(&report.endpoint), &[]);
    w.key("unmapped");
    w.begin_obj();
    w.kv_str("pool_id", pool_id);
    w.kv_str("replica_id", replica_id);
    w.kv_str("gnmi_version", &report.gnmi_version);
    w.kv_bool("has_proto", report.has_proto);
    w.kv_bool(
        "openconfig_interfaces_supported",
        report.openconfig_interfaces_supported,
    );
    w.kv_bool("openconfig_qos", report.openconfig_qos);
    w.kv_bool(
        "openconfig_platform_transceiver",
        report.openconfig_platform_transceiver,
    );
    w.kv_bool("wjh_supported", report.wjh_supported);
    w.key("supported_encodings");
    w.begin_arr();
    for enc in &report.supported_encodings {
        w.write_str_item(enc);
    }
    w.end_arr();
    w.kv_bool("supported", report.supported);
    w.kv_u64("latency_ms", report.latency_ms);
    w.kv_opt_str("error_code", report.error_code.as_deref());
    w.end_obj();
    w.end_obj();
}

/// Serialize an OCSF v1.7.0 `1008` (`category_uid: 1`) event directly into `out`.
#[allow(clippy::too_many_arguments)]
pub fn write_lifecycle_gap_event(
    out: &mut BytesMut,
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
) {
    let time_ms = now_unix_ms();
    let mut w = JsonWriter::new(out);
    write_envelope_head(
        &mut w,
        id_gen,
        time_ms,
        1008,
        1,
        activity_id,
        severity_id,
        status_id,
        Some(reason),
        "gnmi-collector",
    );
    w.kv_str("message", message);
    write_metadata(&mut w, pool_id, replica_id);
    w.key("device");
    w.begin_obj();
    w.kv_str("uid", device_uid);
    w.end_obj();
    write_observables(&mut w, Some(device_uid), endpoint, &[]);
    w.key("unmapped");
    w.begin_obj();
    w.kv_str("pool_id", pool_id);
    w.kv_str("replica_id", replica_id);
    w.kv_str("reason", reason);
    w.kv_u64("dropped_points", dropped_points as u64);
    w.end_obj();
    w.end_obj();
}

/// Serialize an OCSF v1.7.0 event (`4001` or `1008`) for an `ON_CHANGE` gNMI update or WJH drop directly into `out`.
#[allow(clippy::too_many_arguments)]
pub fn write_notification_ocsf_event(
    out: &mut BytesMut,
    id_gen: &mut OcsfIdGenerator,
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    kind: OnChangeEventKind,
    timestamp_ns: u64,
    value: &str,
    attrs: &[(&str, &str)],
) {
    let time_ms = ns_to_ms(timestamp_ns);
    let (class_uid, category_uid, activity_id, severity_id, status_id, msg_prefix) = match kind {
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
        OnChangeEventKind::HardwareDropWjh => (1008, 1, 2, 4, 2, "gNMI hardware drop (WJH) on "),
    };
    let mut w = JsonWriter::new(out);
    write_envelope_head(
        &mut w,
        id_gen,
        time_ms,
        class_uid,
        category_uid,
        activity_id,
        severity_id,
        status_id,
        Some(value),
        "gnmi-collector",
    );
    w.key("message");
    w.out.put_u8(b'"');
    w.out.put_slice(msg_prefix.as_bytes());
    write_json_str_inner(w.out, device_uid);
    w.out.put_slice(b": ");
    write_json_str_inner(w.out, value);
    w.out.put_u8(b'"');
    write_metadata(&mut w, pool_id, replica_id);
    w.key("device");
    w.begin_obj();
    w.kv_str("uid", device_uid);
    w.end_obj();
    write_observables(&mut w, Some(device_uid), endpoint, attrs);
    w.key("unmapped");
    w.begin_obj();
    w.kv_str("pool_id", pool_id);
    w.kv_str("replica_id", replica_id);
    w.kv_str("state", value);
    w.key("attributes");
    w.begin_obj();
    for &(k, v) in attrs {
        w.kv_str(k, v);
    }
    w.end_obj();
    w.end_obj();
    w.end_obj();
}

#[inline]
fn write_json_str_inner(out: &mut BytesMut, s: &str) {
    let bytes = s.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let esc: Option<&[u8]> = match b {
            b'"' => Some(b"\\\""),
            b'\\' => Some(b"\\\\"),
            0x08 => Some(b"\\b"),
            0x0c => Some(b"\\f"),
            b'\n' => Some(b"\\n"),
            b'\r' => Some(b"\\r"),
            b'\t' => Some(b"\\t"),
            0x00..=0x1f => None,
            _ => continue,
        };
        if start < i {
            out.put_slice(&bytes[start..i]);
        }
        if let Some(seq) = esc {
            out.put_slice(seq);
        } else {
            let unicode = [
                b'\\',
                b'u',
                b'0',
                b'0',
                HEX_LOWER[(b >> 4) as usize],
                HEX_LOWER[(b & 0x0f) as usize],
            ];
            out.put_slice(&unicode);
        }
        start = i + 1;
    }
    if start < bytes.len() {
        out.put_slice(&bytes[start..]);
    }
}

pub async fn publish_ocsf_bytes(client: &async_nats::Client, payload: Bytes) {
    if let Err(err) = client.publish(OCSF_EVENT_SUBJECT, payload).await {
        tracing::warn!(subject = OCSF_EVENT_SUBJECT, error = %err, "failed to publish gNMI OCSF event");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn direct_ocsf_json_escapes_strings_and_emits_valid_uuidv7() {
        let mut id_gen = OcsfIdGenerator::from_seed(0x0102_0304_0506_0708);
        let mut out = BytesMut::with_capacity(2048);
        let attrs = [
            ("interface", "eth0\n\"quoted\"\\x"),
            ("neighbor", "192.0.2.1"),
        ];
        write_notification_ocsf_event(
            &mut out,
            &mut id_gen,
            "pool-1",
            "rep-1",
            "dev-1",
            Some("192.0.2.10:6030"),
            OnChangeEventKind::HardwareDropWjh,
            1_800_000_000_000_000_000,
            "L3_DROP\t\x01",
            &attrs,
        );
        let v: serde_json::Value = serde_json::from_slice(&out).expect("valid OCSF JSON");
        let id = Uuid::parse_str(v["id"].as_str().unwrap()).unwrap();
        assert_eq!(id.get_version_num(), 7);
        assert_eq!(v["class_uid"], 1008);
        assert_eq!(v["category_uid"], 1);
        assert_eq!(v["type_uid"], 100802);
        assert_eq!(v["status_detail"], "L3_DROP\t\x01");
        assert_eq!(
            v["unmapped"]["attributes"]["interface"],
            "eth0\n\"quoted\"\\x"
        );
        assert!(v["observables"].as_array().is_some_and(|a| a.len() == 5));
        let first_id = v["id"].as_str().unwrap().to_owned();

        out.clear();
        write_lifecycle_gap_event(
            &mut out,
            &mut id_gen,
            "pool-1",
            "rep-1",
            "dev-1",
            Some("dialout://leaf-01:9339"),
            3,
            2,
            2,
            "gap",
            "test_reason",
            7,
        );
        let v2: serde_json::Value = serde_json::from_slice(&out).expect("valid lifecycle JSON");
        assert_ne!(v2["id"].as_str().unwrap(), first_id);
        assert_eq!(v2["unmapped"]["dropped_points"], 7);
    }

    #[test]
    fn uuidv7_counter_is_strictly_monotonic_within_and_across_ms_rollover() {
        let mut id_gen = OcsfIdGenerator::from_seed(0xdead_beef_cafe_babe);
        let mut buf = [0u8; 36];
        let mut prev = String::new();
        for i in 0..5_000 {
            let ms = if i == 4_500 {
                1_800_000_000_000u64 - 5 // clock step backward must remain monotonic
            } else {
                1_800_000_000_000u64
            };
            let cur = id_gen.next_uuidv7_into(ms, &mut buf).to_owned();
            if !prev.is_empty() {
                assert!(cur > prev, "UUIDv7 regressed at {i}: {cur} <= {prev}");
            }
            let parsed = Uuid::parse_str(&cur).unwrap();
            assert_eq!(parsed.get_version_num(), 7);
            prev = cur;
        }
    }
}
