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
//! The binding table mirrors the streams core's `ConsumerReconciler` creates
//! (`event_writer/config.ex`); durable names keep EventWriter's
//! `<base>-<sanitized consumer name>` form so cursors carry over (design D1).
//! Subject routing mirrors `EventWriter.Pipeline.batcher_rules/0`.

use crate::tables::DatasetId;
mod otlp;
pub(super) use otlp::delivery_dataset;

/// Durable consumer base name shared with the Elixir EventWriter.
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

/// Every durable EventWriter consumes today.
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
    (id < 128).then_some((prefix, tail))
}

pub(super) fn logical_subject<'a>(
    raw: &'a str,
    logical: &'a mut crate::transforms::logs::wire::StackStr<1024>,
) -> std::borrow::Cow<'a, str> {
    let Some((prefix, tail)) = partition(raw) else {
        return raw.into();
    };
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
    let raw = std::env::var("EVENT_WRITER_FLOW_EXTRA_SUBJECTS")
        .or_else(|_| std::env::var("EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS"))
        .unwrap_or_default();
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
mod tests {
    use super::*;
    use crate::worker::config::{default_enabled_datasets, is_exposure};

    #[test]
    fn only_native_bmp_subjects_get_routing_consumers() {
        assert_eq!(
            logical_dataset("arancini.updates.example"),
            DatasetId::AnalyticsSignals
        );
        assert_eq!(
            logical_dataset("arancini.peers.example"),
            DatasetId::AnalyticsSignals
        );
        assert_eq!(
            logical_dataset("arancini.routers.example"),
            DatasetId::BmpRouterState
        );
        assert_eq!(logical_dataset("bmp.events.example"), DatasetId::Default);
        assert!(partition("bmp.events.v1.b024.example").is_none());
        assert!(
            !active_bindings(&[DatasetId::AnalyticsSignals])
                .iter()
                .any(|b| b.consumer == "BMP_CAUSAL")
        );
    }

    #[test]
    fn concrete_extra_flow_subjects_match_core_durables() {
        let raw = "flows.raw.example, flows.raw.netflow,flows.raw.example,flows.raw.>";
        assert_eq!(
            flow_durables("example-writer", raw),
            ["example-writer-flow-example-4a301c4f"]
        );
    }

    #[test]
    fn durable_names_match_event_writer_form() {
        assert_eq!(
            durable_name(DEFAULT_CONSUMER_BASE, "EVENTS"),
            "serviceradar-event-writer-events"
        );
        assert_eq!(
            durable_name(DEFAULT_CONSUMER_BASE, "NETFLOW_RAW"),
            "serviceradar-event-writer-netflow-raw"
        );
        assert_eq!(
            durable_name(DEFAULT_CONSUMER_BASE, "SNMP_TRAPS"),
            "serviceradar-event-writer-snmp-traps"
        );
        assert_eq!(
            block_durable_name(DEFAULT_CONSUMER_BASE, "SNMP_TRAPS", 7),
            "serviceradar-event-writer-snmp-traps-b007"
        );
        assert_eq!(
            block_durable_name(DEFAULT_CONSUMER_BASE, "LOGS", 127),
            "serviceradar-event-writer-logs-b127"
        );
        assert_eq!(durable_name("base", "__"), "base-stream");
    }

    #[test]
    fn exposure_bindings_are_dropped_without_starrocks() {
        let bindings = active_bindings(&default_enabled_datasets(false));
        assert!(!bindings.iter().any(|b| is_exposure(b.dataset)));
        assert!(bindings.iter().any(|b| b.consumer == "LOGS"));
        let with_sr = active_bindings(&default_enabled_datasets(true));
        assert!(
            with_sr
                .iter()
                .any(|b| b.dataset == DatasetId::ExposureSnapshots)
        );
        assert!(!with_sr.iter().any(|b| b.dataset == DatasetId::AxisMqtt));
        let mqtt = active_bindings(&[DatasetId::AxisMqtt]);
        assert_eq!(mqtt.len(), 1);
        assert_eq!(mqtt[0].stream, "MQTT_EVENTS");
    }

    #[test]
    fn subjects_route_like_the_event_writer_pipeline() {
        assert_eq!(partition("logs.v1.b017.example"), Some(("logs", "example")));
        assert_eq!(partition("logs.custom.v1.b017.example"), None);
        assert_eq!(logical_dataset("telemetry.sysmon"), DatasetId::Default);
        use DatasetId::*;
        let cases = [
            ("events.syslog.processed", Events, Default),
            ("events.flow.attribution", Events, FlowAttributionUpdates),
            ("events.ocsf.processed", Events, Events),
            ("events.v1.b017.example", Events, Events),
            ("events.otlp.logs", Events, Events),
            ("logs.otel.processed", Logs, Logs),
            ("logs.custom.region.example", Logs, Logs),
            ("logs.v1.b017.custom.region.example", Logs, Logs),
            ("metrics.v1.b127.custom.region.example", Metrics, Metrics),
            ("pdns.ocsf.v1.b000.example", PowerDns, PowerDns),
            ("logs.v1.b128.custom", Logs, Logs),
            (
                "exposure.dimensions.cve",
                ExposureDimensions,
                ExposureDimensions,
            ),
            (
                "exposure.snapshot.page",
                ExposureSnapshots,
                ExposureSnapshots,
            ),
            (
                "telemetry.edge-record-recovery.v1",
                EdgeRecordRecovery,
                EdgeRecordRecovery,
            ),
            (
                "telemetry.edge-record.v1.bulk.p01.metrics.v1",
                EdgeRecord,
                EdgeRecord,
            ),
            ("metrics.sysmon", Metrics, Metrics),
            ("arancini.routers.r1", BmpRouterState, BmpRouterState),
            ("falcon.logs", Falco, Default),
            ("falco.logs", Falco, Falco),
            ("flows.raw.example", Flows, Flows),
            ("flows.raw.netflow", Flows, Flows),
            ("inventory.k8s.nodes", K8sNodes, K8sNodes),
        ];
        let settings = serde_json::from_str(r#"{"otlp_log_subjects":["events.example"]}"#).unwrap();
        for (raw, binding, expected) in cases {
            let mut scratch = crate::transforms::logs::wire::StackStr::new();
            let subject = logical_subject(raw, &mut scratch);
            assert_eq!(
                delivery_dataset(binding, raw, &subject, None, None, 0, Some(&settings)),
                Ok(expected),
                "{raw}"
            );
        }
    }
}
