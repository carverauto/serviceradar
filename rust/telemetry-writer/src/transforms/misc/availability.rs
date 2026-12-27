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

//! Device availability transitions (`availability.transitions.>`) transform.

use std::borrow::Cow;

use serde::Deserialize;

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::{non_empty_trimmed, parse_timestamp_micros, sink_for};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

#[derive(Deserialize)]
struct AvailabilityTransitionJson<'a> {
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    device_uid: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    from_state: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    to_state: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    changed_at: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    from_since: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    authority_class: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    source_kind: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    reporter_agent_id: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        deserialize_with = "crate::transforms::events::optional_text"
    )]
    rule: Option<Cow<'a, str>>,
    #[serde(default)]
    conflict: Option<bool>,
}

#[inline]
fn is_valid_availability_state(s: &str) -> bool {
    matches!(s, "available" | "unavailable" | "unknown")
}

/// Transforms `availability.transitions.>` into `TableId::DeviceAvailabilityTransitions`.
pub fn transform_availability_transitions(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let rec: AvailabilityTransitionJson<'_> = match serde_json::from_slice(msg.payload) {
        Ok(r) => r,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };

    let (Some(uid), Some(from_state), Some(to_state)) = (
        non_empty_trimmed(rec.device_uid.as_deref()),
        rec.from_state
            .as_deref()
            .filter(|s| is_valid_availability_state(s)),
        rec.to_state
            .as_deref()
            .filter(|s| is_valid_availability_state(s)),
    ) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_availability_transition".to_owned(),
            detail:
                "device_uid required; from_state/to_state must be available|unavailable|unknown"
                    .to_owned(),
        });
    };

    let Some(changed_at_us) = rec.changed_at.as_deref().and_then(parse_timestamp_micros) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_changed_at".to_owned(),
            detail: "changed_at ISO-8601 timestamp required".to_owned(),
        });
    };
    let from_since_us = match rec.from_since.as_deref() {
        Some(s) if !s.is_empty() => match parse_timestamp_micros(s) {
            Some(ts) => Some(ts),
            None => {
                return Ok(TransformOutcome::DeadLetter {
                    reason: "invalid_from_since".to_owned(),
                    detail: s.to_owned(),
                });
            }
        },
        _ => None,
    };

    if let Some(sink) = sink_for(sinks, TableId::DeviceAvailabilityTransitions) {
        sink.begin_row(ctx.msg_idx);
        outputs.availability_uid.push_str(uid);
        sink.push_str(uid); // 0 device_uid
        sink.push_timestamp_micros(changed_at_us); // 1 changed_at
        sink.push_str(to_state); // 2 to_state
        sink.push_str(from_state); // 3 from_state
        sink.push_opt_timestamp_micros(from_since_us); // 4 from_since
        sink.push_opt_str(non_empty_trimmed(rec.authority_class.as_deref())); // 5 authority_class
        sink.push_opt_str(non_empty_trimmed(rec.source_kind.as_deref())); // 6 source_kind
        sink.push_opt_str(non_empty_trimmed(rec.reporter_agent_id.as_deref())); // 7 reporter_agent_id
        sink.push_opt_str(non_empty_trimmed(rec.rule.as_deref())); // 8 rule
        sink.push_bool(rec.conflict.unwrap_or(false)); // 9 conflict
        sink.push_timestamp_micros(msg.received_at_us); // 10 created_at
        if let Err(err) = sink.end_row() {
            return Ok(super::mtr_scans::row_rejected(&err));
        }
    }

    Ok(TransformOutcome::Stored)
}
