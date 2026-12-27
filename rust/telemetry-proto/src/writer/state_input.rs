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

use prost::Oneof;
use serde::{Deserialize, Serialize};

use super::*;

/// Typed decoded state input payload matching `StateInput.payload`.
#[derive(Clone, PartialEq, Oneof, Serialize, Deserialize)]
pub enum Payload {
    #[prost(message, tag = "10")]
    ServiceCatalogObservation(ServiceCatalogObservation),
    #[prost(message, tag = "11")]
    PromotionAlertRequest(PromotionAlertRequest),
    #[prost(message, tag = "12")]
    DeviceSnmpFact(DeviceSnmpFact),
    #[prost(message, tag = "13")]
    InterfaceHostObservation(InterfaceHostObservation),
    #[prost(message, tag = "14")]
    TraceSummaryRefreshRequest(TraceSummaryRefreshRequest),
    #[prost(message, tag = "15")]
    NetflowInterfaceCacheEntry(NetflowInterfaceCacheEntry),
    #[prost(message, tag = "16")]
    BgpRoutingObservation(BgpRoutingObservation),
    #[prost(message, tag = "17")]
    MtrPathObservation(MtrPathObservation),
    #[prost(message, tag = "18")]
    AdhocScanResult(AdhocScanResult),
    #[prost(message, tag = "19")]
    ExposureDeliveryInput(ExposureDeliveryInput),
    #[prost(message, tag = "20")]
    TrivyReportInput(TrivyReportInput),
    #[prost(message, tag = "21")]
    K8sNodeSnapshotInput(K8sNodeSnapshotInput),
    #[prost(message, tag = "22")]
    K8sPublicEndpointsInput(K8sPublicEndpointsInput),
    #[prost(message, tag = "23")]
    BmpRouterStateInput(BmpRouterStateInput),
    #[prost(message, tag = "24")]
    BmpPeerSessionInput(BmpPeerSessionInput),
    #[prost(message, tag = "25")]
    AnalyticsPredictionInput(AnalyticsPredictionInput),
    #[prost(message, tag = "26")]
    AnalyticsInventoryInput(AnalyticsInventoryInput),
    #[prost(message, tag = "27")]
    EdgeRecordLedgerInput(EdgeRecordLedgerInput),
}

impl Payload {
    /// Returns the corresponding [`StateFamily`] variant.
    pub fn family(&self) -> StateFamily {
        match self {
            Self::ServiceCatalogObservation(_) => StateFamily::ServiceCatalog,
            Self::PromotionAlertRequest(_) => StateFamily::PromotionAlert,
            Self::DeviceSnmpFact(_) => StateFamily::DeviceSnmpFact,
            Self::InterfaceHostObservation(_) => StateFamily::InterfaceHostObservation,
            Self::TraceSummaryRefreshRequest(_) => StateFamily::TraceSummaryRefresh,
            Self::NetflowInterfaceCacheEntry(_) => StateFamily::NetflowInterfaceCache,
            Self::BgpRoutingObservation(_) => StateFamily::BgpRoutingObservation,
            Self::MtrPathObservation(_) => StateFamily::MtrPathObservation,
            Self::AdhocScanResult(_) => StateFamily::AdhocScanResult,
            Self::ExposureDeliveryInput(_) => StateFamily::ExposureDelivery,
            Self::TrivyReportInput(_) => StateFamily::TrivyReport,
            Self::K8sNodeSnapshotInput(_) => StateFamily::K8sNodeSnapshot,
            Self::K8sPublicEndpointsInput(_) => StateFamily::K8sPublicEndpoints,
            Self::BmpRouterStateInput(_) => StateFamily::BmpRouterState,
            Self::BmpPeerSessionInput(_) => StateFamily::BmpPeerSession,
            Self::AnalyticsPredictionInput(_) => StateFamily::AnalyticsPrediction,
            Self::AnalyticsInventoryInput(_) => StateFamily::AnalyticsInventory,
            Self::EdgeRecordLedgerInput(_) => StateFamily::EdgeRecordLedger,
        }
    }
}
