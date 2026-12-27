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

//! BMP router state and analytics/causal signal transforms.

use std::borrow::Cow;

use serde::Deserialize;
use serde_json::Value;
use serviceradar_telemetry_proto::partition::block_for_key;
use serviceradar_telemetry_proto::{
    AnalyticsInventoryInput, AnalyticsPredictionInput, BmpPeerSessionInput, BmpRouterStateInput,
    StateFamily, state_input,
};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::{
    EventRowFields, make_state_input, match_row, non_empty_trimmed, parse_uuid_v7_bytes,
    parse_value_timestamp_micros, severity_name, sink_for, write_event_row,
};
use crate::transforms::ids::{
    deterministic_uuid_v7_bytes, format_uuid_bytes_lower, timestamp_ms_from_micros,
};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

// ---------------------------------------------------------------------------
// 1. BMP router state (`arancini.routers.>`)
// ---------------------------------------------------------------------------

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

// ---------------------------------------------------------------------------
// 2. Analytics signals (`bmp.events.>`, `arancini.updates.>`, `arancini.peers.>`,
//    `siem.events.>`, `signals.analytics.predictions.>`, `signals.analytics.inventory.>`)
// ---------------------------------------------------------------------------

/// Transforms insert-only causal signals (BMP/Arancini/SIEM) into
/// `TableId::BmpRoutingEvents` / `TableId::Events` + candidates, and routes
/// lifecycle streams (`signals.analytics.predictions.>`,
/// `signals.analytics.inventory.>`) to Core via `StateInput`.
pub fn transform_analytics_signals(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let mut payload: Value = match serde_json::from_slice::<Value>(msg.payload) {
        Ok(v) if v.is_object() => v,
        Ok(_) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "payload_not_object".to_owned(),
                detail: msg.subject.to_owned(),
            });
        }
        Err(_) if msg.subject.starts_with("arancini.updates.") => {
            match crate::arancini::decode_capnp_payload(msg.payload) {
                Ok(update) => update,
                Err(err) => {
                    return Ok(TransformOutcome::DeadLetter {
                        reason: "invalid_capnp".to_owned(),
                        detail: err.to_string(),
                    });
                }
            }
        }
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    crate::transforms::logs::nul::replace_nul_in_value(&mut payload);
    let obj = payload.as_object().unwrap();
    let observed_at_us = obj
        .get("timestamp")
        .or_else(|| obj.get("time"))
        .or_else(|| obj.get("observed_at"))
        .or_else(|| obj.get("event_time"))
        .or_else(|| obj.get("transition_at"))
        .and_then(parse_value_timestamp_micros)
        .or_else(|| {
            obj.get("time_bmp_header_ns")
                .and_then(parse_value_timestamp_micros)
        })
        .or_else(|| {
            obj.get("time_received_ns")
                .and_then(parse_value_timestamp_micros)
        })
        .unwrap_or(msg.received_at_us);
    let compact_json = payload.to_string();
    let raw_clean = crate::transforms::logs::nul::replace_json_nul_cow(
        std::str::from_utf8(msg.payload)
            .ok()
            .filter(|s| s.trim_start().starts_with('{'))
            .unwrap_or(&compact_json),
    );
    let raw_json = raw_clean.as_ref();

    // Lifecycle stream: anomaly predictions -> Core owns episodes.
    if msg.subject.starts_with("signals.analytics.predictions.") {
        let event_identity = obj
            .get("event_identity")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let series_key = obj
            .get("series_key")
            .or_else(|| payload.pointer("/anomaly/series_key"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                obj.get("source_identity")
                    .and_then(|s| s.get("entity_uid"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .or(event_identity)
            .unwrap_or("");
        if series_key.is_empty() {
            return Ok(TransformOutcome::DeadLetter {
                reason: "missing_series_key".to_owned(),
                detail: msg.subject.to_owned(),
            });
        }
        let transition_kind = obj
            .get("state")
            .or_else(|| obj.get("transition_kind"))
            .or_else(|| payload.pointer("/anomaly/state"))
            .or_else(|| payload.pointer("/capacity_forecast/status"))
            .or_else(|| obj.get("event_type"))
            .and_then(Value::as_str)
            .unwrap_or("unknown");
        let severity = obj
            .get("severity")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                obj.get("severity_id")
                    .and_then(Value::as_i64)
                    .and_then(|id| i32::try_from(id).ok())
                    .map(severity_name)
            })
            .unwrap_or("info");
        let idemp_key = match event_identity {
            Some(eid) => format!("pred:{eid}:{}:{}", msg.stream, msg.stream_seq),
            None => format!("pred:{series_key}:{}:{}", msg.stream, msg.stream_seq),
        };
        let block = u32::from(block_for_key(series_key));
        outputs.state_inputs.push(make_state_input(
            msg,
            StateFamily::AnalyticsPrediction,
            idemp_key,
            block,
            state_input::Payload::AnalyticsPredictionInput(AnalyticsPredictionInput {
                series_key: series_key.to_owned(),
                transition_kind: transition_kind.to_owned(),
                severity: severity.to_owned(),
                observed_at_ns: observed_at_us.saturating_mul(1_000),
                payload_json: raw_json.to_owned(),
            }),
        ));
        return Ok(TransformOutcome::Stored);
    }

    // Lifecycle stream: inventory vulnerability findings & package changes -> Core owns finding fence.
    if msg.subject.starts_with("signals.analytics.inventory.") {
        let entity_key = obj
            .get("entity_key")
            .or_else(|| payload.pointer("/device/uid"))
            .or_else(|| obj.get("device_uid"))
            .or_else(|| obj.get("device_id"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let raw_finding_id = obj
            .get("finding_id")
            .or_else(|| obj.get("id"))
            .or_else(|| obj.get("event_id"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        if entity_key.is_empty() || raw_finding_id.is_empty() {
            return Ok(TransformOutcome::DeadLetter {
                reason: "missing_inventory_identity".to_owned(),
                detail: "entity_key/device_uid/device_id and finding_id/id/event_id required"
                    .to_owned(),
            });
        }
        let assessment_ref = obj
            .get("assessment_ref")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or("");
        let version_fence = obj
            .get("finding_version")
            .or_else(|| obj.get("version_fence"))
            .and_then(|v| match v {
                Value::Number(n) => n.as_u64(),
                Value::String(s) => {
                    let trimmed = s.trim();
                    trimmed.parse::<u64>().ok().or_else(|| {
                        crate::transforms::events::parse_timestamp_micros(trimmed)
                            .and_then(|us| u64::try_from(us).ok())
                    })
                }
                _ => None,
            })
            .unwrap_or(0);
        let fence_key = match uuid::Uuid::parse_str(raw_finding_id) {
            Ok(id) => id.to_string(),
            Err(_) => format!("inv-finding:{entity_key}:{assessment_ref}:{raw_finding_id}"),
        };
        use sha2::{Digest, Sha256};
        let seed = Sha256::new_with_prefix(b"analytics-inv:")
            .chain_update((entity_key.len() as u32).to_be_bytes())
            .chain_update(entity_key)
            .chain_update(&fence_key)
            .chain_update(version_fence.to_be_bytes());
        let finding_uuid = serviceradar_telemetry_proto::partition::finish_deterministic_uuidv7(
            timestamp_ms_from_micros(observed_at_us),
            seed,
        );
        let block = u32::from(block_for_key(&fence_key));
        outputs.state_inputs.push(make_state_input(
            msg,
            StateFamily::AnalyticsInventory,
            format!("inv:{fence_key}:{version_fence}"),
            block,
            state_input::Payload::AnalyticsInventoryInput(AnalyticsInventoryInput {
                entity_key: entity_key.to_owned(),
                finding_id: finding_uuid.to_string(),
                fence_key,
                version_fence,
                observed_at_ns: observed_at_us.saturating_mul(1_000),
                payload_json: raw_json.to_owned(),
            }),
        ));
        return Ok(TransformOutcome::Stored);
    }

    // Insert-only causal streams: `bmp.events.>`, `arancini.updates.>`,
    // `arancini.peers.>`, `siem.events.>`.
    let is_bmp = msg.subject.starts_with("bmp.events.")
        || msg.subject.starts_with("arancini.updates.")
        || msg.subject.starts_with("arancini.peers.");
    let event_type = obj
        .get("event_type")
        .or_else(|| obj.get("event"))
        .and_then(Value::as_str)
        .unwrap_or_else(
            || match (is_bmp, obj.get("announced").and_then(Value::as_bool)) {
                (false, _) => "siem_event",
                (_, Some(true)) => "route_update",
                (_, Some(false)) => "route_withdraw",
                _ if msg.subject.starts_with("arancini.peers.") => {
                    match obj.get("state").and_then(Value::as_str) {
                        Some("up") => "peer_up",
                        Some("down") => "peer_down",
                        _ => "bmp_update",
                    }
                }
                _ => "bmp_update",
            },
        );
    let severity_id = obj
        .get("severity_id")
        .and_then(Value::as_i64)
        .and_then(|v| i32::try_from(v).ok())
        .unwrap_or(1);

    let event_id_bytes = obj
        .get("id")
        .and_then(Value::as_str)
        .and_then(parse_uuid_v7_bytes)
        .unwrap_or_else(|| {
            deterministic_uuid_v7_bytes(timestamp_ms_from_micros(observed_at_us), msg.payload)
        });
    let mut id_buf = [0u8; 36];
    format_uuid_bytes_lower(&event_id_bytes, &mut id_buf);
    let id_str = std::str::from_utf8(&id_buf).unwrap_or("");

    let router_id = obj
        .get("router_id")
        .or_else(|| obj.get("routerId"))
        .and_then(Value::as_str);
    let router_ip = obj
        .get("router_addr")
        .or_else(|| obj.get("router_ip"))
        .or_else(|| obj.get("routerIp"))
        .and_then(Value::as_str);
    let peer_ip = obj
        .get("peer_addr")
        .or_else(|| obj.get("peer_ip"))
        .or_else(|| obj.get("peerIp"))
        .and_then(Value::as_str);
    let asn = |k: &str| {
        obj.get(k)
            .and_then(Value::as_u64)
            .and_then(|v| u32::try_from(v).ok())
    };
    let peer_asn = asn("peer_asn");
    let local_asn = asn("local_asn");
    let cidr = obj
        .get("prefix_addr")
        .and_then(Value::as_str)
        .zip(obj.get("prefix_len").and_then(Value::as_u64))
        .map(|(addr, len)| format!("{addr}/{len}"));
    let prefix = obj
        .get("prefix")
        .or_else(|| obj.get("nlri"))
        .or_else(|| obj.get("announced_prefix"))
        .and_then(Value::as_str)
        .or(cidr.as_deref());
    let message = obj
        .get("message")
        .or_else(|| obj.get("description"))
        .and_then(Value::as_str)
        .unwrap_or(if is_bmp {
            "bmp routing signal"
        } else {
            "siem event"
        });

    if is_bmp && let Some(sink) = sink_for(sinks, TableId::BmpRoutingEvents) {
        sink.begin_row(ctx.msg_idx);
        sink.push_uuid(&event_id_bytes); // 0 id
        sink.push_timestamp_micros(observed_at_us); // 1 time
        sink.push_str(event_type); // 2 event_type
        sink.push_i32(severity_id); // 3 severity_id
        sink.push_opt_str(router_id); // 4 router_id
        sink.push_opt_str(router_ip); // 5 router_ip
        sink.push_opt_str(peer_ip); // 6 peer_ip
        sink.push_opt_i64(peer_asn.map(i64::from)); // 7 peer_asn
        sink.push_opt_i64(local_asn.map(i64::from)); // 8 local_asn
        sink.push_opt_str(prefix); // 9 prefix
        sink.push_str(message); // 10 message
        sink.push_json_raw(&compact_json); // 11 metadata
        sink.push_str(raw_json); // 12 raw_data
        sink.push_timestamp_micros(msg.received_at_us); // 13 created_at
        if let Err(err) = sink.end_row() {
            return Ok(TransformOutcome::DeadLetter {
                reason: "row_rejected".to_owned(),
                detail: err.to_string(),
            });
        }
    }

    let event_row = EventRowFields {
        id: event_id_bytes,
        time_us: observed_at_us,
        class_uid: 1008,
        category_uid: 1,
        type_uid: 100801,
        activity_id: 1,
        severity_id,
        severity: Some(severity_name(severity_id)),
        source: Some(if is_bmp { "bmp" } else { "siem" }),
        src_endpoint_ip: peer_ip.or(router_ip),
        firewall_rule_name: None,
        source_type: Some(if is_bmp { "bmp" } else { "siem" }),
        message: Some(message),
        activity_name: Some("Create"),
        status: Some("Success"),
        status_id: Some(1),
        log_name: Some(msg.subject),
        log_provider: Some(if is_bmp { "arancini" } else { "siem" }),
        trace_id: None,
        span_id: None,
        log_level: None,
        metadata_json: &compact_json,
        unmapped_json: &compact_json,
        device_json: "{}",
        observables_json: "[]",
        status_code: None,
        status_detail: None,
        log_version: Some("1.0"),
        actor_json: "{}",
        src_endpoint_json: "{}",
        dst_endpoint_json: "{}",
        raw_data: Some(raw_json),
        created_at_us: msg.received_at_us,
        event_type: Some(event_type),
    };
    if let Some(sink) = sink_for(sinks, TableId::Events)
        && let Err(err) = write_event_row(sink, ctx.msg_idx, &event_row)
    {
        return Ok(TransformOutcome::DeadLetter {
            reason: "row_rejected".to_owned(),
            detail: err.to_string(),
        });
    }

    match_row(ctx, &event_row, id_str, outputs);

    // For `arancini.peers.>`, also emit `BmpPeerSessionInput` state input.
    if msg.subject.starts_with("arancini.peers.")
        && let (Some(r_ip), Some(p_ip)) = (router_ip, peer_ip)
    {
        let session_state = obj
            .get("state")
            .and_then(Value::as_str)
            .unwrap_or("unknown");
        let block = u32::from(block_for_key(r_ip));
        outputs.state_inputs.push(make_state_input(
            msg,
            StateFamily::BmpPeerSession,
            format!("bmp:peer:{r_ip}:{p_ip}:{}", msg.stream_seq),
            block,
            state_input::Payload::BmpPeerSessionInput(BmpPeerSessionInput {
                router_id: router_id.unwrap_or(r_ip).to_owned(),
                peer_ip: p_ip.to_owned(),
                peer_as: peer_asn.unwrap_or(0),
                session_state: session_state.to_owned(),
                confidence: "live".to_owned(),
                observed_at_ns: observed_at_us.saturating_mul(1_000),
                payload_json: raw_json.to_owned(),
            }),
        ));
    }

    Ok(TransformOutcome::Stored)
}
