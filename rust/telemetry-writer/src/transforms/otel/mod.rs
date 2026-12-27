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

//! Pure zero-copy transforms for `otel.metrics.>` and `otel.traces.>`.

mod metrics_derived;
mod metrics_emit;
mod metrics_points;
#[cfg(test)]
mod tests;
mod traces;
mod traces_json;

use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

const DERIVED_METRICS_PREFIX: &str = "otel.metrics.derived";

pub fn transform_metrics(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let derived = match msg.otlp_signal {
        Some("metrics_derived") => true,
        Some("metrics_raw") => false,
        Some(other) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_metric_signal".to_owned(),
                detail: other.to_owned(),
            });
        }
        None => {
            msg.subject.ends_with(".metrics.derived")
                || (msg.subject.starts_with(DERIVED_METRICS_PREFIX)
                    && !msg.subject.ends_with(".metrics.raw"))
        }
    };
    if derived {
        metrics_derived::transform_derived_metrics(msg, ctx, arena, sinks, outputs)
    } else {
        metrics_points::transform_otlp_metric_points(msg, ctx, arena, sinks, outputs)
    }
}

pub fn transform_traces(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if wire::looks_like_json(msg.payload) {
        return traces_json::transform_json_trace(msg, ctx, sinks, outputs);
    }
    traces::transform_otlp_traces(msg, ctx, arena, sinks, outputs)
}

/// Clamps an unsigned protobuf integer into a signed BIGINT column, matching
/// Elixir `FieldParser.safe_bigint/1`.
#[inline]
pub(super) fn saturating_i64(v: u64) -> i64 {
    i64::try_from(v).unwrap_or(i64::MAX)
}

/// Clamps an unsigned protobuf counter into an INTEGER column.
#[inline]
pub(super) fn saturating_i32(v: u64) -> i32 {
    i32::try_from(v).unwrap_or(i32::MAX)
}
