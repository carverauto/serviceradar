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

//! Zero-copy OTLP `ExportTraceServiceRequest` transform (`otel.traces.>`).

use std::fmt::Write as _;
use std::ops::Range;

use serviceradar_telemetry_proto::{StateFamily, TraceSummaryRefreshRequest, state_input};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::traces_json::{write_span_events_json, write_span_links_json};
use super::{saturating_i32, saturating_i64};

/// Largest timestamp (9999-12-31T23:59:59.999999Z) a TIMESTAMPTZ row accepts.
pub(super) const MAX_TIMESTAMP_US: i64 = 253_402_300_799_999_999;

struct TraceRun<'a, 'm> {
    msg: &'a MessageView<'m>,
    ctx: &'a TransformContext<'a>,
    emitted: usize,
    min_ts_us: i64,
    max_ts_us: i64,
}

struct SpanScope<'a> {
    resource_bytes: &'a [u8],
    res_fields: wire::ResourceFields<'a>,
    service_name: &'a str,
    scope_bytes: &'a [u8],
    scope_name: Option<&'a str>,
    scope_version: Option<&'a str>,
    scope_has_attrs: bool,
}

pub(super) fn transform_otlp_traces(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let mut run = TraceRun {
        msg,
        ctx,
        emitted: 0,
        min_ts_us: i64::MAX,
        max_ts_us: i64::MIN,
    };
    let result = (|| -> Result<(), wire::WireError> {
        let mut req = wire::WireReader::new(msg.payload);
        while let Some((tag, wt)) = req.next_tag()? {
            if tag == 1 && wt == wire::WIRE_LEN_DELIM {
                walk_resource_spans(req.read_len_delimited()?, &mut run, arena, sinks, outputs)?;
            } else {
                req.skip(wt)?;
            }
        }
        Ok(())
    })();
    if let Err(e) = result {
        return Ok(e.into_dead_letter("invalid_otlp_traces_protobuf"));
    }
    if run.emitted == 0 {
        return Ok(TransformOutcome::AckUnstored);
    }
    emit_trace_summary_refresh(msg, run.min_ts_us, run.max_ts_us, outputs);
    Ok(TransformOutcome::Stored)
}

fn walk_resource_spans(
    rs_bytes: &[u8],
    run: &mut TraceRun<'_, '_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<(), wire::WireError> {
    let mut resource_bytes: &[u8] = &[];
    let mut rs = wire::WireReader::new(rs_bytes);
    while let Some((rtag, rwt)) = rs.next_tag()? {
        if rtag == 1 && rwt == wire::WIRE_LEN_DELIM {
            resource_bytes = rs.read_len_delimited()?;
        } else {
            rs.skip(rwt)?;
        }
    }
    let res_fields = wire::scan_resource_fields(resource_bytes)?;
    let service_name = res_fields.service_name.unwrap_or("unknown");
    let before = run.emitted;

    let mut rs2 = wire::WireReader::new(rs_bytes);
    while let Some((rtag, rwt)) = rs2.next_tag()? {
        if rtag != 2 || rwt != wire::WIRE_LEN_DELIM {
            rs2.skip(rwt)?;
            continue;
        }
        let ss_bytes = rs2.read_len_delimited()?;
        let mut scope_bytes: &[u8] = &[];
        let mut ss = wire::WireReader::new(ss_bytes);
        while let Some((stag, swt)) = ss.next_tag()? {
            if stag == 1 && swt == wire::WIRE_LEN_DELIM {
                scope_bytes = ss.read_len_delimited()?;
            } else {
                ss.skip(swt)?;
            }
        }
        let (scope_name, scope_version, scope_has_attrs) = wire::scan_scope_header(scope_bytes)?;
        let scope = SpanScope {
            resource_bytes,
            res_fields,
            service_name,
            scope_bytes,
            scope_name,
            scope_version,
            scope_has_attrs,
        };

        let mut ss2 = wire::WireReader::new(ss_bytes);
        while let Some((stag, swt)) = ss2.next_tag()? {
            if stag != 2 || swt != wire::WIRE_LEN_DELIM {
                ss2.skip(swt)?;
                continue;
            }
            if let Some(ts) = emit_span(ss2.read_len_delimited()?, &scope, run, arena, sinks)? {
                run.min_ts_us = run.min_ts_us.min(ts);
                run.max_ts_us = run.max_ts_us.max(ts);
                run.emitted += 1;
            }
        }
    }

    if run.emitted > before && service_name != "unknown" {
        wire::emit_service_catalog_observation(run.msg, "traces", service_name, outputs);
    }
    Ok(())
}

#[inline]
fn append(
    dst: &mut String,
    f: impl FnOnce(&mut String) -> Result<(), wire::WireError>,
) -> Result<Range<usize>, wire::WireError> {
    let start = dst.len();
    f(dst)?;
    Ok(start..dst.len())
}

/// Writes one span row; returns its row timestamp, or `None` when the span
/// carries an invalid or all-zero trace/span id and is skipped.
fn emit_span(
    sp_bytes: &[u8],
    scope: &SpanScope<'_>,
    run: &TraceRun<'_, '_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
) -> Result<Option<i64>, wire::WireError> {
    let msg = run.msg;
    let mut sp = wire::WireReader::new(sp_bytes);
    let mut trace_raw: &[u8] = &[];
    let mut span_raw: &[u8] = &[];
    let mut parent_raw: &[u8] = &[];
    let mut trace_state: Option<&str> = None;
    let mut name: Option<&str> = None;
    let mut kind: i32 = 0;
    let mut start_ns: u64 = 0;
    let mut end_ns: u64 = 0;
    let mut dropped_attrs: u64 = 0;
    let mut dropped_events: u64 = 0;
    let mut dropped_links: u64 = 0;
    let mut status_code: i32 = 0;
    let mut status_msg: Option<&str> = None;

    while let Some((ptag, pwt)) = sp.next_tag()? {
        match (ptag, pwt) {
            (1, wire::WIRE_LEN_DELIM) => trace_raw = sp.read_len_delimited()?,
            (2, wire::WIRE_LEN_DELIM) => span_raw = sp.read_len_delimited()?,
            (3, wire::WIRE_LEN_DELIM) => {
                let s = sp.read_str()?;
                trace_state = (!s.is_empty()).then_some(s);
            }
            (4, wire::WIRE_LEN_DELIM) => parent_raw = sp.read_len_delimited()?,
            (5, wire::WIRE_LEN_DELIM) => name = Some(sp.read_str()?),
            (6, wire::WIRE_VARINT) => kind = sp.read_varint()? as i32,
            (7, wire::WIRE_FIXED64) => start_ns = sp.read_fixed64()?,
            (8, wire::WIRE_FIXED64) => end_ns = sp.read_fixed64()?,
            (10, wire::WIRE_VARINT) => dropped_attrs = sp.read_varint()?,
            (12, wire::WIRE_VARINT) => dropped_events = sp.read_varint()?,
            (14, wire::WIRE_VARINT) => dropped_links = sp.read_varint()?,
            (15, wire::WIRE_LEN_DELIM) => {
                let mut sr = wire::WireReader::new(sp.read_len_delimited()?);
                while let Some((st_tag, st_wt)) = sr.next_tag()? {
                    match (st_tag, st_wt) {
                        (2, wire::WIRE_LEN_DELIM) => {
                            let m = sr.read_str()?;
                            status_msg = (!m.is_empty()).then_some(m);
                        }
                        (3, wire::WIRE_VARINT) => status_code = sr.read_varint()? as i32,
                        _ => sr.skip(st_wt)?,
                    }
                }
            }
            _ => sp.skip(pwt)?,
        }
    }

    let mut trace_hex = [0u8; 32];
    let Some(trace_id) = wire::normalize_trace_id(trace_raw, &mut trace_hex) else {
        return Ok(None);
    };
    let mut span_hex = [0u8; 16];
    let Some(span_id) = wire::normalize_span_id(span_raw, &mut span_hex) else {
        return Ok(None);
    };
    let mut parent_hex = [0u8; 16];
    let parent_id = wire::normalize_span_id(parent_raw, &mut parent_hex);

    let timestamp_us = [start_ns, end_ns]
        .into_iter()
        .find(|&ns| ns > 0)
        .map(|ns| (ns / 1_000) as i64)
        .filter(|&us| us <= MAX_TIMESTAMP_US)
        .unwrap_or(msg.received_at_us);

    let s = &mut arena.scratch_str;
    s.clear();
    let scope_range = append(s, |d| {
        if scope.scope_has_attrs {
            wire::write_sorted_kv_slices_json(scope.scope_bytes, 3, d, 0)?;
        }
        Ok(())
    })?;
    let attrs_range = append(s, |d| {
        wire::write_kv_fields_json(sp_bytes, 9, None, None, d).map(drop)
    })?;
    let res_range = append(s, |d| {
        wire::write_kv_fields_json(scope.resource_bytes, 1, None, None, d).map(drop)
    })?;
    let events_range = append(s, |d| write_span_events_json(sp_bytes, d))?;
    let links_range = append(s, |d| write_span_links_json(sp_bytes, d))?;
    let scope_attrs = Some(&s[scope_range]).filter(|j| !j.is_empty() && *j != "{}");

    if let Some(sink) = wire::find_sink(sinks, TableId::OtelTraces) {
        use crate::transforms::logs::nul;
        let trace_state = nul::replace_nul_opt(trace_state);
        let name = nul::replace_nul_opt(name);
        let service_name = nul::replace_nul_cow(scope.service_name);
        let service_version = nul::replace_nul_opt(scope.res_fields.service_version);
        let service_instance = nul::replace_nul_opt(scope.res_fields.service_instance);
        let service_namespace =
            nul::replace_nul_cow(scope.res_fields.service_namespace.unwrap_or(""));
        let deployment_environment =
            nul::replace_nul_cow(scope.res_fields.deployment_environment.unwrap_or(""));
        let scope_name = nul::replace_nul_opt(scope.scope_name);
        let scope_version = nul::replace_nul_opt(scope.scope_version);
        let status_msg = nul::replace_nul_opt(status_msg);
        sink.begin_row(run.ctx.msg_idx);
        sink.push_str(trace_id); // 0: trace_id
        sink.push_str(span_id); // 1: span_id
        sink.push_timestamp_micros(timestamp_us); // 2: timestamp
        sink.push_opt_str(parent_id); // 3: parent_span_id
        sink.push_opt_str(trace_state.as_deref()); // 4: trace_state
        sink.push_opt_str(name.as_deref()); // 5: name
        sink.push_opt_i32(Some(kind)); // 6: kind
        sink.push_opt_i64(Some(saturating_i64(start_ns))); // 7: start_time_unix_nano
        sink.push_opt_i64(Some(saturating_i64(end_ns))); // 8: end_time_unix_nano
        sink.push_str(&service_name); // 9: service_name
        sink.push_opt_str(service_version.as_deref()); // 10: service_version
        sink.push_opt_str(service_instance.as_deref()); // 11: service_instance
        sink.push_str(&service_namespace); // 12: service_namespace
        sink.push_str(&deployment_environment); // 13: deployment_environment
        sink.push_opt_str(scope_name.as_deref()); // 14: scope_name
        sink.push_opt_str(scope_version.as_deref()); // 15: scope_version
        sink.push_opt_json_raw(scope_attrs); // 16: scope_attributes
        sink.push_i32(status_code); // 17: status_code
        sink.push_opt_str(status_msg.as_deref()); // 18: status_message
        sink.push_json_raw(&s[attrs_range]); // 19: attributes
        sink.push_json_raw(&s[res_range]); // 20: resource_attributes
        sink.push_json_raw(&s[events_range]); // 21: events
        sink.push_json_raw(&s[links_range]); // 22: links
        sink.push_i32(saturating_i32(dropped_attrs)); // 23: dropped_attributes_count
        sink.push_i32(saturating_i32(dropped_events)); // 24: dropped_events_count
        sink.push_i32(saturating_i32(dropped_links)); // 25: dropped_links_count
        sink.push_str(msg.ingest_identity); // 26: ingest_identity
        sink.push_str(msg.ingest_agent_id); // 27: ingest_agent_id
        sink.push_str(msg.ingest_partition); // 28: ingest_partition
        sink.end_row()?;
    }
    Ok(Some(timestamp_us))
}

pub(super) fn emit_trace_summary_refresh(
    msg: &MessageView<'_>,
    min_ts_us: i64,
    max_ts_us: i64,
    outputs: &mut TransformOutputs,
) {
    let start_ns = min_ts_us.saturating_mul(1_000);
    let end_ns = max_ts_us.saturating_mul(1_000);
    let mut key_buf = wire::StackStr::<128>::new();
    let fits = write!(
        &mut key_buf,
        "trace_refresh:{}:{}",
        min_ts_us / 60_000_000,
        max_ts_us / 60_000_000
    )
    .is_ok();
    let key_str = key_buf.as_str();
    if fits && !wire::mark_state_input_seen(key_str, outputs) {
        return;
    }
    let mut input = TransformOutputs::observation(
        &mut outputs.trace_pool,
        msg,
        key_str,
        StateFamily::TraceSummaryRefresh,
        || {
            state_input::Payload::TraceSummaryRefreshRequest(TraceSummaryRefreshRequest {
                reason: "ingest".to_owned(),
                ..Default::default()
            })
        },
    );
    let Some(state_input::Payload::TraceSummaryRefreshRequest(req)) = &mut input.payload else {
        unreachable!()
    };
    req.window_start_ns = start_ns;
    req.window_end_ns = end_ns;
    outputs.state_inputs.push(input);
}
