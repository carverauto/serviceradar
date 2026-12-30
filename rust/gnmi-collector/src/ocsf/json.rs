// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-DOM JSON encoding for callers that need the JSON representation.

use super::*;
use bytes::{BufMut, BytesMut};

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
    type_id: i64,
    value: ObservableValue<'_>,
) {
    w.comma();
    w.begin_obj();
    w.kv_str("name", name);
    w.kv_str("type", type_name);
    w.kv_i64("type_id", type_id);
    match value {
        ObservableValue::Text(s) => w.kv_str("value", s),
        ObservableValue::Port(port) => {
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
            w.kv_str("value", pstr);
        }
    }
    w.end_obj();
}

impl Event<'_> {
    fn encode_json<'a>(
        &self,
        out: &mut BytesMut,
        id_gen: &mut OcsfIdGenerator,
        attrs: impl Iterator<Item = (&'a str, &'a str)>,
        unmapped: impl FnOnce(&mut JsonWriter<'_>),
    ) {
        let mut id_buf = [0u8; 36];
        let id = id_gen.next_uuidv7_into(self.time_ms, &mut id_buf);
        let scan_endpoint = self.scan_endpoint();
        let mut w = JsonWriter::new(out);
        w.begin_obj();
        w.kv_str("id", id);
        w.kv_u64("time", self.time_ms);
        w.kv_i32("class_uid", self.class_uid);
        w.kv_i32("category_uid", self.category_uid());
        w.kv_i32("activity_id", self.activity_id);
        w.kv_i64("type_uid", self.type_uid());
        w.kv_i32("severity_id", self.severity_id);
        w.kv_str("severity", severity_label(self.severity_id));
        w.kv_i32("status_id", self.status_id);
        w.kv_str("status", self.status_label());
        w.kv_opt_str("status_detail", self.detail);
        w.kv_str("source", "gnmi");
        w.kv_str("source_type", "gnmi-collector");
        w.kv_str("log_provider", self.log_provider());
        w.kv_str("log_name", OCSF_EVENT_SUBJECT);
        w.key("message");
        w.out.put_u8(b'"');
        for part in self.message {
            write_json_str_inner(w.out, part);
        }
        w.out.put_u8(b'"');
        w.key("metadata");
        w.begin_obj();
        w.kv_str("version", OCSF_VERSION);
        w.key("product");
        w.begin_obj();
        w.kv_str("name", "serviceradar-gnmi-collector");
        w.kv_str("vendor_name", "Carver Automation Corporation");
        w.kv_str("uid", self.replica_id);
        w.end_obj();
        w.key("extensions");
        w.begin_arr();
        w.comma();
        w.begin_obj();
        w.kv_str("name", "gnmi");
        w.kv_str("uid", self.pool_id);
        w.end_obj();
        w.end_arr();
        w.end_obj();
        w.key("device");
        w.begin_obj();
        w.kv_str("uid", self.device_uid_value());
        if let Some(endpoint) = scan_endpoint {
            w.kv_str("name", endpoint);
        }
        w.end_obj();
        if let Some(endpoint) = scan_endpoint {
            w.key("dst_endpoint");
            w.begin_obj();
            w.kv_str("svc_name", "gnmi");
            w.kv_str("hostname", endpoint);
            w.end_obj();
        }
        w.key("observables");
        w.begin_arr();
        for_each_observable(
            self.device_uid,
            self.endpoint,
            attrs,
            |name, kind, type_id, val| {
                write_observable(&mut w, name, kind, type_id, val);
            },
        );
        w.end_arr();
        w.key("unmapped");
        w.begin_obj();
        unmapped(&mut w);
        w.end_obj();
        w.end_obj();
    }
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
    .encode_json(out, id_gen, std::iter::empty(), |w| {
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
    });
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
    .encode_json(out, id_gen, std::iter::empty(), |w| {
        w.kv_str("pool_id", pool_id);
        w.kv_str("replica_id", replica_id);
        w.kv_str("reason", reason);
        w.kv_u64("dropped_points", dropped_points as u64);
    });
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
    let (class_uid, activity_id, severity_id, status_id, prefix) = notification_spec(kind, value);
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
    .encode_json(out, id_gen, attrs.iter().copied(), |w| {
        w.kv_str("pool_id", pool_id);
        w.kv_str("replica_id", replica_id);
        w.kv_str("state", value);
        w.key("attributes");
        w.begin_obj();
        for &(k, v) in attrs {
            w.kv_str(k, v);
        }
        w.end_obj();
    });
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
