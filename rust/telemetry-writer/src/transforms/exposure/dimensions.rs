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

//! Exposure dimension transform (`exposure.dimensions.*`).

use serviceradar_telemetry_proto::ExposureDeliveryKind;

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::sink_for;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::rows::{
    DimensionRow, ExposureDimensionPayload, dead_letter, parse_dimension, write_dimension,
};
use super::{CVE_LANE, PACKAGE_LANE, emit_exposure_state_input, row_rejected};

/// Transforms `exposure.dimensions.*` into `ExposureCveDim` (lane 16) or
/// `ExposurePackageDim` (lane 17) plus an `ExposureDeliveryInput` state input.
pub fn transform_dimensions(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !ctx.starrocks_enabled {
        return Ok(TransformOutcome::AckUnstored);
    }
    if !matches!(
        serde_json::from_slice::<serde_json::Value>(msg.payload),
        Ok(serde_json::Value::Object(_))
    ) {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_json".to_owned(),
            detail: "dimension payload must be a JSON object".to_owned(),
        });
    }
    let p: ExposureDimensionPayload<'_> = match sonic_rs::from_slice(msg.payload) {
        Ok(v) => v,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    let row = match parse_dimension(&p) {
        Ok(row) => row,
        Err(invalid) => return Ok(dead_letter(invalid)),
    };
    let (table, lane, batch_id) = match row {
        DimensionRow::Cve { cve_ord, seq, .. } => (
            TableId::ExposureCveDim,
            CVE_LANE,
            format!("exp:dim:cve:{cve_ord}:{seq}"),
        ),
        DimensionRow::Package {
            pkgver_ord, seq, ..
        } => (
            TableId::ExposurePackageDim,
            PACKAGE_LANE,
            format!("exp:dim:pkg:{pkgver_ord}:{seq}"),
        ),
    };
    if let Some(sink) = sink_for(sinks, table)
        && let Err(err) = write_dimension(sink, ctx.msg_idx, &row)
    {
        return Ok(row_rejected(&err));
    }
    emit_exposure_state_input(
        msg,
        ExposureDeliveryKind::Dimensions,
        lane,
        0,
        batch_id,
        outputs,
    );
    Ok(TransformOutcome::Stored)
}
