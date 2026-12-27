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

//! Canonical table and dataset identifiers, StarRocks column lists matching
//! `priv/starrocks/*.sql`, and CNPG binary `COPY` specifications.

mod cnpg;
mod starrocks;
#[cfg(test)]
mod tests;

use serviceradar_cnpg_copy::TableCopySpec;

pub use starrocks::{
    BMP_ROUTING_EVENTS_COLUMNS, DEVICE_AVAILABILITY_TRANSITIONS_COLUMNS, EXPOSURE_CVE_DIM_COLUMNS,
    EXPOSURE_FACTS_COLUMNS, EXPOSURE_PACKAGE_DIM_COLUMNS, EXPOSURE_RETIRED_ORDINALS_COLUMNS,
    EXPOSURE_TRANSITIONS_LOG_COLUMNS, FLOW_PROCESS_ATTRIBUTION_OBSERVATIONS_COLUMNS,
    HORIZON_BGP_EVENTS_COLUMNS, HORIZON_BGP_ZOMBIES_COLUMNS, HORIZON_OUTAGES_COLUMNS,
    HORIZON_PATH_HOPS_COLUMNS, MTR_HOPS_COLUMNS, MTR_TRACES_COLUMNS, OCSF_NETWORK_ACTIVITY_COLUMNS,
    RUM_BEACONS_COLUMNS,
};

/// All 22 StarRocks / CNPG telemetry tables written by `serviceradar-telemetry-writer`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[repr(u8)]
pub enum TableId {
    Logs = 0,
    Events = 1,
    TimeseriesMetrics = 2,
    OtelMetrics = 3,
    OtelMetricPoints = 4,
    OtelTraces = 5,
    OcsfNetworkActivity = 6,
    FlowProcessAttributionObservations = 7,
    RumBeacons = 8,
    DeviceAvailabilityTransitions = 9,
    MtrTraces = 10,
    MtrHops = 11,
    BmpRoutingEvents = 12,
    ExposureFacts = 13,
    ExposureTransitionsLog = 14,
    ExposureRetiredOrdinals = 15,
    ExposureCveDim = 16,
    ExposurePackageDim = 17,
    HorizonOutages = 18,
    HorizonBgpEvents = 19,
    HorizonBgpZombies = 20,
    HorizonPathHops = 21,
    FlowAttributionUpdate = 22,
}

impl TableId {
    pub const COUNT: usize = 23;

    pub const ALL: [Self; Self::COUNT] = [
        Self::Logs,
        Self::Events,
        Self::TimeseriesMetrics,
        Self::OtelMetrics,
        Self::OtelMetricPoints,
        Self::OtelTraces,
        Self::OcsfNetworkActivity,
        Self::FlowProcessAttributionObservations,
        Self::RumBeacons,
        Self::DeviceAvailabilityTransitions,
        Self::MtrTraces,
        Self::MtrHops,
        Self::BmpRoutingEvents,
        Self::ExposureFacts,
        Self::ExposureTransitionsLog,
        Self::ExposureRetiredOrdinals,
        Self::ExposureCveDim,
        Self::ExposurePackageDim,
        Self::HorizonOutages,
        Self::HorizonBgpEvents,
        Self::HorizonBgpZombies,
        Self::HorizonPathHops,
        Self::FlowAttributionUpdate,
    ];

    /// Compact index in `0..Self::COUNT` for lock-free per-worker arrays.
    #[inline]
    pub const fn index(self) -> usize {
        self as usize
    }

    /// Exact StarRocks table name (matches `priv/starrocks/*.sql`).
    #[inline]
    pub const fn starrocks_table_name(self) -> &'static str {
        starrocks::starrocks_table_name(self)
    }

    /// Exact CNPG table name inside schema `platform`, or `None` if StarRocks-only.
    ///
    /// Note: `Events` maps to `"ocsf_events"` in CNPG and `"events"` in StarRocks.
    #[inline]
    pub const fn cnpg_table_name(self) -> Option<&'static str> {
        cnpg::cnpg_table_name(self)
    }

    /// Returns `true` for tables that exist exclusively in StarRocks (no CNPG fallback).
    #[inline]
    pub const fn is_starrocks_only(self) -> bool {
        self.cnpg_table_name().is_none()
    }

    /// Exact ordered StarRocks column list matching `priv/starrocks/*.sql`.
    #[inline]
    pub const fn starrocks_columns(self) -> &'static [&'static str] {
        starrocks::starrocks_columns(self)
    }

    /// Returns the CNPG binary `COPY` specification for dual-backend tables,
    /// or `None` for StarRocks-only tables.
    pub fn cnpg_copy_spec(self) -> Option<TableCopySpec> {
        cnpg::cnpg_copy_spec(self)
    }
}

/// All 31 logical ingestion datasets consumed by `serviceradar-telemetry-writer`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum DatasetId {
    Logs,
    SnmpTraps,
    Metrics,
    OtelMetrics,
    OtelTraces,
    Flows,
    FlowAttributionObservations,
    FlowAttributionUpdates,
    Events,
    PowerDns,
    AxisMqtt,
    Falco,
    RumBeacons,
    AvailabilityTransitions,
    Mtr,
    AdhocScan,
    Telemetry,
    ExposureTransitions,
    ExposureDimensions,
    ExposureSnapshots,
    Trivy,
    K8sNodes,
    K8sPublicEndpoints,
    BmpRouterState,
    AnalyticsSignals,
    EdgeRecord,
    EdgeRecordAudit,
    EdgeRecordRecovery,
    EdgeRecordQuarantine,
    EdgeRecordDlq,
    Default,
}

impl DatasetId {
    /// Canonical lowercase dataset string used in settings, metrics, and notifications.
    #[inline]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Logs => "logs",
            Self::SnmpTraps => "snmp_traps",
            Self::Metrics => "metrics",
            Self::OtelMetrics => "otel_metrics",
            Self::OtelTraces => "otel_traces",
            Self::Flows => "flows",
            Self::FlowAttributionObservations => "flow_attribution_observations",
            Self::FlowAttributionUpdates => "flow_attribution_updates",
            Self::Events => "events",
            Self::PowerDns => "powerdns",
            Self::AxisMqtt => "axis_mqtt",
            Self::Falco => "falco",
            Self::RumBeacons => "rum_beacons",
            Self::AvailabilityTransitions => "availability_transitions",
            Self::Mtr => "mtr",
            Self::AdhocScan => "adhoc_scan",
            Self::Telemetry => "telemetry",
            Self::ExposureTransitions => "exposure_transitions",
            Self::ExposureDimensions => "exposure_dimensions",
            Self::ExposureSnapshots => "exposure_snapshots",
            Self::Trivy => "trivy",
            Self::K8sNodes => "k8s_nodes",
            Self::K8sPublicEndpoints => "k8s_public_endpoints",
            Self::BmpRouterState => "bmp_router_state",
            Self::AnalyticsSignals => "analytics_signals",
            Self::EdgeRecord => "edge_record",
            Self::EdgeRecordAudit => "edge_record_audit",
            Self::EdgeRecordRecovery => "edge_record_recovery",
            Self::EdgeRecordQuarantine => "edge_record_quarantine",
            Self::EdgeRecordDlq => "edge_record_dlq",
            Self::Default => "default",
        }
    }

    /// Snapshot registry dataset key used by `snapshot_client::required_snapshots_for_dataset`.
    #[inline]
    pub const fn snapshot_key(self) -> &'static str {
        match self {
            Self::Logs | Self::SnmpTraps => "logs",
            Self::Metrics | Self::Telemetry => "metrics",
            Self::OtelMetrics => "otel_metrics",
            Self::OtelTraces => "otel_traces",
            Self::Flows | Self::FlowAttributionObservations | Self::FlowAttributionUpdates => {
                "flows"
            }
            Self::Events | Self::PowerDns | Self::AnalyticsSignals => "events",
            Self::AxisMqtt => "axis_mqtt",
            Self::Falco => "falco",
            Self::RumBeacons => "rum",
            Self::AvailabilityTransitions => "availability",
            Self::Mtr => "mtr",
            Self::Trivy => "trivy",
            Self::EdgeRecord | Self::EdgeRecordAudit | Self::EdgeRecordRecovery => "edge_records",
            _ => "default",
        }
    }

    /// Returns `true` when this dataset feeds alert rules or requires ordered
    /// block-lease ownership and must wait for the cutover marker (design D14).
    #[inline]
    pub const fn is_alert_feeding(self) -> bool {
        matches!(
            self,
            Self::Logs
                | Self::EdgeRecord
                | Self::EdgeRecordRecovery
                | Self::SnmpTraps
                | Self::Metrics
                | Self::Events
                | Self::PowerDns
                | Self::AxisMqtt
                | Self::Falco
                | Self::Trivy
                | Self::AnalyticsSignals
                | Self::Telemetry
        )
    }

    /// Returns `true` when this dataset is StarRocks-only (flows, attribution, exposure).
    #[inline]
    pub const fn is_starrocks_only(self) -> bool {
        matches!(
            self,
            Self::Flows
                | Self::FlowAttributionObservations
                | Self::FlowAttributionUpdates
                | Self::ExposureTransitions
                | Self::ExposureDimensions
                | Self::ExposureSnapshots
        )
    }
}

// ---------------------------------------------------------------------------
// Core telemetry column lists shared across StarRocks and CNPG
// ---------------------------------------------------------------------------

pub const LOGS_COLUMNS: &[&str] = &[
    "id",
    "timestamp",
    "ingest_identity",
    "severity_text",
    "severity_number",
    "body",
    "service_name",
    "source",
    "ingest_agent_id",
    "ingest_partition",
    "trace_id",
    "span_id",
    "event_name",
    "source_ip",
    "service_version",
    "observed_timestamp",
    "trace_flags",
    "service_instance",
    "scope_name",
    "scope_version",
    "scope_attributes",
    "attributes",
    "resource_attributes",
    "created_at",
];

pub const EVENTS_COLUMNS: &[&str] = &[
    "id",
    "time",
    "class_uid",
    "category_uid",
    "type_uid",
    "activity_id",
    "severity_id",
    "severity",
    "source",
    "src_endpoint_ip",
    "firewall_rule_name",
    "source_type",
    "message",
    "activity_name",
    "status",
    "status_id",
    "log_name",
    "log_provider",
    "trace_id",
    "span_id",
    "log_level",
    "metadata",
    "unmapped",
    "device",
    "observables",
    "status_code",
    "status_detail",
    "log_version",
    "actor",
    "src_endpoint",
    "dst_endpoint",
    "raw_data",
    "created_at",
    "event_type",
];

pub const TIMESERIES_METRICS_COLUMNS: &[&str] = &[
    "timestamp",
    "gateway_id",
    "series_key",
    "agent_id",
    "metric_name",
    "metric_type",
    "device_id",
    "value",
    "unit",
    "if_index",
    "partition",
    "scale",
    "is_delta",
    "counter_width",
    "target_device_ip",
    "tags",
    "metadata",
];

pub const OTEL_METRICS_COLUMNS: &[&str] = &[
    "id",
    "timestamp",
    "trace_id",
    "span_id",
    "service_name",
    "span_name",
    "span_kind",
    "duration_ms",
    "duration_seconds",
    "metric_type",
    "http_method",
    "http_route",
    "http_status_code",
    "grpc_service",
    "grpc_method",
    "grpc_status_code",
    "is_slow",
    "component",
    "level",
    "unit",
    "ingest_identity",
    "ingest_agent_id",
    "ingest_partition",
    "created_at",
];

pub const OTEL_METRIC_POINTS_COLUMNS: &[&str] = &[
    "id",
    "timestamp",
    "metric_name",
    "metric_type",
    "unit",
    "temporality",
    "is_monotonic",
    "service_name",
    "attributes",
    "attributes_hash",
    "value",
    "count",
    "sum",
    "bucket_counts",
    "explicit_bounds",
    "start_time_unix_nano",
    "scope_name",
    "service_instance_id",
    "ingest_identity",
    "ingest_agent_id",
    "ingest_partition",
    "created_at",
];

pub const OTEL_TRACES_COLUMNS: &[&str] = &[
    "trace_id",
    "span_id",
    "timestamp",
    "parent_span_id",
    "trace_state",
    "name",
    "kind",
    "start_time_unix_nano",
    "end_time_unix_nano",
    "service_name",
    "service_version",
    "service_instance",
    "service_namespace",
    "deployment_environment",
    "scope_name",
    "scope_version",
    "scope_attributes",
    "status_code",
    "status_message",
    "attributes",
    "resource_attributes",
    "events",
    "links",
    "dropped_attributes_count",
    "dropped_events_count",
    "dropped_links_count",
    "ingest_identity",
    "ingest_agent_id",
    "ingest_partition",
];

pub fn trace_load_columns(stored_at_us: i64) -> Vec<String> {
    let mut columns: Vec<_> = OTEL_TRACES_COLUMNS.iter().map(|c| (*c).to_owned()).collect();
    let utc = crate::arena::datetime_bytes(stored_at_us);
    columns.push(format!("created_at='{}'", std::str::from_utf8(&utc).unwrap()));
    columns
}
