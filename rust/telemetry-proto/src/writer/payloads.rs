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

use prost::{Enumeration, Message};
use serde::{Deserialize, Serialize};

use super::HeaderEntry;

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct ServiceCatalogObservation {
    #[prost(string, tag = "1")]
    pub signal: String,
    #[prost(string, repeated, tag = "2")]
    pub service_names: Vec<String>,
    #[prost(int64, tag = "3")]
    pub seen_at_ns: i64,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct PromotionAlertRequest {
    #[prost(string, tag = "1")]
    pub promotion_rule_id: String,
    #[prost(string, tag = "2")]
    pub event_id: String,
    #[prost(string, tag = "3")]
    pub fire_key: String,
    #[prost(string, tag = "4")]
    pub alert_config_json: String,
    #[prost(string, tag = "5")]
    pub title: String,
    #[prost(string, tag = "6")]
    pub description: String,
    #[prost(string, tag = "7")]
    pub severity: String,
    #[prost(int32, tag = "8")]
    pub severity_id: i32,
    #[prost(string, tag = "9")]
    pub device_uid: String,
    #[prost(string, tag = "10")]
    pub service_name: String,
    #[prost(int64, tag = "11")]
    pub event_timestamp_ns: i64,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct DeviceSnmpFact {
    #[prost(string, tag = "1")]
    pub device_uid: String,
    #[prost(string, tag = "2")]
    pub partition: String,
    #[prost(string, tag = "3")]
    pub agent_id: String,
    #[prost(int64, tag = "4")]
    pub observed_at_ns: i64,
    #[prost(string, tag = "5")]
    pub facts_json: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct InterfaceHostObservation {
    #[prost(string, tag = "1")]
    pub device_uid: String,
    #[prost(string, tag = "2")]
    pub interface_uid: String,
    #[prost(int32, tag = "3")]
    pub if_index: i32,
    #[prost(string, tag = "4")]
    pub host_ip: String,
    #[prost(string, tag = "5")]
    pub host_id: String,
    #[prost(string, tag = "6")]
    pub partition: String,
    #[prost(int64, tag = "7")]
    pub observed_at_ns: i64,
    #[prost(string, tag = "8")]
    pub attributes_json: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct TraceSummaryRefreshRequest {
    #[prost(int64, tag = "1")]
    pub window_start_ns: i64,
    #[prost(int64, tag = "2")]
    pub window_end_ns: i64,
    #[prost(string, repeated, tag = "3")]
    pub trace_ids: Vec<String>,
    #[prost(string, tag = "4")]
    pub reason: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct NetflowInterfaceCacheEntry {
    #[prost(string, tag = "1")]
    pub exporter_ip: String,
    #[prost(int32, tag = "2")]
    pub if_index: i32,
    #[prost(string, tag = "3")]
    pub interface_name: String,
    #[prost(string, tag = "4")]
    pub interface_alias: String,
    #[prost(string, tag = "5")]
    pub device_uid: String,
    #[prost(string, tag = "6")]
    pub partition: String,
    #[prost(int64, tag = "7")]
    pub observed_at_ns: i64,
    #[prost(string, tag = "8")]
    pub metadata_json: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct BgpRoutingObservation {
    #[prost(string, tag = "1")]
    pub observation_key: String,
    #[prost(string, tag = "2")]
    pub router_ip: String,
    #[prost(string, tag = "3")]
    pub peer_ip: String,
    #[prost(uint32, tag = "4")]
    pub peer_as: u32,
    #[prost(uint32, tag = "5")]
    pub local_as: u32,
    #[prost(string, tag = "6")]
    pub prefix: String,
    #[prost(string, tag = "7")]
    pub next_hop: String,
    #[prost(string, tag = "8")]
    pub origin: String,
    #[prost(int64, tag = "9")]
    pub observed_at_ns: i64,
    #[prost(uint64, tag = "10")]
    pub event_count: u64,
    #[prost(string, tag = "11")]
    pub metadata_json: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct MtrPathObservation {
    #[prost(string, tag = "1")]
    pub trace_id: String,
    #[prost(string, tag = "2")]
    pub agent_id: String,
    #[prost(string, tag = "3")]
    pub partition: String,
    #[prost(string, tag = "4")]
    pub source_ip: String,
    #[prost(string, tag = "5")]
    pub target_ip: String,
    #[prost(string, tag = "6")]
    pub device_uid: String,
    #[prost(int64, tag = "7")]
    pub observed_at_ns: i64,
    #[prost(string, tag = "8")]
    pub hops_json: String,
}

#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct AdhocScanResult {
    #[prost(string, tag = "1")]
    pub id: String,
    #[prost(string, tag = "2")]
    pub scan_run_id: String,
    #[prost(string, tag = "3")]
    pub agent_id: String,
    #[prost(string, tag = "4")]
    pub gateway_id: String,
    #[prost(string, tag = "5")]
    pub partition: String,
    #[prost(string, tag = "6")]
    pub target_ip: String,
    #[prost(string, tag = "7")]
    pub mode: String,
    #[prost(int32, optional, tag = "8")]
    pub port: Option<i32>,
    #[prost(bool, tag = "9")]
    pub available: bool,
    #[prost(double, optional, tag = "10")]
    pub response_ms: Option<f64>,
    #[prost(string, tag = "11")]
    pub service: String,
    #[prost(int64, tag = "12")]
    pub timestamp_ns: i64,
    #[prost(string, tag = "13")]
    pub trace_json: String,
}

#[derive(
    Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Enumeration, Serialize, Deserialize,
)]
#[repr(i32)]
pub enum ExposureDeliveryKind {
    Unspecified = 0,
    Transitions = 1,
    Dimensions = 2,
    Snapshot = 3,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct ExposureDeliveryInput {
    #[prost(enumeration = "ExposureDeliveryKind", tag = "1")]
    pub kind: i32,
    #[prost(string, tag = "2")]
    pub batch_id: String,
    #[prost(uint32, tag = "3")]
    pub bucket_id: u32,
    #[prost(uint64, tag = "4")]
    pub generation: u64,
    #[prost(uint64, tag = "5")]
    pub fence_epoch: u64,
    #[prost(uint64, tag = "6")]
    pub row_count: u64,
    #[prost(string, tag = "7")]
    pub journal_state: String,
    #[prost(string, tag = "8")]
    pub metadata_json: String,
    #[prost(bytes = "vec", tag = "9")]
    pub payload_json: Vec<u8>,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct TrivyReportInput {
    #[prost(string, tag = "1")]
    pub report_key: String,
    #[prost(string, tag = "2")]
    pub report_kind: String,
    #[prost(string, tag = "3")]
    pub cluster_id: String,
    #[prost(string, tag = "4")]
    pub namespace: String,
    #[prost(string, tag = "5")]
    pub resource_name: String,
    #[prost(string, tag = "6")]
    pub resource_kind: String,
    #[prost(string, tag = "7")]
    pub device_uid: String,
    #[prost(string, tag = "8")]
    pub content_digest: String,
    #[prost(string, tag = "9")]
    pub max_severity: String,
    #[prost(int32, tag = "10")]
    pub severity_id: i32,
    #[prost(uint32, tag = "11")]
    pub finding_count: u32,
    #[prost(int64, tag = "12")]
    pub observed_at_ns: i64,
    #[prost(string, tag = "14")]
    pub observation_id: String,
    #[prost(bytes = "vec", tag = "15")]
    pub report_fields: Vec<u8>,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct K8sNodeSnapshotInput {
    #[prost(string, tag = "1")]
    pub cluster_id: String,
    #[prost(int64, tag = "2")]
    pub snapshot_at_ns: i64,
    #[prost(uint32, tag = "3")]
    pub node_count: u32,
    #[prost(bytes = "vec", tag = "5")]
    pub snapshot_proto: Vec<u8>,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct K8sPublicEndpointsInput {
    #[prost(string, tag = "1")]
    pub cluster_id: String,
    #[prost(string, tag = "2")]
    pub source: String,
    #[prost(int64, tag = "3")]
    pub snapshot_at_ns: i64,
    #[prost(uint32, tag = "4")]
    pub endpoint_count: u32,
    #[prost(bytes = "vec", tag = "7")]
    pub snapshot_proto: Vec<u8>,
    #[prost(string, tag = "8")]
    pub ingest_partition: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct BmpRouterEvent {
    #[prost(string, tag = "1")]
    pub router_addr: String,
    #[prost(string, tag = "2")]
    pub state: String,
    #[prost(string, tag = "3")]
    pub event: String,
    #[prost(string, tag = "4")]
    pub connection_id: String,
    #[prost(int64, tag = "5")]
    pub timestamp_ns: i64,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct BmpPeerEvent {
    #[prost(string, tag = "1")]
    pub router_addr: String,
    #[prost(string, tag = "2")]
    pub peer_type: String,
    #[prost(string, tag = "3")]
    pub peer_distinguisher: String,
    #[prost(string, tag = "4")]
    pub peer_addr: String,
    #[prost(string, tag = "5")]
    pub peer_bgp_id: String,
    #[prost(uint32, tag = "6")]
    pub peer_asn: u32,
    #[prost(uint32, optional, tag = "7")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub local_asn: Option<u32>,
    #[prost(string, tag = "8")]
    pub state: String,
    #[prost(uint32, optional, tag = "9")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason_code: Option<u32>,
    #[prost(string, optional, tag = "10")]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[prost(int64, tag = "11")]
    pub timestamp_ns: i64,
    #[prost(string, tag = "12")]
    pub connection_id: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct BmpRouterStateInput {
    #[prost(string, tag = "1")]
    pub router_id: String,
    #[prost(string, tag = "2")]
    pub router_ip: String,
    #[prost(string, tag = "3")]
    pub state: String,
    #[prost(string, tag = "4")]
    pub collector_id: String,
    #[prost(int64, tag = "5")]
    pub observed_at_ns: i64,
    #[prost(uint64, tag = "6")]
    pub stream_sequence: u64,
    #[prost(message, optional, tag = "8")]
    pub event: Option<BmpRouterEvent>,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct BmpPeerSessionInput {
    #[prost(string, tag = "1")]
    pub router_id: String,
    #[prost(string, tag = "2")]
    pub peer_ip: String,
    #[prost(uint32, tag = "3")]
    pub peer_as: u32,
    #[prost(string, tag = "4")]
    pub session_state: String,
    #[prost(string, tag = "5")]
    pub confidence: String,
    #[prost(int64, tag = "6")]
    pub observed_at_ns: i64,
    #[prost(message, optional, tag = "8")]
    pub event: Option<BmpPeerEvent>,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct AnalyticsPredictionInput {
    #[prost(string, tag = "1")]
    pub series_key: String,
    #[prost(string, tag = "2")]
    pub transition_kind: String,
    #[prost(string, tag = "3")]
    pub severity: String,
    #[prost(int64, tag = "4")]
    pub observed_at_ns: i64,
    #[prost(string, tag = "5")]
    pub payload_json: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct AnalyticsInventoryInput {
    #[prost(string, tag = "1")]
    pub entity_key: String,
    #[prost(string, tag = "2")]
    pub finding_id: String,
    #[prost(string, tag = "6")]
    pub fence_key: String,
    #[prost(uint64, tag = "3")]
    pub version_fence: u64,
    #[prost(int64, tag = "4")]
    pub observed_at_ns: i64,
    #[prost(string, tag = "5")]
    pub payload_json: String,
}

#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct EdgeRecordLedgerInput {
    #[prost(string, tag = "1")]
    pub scope: String,
    #[prost(string, tag = "2")]
    pub agent_id: String,
    #[prost(string, tag = "3")]
    pub spool_id: String,
    #[prost(uint64, tag = "4")]
    pub sequence: u64,
    #[prost(string, tag = "5")]
    pub event_id: String,
    #[prost(string, tag = "6")]
    pub digest: String,
    #[prost(string, tag = "7")]
    pub contract: String,
    #[prost(bytes = "vec", optional, tag = "8")]
    pub decoded_payload: Option<Vec<u8>>,
    #[prost(string, tag = "9")]
    pub decoded_contract_type: String,
    #[prost(message, repeated, tag = "10")]
    pub headers: Vec<HeaderEntry>,
    #[prost(string, tag = "11")]
    pub semantic_envelope_sha256: String,
}
