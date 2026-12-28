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

//! Pure transform for `logs.>` and `traps.snmp.v1.<partition>.b<block>`, plus
//! shared zero-copy protobuf wire scanning and formatting helpers reused by
//! `metrics`, `otel`, and `flows`.

mod helpers;
mod json_zen;
pub(crate) mod nul;
mod otlp;
mod otlp_record;
pub(crate) mod rules_promo;
#[cfg(test)]
pub(crate) mod tests;
mod waf;
pub(crate) mod wire;

pub(crate) use rules_promo::{candidate_kind, mark_state_input_seen};

use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};
use json_zen::transform_json_log;
use otlp::{transform_otlp_logs, transform_snmp_traps};

pub(super) const NORMALIZED_SUBJECT_PREFIX: &str = "logs.normalized.";
pub(super) use snmp_trap::OTLP_NORMALIZED_SCHEMA as NORMALIZED_LOG_SCHEMA;
pub(super) use snmp_trap::SNMP_TRAPS_SUBJECT_PREFIX;
pub(super) const COLLECTOR_COLUMN_PREFIX: &str = "serviceradar.column.";

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

pub fn transform(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let subject = msg.subject;
    if super::events::collector::binary_log(subject) {
        if msg.payload.first() != Some(&0x0a) {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_collector_log".into(),
                detail: "expected an OTLP log export request".into(),
            });
        }
        return transform_otlp_logs(
            msg.payload,
            msg,
            ctx,
            &mut arena.scratch_str,
            sinks,
            outputs,
            false,
            None,
        );
    }
    if subject.starts_with(SNMP_TRAPS_SUBJECT_PREFIX) {
        return transform_snmp_traps(msg, ctx, arena, sinks, outputs);
    }
    if subject.starts_with(NORMALIZED_SUBJECT_PREFIX) {
        if msg.log_schema != Some(NORMALIZED_LOG_SCHEMA) {
            return Ok(TransformOutcome::DeadLetter {
                reason: "unsupported_log_schema".to_owned(),
                detail: format!("expected {NORMALIZED_LOG_SCHEMA}, got {:?}", msg.log_schema),
            });
        }
        return transform_otlp_logs(
            msg.payload,
            msg,
            ctx,
            &mut arena.scratch_str,
            sinks,
            outputs,
            true,
            None,
        );
    }
    fn tail(name: &str) -> Option<&str> {
        match crate::worker::routing::partition(name) {
            Some(("logs", tail)) => Some(tail),
            _ => name.strip_prefix("logs."),
        }
    }
    let suffix = tail(subject);
    if matches!(
        suffix.and_then(|s| s.split('.').next()),
        Some("snmp" | "syslog")
    ) {
        return Ok(TransformOutcome::DeadLetter {
            reason: "unsupported_log_subject".to_owned(),
            detail: "use the dedicated trap or normalized syslog subject".to_owned(),
        });
    }
    let configured = suffix == Some("otel")
        || msg.otlp_signal == Some("logs")
        || msg
            .content_type
            .is_some_and(|v| v.eq_ignore_ascii_case("application/x-protobuf"))
        || ctx.snapshots.settings.load().is_some_and(|settings| {
            settings
                .value
                .otlp_log_subjects
                .iter()
                .any(|s| s == subject || (suffix.is_some() && tail(s) == suffix))
        });
    if !configured && wire::looks_like_json(msg.payload) {
        return transform_json_log(msg, ctx, arena, sinks, outputs);
    }
    if !configured {
        return Ok(TransformOutcome::DeadLetter {
            reason: "non_json_log_payload".to_owned(),
            detail: format!("subject {subject} requires JSON payload"),
        });
    }
    transform_otlp_logs(
        msg.payload,
        msg,
        ctx,
        &mut arena.scratch_str,
        sinks,
        outputs,
        false,
        None,
    )
}
