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

//! Durable bindings and subject-to-dataset routing.
//!
//! Core provisions shared durables through `ConsumerReconciler` and ordered
//! durables through `StateStreamReconciler`. Preserve the durable naming
//! convention so existing delivery cursors carry over (design D1).

use crate::tables::DatasetId;
mod otlp;
pub(super) use otlp::delivery_dataset;

/// Durable consumer base name shared with Core.
pub const DEFAULT_CONSUMER_BASE: &str = "serviceradar-event-writer";

/// Number of ordered shard consumers per high-volume alert-feeding stream
/// (`EVENTS`, `LOGS`, `METRICS`). Each shard covers `BLOCK_COUNT / ORDERED_SHARD_COUNT`
/// (8) wire blocks via JetStream `filter_subjects`.
pub const ORDERED_SHARD_COUNT: u16 = 16;

/// One externally managed stream/durable pair the writer binds to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Binding {
    pub stream: &'static str,
    pub consumer: &'static str,
    /// Dataset that decides whether this binding is enabled and cutover-gated.
    pub dataset: DatasetId,
    /// Transient retries hand the message back without delay (exposure pages, #7833).
    pub immediate_retry: bool,
    /// Whether this binding participates in fenced ordered leasing.
    pub block_leased: bool,
    /// Whether this leased binding fans out across `ORDERED_SHARD_COUNT` shards
    /// instead of using a single block-0 leased durable.
    pub sharded_blocks: bool,
}

const fn b(stream: &'static str, consumer: &'static str, dataset: DatasetId) -> Binding {
    Binding {
        stream,
        consumer,
        dataset,
        immediate_retry: false,
        block_leased: dataset.is_alert_feeding(),
        sharded_blocks: false,
    }
}

const fn sharded(stream: &'static str, consumer: &'static str, dataset: DatasetId) -> Binding {
    Binding {
        stream,
        consumer,
        dataset,
        immediate_retry: false,
        block_leased: true,
        sharded_blocks: true,
    }
}

/// Static bindings. Extra raw flow subjects generate additional durables at runtime.
pub const BINDINGS: &[Binding] = &[
    sharded("events", "EVENTS", DatasetId::Events),
    b("events", "PDNS_OCSF", DatasetId::PowerDns),
    b("events", "FALCO", DatasetId::Falco),
    b("events", "OTEL_METRICS", DatasetId::OtelMetrics),
    b("events", "OTEL_TRACES", DatasetId::OtelTraces),
    sharded("events", "LOGS", DatasetId::Logs),
    b("SNMP_TRAPS", "SNMP_TRAPS", DatasetId::SnmpTraps),
    b(
        "events",
        "AVAILABILITY_TRANSITIONS",
        DatasetId::AvailabilityTransitions,
    ),
    b("events", "RUM_BEACONS", DatasetId::RumBeacons),
    b("events", "SIEM_CAUSAL", DatasetId::AnalyticsSignals),
    sharded("metrics", "METRICS", DatasetId::Metrics),
    b("trivy_reports", "TRIVY", DatasetId::Trivy),
    b(
        "k8s_inventory",
        "K8S_INVENTORY",
        DatasetId::K8sPublicEndpoints,
    ),
    b("k8s_inventory", "K8S_NODES", DatasetId::K8sNodes),
    b(
        "ARANCINI_CAUSAL",
        "ARANCINI_CAUSAL",
        DatasetId::AnalyticsSignals,
    ),
    b(
        "ARANCINI_CAUSAL",
        "ARANCINI_PEERS",
        DatasetId::AnalyticsSignals,
    ),
    b(
        "ARANCINI_CAUSAL",
        "ARANCINI_ROUTERS",
        DatasetId::BmpRouterState,
    ),
    b(
        "analytics_predictions",
        "ANALYTICS_PREDICTIONS",
        DatasetId::AnalyticsSignals,
    ),
    b(
        "analytics_predictions",
        "ANALYTICS_INVENTORY",
        DatasetId::AnalyticsSignals,
    ),
    b(
        "TELEMETRY_EDGE_RECORD_V1_BULK",
        "EDGE_RECORD",
        DatasetId::EdgeRecord,
    ),
    b(
        "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK",
        "EDGE_RECORD_AUDIT",
        DatasetId::EdgeRecordAudit,
    ),
    b(
        "TELEMETRY_EDGE_RECORD_RECOVERY_V1",
        "EDGE_RECORD_RECOVERY",
        DatasetId::EdgeRecordRecovery,
    ),
    b(
        "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK",
        "EDGE_RECORD_SECURITY_QUARANTINE",
        DatasetId::EdgeRecordQuarantine,
    ),
    b("scan_results", "SCAN_RESULTS", DatasetId::AdhocScan),
    b("mtr_results", "MTR_RESULTS", DatasetId::Mtr),
    b("MQTT_EVENTS", "MQTT_EVENTS", DatasetId::AxisMqtt),
    b("flows", "SFLOW_RAW", DatasetId::Flows),
    b("flows", "NETFLOW_RAW", DatasetId::Flows),
    b(
        "flows",
        "FLOW_ATTRIBUTION_OBSERVATIONS",
        DatasetId::FlowAttributionObservations,
    ),
    b(
        "EXPOSURE_TRANSITIONS",
        "EXPOSURE_TRANSITIONS",
        DatasetId::ExposureTransitions,
    ),
    b(
        "EXPOSURE_DIMENSIONS",
        "EXPOSURE_DIMENSIONS",
        DatasetId::ExposureDimensions,
    ),
    Binding {
        stream: "EXPOSURE_RECOVERY",
        consumer: "EXPOSURE_RECOVERY",
        dataset: DatasetId::ExposureSnapshots,
        immediate_retry: true,
        block_leased: false,
        sharded_blocks: false,
    },
];

/// Bindings whose gating dataset is in `active` (already filtered for the store mode).
pub fn active_bindings(active: &[DatasetId]) -> Vec<Binding> {
    BINDINGS
        .iter()
        .copied()
        .filter(|binding| active.contains(&binding.dataset))
        .collect()
}

/// EventWriter's durable name: `<base>-<lowercase name, non-alphanumerics as '-'>`.
pub fn durable_name(base: &str, consumer: &str) -> String {
    let sanitize = |name: &str, fallback: &str| {
        let mut token = String::with_capacity(name.len());
        let mut dash = false;
        for ch in name.chars().flat_map(char::to_lowercase) {
            if ch.is_ascii_alphanumeric() {
                if dash && !token.is_empty() {
                    token.push('-');
                }
                token.push(ch);
                dash = false;
            } else {
                dash = true;
            }
        }
        if token.is_empty() {
            token.push_str(fallback);
        }
        token
    };
    let mut suffix = sanitize(consumer, "stream");
    if base.len() + 1 + suffix.len() <= 255 {
        return format!("{base}-{suffix}");
    }
    use sha2::{Digest, Sha256};
    let hash = hex::encode(&Sha256::digest(consumer.as_bytes())[..4]);
    let mut token = sanitize(base, "ew");
    if suffix.len() > 244 {
        token.truncate(81);
        suffix.truncate(163);
    } else {
        token.truncate((244 - suffix.len()).max(1));
    }
    format!("{token}-{suffix}-{hash}")
}

/// Per-block durable name for a leased ordered stream binding:
/// `<base>-<sanitized consumer name>-b<block:03>`.
pub fn block_durable_name(base: &str, consumer: &str, block_id: u16) -> String {
    format!("{}-b{:03}", durable_name(base, consumer), block_id)
}

pub(crate) fn partition(subject: &str) -> Option<(&str, &str)> {
    let (prefix, rest) = subject.split_once(".v1.b")?;
    if !matches!(
        prefix,
        "logs"
            | "events"
            | "metrics"
            | "pdns.ocsf"
            | "falco.logs"
            | "trivy.report"
            | "siem.events"
            | "arancini.updates"
            | "arancini.peers"
            | "signals.analytics.inventory"
            | "signals.analytics.predictions"
            | "mqtt.events"
    ) {
        return None;
    }
    let (block, tail) = rest.split_once('.')?;
    if block.len() != 3 || tail.is_empty() || !block.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let id = block.parse::<u16>().ok()?;
    (id < u16::from(serviceradar_telemetry_proto::partition::BLOCK_COUNT)).then_some((prefix, tail))
}

pub(super) fn logical_subject<'a>(
    raw: &'a str,
    logical: &'a mut crate::transforms::logs::wire::StackStr<1024>,
) -> std::borrow::Cow<'a, str> {
    let Some((prefix, tail)) = partition(raw) else {
        return raw.into();
    };
    // The gNMI validator checks the device against the broker-authorized block.
    // Stripping the block here makes every real MetricBatch fail that check.
    if prefix == "metrics" && (tail == "gnmi" || has_child(tail, "gnmi")) {
        return raw.into();
    }
    if logical.push_str(prefix) && logical.push_byte(b'.') && logical.push_str(tail) {
        logical.as_str().into()
    } else {
        format!("{prefix}.{tail}").into()
    }
}

fn logical_dataset(subject: &str) -> DatasetId {
    let is = |token: &str| subject == token || has_child(subject, token);
    let starts = |prefix: &str| subject.starts_with(prefix);

    if starts("events.syslog") || starts("events.snmp") || starts("snmp.traps") {
        DatasetId::Default
    } else if starts("traps.snmp.v1.") {
        DatasetId::SnmpTraps
    } else if is("signals.analytics")
        || is("siem.events")
        || is("arancini.updates")
        || is("arancini.peers")
    {
        DatasetId::AnalyticsSignals
    } else if is("arancini.routers") {
        DatasetId::BmpRouterState
    } else if is("pdns.ocsf") {
        DatasetId::PowerDns
    } else if is("falco") {
        DatasetId::Falco
    } else if is("trivy.report") {
        DatasetId::Trivy
    } else if starts("exposure.dimensions.") {
        DatasetId::ExposureDimensions
    } else if starts("exposure.") {
        DatasetId::ExposureSnapshots
    } else if starts("vulnerability.assessment.transitions.") {
        DatasetId::ExposureTransitions
    } else if subject == "inventory.k8s.nodes" {
        DatasetId::K8sNodes
    } else if is("inventory.k8s.public_endpoints") {
        DatasetId::K8sPublicEndpoints
    } else if is("scans.results") {
        DatasetId::AdhocScan
    } else if is("mtr.results") {
        DatasetId::Mtr
    } else if starts("availability.transitions.") {
        DatasetId::AvailabilityTransitions
    } else if starts("rum.beacons.") {
        DatasetId::RumBeacons
    } else if has_child(subject, "otel.metrics") {
        DatasetId::OtelMetrics
    } else if has_child(subject, "otel.traces") {
        DatasetId::OtelTraces
    } else if starts("metrics.") {
        DatasetId::Metrics
    } else if starts("logs.") {
        DatasetId::Logs
    } else if starts("events.flow.attribution") {
        DatasetId::FlowAttributionUpdates
    } else if starts("events.") {
        DatasetId::Events
    } else if is("mqtt.events") {
        DatasetId::AxisMqtt
    } else if subject == "telemetry.edge-record-recovery.v1" {
        DatasetId::EdgeRecordRecovery
    } else if starts("telemetry.edge-record.") {
        DatasetId::EdgeRecord
    } else if starts("telemetry.edge-record-audit.") {
        DatasetId::EdgeRecordAudit
    } else if starts("telemetry.edge-record-security-quarantine.") {
        DatasetId::EdgeRecordQuarantine
    } else if starts("telemetry.edge-record-dlq.") {
        DatasetId::EdgeRecordDlq
    } else if starts("flows.raw.") {
        DatasetId::Flows
    } else if starts("flows.attribution.observations") {
        DatasetId::FlowAttributionObservations
    } else {
        DatasetId::Default
    }
}

#[inline]
fn has_child(subject: &str, token: &str) -> bool {
    subject.len() > token.len()
        && subject.starts_with(token)
        && subject.as_bytes()[token.len()] == b'.'
}

pub(crate) fn extra_flow_durables(base: &str) -> Vec<String> {
    let raw = std::env::var("EVENT_WRITER_FLOW_EXTRA_SUBJECTS").unwrap_or_default();
    flow_durables(base, &raw)
}

fn flow_durables(base: &str, raw: &str) -> Vec<String> {
    use sha2::{Digest, Sha256};
    let mut seen = std::collections::HashSet::new();
    raw.split(',')
        .map(str::trim)
        .filter_map(|subject| {
            let name = subject.strip_prefix("flows.raw.")?;
            if matches!(name, "netflow" | "sflow")
                || name.contains(char::is_whitespace)
                || name.split('.').any(|s| matches!(s, "" | "*" | ">"))
                || !seen.insert(subject)
            {
                return None;
            }
            let mut readable = name
                .to_uppercase()
                .split(|c: char| !c.is_ascii_alphanumeric())
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join("_");
            readable.truncate(24);
            let hash = hex::encode(&Sha256::digest(subject.as_bytes())[..4]);
            Some(durable_name(base, &format!("FLOW_{readable}_{hash}")))
        })
        .collect()
}

#[cfg(test)]
mod tests;
