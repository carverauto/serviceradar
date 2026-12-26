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

//! Transforms for StarRocks-only exposure intelligence streams:
//! - `vulnerability.assessment.transitions.>`
//! - `exposure.dimensions.*`
//! - `exposure.>` (retained snapshot start/page/end envelopes)

mod dimensions;
mod rows;
mod snapshots;
mod transitions;

pub use dimensions::transform_dimensions;
pub use snapshots::transform_snapshots;
pub use transitions::transform_transitions;

use std::borrow::Cow;

use serde::Deserialize;
use serde_json::Value;
use serviceradar_telemetry_proto::{
    ExposureDeliveryInput, ExposureDeliveryKind, StateFamily, state_input,
};

use crate::transforms::events::make_state_input;
use crate::transforms::{MessageView, TransformOutputs};

pub(super) const MAX_DEVICE_ORD: u64 = 4_294_967_295;
pub(super) const CVE_LANE: u32 = 16;
pub(super) const PACKAGE_LANE: u32 = 17;

pub(super) fn severity_rank(raw: Option<&str>) -> Option<i32> {
    let s = raw?.trim();
    match s.to_ascii_lowercase().as_str() {
        "none" | "unknown" => Some(0),
        "low" => Some(1),
        "medium" => Some(2),
        "high" => Some(3),
        "critical" => Some(4),
        _ => None,
    }
}

pub(super) fn row_rejected(err: &crate::arena::RowError) -> crate::transforms::TransformOutcome {
    crate::transforms::TransformOutcome::DeadLetter {
        reason: "row_rejected".to_owned(),
        detail: err.to_string(),
    }
}

pub(super) fn truncate_to_second_micros(us: i64) -> i64 {
    us.div_euclid(1_000_000) * 1_000_000
}

#[derive(Deserialize)]
pub(super) struct ExposureTransitionPayload<'a> {
    #[serde(default)]
    pub(super) schema_version: Option<u32>,
    #[serde(borrow, default)]
    pub(super) event_type: Option<Cow<'a, str>>,
    #[serde(default)]
    pub(super) device_ord: Option<u64>,
    #[serde(default)]
    pub(super) device_lifecycle_seq: Option<i64>,
    #[serde(default)]
    pub(super) cve_ord: Option<i64>,
    #[serde(default)]
    pub(super) pkg_ord: Option<i64>,
    #[serde(default)]
    pub(super) pkgver_ord: Option<i64>,
    #[serde(default)]
    pub(super) transition_seq: Option<i64>,
    #[serde(default)]
    pub(super) transition_xid: Option<i64>,
    #[serde(default)]
    pub(super) retired_seq: Option<i64>,
    #[serde(default)]
    pub(super) retired_xid: Option<i64>,
    #[serde(borrow, default)]
    pub(super) state: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    pub(super) source_scope: Option<Cow<'a, str>>,
    #[serde(default)]
    pub(super) severity: Option<Value>,
    #[serde(default)]
    pub(super) cvss_score: Option<f64>,
    #[serde(default)]
    pub(super) kev: Option<bool>,
    #[serde(default)]
    pub(super) exploit_available: Option<bool>,
    #[serde(default)]
    pub(super) fix_available: Option<bool>,
    #[serde(borrow, default)]
    pub(super) first_exposed_at: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    pub(super) resolved_at: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    pub(super) changed_at: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    pub(super) retired_at: Option<Cow<'a, str>>,
    #[serde(default)]
    pub(super) snapshot_generation: Option<i64>,
}

pub(super) fn emit_exposure_state_input(
    msg: &MessageView<'_>,
    kind: ExposureDeliveryKind,
    bucket_id: u32,
    generation: u64,
    batch_id: String,
    outputs: &mut TransformOutputs,
) {
    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::ExposureDelivery,
        batch_id.clone(),
        bucket_id,
        state_input::Payload::ExposureDeliveryInput(ExposureDeliveryInput {
            kind: kind as i32,
            batch_id,
            bucket_id,
            generation,
            fence_epoch: 0,
            row_count: 1,
            journal_state: "pending".to_owned(),
            metadata_json: "{}".to_owned(),
            payload_json: msg.payload.to_vec(),
        }),
    ));
}

#[cfg(test)]
mod tests;
