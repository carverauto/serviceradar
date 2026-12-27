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

//! Per-record zero-allocation OTLP `LogRecord` decoder and sink writer.

use std::ops::Range;

use snapshot_client::{DeviceAttributionSnapshot, RuleSetSnapshot as ClientRuleSetSnapshot};

use crate::arena::TableRowSink;
use crate::tables::TableId;
use crate::transforms::ids::timestamp_ms_from_micros;
use crate::transforms::{MessageView, TransformContext, TransformOutputs};

use super::COLLECTOR_COLUMN_PREFIX;
use super::helpers::{derive_log_row_uuid, normalize_otlp_severity};
use super::wire;

#[derive(Default, Clone, Copy)]
struct LogColumnOverrides<'a> {
    source: Option<&'a str>,
    source_ip: Option<&'a str>,
    service_name: Option<&'a str>,
    service_version: Option<&'a str>,
    service_instance: Option<&'a str>,
}

/// Per-message read-only context shared by every `LogRecord` in a request.
pub(super) struct LogEnv<'a> {
    pub(super) msg: &'a MessageView<'a>,
    pub(super) ctx: &'a TransformContext<'a>,
    pub(super) normalized: bool,
    pub(super) snmp_partition: Option<&'a str>,
    pub(super) msg_identity: Option<&'a str>,
    pub(super) subject_source: Option<&'a str>,
    pub(super) rule_snap: Option<&'a ClientRuleSetSnapshot>,
    pub(super) attr_snap: Option<&'a DeviceAttributionSnapshot>,
}

/// Resolved `Resource` and `InstrumentationScope` context for a `ScopeLogs`.
pub(super) struct ScopeCtx<'a> {
    pub(super) resource_end: usize,
    pub(super) res_fields: wire::ResourceFields<'a>,
    pub(super) scope_end: usize,
    pub(super) scope_name: Option<&'a str>,
    pub(super) scope_version: Option<&'a str>,
}

/// Mutable worker-owned outputs for the current message.
pub(super) struct LogSinks<'a> {
    pub(super) scratch_str: &'a mut String,
    pub(super) sinks: &'a mut [TableRowSink],
    pub(super) outputs: &'a mut TransformOutputs,
    pub(super) emitted: usize,
}

#[inline]
fn append_json(
    dst: &mut String,
    f: impl FnOnce(&mut String) -> Result<(), wire::WireError>,
) -> Result<Range<usize>, wire::WireError> {
    let start = dst.len();
    f(dst)?;
    Ok(start..dst.len())
}

pub(super) fn process_otlp_log_record(
    lr_bytes: &[u8],
    env: &LogEnv<'_>,
    scope: &ScopeCtx<'_>,
    out: &mut LogSinks<'_>,
) -> Result<(), wire::WireError> {
    let msg = env.msg;
    let normalized = env.normalized;
    let mut lr = wire::WireReader::new(lr_bytes);
    let mut time_ns: u64 = 0;
    let mut observed_ns: u64 = 0;
    let mut sev_num: i32 = 0;
    let mut sev_text: Option<&str> = None;
    let mut body_bytes: Option<&[u8]> = None;
    let mut flags: u32 = 0;
    let mut trace_raw: &[u8] = &[];
    let mut span_raw: &[u8] = &[];
    let mut event_name: Option<&str> = None;
    let mut col = LogColumnOverrides::default();
    let mut attr_source_ip: Option<&str> = None;
    let mut attr_remote_addr: Option<&str> = None;
    let mut attr_source: Option<&str> = None;

    while let Some((ltag, lwt)) = lr.next_tag()? {
        match (ltag, lwt) {
            (1, wire::WIRE_FIXED64) => time_ns = lr.read_fixed64()?,
            (2, wire::WIRE_VARINT) => sev_num = lr.read_varint()? as i32,
            (3, wire::WIRE_LEN_DELIM) => {
                let s = lr.read_str()?;
                sev_text = (!s.is_empty()).then_some(s);
            }
            (5, wire::WIRE_LEN_DELIM) => body_bytes = Some(lr.read_len_delimited()?),
            (6, wire::WIRE_LEN_DELIM) => {
                let (k, v) = wire::read_otlp_kv(lr.read_len_delimited()?)?;
                let Some(s) = v.and_then(wire::any_value_as_str) else {
                    continue;
                };
                if normalized && let Some(col_name) = k.strip_prefix(COLLECTOR_COLUMN_PREFIX) {
                    let val = if s.is_empty() { None } else { Some(s) };
                    match col_name {
                        "source" => col.source = val,
                        "source_ip" => col.source_ip = val,
                        "service_name" => col.service_name = val,
                        "service_version" => col.service_version = val,
                        "service_instance" => col.service_instance = val,
                        _ => {}
                    }
                } else if !normalized {
                    match k {
                        "source_ip" | "sourceIp" => attr_source_ip = Some(s),
                        "_remote_addr" => attr_remote_addr = Some(s),
                        "source" => attr_source = Some(s),
                        _ => {}
                    }
                }
            }
            (8, wire::WIRE_FIXED32) => flags = lr.read_fixed32()?,
            (9, wire::WIRE_LEN_DELIM) => trace_raw = lr.read_len_delimited()?,
            (10, wire::WIRE_LEN_DELIM) => span_raw = lr.read_len_delimited()?,
            (11, wire::WIRE_FIXED64) => observed_ns = lr.read_fixed64()?,
            (12, wire::WIRE_LEN_DELIM) => {
                let s = lr.read_str()?;
                event_name = (!s.is_empty()).then_some(s);
            }
            _ => lr.skip(lwt)?,
        }
    }

    let mut trace_hex = [0u8; 32];
    let trace_id = wire::normalize_trace_id(trace_raw, &mut trace_hex);
    let mut span_hex = [0u8; 16];
    let span_id = wire::normalize_span_id(span_raw, &mut span_hex);

    let timestamp_us = if time_ns > 0 {
        (time_ns / 1_000) as i64
    } else if observed_ns > 0 {
        (observed_ns / 1_000) as i64
    } else {
        msg.received_at_us
    };
    let observed_us = if observed_ns > 0 {
        (observed_ns / 1_000) as i64
    } else {
        msg.received_at_us
    };

    let (severity_text, severity_number) = normalize_otlp_severity(sev_num, sev_text, normalized);

    let trace_flags = trace_id.and_then(|_| {
        let low = (flags & 0xff) as i32;
        if normalized && low == 0 {
            None
        } else {
            Some(low)
        }
    });

    let (source, source_ip, service_name, service_version, service_instance) = if normalized {
        (
            col.source.or(env.subject_source),
            col.source_ip,
            col.service_name,
            col.service_version,
            col.service_instance,
        )
    } else {
        let resolved_ip = attr_source_ip
            .and_then(wire::extract_ip_address)
            .or_else(|| attr_remote_addr.and_then(wire::extract_ip_address))
            .or_else(|| attr_source.and_then(wire::extract_ip_address))
            .map(|(s, _)| s);
        (
            env.subject_source,
            resolved_ip,
            scope.res_fields.service_name,
            scope.res_fields.service_version,
            scope.res_fields.service_instance,
        )
    };

    // SNMP trap confirmed-only device_uid attribution (never fails batch).
    let attributed_device_uid = if let (Some(part), Some(ip_str), Some(snap)) =
        (env.snmp_partition, source_ip, env.attr_snap)
        && let Some((_, parsed_ip)) = wire::extract_ip_address(ip_str)
    {
        snap.device_by_confirmed_ip(part, parsed_ip)
    } else {
        None
    };

    let row_uuid = derive_log_row_uuid(
        timestamp_ms_from_micros(timestamp_us),
        env.msg_identity,
        out.emitted,
        lr_bytes,
    );

    // SNMP trap partition comes strictly from the 4th subject token; the
    // attribution columns are NOT NULL DEFAULT '' so absent values are "".
    let (ingest_agent_id, ingest_partition) = match env.snmp_partition {
        Some(part) => ("", part),
        None => (msg.ingest_agent_id, msg.ingest_partition),
    };

    let skip_prefix = normalized.then_some(COLLECTOR_COLUMN_PREFIX);
    let extra = attributed_device_uid.map(|uid| ("device_uid", uid));
    let s = &mut *out.scratch_str;
    s.truncate(scope.scope_end);
    let body_range = match body_bytes {
        Some(bb) => {
            let start = s.len();
            wire::write_any_value_body(bb, s)?.then_some(start..s.len())
        }
        None => None,
    };
    let scope_range = scope.resource_end..scope.scope_end;
    let attrs_range = append_json(s, |d| {
        wire::write_kv_fields_json(lr_bytes, 6, skip_prefix, extra, d).map(drop)
    })?;
    let res_range = 0..scope.resource_end;
    let body = body_range.clone().map(|r| &s[r]);

    if let Some(sink) = wire::find_sink(out.sinks, TableId::Logs) {
        sink.begin_row(env.ctx.msg_idx);
        sink.push_uuid(&row_uuid); // 0: id
        sink.push_timestamp_micros(timestamp_us); // 1: timestamp
        sink.push_str(msg.ingest_identity); // 2: ingest_identity
        sink.push_opt_str(severity_text); // 3: severity_text
        sink.push_opt_i32(severity_number); // 4: severity_number
        sink.push_opt_str(body); // 5: body
        sink.push_opt_str(service_name); // 6: service_name
        sink.push_opt_str(source); // 7: source
        sink.push_str(ingest_agent_id); // 8: ingest_agent_id
        sink.push_str(ingest_partition); // 9: ingest_partition
        sink.push_opt_str(trace_id); // 10: trace_id
        sink.push_opt_str(span_id); // 11: span_id
        sink.push_opt_str(event_name); // 12: event_name
        sink.push_opt_str(source_ip); // 13: source_ip
        sink.push_opt_str(service_version); // 14: service_version
        sink.push_opt_timestamp_micros(Some(observed_us)); // 15: observed_timestamp
        sink.push_opt_i32(trace_flags); // 16: trace_flags
        sink.push_opt_str(service_instance); // 17: service_instance
        sink.push_opt_str(scope.scope_name); // 18: scope_name
        sink.push_opt_str(scope.scope_version); // 19: scope_version
        sink.push_json_raw(&s[scope_range]); // 20: scope_attributes
        sink.push_json_raw(&s[attrs_range.clone()]); // 21: attributes
        sink.push_json_raw(&s[res_range.clone()]); // 22: resource_attributes
        sink.push_timestamp_micros(msg.received_at_us); // 23: created_at
        sink.end_row()?;
    }

    if let Some(svc) = service_name
        && !svc.is_empty()
    {
        wire::emit_service_catalog_observation(msg, "logs", svc, out.outputs);
    }

    if let Some(snap) = env.rule_snap
        && (snap.index.stats().log_rules > 0 || snap.index.stats().promotion_rules > 0)
    {
        use crate::transforms::candidates::{emit, string_field};
        use std::fmt::Write as _;
        let attrs = &s[attrs_range];
        let resource = &s[res_range];
        let mut buf = [0; 36];
        crate::transforms::ids::format_uuid_bytes_lower(&row_uuid, &mut buf);
        let id = std::str::from_utf8(&buf).unwrap();
        let slot = 1 + usize::from(attributed_device_uid.is_some());
        let mut scratch = std::mem::take(&mut out.outputs.rule_records[slot]);
        let dst = &mut scratch.json;
        dst.clear();
        dst.push('{');
        string_field(dst, "id", id);
        write!(dst, ",\"timestamp_us\":{timestamp_us}").unwrap();
        if let Some(n) = severity_number {
            write!(dst, ",\"severity_number\":{n}").unwrap();
        }
        for (name, field) in [
            ("severity_text", severity_text), ("body", body),
            ("service_name", service_name), ("source", source),
            ("source_ip", source_ip), ("device_uid", attributed_device_uid),
        ] {
            if let Some(text) = field {
                string_field(dst, name, text);
            }
        }
        dst.push_str(",\"attributes\":");
        if attrs.contains("serviceradar.ingest") {
            if !scratch.value.decode(attrs) {
                out.outputs.rule_records[slot] = scratch;
                return Err(wire::WireError::new("invalid log attributes"));
            }
            let attributes = scratch.value.root();
            dst.push('{');
            attributes.for_each_field(|key, value| {
                if key != "serviceradar.ingest" {
                    crate::transforms::candidates::node_field(dst, key, value);
                }
            });
            append_ingest(dst, attributes.get("serviceradar.ingest"), msg.subject);
        } else {
            dst.push_str(&attrs[..attrs.len() - 1]);
            append_ingest(dst, None, msg.subject);
        }
        dst.push_str(",\"resource_attributes\":");
        dst.push_str(resource);
        dst.push('}');
        if !scratch.value.decode(dst) {
            out.outputs.rule_records[slot] = scratch;
            return Err(wire::WireError::new("invalid log rule record"));
        }
        let view = serviceradar_rule_index::RecordView::from_log(scratch.value.root());
        let promotion = snap.index.borrowed_promotion(&view, &mut scratch.indexes);
        snap.index.visit_matches(
            serviceradar_rule_index::Signal::Log, &view, &mut scratch.indexes,
            |rule, rev, fields, group, violated, recovery| {
                    emit(out.outputs, env.ctx.candidate_inline_max_bytes(), rule, rev, fields, violated, recovery,
                        "log", group, id, timestamp_us, scratch.value.root(), &scratch.json);
            });
        let result = if let Some(pm) = promotion {
            super::rules_promo::emit_promoted_event(msg, env.ctx, out.sinks, out.outputs,
                &pm.rule_id, &pm.name, &pm.event, id, timestamp_us, body, service_name,
                source, source_ip, trace_id, span_id, attributed_device_uid,
                scratch.value.root(), (attrs, resource))
        } else {
            Ok(())
        };
        out.outputs.rule_records[slot] = scratch;
        result?;
    }
    Ok(())
}

fn append_ingest(dst: &mut String, ingest: Option<serviceradar_rule_index::Node<'_>>, subject: &str) {
    if let Some(value) = ingest
        && (!value.is_object() || value.get("subject").is_some())
    {
        crate::transforms::candidates::node_field(dst, "serviceradar.ingest", value);
    } else {
        if !dst.ends_with('{') {
            dst.push(',');
        }
        dst.push_str(r#""serviceradar.ingest":{"#);
        if let Some(obj) = ingest {
            obj.for_each_field(|key, value| crate::transforms::candidates::node_field(dst, key, value));
        }
        crate::transforms::candidates::string_field(dst, "subject", subject);
        dst.push('}');
    }
    dst.push('}');
}
