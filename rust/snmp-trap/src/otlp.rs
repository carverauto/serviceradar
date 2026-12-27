//! Zero-dependency OTLP `ExportLogsServiceRequest` protobuf encoder and zstd
//! batch compressor matching `rust/telemetry-writer`'s `transform_snmp_traps`.

use crate::translate::TranslatedTrap;
use std::io;

/// NATS header name checked by `rust/telemetry-writer` on `traps.snmp.v1.*`.
pub const LOG_SCHEMA_HEADER: &str = "Sr-Log-Schema";

/// Required value of [`LOG_SCHEMA_HEADER`] on `traps.snmp.v1.*`.
pub const OTLP_NORMALIZED_SCHEMA: &str = "otlp-normalized-v1";

/// Collector column attributes stripped into top-level columns by `telemetry-writer`.
const COL_SOURCE: &str = "serviceradar.column.source";
const COL_SOURCE_IP: &str = "serviceradar.column.source_ip";
const COL_SERVICE_NAME: &str = "serviceradar.column.service_name";
const COL_SERVICE_VERSION: &str = "serviceradar.column.service_version";
const COL_SERVICE_INSTANCE: &str = "serviceradar.column.service_instance";

/// Descriptive collector identity attached to every batch.
///
/// The writer never treats these fields as an authenticated agent identity;
/// the authoritative partition comes strictly from the NATS subject.
#[derive(Clone, Debug)]
pub struct CollectorInfo<'a> {
    pub service_name: &'a str,
    pub service_version: &'a str,
    pub service_instance: &'a str,
    pub scope_name: &'a str,
    pub scope_version: &'a str,
}

impl Default for CollectorInfo<'static> {
    fn default() -> Self {
        Self {
            service_name: "serviceradar-trapd",
            service_version: env!("CARGO_PKG_VERSION"),
            service_instance: "",
            scope_name: "serviceradar.trapd",
            scope_version: env!("CARGO_PKG_VERSION"),
        }
    }
}

/// Encodes one translated trap as a length-delimited `ScopeLogs.log_records`
/// field entry (tag 2, wire type 2). Multiple entries can be concatenated
/// inside [`crate::Batcher`] and wrapped once with [`wrap_scope_logs_request`].
pub fn encode_log_record_entry(
    trap: &TranslatedTrap,
    time_unix_nano: u64,
    observed_unix_nano: u64,
    collector: &CollectorInfo<'_>,
    out: &mut Vec<u8>,
) {
    pb::msg(2, out, |rec| {
        pb::fixed64(1, time_unix_nano, rec);
        pb::varint_field(2, trap.severity_number as u64, rec);
        pb::str(3, trap.severity_text, rec);
        pb::msg(5, rec, |body| pb::str(1, &trap.body, body));

        encode_kv_str(6, COL_SOURCE, "snmp", rec);
        encode_kv_str(6, COL_SOURCE_IP, &trap.source_ip, rec);
        if !collector.service_name.is_empty() {
            encode_kv_str(6, COL_SERVICE_NAME, collector.service_name, rec);
        }
        if !collector.service_version.is_empty() {
            encode_kv_str(6, COL_SERVICE_VERSION, collector.service_version, rec);
        }
        if !collector.service_instance.is_empty() {
            encode_kv_str(6, COL_SERVICE_INSTANCE, collector.service_instance, rec);
        }
        encode_kv_str(6, "source", &trap.source, rec);
        encode_kv_str(6, "source_ip", &trap.source_ip, rec);
        encode_kv_str(6, "version", trap.version, rec);
        encode_snmp_attr(trap, rec);

        pb::fixed64(11, observed_unix_nano, rec);
        pb::str(12, &trap.event_name, rec);
    });
}

/// Wraps concatenated `ScopeLogs.log_records` entries in an OTLP
/// `ExportLogsServiceRequest` protobuf payload.
pub fn wrap_scope_logs_request(
    log_record_entries: &[u8],
    collector: &CollectorInfo<'_>,
    out: &mut Vec<u8>,
) {
    out.clear();
    pb::msg(1, out, |rl| {
        pb::msg(1, rl, |resource| {
            if !collector.service_name.is_empty() {
                encode_kv_str(1, "service.name", collector.service_name, resource);
            }
            if !collector.service_version.is_empty() {
                encode_kv_str(1, "service.version", collector.service_version, resource);
            }
            if !collector.service_instance.is_empty() {
                encode_kv_str(
                    1,
                    "service.instance.id",
                    collector.service_instance,
                    resource,
                );
            }
        });
        pb::msg(2, rl, |sl| {
            pb::msg(1, sl, |scope| {
                if !collector.scope_name.is_empty() {
                    pb::str(1, collector.scope_name, scope);
                }
                if !collector.scope_version.is_empty() {
                    pb::str(2, collector.scope_version, scope);
                }
            });
            sl.extend_from_slice(log_record_entries);
        });
    });
}

/// Compresses an encoded OTLP `ExportLogsServiceRequest` with zstd.
pub fn compress_otlp_batch(payload: &[u8], level: i32) -> io::Result<Vec<u8>> {
    zstd::encode_all(payload, level)
}

fn encode_snmp_attr(trap: &TranslatedTrap, rec: &mut Vec<u8>) {
    encode_kv_msg(6, "snmp", rec, |snmp| {
        encode_kv_str(1, "pdu_type", trap.pdu_type, snmp);
        encode_kv_msg(1, "trap", snmp, |meta| {
            if let Some(oid) = &trap.trap.oid {
                encode_kv_str(1, "oid", oid, meta);
            }
            if let Some(name) = &trap.trap.name {
                encode_kv_str(1, "name", name, meta);
            }
            if let Some(module) = &trap.trap.module {
                encode_kv_str(1, "module", module, meta);
            }
            encode_kv_bool(1, "resolved", trap.trap.resolved, meta);
            encode_kv_str(1, "severity", trap.trap.severity.name(), meta);
        });
        if let Some(uptime) = trap.uptime {
            encode_kv_int(1, "uptime", i64::from(uptime), snmp);
        }
        if let Some(v1) = &trap.v1 {
            encode_kv_str(1, "enterprise", &v1.enterprise, snmp);
            encode_kv_str(1, "agent_address", &v1.agent_address.to_string(), snmp);
            encode_kv_int(1, "generic_trap", v1.generic_trap, snmp);
            encode_kv_int(1, "specific_trap", v1.specific_trap, snmp);
        }
        if let Some(undecoded) = trap.undecoded {
            encode_kv_bool(1, "partial", true, snmp);
            encode_kv_int(1, "undecoded_varbind", undecoded.position as i64, snmp);
            encode_kv_int(1, "undecoded_bytes", undecoded.bytes_left as i64, snmp);
        }
        if trap.oversized {
            encode_kv_bool(1, "oversized", true, snmp);
        }
        encode_kv_array(1, "varbinds", snmp, |arr| {
            for vb in &trap.varbinds {
                pb::msg(1, arr, |elem| {
                    pb::msg(6, elem, |kv| {
                        encode_kv_str(1, "oid", &vb.oid, kv);
                        encode_kv_str(1, "value", &vb.value, kv);
                        encode_kv_str(1, "type", vb.value_type, kv);
                        if let Some(name) = &vb.name {
                            encode_kv_str(1, "name", name, kv);
                        }
                        if let Some(instance) = &vb.instance {
                            encode_kv_str(1, "instance", instance, kv);
                        }
                        if let Some(display) = &vb.display_value {
                            encode_kv_str(1, "display_value", display, kv);
                        }
                        if let Some(raw) = &vb.raw {
                            encode_kv_str(1, "raw", raw, kv);
                        }
                    });
                });
            }
        });
        encode_kv_msg(1, "vars", snmp, |vars| {
            for (k, v) in &trap.vars {
                encode_kv_str(1, k, v, vars);
            }
        });
        encode_kv_msg(1, "catalog", snmp, |cat| {
            if let Some(digest) = &trap.shipped_digest {
                encode_kv_str(1, "shipped_digest", digest, cat);
            }
            if let Some(digest) = &trap.operator_digest {
                encode_kv_str(1, "operator_digest", digest, cat);
            }
        });
    });
}

fn encode_kv_str(field: u32, key: &str, value: &str, out: &mut Vec<u8>) {
    pb::msg(field, out, |kv| {
        pb::str(1, key, kv);
        pb::msg(2, kv, |any| pb::str(1, value, any));
    });
}

fn encode_kv_bool(field: u32, key: &str, value: bool, out: &mut Vec<u8>) {
    pb::msg(field, out, |kv| {
        pb::str(1, key, kv);
        pb::msg(2, kv, |any| pb::varint_field(2, u64::from(value), any));
    });
}

fn encode_kv_int(field: u32, key: &str, value: i64, out: &mut Vec<u8>) {
    pb::msg(field, out, |kv| {
        pb::str(1, key, kv);
        pb::msg(2, kv, |any| pb::varint_field(3, value as u64, any));
    });
}

fn encode_kv_msg(field: u32, key: &str, out: &mut Vec<u8>, f: impl FnOnce(&mut Vec<u8>)) {
    pb::msg(field, out, |kv| {
        pb::str(1, key, kv);
        pb::msg(2, kv, |any| pb::msg(6, any, f));
    });
}

fn encode_kv_array(field: u32, key: &str, out: &mut Vec<u8>, f: impl FnOnce(&mut Vec<u8>)) {
    pb::msg(field, out, |kv| {
        pb::str(1, key, kv);
        pb::msg(2, kv, |any| pb::msg(5, any, f));
    });
}

/// Minimal protobuf wire writer with in-place length backpatching.
///
/// Reserves a 1-byte length slot first and shifts only when a message exceeds
/// 127 bytes, avoiding any intermediate `Vec` allocations.
mod pb {
    #[inline]
    pub(super) fn varint(mut v: u64, out: &mut Vec<u8>) {
        while v >= 0x80 {
            out.push((v as u8) | 0x80);
            v >>= 7;
        }
        out.push(v as u8);
    }

    #[inline]
    fn tag(field: u32, wire_type: u8, out: &mut Vec<u8>) {
        varint((u64::from(field) << 3) | u64::from(wire_type), out);
    }

    #[inline]
    pub(super) fn varint_field(field: u32, v: u64, out: &mut Vec<u8>) {
        tag(field, 0, out);
        varint(v, out);
    }

    #[inline]
    pub(super) fn fixed64(field: u32, v: u64, out: &mut Vec<u8>) {
        tag(field, 1, out);
        out.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub(super) fn str(field: u32, s: &str, out: &mut Vec<u8>) {
        let bytes = s.as_bytes();
        tag(field, 2, out);
        varint(bytes.len() as u64, out);
        out.extend_from_slice(bytes);
    }

    #[inline]
    pub(super) fn msg(field: u32, out: &mut Vec<u8>, f: impl FnOnce(&mut Vec<u8>)) {
        tag(field, 2, out);
        let len_pos = out.len();
        out.push(0);
        let body_start = out.len();
        f(out);
        let body_len = out.len() - body_start;
        if body_len < 0x80 {
            out[len_pos] = body_len as u8;
        } else {
            let mut len_buf = [0u8; 10];
            let mut n = body_len as u64;
            let mut len_bytes = 0usize;
            while n >= 0x80 {
                len_buf[len_bytes] = (n as u8) | 0x80;
                n >>= 7;
                len_bytes += 1;
            }
            len_buf[len_bytes] = n as u8;
            len_bytes += 1;
            let extra = len_bytes - 1;
            out.resize(out.len() + extra, 0);
            out.copy_within(body_start..body_start + body_len, body_start + extra);
            out[len_pos..len_pos + len_bytes].copy_from_slice(&len_buf[..len_bytes]);
        }
    }
}
