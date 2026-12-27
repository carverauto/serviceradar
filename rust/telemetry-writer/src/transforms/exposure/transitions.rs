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

use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::rows::{TransitionRow, dead_letter, parse_transition};
use super::{ExposureTransitionPayload, emit_exposure_state_input};

fn invalid_json(detail: impl Into<String>) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "invalid_json".to_owned(),
        detail: detail.into(),
    }
}

pub fn transform_transitions(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !ctx.starrocks_enabled {
        return Ok(TransformOutcome::AckUnstored);
    }

    let Some(bucket) = msg
        .subject
        .strip_prefix("vulnerability.assessment.transitions.")
        .and_then(|tail| tail.parse::<u32>().ok())
        .filter(|id| *id < 16)
    else {
        return Ok(invalid_json("missing exposure delivery bucket"));
    };
    match serde_json::from_slice::<Value>(msg.payload) {
        Ok(Value::Object(_)) => {}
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
