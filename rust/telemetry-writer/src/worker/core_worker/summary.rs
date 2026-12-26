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

//! Extracts bounded `NotifyRelay` summary metadata for `mtr_traces`,
//! `device_availability_transitions`, and `events` batches without touching
//! the five zero-allocation benchmarked datasets (`logs`, `snmp_traps`,
//! `metrics`, `otel_traces`, `flows`).

use serde_json::{Map, Value};

use crate::arena::TableRowSink;
use crate::coalescer::TableCoalescer;
use crate::tables::TableId;

/// Event row keys consumed by `ServiceRadar.TelemetryWriter.NotifyRelay`.
const EVENT_SUMMARY_KEYS: &[&str] = &[
    "id",
    "time",
    "device",
    "metadata",
    "class_uid",
    "category_uid",
    "type_uid",
    "activity_id",
    "activity_name",
    "severity_id",
    "severity",
    "message",
    "status_id",
    "status",
    "status_code",
    "log_name",
    "log_provider",
];

/// Records per-message summary metadata into coalescers for the three tables
/// whose `NotifyRelay` broadcast reads `FlushNotification.summary_json`.
pub(super) fn record_batch_summaries(
    msg_idx: u32,
    payload: &[u8],
    ingest_agent_id: &str,
    sinks: &[TableRowSink],
    coalescers: &mut [TableCoalescer],
) {
    let has_mtr = sink_non_empty(sinks, TableId::MtrTraces);
    let has_avail = sink_non_empty(sinks, TableId::DeviceAvailabilityTransitions);
    let has_events = sink_non_empty(sinks, TableId::Events);
    if !has_mtr && !has_avail && !has_events {
        return;
    }

    let parsed = serde_json::from_slice::<Value>(payload).ok();
    if has_mtr {
        let (cmd, target, agent) = extract_mtr_fields(parsed.as_ref(), ingest_agent_id);
        coalescers[TableId::MtrTraces.index()].record_mtr_summary(msg_idx, cmd, target, agent);
    }
    if has_avail && let Some(uid) = extract_availability_uid(parsed.as_ref()) {
        coalescers[TableId::DeviceAvailabilityTransitions.index()]
            .record_availability_uid(msg_idx, uid);
    }
    if has_events {
        let count = sinks[TableId::Events.index()].row_count() as u64;
        let row = extract_event_summary_row(parsed.as_ref());
        coalescers[TableId::Events.index()].record_event_summary(msg_idx, count, row);
    }
}

#[inline]
fn sink_non_empty(sinks: &[TableRowSink], table: TableId) -> bool {
    sinks
        .get(table.index())
        .is_some_and(|s| !s.is_empty() && !s.discards_rows())
}

fn non_empty_str(v: Option<&Value>) -> Option<String> {
    v.and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

fn extract_mtr_fields(
    parsed: Option<&Value>,
    fallback_agent: &str,
) -> (Option<String>, Option<String>, Option<String>) {
    let obj = parsed.and_then(Value::as_object);
    let trace = obj.and_then(|o| o.get("trace")).and_then(Value::as_object);
    let command_id = obj
        .and_then(|o| non_empty_str(o.get("command_id")))
        .or_else(|| trace.and_then(|t| non_empty_str(t.get("command_id"))));
    let target = obj
        .and_then(|o| non_empty_str(o.get("target")))
        .or_else(|| obj.and_then(|o| non_empty_str(o.get("target_ip"))))
        .or_else(|| trace.and_then(|t| non_empty_str(t.get("target"))))
        .or_else(|| trace.and_then(|t| non_empty_str(t.get("target_ip"))));
    let agent_id = obj
        .and_then(|o| non_empty_str(o.get("agent_id")))
        .or_else(|| trace.and_then(|t| non_empty_str(t.get("agent_id"))))
        .or_else(|| {
            let trimmed = fallback_agent.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_owned())
        });
    (command_id, target, agent_id)
}

fn extract_availability_uid(parsed: Option<&Value>) -> Option<String> {
    parsed
        .and_then(Value::as_object)
        .and_then(|o| non_empty_str(o.get("device_uid")))
}

fn extract_event_summary_row(parsed: Option<&Value>) -> Option<Value> {
    let obj = parsed?.as_object()?;
    let mut row = Map::new();
    for &key in EVENT_SUMMARY_KEYS {
        if let Some(val) = obj.get(key) {
            row.insert(key.to_owned(), val.clone());
        }
    }
    (!row.is_empty()).then_some(Value::Object(row))
}
