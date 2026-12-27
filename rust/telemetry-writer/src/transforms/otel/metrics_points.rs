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

//! Transform for OTLP `ExportMetricsServiceRequest` (`otel.metrics.>`).

use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::metrics_emit::{PointIdentity, emit_histogram_point, emit_number_point};

pub(super) fn transform_otlp_metric_points(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let mut emitted = 0usize;
    let result = (|| -> Result<(), wire::WireError> {
        let mut req = wire::WireReader::new(msg.payload);
        while let Some((tag, wt)) = req.next_tag()? {
            if tag == 1 && wt == wire::WIRE_LEN_DELIM {
                let rm_bytes = req.read_len_delimited()?;
                emitted += walk_resource_metrics(rm_bytes, msg, ctx, arena, sinks, outputs)?;
            } else {
                req.skip(wt)?;
            }
        }
        Ok(())
    })();
    Ok(match result {
        Err(e) => e.into_dead_letter("invalid_otlp_metrics_protobuf"),
        Ok(()) if emitted == 0 => TransformOutcome::AckUnstored,
        Ok(()) => TransformOutcome::Stored,
    })
}

/// Emits every data point of one `ResourceMetrics` and records the service in
/// the catalog only when this resource produced at least one point.
fn walk_resource_metrics(
    rm_bytes: &[u8],
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<usize, wire::WireError> {
    let mut resource_bytes: &[u8] = &[];
    let mut rm = wire::WireReader::new(rm_bytes);
    while let Some((rtag, rwt)) = rm.next_tag()? {
        if rtag == 1 && rwt == wire::WIRE_LEN_DELIM {
            resource_bytes = rm.read_len_delimited()?;
        } else {
            rm.skip(rwt)?;
        }
    }
    let res_fields = wire::scan_resource_fields(resource_bytes)?;
    let service_name = res_fields.service_name.unwrap_or("");
    let service_instance_id = res_fields.service_instance.unwrap_or("");
    let mut rm_emitted = 0usize;

    let mut rm2 = wire::WireReader::new(rm_bytes);
    while let Some((rtag, rwt)) = rm2.next_tag()? {
        if rtag != 2 || rwt != wire::WIRE_LEN_DELIM {
            rm2.skip(rwt)?;
            continue;
        }
        let sm_bytes = rm2.read_len_delimited()?;
        let mut scope_bytes: &[u8] = &[];
        let mut sm = wire::WireReader::new(sm_bytes);
        while let Some((stag, swt)) = sm.next_tag()? {
            if stag == 1 && swt == wire::WIRE_LEN_DELIM {
                scope_bytes = sm.read_len_delimited()?;
            } else {
                sm.skip(swt)?;
            }
        }
        let scope_name = wire::scan_scope_header(scope_bytes)?.0.unwrap_or("");

        let mut sm2 = wire::WireReader::new(sm_bytes);
        while let Some((stag, swt)) = sm2.next_tag()? {
            if stag != 2 || swt != wire::WIRE_LEN_DELIM {
                sm2.skip(swt)?;
                continue;
            }
            let m_bytes = sm2.read_len_delimited()?;
            rm_emitted += emit_metric(
                m_bytes,
                service_name,
                service_instance_id,
                scope_name,
                msg,
                ctx,
                arena,
                sinks,
                outputs,
            )?;
        }
    }

    if !service_name.is_empty() && rm_emitted > 0 {
        wire::emit_service_catalog_observation(msg, "metrics", service_name, outputs);
    }
    Ok(rm_emitted)
}

#[allow(clippy::too_many_arguments)]
fn emit_metric(
    m_bytes: &[u8],
    service_name: &str,
    service_instance_id: &str,
    scope_name: &str,
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<usize, wire::WireError> {
    let mut m = wire::WireReader::new(m_bytes);
    let mut metric_name = "";
    let mut unit: Option<&str> = None;
    let mut data: Option<(u32, &[u8])> = None;

    while let Some((mtag, mwt)) = m.next_tag()? {
        match (mtag, mwt) {
            (1, wire::WIRE_LEN_DELIM) => metric_name = m.read_str()?,
            (3, wire::WIRE_LEN_DELIM) => {
                let u = m.read_str()?;
                unit = (!u.is_empty()).then_some(u);
            }
            (5 | 7 | 9 | 10 | 11, wire::WIRE_LEN_DELIM) => {
                data = Some((mtag, m.read_len_delimited()?))
            }
            _ => m.skip(mwt)?,
        }
    }
    let Some((kind, data_bytes)) = data else {
        return Ok(0);
    };
    let ident = PointIdentity {
        metric_name,
        unit,
        service_name,
        service_instance_id,
        scope_name,
    };

    let mut temporality = 0u64;
    let mut is_monotonic = false;
    let mut dr = wire::WireReader::new(data_bytes);
    while let Some((tag, wt)) = dr.next_tag()? {
        match (tag, wt) {
            (2, wire::WIRE_VARINT) if kind != 5 => temporality = dr.read_varint()?,
            (3, wire::WIRE_VARINT) if kind == 7 => is_monotonic = dr.read_varint()? != 0,
            _ => dr.skip(wt)?,
        }
    }
    let temp_str = temporality_str(temporality);

    let mut emitted = 0usize;
    let mut dr2 = wire::WireReader::new(data_bytes);
    while let Some((tag, wt)) = dr2.next_tag()? {
        if tag != 1 || wt != wire::WIRE_LEN_DELIM {
            dr2.skip(wt)?;
            continue;
        }
        let dp = dr2.read_len_delimited()?;
        match kind {
            5 => emit_number_point(dp, &ident, "gauge", None, None, msg, ctx, arena, sinks)?,
            7 => emit_number_point(
                dp,
                &ident,
                "sum",
                Some(temp_str),
                Some(is_monotonic),
                msg,
                ctx,
                arena,
                sinks,
            )?,
            10 | 11 => {
                outputs.unstored_records += 1;
                continue;
            }
            _ => emit_histogram_point(dp, &ident, temp_str, msg, ctx, arena, sinks)?,
        }
        emitted += 1;
    }
    Ok(emitted)
}

#[inline]
fn temporality_str(val: u64) -> &'static str {
    match val {
        1 => "delta",
        2 => "cumulative",
        _ => "unspecified",
    }
}
