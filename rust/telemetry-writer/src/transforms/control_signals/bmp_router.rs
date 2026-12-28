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

use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::events::make_state_input;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};
use prost::Message;
use serviceradar_telemetry_proto::partition::block_for_key;
use serviceradar_telemetry_proto::{BmpRouterEvent, BmpRouterStateInput, StateFamily, state_input};
use std::net::IpAddr;

/// Transforms `arancini.routers.>` into `BmpRouterStateInput` (leased block).
pub fn transform_bmp_router_state(
    msg: &MessageView<'_>,
    _ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    _sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if msg
        .subject
        .strip_prefix("arancini.routers.")
        .is_none_or(str::is_empty)
    {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_bmp_wire".into(),
            detail: "unexpected Arancini subject".into(),
        });
    }
    let event = match BmpRouterEvent::decode(msg.payload) {
        Ok(event) => event,
        Err(error) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_bmp_wire".into(),
                detail: error.to_string(),
            });
        }
    };
    let router_ip = &event.router_addr;
    if router_ip.parse::<IpAddr>().is_err()
        || event.connection_id.trim().is_empty()
        || event.timestamp_ns <= 0
        || !matches!(
            (event.event.as_str(), event.state.as_str()),
            ("connected" | "heartbeat", "connected") | ("disconnected", "disconnected")
        )
    {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_bmp_router_state".into(),
            detail: "invalid router, connection, timestamp or lifecycle state".into(),
        });
    }
    let block = u32::from(block_for_key(router_ip));
    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::BmpRouterState,
        format!(
            "bmp:rtr:{router_ip}:{}:{}",
            event.connection_id, msg.stream_seq
        ),
        block,
        state_input::Payload::BmpRouterStateInput(BmpRouterStateInput {
            router_id: router_ip.clone(),
            router_ip: router_ip.clone(),
            state: event.event.clone(),
            collector_id: msg.ingest_agent_id.to_owned(),
            observed_at_ns: event.timestamp_ns,
            stream_sequence: msg.stream_seq,
            event: Some(event),
        }),
    ));
    Ok(TransformOutcome::Stored)
}
