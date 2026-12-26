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

use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::rows::{
    DimensionRow, ExposureDimensionPayload, dead_letter, parse_dimension,
};
use super::{CVE_LANE, PACKAGE_LANE, emit_exposure_state_input};

pub fn transform_dimensions(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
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
    let (lane, batch_id) = match row {
        DimensionRow::Cve { cve_ord, seq } => (
            CVE_LANE,
            format!("exp:dim:cve:{cve_ord}:{seq}"),
        ),
        DimensionRow::Package {
            pkgver_ord, seq
        } => (
            PACKAGE_LANE,
            format!("exp:dim:pkg:{pkgver_ord}:{seq}"),
        ),
    };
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
