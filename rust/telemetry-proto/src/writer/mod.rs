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

//! Wire-compatible types for `proto/writer/telemetry_writer.proto` (`serviceradar.writer.v1`).

use prost::{Enumeration, Message};
use serde::{Deserialize, Serialize};

use crate::ProtoError;
use crate::partition::BLOCK_COUNT;

mod payloads;
mod settings;
pub mod state_input;

pub use payloads::*;
pub use settings::*;

/// Core-owned state families carried inside [`StateInput`].
#[derive(
    Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Enumeration, Serialize, Deserialize,
)]
#[repr(i32)]
pub enum StateFamily {
    Unspecified = 0,
    ServiceCatalog = 1,
    PromotionAlert = 2,
    DeviceSnmpFact = 3,
    InterfaceHostObservation = 4,
    TraceSummaryRefresh = 5,
    NetflowInterfaceCache = 6,
    BgpRoutingObservation = 7,
    MtrPathObservation = 8,
    AdhocScanResult = 9,
    ExposureDelivery = 10,
    TrivyReport = 11,
    K8sNodeSnapshot = 12,
    K8sPublicEndpoints = 13,
    BmpRouterState = 14,
    BmpPeerSession = 15,
    AnalyticsPrediction = 16,
    AnalyticsInventory = 17,
    EdgeRecordLedger = 18,
}

impl StateFamily {
    /// Subject token used in `state.v1.<token>.b<block>`.
    pub fn subject_token(self) -> &'static str {
        match self {
            Self::Unspecified => "unspecified",
            Self::ServiceCatalog => "service_catalog",
            Self::PromotionAlert => "promotion_alert",
            Self::DeviceSnmpFact => "device_snmp_fact",
            Self::InterfaceHostObservation => "interface_host_observation",
            Self::TraceSummaryRefresh => "trace_summary_refresh",
            Self::NetflowInterfaceCache => "netflow_interface_cache",
            Self::BgpRoutingObservation => "bgp_routing_observation",
            Self::MtrPathObservation => "mtr_path_observation",
            Self::AdhocScanResult => "adhoc_scan_result",
            Self::ExposureDelivery => "exposure_delivery",
            Self::TrivyReport => "trivy_report",
            Self::K8sNodeSnapshot => "k8s_node_snapshot",
            Self::K8sPublicEndpoints => "k8s_public_endpoints",
            Self::BmpRouterState => "bmp_router_state",
            Self::BmpPeerSession => "bmp_peer_session",
            Self::AnalyticsPrediction => "analytics_prediction",
            Self::AnalyticsInventory => "analytics_inventory",
            Self::EdgeRecordLedger => "edge_record_ledger",
        }
    }
}

/// Raw NATS header entry preserving duplicate keys and order.
#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct HeaderEntry {
    #[prost(string, tag = "1")]
    pub key: String,

    #[prost(string, tag = "2")]
    pub value: String,
}

/// Canonical envelope published to `STATE_V1` on `state.v1.<family>.b<block>`.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct StateInput {
    #[prost(enumeration = "StateFamily", tag = "1")]
    pub family: i32,

    #[prost(uint32, tag = "2")]
    pub contract_version: u32,

    #[prost(string, tag = "3")]
    pub idempotency_key: String,

    #[prost(uint32, tag = "4")]
    pub block: u32,

    #[prost(string, tag = "5")]
    pub source_stream: String,

    #[prost(uint64, tag = "6")]
    pub source_sequence: u64,

    #[prost(string, tag = "7")]
    pub source_subject: String,

    #[prost(int64, tag = "8")]
    pub received_at_ns: i64,

    #[prost(
        oneof = "state_input::Payload",
        tags = "10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27"
    )]
    pub payload: Option<state_input::Payload>,
}

impl StateInput {
    /// Returns the typed [`StateFamily`] implied by the `oneof payload`.
    pub fn payload_family(&self) -> Option<StateFamily> {
        self.payload.as_ref().map(state_input::Payload::family)
    }

    /// Validates block bounds, family tag, and family-to-payload consistency.
    pub fn validate(&self) -> Result<(), ProtoError> {
        if self.block >= u32::from(BLOCK_COUNT) {
            return Err(ProtoError::InvalidBlock(self.block));
        }
        let family = StateFamily::try_from(self.family)
            .ok()
            .filter(|f| *f != StateFamily::Unspecified)
            .ok_or(ProtoError::InvalidStateFamily(self.family))?;
        let payload_family = self.payload_family().ok_or(ProtoError::MissingPayload)?;
        if family != payload_family {
            return Err(ProtoError::FamilyPayloadMismatch {
                family: family as i32,
                payload_family: payload_family as i32,
            });
        }
        Ok(())
    }
}

/// Best-effort notification emitted once per flush on `notify.v1.<dataset>`.
#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct FlushNotification {
    #[prost(string, tag = "1")]
    pub dataset: String,
    #[prost(uint64, tag = "2")]
    pub row_count: u64,
    #[prost(int64, tag = "3")]
    pub flushed_at_ns: i64,
    #[prost(string, tag = "4")]
    pub replica_id: String,
    #[prost(string, tag = "5")]
    pub summary_json: String,
}

/// Dead-letter envelope written to `TELEMETRY_DLQ_V1` (or edge DLQ) before
/// ending a permanently failed source delivery.
#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct DeadLetterEnvelope {
    #[prost(string, tag = "1")]
    pub source_stream: String,
    #[prost(string, tag = "2")]
    pub source_subject: String,
    #[prost(uint64, tag = "3")]
    pub source_sequence: u64,
    #[prost(string, tag = "4")]
    pub reason: String,
    #[prost(string, tag = "5")]
    pub error_detail: String,
    #[prost(int64, tag = "6")]
    pub failed_at_ns: i64,
    #[prost(message, repeated, tag = "7")]
    pub headers: Vec<HeaderEntry>,
    #[prost(bytes = "vec", tag = "8")]
    pub payload: Vec<u8>,
}
