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

//! BMP router state (`arancini.routers.>`) transform.

use std::borrow::Cow;

use serde::Deserialize;
use serde_json::Value;
use serviceradar_telemetry_proto::partition::block_for_key;
use serviceradar_telemetry_proto::{BmpRouterStateInput, StateFamily, state_input};

use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::events::{
    make_state_input, non_empty_trimmed, parse_value_timestamp_micros,
};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

#[derive(Deserialize)]
struct BmpRouterPayload<'a> {
    #[serde(borrow, default, alias = "router_addr")]
    router_ip: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    router_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    connection_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    event: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    state: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    collector_id: Option<Cow<'a, str>>,
    #[serde(default)]
    timestamp: Option<Value>,
}

/// Transforms `arancini.routers.>` into `BmpRouterStateInput` (leased block).
pub fn transform_bmp_router_state(
    msg: &MessageView<'_>,
    _ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    _sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let payload: BmpRouterPayload<'_> = match serde_json::from_slice(msg.payload) {
        Ok(p) => p,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    let (Some(router_ip), Some(connection_id), Some(state)) = (
        non_empty_trimmed(payload.router_ip.as_deref()),
        non_empty_trimmed(payload.connection_id.as_deref()),
        non_empty_trimmed(payload.event.as_deref())
            .or_else(|| non_empty_trimmed(payload.state.as_deref())),
    ) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_bmp_router_state".to_owned(),
            detail: "router_ip/router_addr, connection_id, and event/state required".to_owned(),
        });
    };
    let observed_at_us = payload
        .timestamp
        .as_ref()
        .and_then(parse_value_timestamp_micros)
        .unwrap_or(msg.received_at_us);
    let router_id = non_empty_trimmed(payload.router_id.as_deref()).unwrap_or(router_ip);
    let block = u32::from(block_for_key(router_ip));

    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::BmpRouterState,
        format!("bmp:rtr:{router_ip}:{connection_id}:{}", msg.stream_seq),
        block,
        state_input::Payload::BmpRouterStateInput(BmpRouterStateInput {
            router_id: router_id.to_owned(),
            router_ip: router_ip.to_owned(),
            state: state.to_owned(),
            collector_id: non_empty_trimmed(payload.collector_id.as_deref())
                .unwrap_or("")
                .to_owned(),
            observed_at_ns: observed_at_us.saturating_mul(1_000),
            stream_sequence: msg.stream_seq,
            payload_json: std::str::from_utf8(msg.payload).unwrap_or("{}").to_owned(),
        }),
    ));
    Ok(TransformOutcome::Stored)
}
