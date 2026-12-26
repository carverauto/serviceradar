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

//! Retained exposure snapshot transform (`exposure.>` start/page/end).

use serde::Deserialize;
use serde_json::Value;
use serviceradar_telemetry_proto::{
    ExposureDeliveryInput, ExposureDeliveryKind, StateFamily, state_input,
};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::{make_state_input, sha256_hex, sink_for};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::rows::{
    DimensionRow, ExposureDimensionPayload, FactRow, LifecycleRow, TransitionRow, dead_letter,
    parse_dimension, parse_transition, write_dimension, write_fact, write_lifecycle,
};
use super::{CVE_LANE, ExposureTransitionPayload, PACKAGE_LANE, row_rejected};

fn refuse(reason: &str, detail: impl Into<String>) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: reason.to_owned(),
        detail: detail.into(),
    }
}

/// Maps a snapshot lane name to its delivery bucket: `device-0`..`device-15`
/// are buckets 0..15, `cve` is 16 and `package` is 17.
pub(super) fn lane_bucket(lane: &str) -> Option<u32> {
    match lane {
        "cve" => Some(CVE_LANE),
        "package" => Some(PACKAGE_LANE),
        _ => {
            let n = lane.strip_prefix("device-")?;
            if n.len() > 1 && n.starts_with('0') {
                return None;
            }
            n.parse::<u32>().ok().filter(|&b| b < 16)
        }
    }
}

enum PageRows<'a> {
    Facts(Vec<FactRow<'a>>),
    Lifecycle(Vec<LifecycleRow>),
    Dimensions(Vec<DimensionRow<'a>>),
}

impl PageRows<'_> {
    fn len(&self) -> usize {
        match self {
            PageRows::Facts(r) => r.len(),
            PageRows::Lifecycle(r) => r.len(),
            PageRows::Dimensions(r) => r.len(),
        }
    }
}

enum Decoded<'a> {
    Transition(ExposureTransitionPayload<'a>),
    Dimension(ExposureDimensionPayload<'a>),
}

fn decode_records<'a>(
    phase: &str,
    records: &'a [Value],
) -> Result<Vec<Decoded<'a>>, TransformOutcome> {
    let mut out = Vec::with_capacity(records.len());
    for (idx, record) in records.iter().enumerate() {
        let bad = |detail: String| refuse("invalid_exposure_snapshot_record", detail);
        if !record.is_object() {
            return Err(bad(format!("records[{idx}] is not an object")));
        }
        let decoded = if phase == "dimensions" {
            ExposureDimensionPayload::deserialize(record).map(Decoded::Dimension)
        } else {
            if !record.get("device_uid").is_some_and(Value::is_string) {
                return Err(bad(format!("records[{idx}].device_uid required")));
            }
            ExposureTransitionPayload::deserialize(record).map(Decoded::Transition)
        };
        out.push(decoded.map_err(|err| bad(format!("records[{idx}]: {err}")))?);
    }
    Ok(out)
}

fn validate_page<'a>(
    phase: &str,
    bucket: u32,
    decoded: &'a [Decoded<'a>],
) -> Result<PageRows<'a>, TransformOutcome> {
    let conflict = |idx: usize| {
        refuse(
            "exposure_snapshot_phase_conflict",
            format!("records[{idx}] does not belong to phase {phase} on lane bucket {bucket}"),
        )
    };
    let mut rows = match phase {
        "facts" => PageRows::Facts(Vec::with_capacity(decoded.len())),
        "lifecycle" => PageRows::Lifecycle(Vec::with_capacity(decoded.len())),
        _ => PageRows::Dimensions(Vec::with_capacity(decoded.len())),
    };
    for (idx, d) in decoded.iter().enumerate() {
        match (d, &mut rows) {
            (Decoded::Transition(p), PageRows::Facts(out)) => match parse_transition(p) {
                Ok(TransitionRow::Fact(f)) => out.push(f),
                Ok(TransitionRow::Lifecycle(_)) => return Err(conflict(idx)),
                Err(invalid) => return Err(dead_letter(invalid)),
            },
            (Decoded::Transition(p), PageRows::Lifecycle(out)) => match parse_transition(p) {
                Ok(TransitionRow::Lifecycle(l)) => out.push(l),
                Ok(TransitionRow::Fact(_)) => return Err(conflict(idx)),
                Err(invalid) => return Err(dead_letter(invalid)),
            },
            (Decoded::Dimension(p), PageRows::Dimensions(out)) => match parse_dimension(p) {
                Ok(row @ DimensionRow::Cve { .. }) if bucket == CVE_LANE => out.push(row),
                Ok(row @ DimensionRow::Package { .. }) if bucket == PACKAGE_LANE => out.push(row),
                Ok(_) => return Err(conflict(idx)),
                Err(invalid) => return Err(dead_letter(invalid)),
            },
            _ => return Err(conflict(idx)),
        }
    }
    Ok(rows)
}

fn write_page(
    rows: &PageRows<'_>,
    generation: i64,
    bucket: u32,
    msg_idx: u32,
    sinks: &mut [TableRowSink],
) -> Result<(), TransformOutcome> {
    let rejected = |err| row_rejected(&err);
    match rows {
        PageRows::Facts(facts) => {
            if let Some(sink) = sink_for(sinks, TableId::ExposureFacts) {
                for f in facts {
                    write_fact(sink, msg_idx, f, generation).map_err(rejected)?;
                }
            }
        }
        PageRows::Lifecycle(events) => {
            if let Some(sink) = sink_for(sinks, TableId::ExposureRetiredOrdinals) {
                for l in events {
                    write_lifecycle(sink, msg_idx, l).map_err(rejected)?;
                }
            }
        }
        PageRows::Dimensions(dims) => {
            let table = if bucket == CVE_LANE {
                TableId::ExposureCveDim
            } else {
                TableId::ExposurePackageDim
            };
            if let Some(sink) = sink_for(sinks, table) {
                for d in dims {
                    write_dimension(sink, msg_idx, d).map_err(rejected)?;
                }
            }
        }
    }
    Ok(())
}

/// Transforms `exposure.>` retained snapshot envelopes (`start`/`page`/`end`).
/// A page's records are validated as a whole before any row is written:
/// `facts` pages write `ExposureFacts` tagged with the generation, `lifecycle`
/// pages write `ExposureRetiredOrdinals`, and `dimensions` pages write the CVE
/// or package dimension of their lane. Every envelope also emits an
/// `ExposureDeliveryInput` so core owns the generation/finalizer journal.
pub fn transform_snapshots(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !ctx.starrocks_enabled {
        return Ok(TransformOutcome::AckUnstored);
    }
    if msg.subject.starts_with("exposure.delivery.recovery.") || msg.subject.contains(".plan.") {
        super::emit_exposure_state_input(
            msg, ExposureDeliveryKind::Snapshot, 0, 0,
            format!("exp:recovery:{}:{}", msg.stream, msg.stream_seq), outputs,
        );
        return Ok(TransformOutcome::Stored);
    }
    let env = match serde_json::from_slice::<Value>(msg.payload) {
        Ok(v @ Value::Object(_)) => v,
        Ok(_) => {
            return Ok(refuse(
                "invalid_json",
                "snapshot envelope must be a JSON object",
            ));
        }
        Err(err) => return Ok(refuse("invalid_json", err.to_string())),
    };
    let Some(generation) = env
        .get("generation")
        .and_then(Value::as_i64)
        .filter(|&g| g > 0)
    else {
        return Ok(refuse(
            "missing_generation",
            "exposure snapshot envelope requires a positive generation",
        ));
    };
    let kind = match env.get("kind") {
        None | Some(Value::Null) => "page",
        Some(Value::String(k)) if matches!(k.as_str(), "start" | "end" | "page") => k.as_str(),
        Some(other) => return Ok(refuse("invalid_snapshot_kind", other.to_string())),
    };
    let lane = env.get("lane").and_then(Value::as_str);
    let phase = env.get("phase").and_then(Value::as_str);

    let (bucket_id, row_count) = if kind == "page" {
        let Some(bucket) = lane.and_then(lane_bucket) else {
            return Ok(refuse(
                "invalid_snapshot_lane",
                format!("expected device-0..device-15, cve or package, got {lane:?}"),
            ));
        };
        let phase_ok = match phase {
            Some("dimensions") => bucket >= CVE_LANE,
            Some("facts" | "lifecycle") => bucket < CVE_LANE,
            _ => false,
        };
        let Some(phase) = phase.filter(|_| phase_ok) else {
            return Ok(refuse(
                "invalid_snapshot_phase",
                format!("phase {phase:?} is not valid on lane {lane:?}"),
            ));
        };
        let Some(records) = env
            .get("records")
            .or_else(|| env.get("rows"))
            .and_then(Value::as_array)
            .filter(|r| !r.is_empty())
        else {
            return Ok(refuse(
                "invalid_snapshot_records",
                "page requires a non-empty records array",
            ));
        };
        let decoded = match decode_records(phase, records) {
            Ok(d) => d,
            Err(outcome) => return Ok(outcome),
        };
        let rows = match validate_page(phase, bucket, &decoded) {
            Ok(rows) => rows,
            Err(outcome) => return Ok(outcome),
        };
        if let Err(outcome) = write_page(&rows, generation, bucket, ctx.msg_idx, sinks) {
            return Ok(outcome);
        }
        (bucket, rows.len() as u64)
    } else {
        (0, 0)
    };

    let page = env.get("page").and_then(Value::as_u64);
    let digest = sha256_hex(msg.payload);
    let batch_id = format!(
        "snap:{generation}:{kind}:{}:{}:{}",
        lane.unwrap_or(""),
        page.unwrap_or(0),
        std::str::from_utf8(&digest[..16]).unwrap_or("")
    );
    let metadata_json = serde_json::json!({
        "kind": kind,
        "lane": lane,
        "page": page,
        "phase": phase,
    })
    .to_string();

    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::ExposureDelivery,
        batch_id.clone(),
        bucket_id,
        state_input::Payload::ExposureDeliveryInput(ExposureDeliveryInput {
            kind: ExposureDeliveryKind::Snapshot as i32,
            batch_id,
            bucket_id,
            generation: generation.unsigned_abs(),
            fence_epoch: 0,
            row_count,
            journal_state: kind.to_owned(),
            metadata_json,
            payload_json: msg.payload.to_vec(),
        }),
    ));

    Ok(TransformOutcome::Stored)
}
