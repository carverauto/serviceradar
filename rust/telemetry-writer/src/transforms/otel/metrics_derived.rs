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

//! Transform for `otel.metrics.derived.*` (`serviceradar.metric.v1`).

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::parse_timestamp_micros;
use crate::transforms::ids::metric_row_id;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

pub(super) fn transform_derived_metrics(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let outcome = match schema_matches(msg.payload) {
        Ok(false) => return Ok(TransformOutcome::AckUnstored),
        Ok(true) => emit_derived_rows(msg, ctx, sinks, outputs),
        Err(e) => Err(e),
    };
    Ok(match outcome {
        Ok(0) => TransformOutcome::AckUnstored,
        Ok(_) => TransformOutcome::Stored,
        Err(e) => e.into_dead_letter("invalid_derived_metrics_protobuf"),
    })
}

fn schema_matches(payload: &[u8]) -> Result<bool, wire::WireError> {
    let mut batch = wire::WireReader::new(payload);
    let mut schema_ok = false;
    while let Some((tag, wt)) = batch.next_tag()? {
        if tag == 1 && wt == wire::WIRE_LEN_DELIM {
            schema_ok = batch.read_str()? == "serviceradar.metric.v1";
        } else {
            batch.skip(wt)?;
        }
    }
    Ok(schema_ok)
}

fn emit_derived_rows(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<usize, wire::WireError> {
    let mut emitted = 0usize;
    let mut batch = wire::WireReader::new(msg.payload);
    while let Some((tag, wt)) = batch.next_tag()? {
        if tag != 20 || wt != wire::WIRE_LEN_DELIM {
            batch.skip(wt)?;
            continue;
        }
        let m_bytes = batch.read_len_delimited()?;
        let mut mr = wire::WireReader::new(m_bytes);
        let mut unit: Option<&str> = None;
        while let Some((mtag, mwt)) = mr.next_tag()? {
            if mtag == 6 && mwt == wire::WIRE_LEN_DELIM {
                let u = mr.read_str()?;
                unit = (!u.is_empty()).then_some(u);
            } else {
                mr.skip(mwt)?;
            }
        }

        let mut mr2 = wire::WireReader::new(m_bytes);
        while let Some((mtag, mwt)) = mr2.next_tag()? {
            if mtag != 20 || mwt != wire::WIRE_LEN_DELIM {
                mr2.skip(mwt)?;
                continue;
            }
            let p_bytes = mr2.read_len_delimited()?;
            emit_derived_point(p_bytes, unit, msg, ctx, sinks, outputs)?;
            emitted += 1;
        }
    }
    Ok(emitted)
}

fn emit_derived_point(
    p_bytes: &[u8],
    unit: Option<&str>,
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<(), wire::WireError> {
    let mut pr = wire::WireReader::new(p_bytes);
    let mut value: f64 = 0.0;
    let mut observed_ns: u64 = 0;

    let mut service_name: &str = "unknown";
    let mut span_name: &str = "unknown";
    let mut span_kind: Option<&str> = None;
    let mut http_method: Option<&str> = None;
    let mut http_route: Option<&str> = None;
    let mut http_status_code: &str = "";
    let mut grpc_service: Option<&str> = None;
    let mut grpc_method: Option<&str> = None;
    let mut grpc_status_code: &str = "";

    let mut trace_raw: &str = "";
    let mut span_raw: &str = "";
    let mut meta_timestamp: Option<&str> = None;
    let mut duration_seconds: Option<f64> = None;
    let mut metric_type: Option<&str> = None;
    let mut is_slow = false;
    let mut component: Option<&str> = None;
    let mut level: Option<&str> = None;

    while let Some((ptag, pwt)) = pr.next_tag()? {
        match (ptag, pwt) {
            (1, wire::WIRE_FIXED64) => value = pr.read_f64()?,
            (4, wire::WIRE_VARINT) => observed_ns = pr.read_varint()?,
            (20, wire::WIRE_LEN_DELIM) => {
                let (k, v) = wire::read_string_map_entry(pr.read_len_delimited()?)?;
                match k {
                    "service_name" if !v.is_empty() => service_name = v,
                    "span_name" if !v.is_empty() => span_name = v,
                    "span_kind" if !v.is_empty() => span_kind = Some(v),
                    "http_method" if !v.is_empty() => http_method = Some(v),
                    "http_route" if !v.is_empty() => http_route = Some(v),
                    "http_status_code" => http_status_code = v,
                    "grpc_service" if !v.is_empty() => grpc_service = Some(v),
                    "grpc_method" if !v.is_empty() => grpc_method = Some(v),
                    "grpc_status_code" => grpc_status_code = v,
                    _ => {}
                }
            }
            (21, wire::WIRE_LEN_DELIM) => {
                let (k, v) = wire::read_string_map_entry(pr.read_len_delimited()?)?;
                match k {
                    "trace_id" => trace_raw = v,
                    "span_id" => span_raw = v,
                    "timestamp" => meta_timestamp = Some(v),
                    "duration_seconds" => duration_seconds = v.parse::<f64>().ok(),
                    "metric_type" if !v.is_empty() => metric_type = Some(v),
                    "is_slow" => is_slow = v.eq_ignore_ascii_case("true"),
                    "component" if !v.is_empty() => component = Some(v),
                    "level" if !v.is_empty() => level = Some(v),
                    _ => {}
                }
            }
            _ => pr.skip(pwt)?,
        }
    }

    let mut trace_hex = [0u8; 32];
    let trace_id = wire::normalize_trace_id(trace_raw.as_bytes(), &mut trace_hex);
    let mut span_hex = [0u8; 16];
    let span_id = wire::normalize_span_id(span_raw.as_bytes(), &mut span_hex);

    let timestamp_us = if observed_ns > 0 {
        (observed_ns / 1_000) as i64
    } else {
        meta_timestamp
            .and_then(parse_timestamp_micros)
            .unwrap_or(msg.received_at_us)
    };

    let mut key_hex = [0u8; 36];
    metric_row_id(
        timestamp_us,
        &[
            Some(span_name.as_bytes()),
            Some(service_name.as_bytes()),
            trace_id.map(str::as_bytes),
            span_id.map(str::as_bytes),
            metric_type.map(str::as_bytes),
        ],
        &mut key_hex,
    );
    let id = std::str::from_utf8(&key_hex).unwrap();

    if let Some(sink) = wire::find_sink(sinks, TableId::OtelMetrics) {
        use crate::transforms::logs::nul;
        let service_name = nul::replace_nul_cow(service_name);
        let span_name = nul::replace_nul_cow(span_name);
        let span_kind = nul::replace_nul_opt(span_kind);
        let metric_type = nul::replace_nul_opt(metric_type);
        let http_method = nul::replace_nul_opt(http_method);
        let http_route = nul::replace_nul_opt(http_route);
        let http_status_code = nul::replace_nul_cow(http_status_code);
        let grpc_service = nul::replace_nul_opt(grpc_service);
        let grpc_method = nul::replace_nul_opt(grpc_method);
        let grpc_status_code = nul::replace_nul_cow(grpc_status_code);
        let component = nul::replace_nul_opt(component);
        let level = nul::replace_nul_opt(level);
        let unit = nul::replace_nul_opt(unit);
        sink.begin_row(ctx.msg_idx);
        sink.push_str(id); // 0: id
        sink.push_timestamp_micros(timestamp_us); // 1: timestamp
        sink.push_opt_str(trace_id); // 2: trace_id
        if ctx.starrocks_enabled {
            sink.push_opt_str(span_id); // 3: span_id (nullable warehouse column)
        } else {
            sink.push_str(span_id.unwrap_or("")); // 3: span_id (CNPG NOT NULL key column)
        }
        sink.push_str(&service_name); // 4: service_name
        sink.push_str(&span_name); // 5: span_name
        sink.push_opt_str(span_kind.as_deref()); // 6: span_kind
        sink.push_opt_f64(Some(value)); // 7: duration_ms
        sink.push_opt_f64(duration_seconds); // 8: duration_seconds
        sink.push_opt_str(metric_type.as_deref()); // 9: metric_type
        sink.push_opt_str(http_method.as_deref()); // 10: http_method
        sink.push_opt_str(http_route.as_deref()); // 11: http_route
        sink.push_str(&http_status_code); // 12: http_status_code
        sink.push_opt_str(grpc_service.as_deref()); // 13: grpc_service
        sink.push_opt_str(grpc_method.as_deref()); // 14: grpc_method
        sink.push_str(&grpc_status_code); // 15: grpc_status_code
        sink.push_bool(is_slow); // 16: is_slow
        sink.push_opt_str(component.as_deref()); // 17: component
        sink.push_opt_str(level.as_deref()); // 18: level
        sink.push_opt_str(unit.as_deref()); // 19: unit
        sink.push_str(msg.ingest_identity); // 20: ingest_identity
        sink.push_str(msg.ingest_agent_id); // 21: ingest_agent_id
        sink.push_str(msg.ingest_partition); // 22: ingest_partition
        sink.push_timestamp_micros(msg.received_at_us); // 23: created_at
        sink.end_row()?;
    }

    if !service_name.is_empty() && service_name != "unknown" {
        wire::emit_service_catalog_observation(msg, "metrics", service_name, outputs);
    }
    Ok(())
}
