/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

//! Spool usage monitoring: a 30-second sampler feeds a pure threshold state
//! machine; only **state transitions** (rising past warn/critical,
//! clearing back down with hysteresis) and a slow heartbeat while elevated
//! become OCSF events on the SDK's native-telemetry stream — never
//! per-sample spam.
//!
//! Event shape: OCSF **Event Log Activity** (class_uid 1008, category_uid 1
//! System Activity, activity_id 1 Create) — the same envelope
//! serviceradar-core publishes for its own operational state events
//! (`go/pkg/natsutil/events.go buildOCSFEvent`), so `events.ocsf` ingestion
//! (`db-event-writer parseOCSFEvent`) and the existing event-to-alert rules
//! treat spool pressure like any other platform state event. OCSF has no
//! canonical "resource pressure" class; this choice mirrors the platform's
//! precedent and is documented in `addons/otel-collector/README.md`. The
//! spool usage attributes ride in `unmapped`.

use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use addon_sdk::pb::TelemetryBatch;
use addon_sdk::{
    SignalSchemaRef, TelemetryBatchBuilder, attach_signal_schema_ref, ocsf_event_record,
};
use log::info;
use otel::agent_forward::spool::{EvictionCounters, Spool};
use serde_json::{Value, json};
use tokio::sync::broadcast;
use tokio::task::JoinHandle;
use uuid::Uuid;

use crate::addon::ADDON_ID;

/// How often the monitor samples [`Spool::stats`].
pub const SAMPLE_INTERVAL: Duration = Duration::from_secs(30);

/// Heartbeat cadence while the spool stays in an elevated state (5 min).
pub const HEARTBEAT_INTERVAL_SECS: u64 = 5 * 60;

/// Rising thresholds (percent of `max_bytes`) and their clearing
/// counterparts. Each clear threshold sits below its rise threshold
/// (hysteresis) so utilization hovering at a boundary cannot flap events.
pub const WARN_RISE_PCT: f64 = 80.0;
pub const WARN_CLEAR_PCT: f64 = 75.0;
pub const CRITICAL_RISE_PCT: f64 = 95.0;
pub const CRITICAL_CLEAR_PCT: f64 = 90.0;

/// OCSF Event Log Activity envelope constants (see module docs).
const OCSF_CLASS_EVENT_LOG_ACTIVITY: i64 = 1008;
const OCSF_CATEGORY_SYSTEM_ACTIVITY: i64 = 1;
const OCSF_ACTIVITY_CREATE: i64 = 1;
/// Matches `ocsfVersion` in `go/pkg/natsutil/events.go`.
const OCSF_VERSION: &str = "1.7.0";

/// Reported spool pressure state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpoolState {
    Ok,
    Warn,
    Critical,
}

impl SpoolState {
    pub fn as_str(self) -> &'static str {
        match self {
            SpoolState::Ok => "ok",
            SpoolState::Warn => "warn",
            SpoolState::Critical => "critical",
        }
    }

    fn rank(self) -> u8 {
        match self {
            SpoolState::Ok => 0,
            SpoolState::Warn => 1,
            SpoolState::Critical => 2,
        }
    }

    /// OCSF severity: ok→1 Informational, warn→3 Medium, critical→5
    /// Critical (the same mapping core's `severityForState` uses for
    /// healthy/degraded/unhealthy).
    fn severity_id(self) -> i64 {
        match self {
            SpoolState::Ok => 1,
            SpoolState::Warn => 3,
            SpoolState::Critical => 5,
        }
    }

    fn severity_name(self) -> &'static str {
        match self {
            SpoolState::Ok => "Informational",
            SpoolState::Warn => "Medium",
            SpoolState::Critical => "Critical",
        }
    }
}

/// One observation fed to the machine (pure data: testable without clocks).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Sample {
    /// Spool bytes used as a percentage of the configured bound.
    pub utilization_pct: f64,
    /// Whether records were evicted since the previous sample.
    pub eviction_active: bool,
    /// Wall-clock seconds, used only for heartbeat pacing.
    pub now_secs: u64,
}

/// Why an event is being emitted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EmitKind {
    /// The state escalated (ok→warn, warn→critical, ok→critical).
    Rise,
    /// The state de-escalated past the clear threshold.
    Clear,
    /// Still elevated; periodic reminder while in warn/critical.
    Heartbeat,
}

impl EmitKind {
    pub fn as_str(self) -> &'static str {
        match self {
            EmitKind::Rise => "rise",
            EmitKind::Clear => "clear",
            EmitKind::Heartbeat => "heartbeat",
        }
    }
}

/// An emission decision from [`ThresholdMachine::observe`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Emit {
    pub kind: EmitKind,
    pub state: SpoolState,
    pub previous: SpoolState,
}

/// The pure threshold state machine. `observe` returns at most one
/// [`Emit`] per sample; identical consecutive states emit nothing except
/// the slow heartbeat while elevated.
#[derive(Debug)]
pub struct ThresholdMachine {
    state: SpoolState,
    last_emit_secs: Option<u64>,
    heartbeat_secs: u64,
}

impl Default for ThresholdMachine {
    fn default() -> Self {
        Self::with_heartbeat(HEARTBEAT_INTERVAL_SECS)
    }
}

impl ThresholdMachine {
    pub fn with_heartbeat(heartbeat_secs: u64) -> Self {
        Self {
            state: SpoolState::Ok,
            last_emit_secs: None,
            heartbeat_secs,
        }
    }

    pub fn observe(&mut self, sample: Sample) -> Option<Emit> {
        let next = next_state(self.state, &sample);
        if next != self.state {
            let previous = self.state;
            self.state = next;
            self.last_emit_secs = Some(sample.now_secs);
            let kind = if next.rank() > previous.rank() {
                EmitKind::Rise
            } else {
                EmitKind::Clear
            };
            return Some(Emit {
                kind,
                state: next,
                previous,
            });
        }
        if self.state != SpoolState::Ok
            && self
                .last_emit_secs
                .is_none_or(|last| sample.now_secs.saturating_sub(last) >= self.heartbeat_secs)
        {
            self.last_emit_secs = Some(sample.now_secs);
            return Some(Emit {
                kind: EmitKind::Heartbeat,
                state: self.state,
                previous: self.state,
            });
        }
        None
    }
}

/// Pure transition function. Active eviction (records lost since the last
/// sample) is always critical regardless of utilization — eviction below
/// `max_bytes` means the free-disk floor is doing the bounding.
fn next_state(current: SpoolState, sample: &Sample) -> SpoolState {
    let critical = sample.eviction_active || sample.utilization_pct >= CRITICAL_RISE_PCT;
    match current {
        SpoolState::Ok => {
            if critical {
                SpoolState::Critical
            } else if sample.utilization_pct >= WARN_RISE_PCT {
                SpoolState::Warn
            } else {
                SpoolState::Ok
            }
        }
        SpoolState::Warn => {
            if critical {
                SpoolState::Critical
            } else if sample.utilization_pct < WARN_CLEAR_PCT {
                SpoolState::Ok
            } else {
                SpoolState::Warn
            }
        }
        SpoolState::Critical => {
            if critical || sample.utilization_pct >= CRITICAL_CLEAR_PCT {
                SpoolState::Critical
            } else if sample.utilization_pct < WARN_CLEAR_PCT {
                SpoolState::Ok
            } else {
                SpoolState::Warn
            }
        }
    }
}

/// Everything one spool-usage OCSF event reports.
#[derive(Debug, Clone)]
pub struct SpoolUsageSnapshot {
    pub spool_bytes_used: u64,
    pub spool_max_bytes: u64,
    pub utilization_pct: f64,
    /// Available bytes on the spool volume (`null` when unprobeable).
    pub free_disk_bytes: Option<u64>,
    pub min_free_disk_bytes: u64,
    pub evicted: EvictionCounters,
    pub spool_dir: String,
}

/// Builds the OCSF Event Log Activity JSON for one emission (see module
/// docs for the class choice). Spool usage attributes ride in `unmapped`.
pub fn build_spool_usage_event(
    emit: Emit,
    snap: &SpoolUsageSnapshot,
    event_id: &str,
    time_unix_nano: i64,
) -> Value {
    let message = match emit.kind {
        EmitKind::Rise => format!(
            "OTEL edge relay spool {}: utilization {:.1}% ({} of {} bytes){}",
            emit.state.as_str(),
            snap.utilization_pct,
            snap.spool_bytes_used,
            snap.spool_max_bytes,
            if snap.evicted.total() > 0 {
                "; eviction active"
            } else {
                ""
            }
        ),
        EmitKind::Clear => format!(
            "OTEL edge relay spool recovered to {}: utilization {:.1}% ({} of {} bytes)",
            emit.state.as_str(),
            snap.utilization_pct,
            snap.spool_bytes_used,
            snap.spool_max_bytes
        ),
        EmitKind::Heartbeat => format!(
            "OTEL edge relay spool still {}: utilization {:.1}%, {} record(s) evicted since open",
            emit.state.as_str(),
            snap.utilization_pct,
            snap.evicted.total()
        ),
    };

    json!({
        "id": event_id,
        "time": time_unix_nano,
        "class_uid": OCSF_CLASS_EVENT_LOG_ACTIVITY,
        "category_uid": OCSF_CATEGORY_SYSTEM_ACTIVITY,
        "type_uid": OCSF_CLASS_EVENT_LOG_ACTIVITY * 100 + OCSF_ACTIVITY_CREATE,
        "activity_id": OCSF_ACTIVITY_CREATE,
        "activity_name": "Create",
        "severity_id": emit.state.severity_id(),
        "severity": emit.state.severity_name(),
        "status_id": 1,
        "status": "Success",
        "status_code": format!("otel_spool_{}", emit.state.as_str()),
        "message": message,
        "log_name": "otel.spool",
        "log_provider": ADDON_ID,
        "actor": { "app_name": "serviceradar-otel-addon" },
        "device": {},
        "observables": [],
        "metadata": {
            "version": OCSF_VERSION,
            "product": {
                "name": "ServiceRadar OTEL Collector Add-on",
                "vendor_name": "Carver Automation"
            }
        },
        "unmapped": {
            "addon_id": ADDON_ID,
            "event_kind": emit.kind.as_str(),
            "state": emit.state.as_str(),
            "previous_state": emit.previous.as_str(),
            "spool_bytes_used": snap.spool_bytes_used,
            "spool_max_bytes": snap.spool_max_bytes,
            "utilization_pct": (snap.utilization_pct * 10.0).round() / 10.0,
            "free_disk_bytes": snap.free_disk_bytes,
            "min_free_disk_bytes": snap.min_free_disk_bytes,
            "evicted_records": {
                "traces": snap.evicted.traces,
                "logs": snap.evicted.logs,
                "metrics": snap.evicted.metrics,
                "derived_metrics": snap.evicted.derived_metrics,
                "other": snap.evicted.other,
                "total": snap.evicted.total()
            },
            "spool_dir": snap.spool_dir
        }
    })
}

/// Wraps one emission into a `TelemetryBatch` carrying a single
/// `TELEMETRY_PAYLOAD_KIND_OCSF_EVENT` record (the agent attaches its own
/// identity/site context when it forwards native telemetry upstream).
pub fn spool_usage_batch(
    emit: Emit,
    snap: &SpoolUsageSnapshot,
    addon_version: &str,
) -> TelemetryBatch {
    let now_nanos = unix_nanos();
    let event_id = Uuid::new_v4().to_string();
    let event = build_spool_usage_event(emit, snap, &event_id, now_nanos);
    let serde_json::Value::Object(payload) = event else {
        unreachable!("locally constructed OCSF record is an object")
    };
    let record = attach_signal_schema_ref(
        ocsf_event_record(event_id, now_nanos, now_nanos, payload),
        &SignalSchemaRef {
            producer_id: ADDON_ID.to_owned(),
            producer_version: addon_version.to_owned(),
            schema_id: "ocsf.event_log_activity".to_owned(),
            schema_version: "1.0.0".to_owned(),
            signal_type: "event".to_owned(),
            payload_kind: "ocsf_event".to_owned(),
            ..Default::default()
        },
    );
    TelemetryBatchBuilder::new(ADDON_ID, "default")
        .push_record(record)
        .build()
}

/// Spawns the periodic sampler: every [`SAMPLE_INTERVAL`] a [`Sample`] runs
/// through the machine and any emission becomes an OCSF batch on the
/// native-telemetry broadcast. A send with no subscriber drops the batch —
/// native-telemetry:v1 is the lossy path by contract (the durable relay is
/// otlp-relay:v1).
pub fn spawn_spool_monitor(
    spool: Arc<Spool>,
    telemetry_tx: broadcast::Sender<TelemetryBatch>,
    addon_version: &'static str,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut machine = ThresholdMachine::default();
        let mut last_evicted_total = spool.stats().evicted.total();
        let mut ticker = tokio::time::interval(SAMPLE_INTERVAL);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            ticker.tick().await;
            let stats = spool.stats();
            let config = spool.config();
            let evicted_total = stats.evicted.total();
            let eviction_active = evicted_total > last_evicted_total;
            last_evicted_total = evicted_total;
            let utilization_pct = if config.max_bytes > 0 {
                stats.total_bytes as f64 * 100.0 / config.max_bytes as f64
            } else {
                0.0
            };
            let sample = Sample {
                utilization_pct,
                eviction_active,
                now_secs: unix_secs(),
            };
            let Some(emit) = machine.observe(sample) else {
                continue;
            };
            let snap = SpoolUsageSnapshot {
                spool_bytes_used: stats.total_bytes,
                spool_max_bytes: config.max_bytes,
                utilization_pct,
                free_disk_bytes: spool.disk_free_bytes(),
                min_free_disk_bytes: config.min_free_disk_bytes,
                evicted: stats.evicted,
                spool_dir: config.dir.display().to_string(),
            };
            info!(
                "spool usage {}: state={} utilization={:.1}% evicted={}",
                emit.kind.as_str(),
                emit.state.as_str(),
                utilization_pct,
                evicted_total
            );
            let _ = telemetry_tx.send(spool_usage_batch(emit, &snap, addon_version));
        }
    })
}

fn unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn unix_nanos() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_nanos()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

#[cfg(test)]
mod tests;
