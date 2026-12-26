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

//! Exposure fact and lifecycle transition transform.

use serde_json::Value;
use serviceradar_telemetry_proto::ExposureDeliveryKind;

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::sink_for;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::rows::{TransitionRow, dead_letter, parse_transition, write_fact, write_lifecycle};
use super::{ExposureTransitionPayload, emit_exposure_state_input, row_rejected};

fn invalid_json(detail: impl Into<String>) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "invalid_json".to_owned(),
        detail: detail.into(),
    }
}

/// Transforms `vulnerability.assessment.transitions.>` (schema_version == 1)
/// into `ExposureFacts` + `ExposureTransitionsLog` (for facts) or
/// `ExposureRetiredOrdinals` (for lifecycle markers), plus an
/// `ExposureDeliveryInput` state input carrying the relay lane.
pub fn transform_transitions(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !ctx.starrocks_enabled {
        return Ok(TransformOutcome::AckUnstored);
    }

    let Some(bucket) = msg.subject.strip_prefix("vulnerability.assessment.transitions.")
        .and_then(|tail| tail.parse::<u32>().ok()).filter(|id| *id < 16)
    else {
        return Ok(invalid_json("missing exposure delivery bucket"));
    };
    let compact_payload = match serde_json::from_slice::<Value>(msg.payload) {
        Ok(v @ Value::Object(_)) => v.to_string(),
        Ok(_) => return Ok(invalid_json("transition payload must be a JSON object")),
        Err(err) => return Ok(invalid_json(err.to_string())),
    };
    let p: ExposureTransitionPayload<'_> = match sonic_rs::from_slice(msg.payload) {
        Ok(v) => v,
        Err(err) => return Ok(invalid_json(err.to_string())),
    };

    if p.schema_version == Some(1) && p.device_ord.is_none() {
        return Ok(TransformOutcome::AckUnstored);
    }
    let row = match parse_transition(&p) {
        Ok(row) => row,
        Err(invalid) => return Ok(dead_letter(invalid)),
    };

    let fact = match row {
        TransitionRow::Lifecycle(lc) => {
            if let Some(sink) = sink_for(sinks, TableId::ExposureRetiredOrdinals)
                && let Err(err) = write_lifecycle(sink, ctx.msg_idx, &lc)
            {
                return Ok(row_rejected(&err));
            }
            emit_exposure_state_input(
                msg,
                ExposureDeliveryKind::Transitions,
                bucket,
                0,
                format!(
                    "exp:lc:{}:{}:{}",
                    lc.device_ord, lc.transition_seq, lc.transition_xid
                ),
                outputs,
            );
            return Ok(TransformOutcome::Stored);
        }
        TransitionRow::Fact(fact) => fact,
    };

    let Some(snapshot_generation) = p.snapshot_generation.or(Some(0)).filter(|&g| g >= 0) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_snapshot_generation".to_owned(),
            detail: "snapshot_generation must be a non-negative bigint".to_owned(),
        });
    };

    if let Some(fact_sink) = sink_for(sinks, TableId::ExposureFacts)
        && let Err(err) = write_fact(fact_sink, ctx.msg_idx, &fact, snapshot_generation)
    {
        return Ok(row_rejected(&err));
    }

    if let Some(hist_sink) = sink_for(sinks, TableId::ExposureTransitionsLog) {
        hist_sink.begin_row(ctx.msg_idx);
        hist_sink.push_timestamp_micros(fact.updated_at_us); // 0 changed_at
        hist_sink.push_u64(fact.device_ord); // 1 device_ord
        hist_sink.push_i64(fact.cve_ord); // 2 cve_ord
        hist_sink.push_i64(fact.pkg_ord); // 3 pkg_ord
        hist_sink.push_i64(fact.transition_seq); // 4 transition_seq
        hist_sink.push_i64(fact.transition_xid); // 5 transition_xid
        hist_sink.push_i64(fact.pkgver_ord); // 6 pkgver_ord
        hist_sink.push_i32(fact.state); // 7 state
        hist_sink.push_opt_timestamp_micros(fact.first_exposed_us); // 8 first_exposed_at
        hist_sink.push_opt_timestamp_micros(fact.resolved_us); // 9 resolved_at
        hist_sink.push_json_raw(&compact_payload); // 10 payload
        if let Err(err) = hist_sink.end_row() {
            return Ok(row_rejected(&err));
        }
    }

    emit_exposure_state_input(
        msg,
        ExposureDeliveryKind::Transitions,
        bucket,
        snapshot_generation.unsigned_abs(),
        format!(
            "exp:tx:{}:{}:{}:{}",
            fact.device_ord, fact.cve_ord, fact.pkg_ord, fact.transition_seq
        ),
        outputs,
    );

    Ok(TransformOutcome::Stored)
}
