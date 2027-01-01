// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Subscription profiles, compiled metric mappings, OpenConfig presets,
//! timeouts, events, and SubscribeRequest builders.

use std::{
    collections::VecDeque,
    pin::Pin,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Result, ensure};
use bytes::{Bytes, BytesMut};
use jetstream_push::{ConfirmedAck, PublishTicket, Publisher};
use serde::{Deserialize, Serialize};
use tokio::time::Sleep;

use crate::{
    batch::{BatchBuilder, BatchConfig},
    client::SessionStats,
    gnmi,
    projection::{self, Leaf},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[repr(u8)]
pub enum MetricId {
    InterfaceInOctets = 0,
    InterfaceOutOctets = 1,
    InterfaceMtu = 2,
    InterfaceInErrors = 3,
    InterfaceOutErrors = 4,
    InterfaceInDiscards = 5,
    InterfaceOutDiscards = 6,
    InterfaceFcsErrors = 7,
    QosEcnMarked = 8,
    QosPfcRx = 9,
    QosPfcTx = 10,
    QosCnpRx = 11,
    QosCnpTx = 12,
    QosQueueDrops = 13,
    QosBufferWatermark = 14,
    TransceiverTxPower = 15,
    TransceiverRxPower = 16,
    TransceiverTemperature = 17,
    TransceiverVoltage = 18,
    TransceiverBiasCurrent = 19,
    TransceiverPreFecBer = 20,
    TransceiverPostFecUncorrectable = 21,
    TransceiverRxPowerThresholdHigh = 22,
    TransceiverRxPowerThresholdLow = 23,
    TransceiverTxPowerThresholdHigh = 24,
    TransceiverTxPowerThresholdLow = 25,
    TransceiverTempThresholdHigh = 26,
    CollectorActiveSessions = 27,
    CollectorPublishQueueDepth = 28,
    CollectorReconnects = 29,
    CollectorDroppedPoints = 30,
    CollectorGapEvents = 31,
    CollectorPubackLatencyNs = 32,
    TransceiverFormFactor = 33,
    TransceiverVendor = 34,
    TransceiverPartNumber = 35,
    TransceiverSerialNumber = 36,
    PlatformComponentType = 37,
    PlatformComponentPartNo = 38,
    PlatformComponentSerialNo = 39,
    PlatformComponentMfgName = 40,
    PlatformComponentDescription = 41,
    PlatformComponentParent = 42,
    PlatformComponentTemperature = 43,
    PlatformFanSpeed = 44,
    PlatformPowerSupplyInputVoltage = 45,
    PlatformPowerSupplyOutputPower = 46,
    PlatformCpuUtilization = 47,
    PlatformMemoryUsed = 48,
    PlatformMemoryAvailable = 49,
    RoutingBgpPrefixesReceived = 50,
    RoutingBgpPrefixesSent = 51,
    RoutingBgpUpdatesReceived = 52,
    RoutingBgpUpdatesSent = 53,
    RoutingIsisAdjacencyCount = 54,
    RoutingOspfNeighborCount = 55,
    RoutingBfdSessionUp = 56,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ValueTypeSpec {
    Uint64,
    Uint16,
    Double,
    NonNegDouble,
    Text,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RequiredAttr {
    Interface,
    ComponentOrInterface,
    Optional,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MetricDef {
    pub id: MetricId,
    pub name: &'static str,
    pub is_counter: bool,
    pub unit: &'static str,
    pub value_spec: ValueTypeSpec,
    pub required_attr: RequiredAttr,
}

impl MetricId {
    pub const COUNT: usize = 57;

    pub const ALL: [Self; Self::COUNT] = [
        Self::InterfaceInOctets,
        Self::InterfaceOutOctets,
        Self::InterfaceMtu,
        Self::InterfaceInErrors,
        Self::InterfaceOutErrors,
        Self::InterfaceInDiscards,
        Self::InterfaceOutDiscards,
        Self::InterfaceFcsErrors,
        Self::QosEcnMarked,
        Self::QosPfcRx,
        Self::QosPfcTx,
        Self::QosCnpRx,
        Self::QosCnpTx,
        Self::QosQueueDrops,
        Self::QosBufferWatermark,
        Self::TransceiverTxPower,
        Self::TransceiverRxPower,
        Self::TransceiverTemperature,
        Self::TransceiverVoltage,
        Self::TransceiverBiasCurrent,
        Self::TransceiverPreFecBer,
        Self::TransceiverPostFecUncorrectable,
        Self::TransceiverRxPowerThresholdHigh,
        Self::TransceiverRxPowerThresholdLow,
        Self::TransceiverTxPowerThresholdHigh,
        Self::TransceiverTxPowerThresholdLow,
        Self::TransceiverTempThresholdHigh,
        Self::CollectorActiveSessions,
        Self::CollectorPublishQueueDepth,
        Self::CollectorReconnects,
        Self::CollectorDroppedPoints,
        Self::CollectorGapEvents,
        Self::CollectorPubackLatencyNs,
        Self::TransceiverFormFactor,
        Self::TransceiverVendor,
        Self::TransceiverPartNumber,
        Self::TransceiverSerialNumber,
        Self::PlatformComponentType,
        Self::PlatformComponentPartNo,
        Self::PlatformComponentSerialNo,
        Self::PlatformComponentMfgName,
        Self::PlatformComponentDescription,
        Self::PlatformComponentParent,
        Self::PlatformComponentTemperature,
        Self::PlatformFanSpeed,
        Self::PlatformPowerSupplyInputVoltage,
        Self::PlatformPowerSupplyOutputPower,
        Self::PlatformCpuUtilization,
        Self::PlatformMemoryUsed,
        Self::PlatformMemoryAvailable,
        Self::RoutingBgpPrefixesReceived,
        Self::RoutingBgpPrefixesSent,
        Self::RoutingBgpUpdatesReceived,
        Self::RoutingBgpUpdatesSent,
        Self::RoutingIsisAdjacencyCount,
        Self::RoutingOspfNeighborCount,
        Self::RoutingBfdSessionUp,
    ];

    #[inline]
    pub const fn index(self) -> usize {
        self as usize
    }

    #[inline]
    pub const fn def(self) -> MetricDef {
        match self {
            Self::InterfaceInOctets => MetricDef {
                id: self,
                name: "gnmi.interface.in_octets",
                is_counter: true,
                unit: "By",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::InterfaceOutOctets => MetricDef {
                id: self,
                name: "gnmi.interface.out_octets",
                is_counter: true,
                unit: "By",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::InterfaceMtu => MetricDef {
                id: self,
                name: "gnmi.interface.mtu",
                is_counter: false,
                unit: "By",
                value_spec: ValueTypeSpec::Uint16,
                required_attr: RequiredAttr::Interface,
            },
            Self::InterfaceInErrors => MetricDef {
                id: self,
                name: "gnmi.interface.in_errors",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::InterfaceOutErrors => MetricDef {
                id: self,
                name: "gnmi.interface.out_errors",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::InterfaceInDiscards => MetricDef {
                id: self,
                name: "gnmi.interface.in_discards",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::InterfaceOutDiscards => MetricDef {
                id: self,
                name: "gnmi.interface.out_discards",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::InterfaceFcsErrors => MetricDef {
                id: self,
                name: "gnmi.interface.fcs_errors",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::QosEcnMarked => MetricDef {
                id: self,
                name: "gnmi.qos.ecn_marked",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::QosPfcRx => MetricDef {
                id: self,
                name: "gnmi.qos.pfc_rx",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::QosPfcTx => MetricDef {
                id: self,
                name: "gnmi.qos.pfc_tx",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::QosCnpRx => MetricDef {
                id: self,
                name: "gnmi.qos.cnp_rx",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::QosCnpTx => MetricDef {
                id: self,
                name: "gnmi.qos.cnp_tx",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::QosQueueDrops => MetricDef {
                id: self,
                name: "gnmi.qos.queue_drops",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::QosBufferWatermark => MetricDef {
                id: self,
                name: "gnmi.qos.buffer_watermark",
                is_counter: false,
                unit: "By",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Interface,
            },
            Self::TransceiverTxPower => MetricDef {
                id: self,
                name: "gnmi.transceiver.tx_power",
                is_counter: false,
                unit: "dBm",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverRxPower => MetricDef {
                id: self,
                name: "gnmi.transceiver.rx_power",
                is_counter: false,
                unit: "dBm",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverTemperature => MetricDef {
                id: self,
                name: "gnmi.transceiver.temperature",
                is_counter: false,
                unit: "Cel",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverVoltage => MetricDef {
                id: self,
                name: "gnmi.transceiver.voltage",
                is_counter: false,
                unit: "V",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverBiasCurrent => MetricDef {
                id: self,
                name: "gnmi.transceiver.bias_current",
                is_counter: false,
                unit: "mA",
                value_spec: ValueTypeSpec::NonNegDouble,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverPreFecBer => MetricDef {
                id: self,
                name: "gnmi.transceiver.pre_fec_ber",
                is_counter: false,
                unit: "1",
                value_spec: ValueTypeSpec::NonNegDouble,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverPostFecUncorrectable => MetricDef {
                id: self,
                name: "gnmi.transceiver.post_fec_uncorrectable",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverRxPowerThresholdHigh => MetricDef {
                id: self,
                name: "gnmi.transceiver.rx_power_threshold_high",
                is_counter: false,
                unit: "dBm",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverRxPowerThresholdLow => MetricDef {
                id: self,
                name: "gnmi.transceiver.rx_power_threshold_low",
                is_counter: false,
                unit: "dBm",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverTxPowerThresholdHigh => MetricDef {
                id: self,
                name: "gnmi.transceiver.tx_power_threshold_high",
                is_counter: false,
                unit: "dBm",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverTxPowerThresholdLow => MetricDef {
                id: self,
                name: "gnmi.transceiver.tx_power_threshold_low",
                is_counter: false,
                unit: "dBm",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverTempThresholdHigh => MetricDef {
                id: self,
                name: "gnmi.transceiver.temp_threshold_high",
                is_counter: false,
                unit: "Cel",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::CollectorActiveSessions => MetricDef {
                id: self,
                name: "gnmi.collector.active_sessions",
                is_counter: false,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::CollectorPublishQueueDepth => MetricDef {
                id: self,
                name: "gnmi.collector.publish_queue_depth",
                is_counter: false,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::CollectorReconnects => MetricDef {
                id: self,
                name: "gnmi.collector.reconnects",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::CollectorDroppedPoints => MetricDef {
                id: self,
                name: "gnmi.collector.dropped_points",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::CollectorGapEvents => MetricDef {
                id: self,
                name: "gnmi.collector.gap_events",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::CollectorPubackLatencyNs => MetricDef {
                id: self,
                name: "gnmi.collector.puback_latency_ns",
                is_counter: false,
                unit: "ns",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::TransceiverFormFactor => MetricDef {
                id: self,
                name: "gnmi.transceiver.form_factor",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverVendor => MetricDef {
                id: self,
                name: "gnmi.transceiver.vendor",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverPartNumber => MetricDef {
                id: self,
                name: "gnmi.transceiver.part_number",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::TransceiverSerialNumber => MetricDef {
                id: self,
                name: "gnmi.transceiver.serial_number",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformComponentType => MetricDef {
                id: self,
                name: "gnmi.platform.component.type",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformComponentPartNo => MetricDef {
                id: self,
                name: "gnmi.platform.component.part_no",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformComponentSerialNo => MetricDef {
                id: self,
                name: "gnmi.platform.component.serial_no",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformComponentMfgName => MetricDef {
                id: self,
                name: "gnmi.platform.component.mfg_name",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformComponentDescription => MetricDef {
                id: self,
                name: "gnmi.platform.component.description",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformComponentParent => MetricDef {
                id: self,
                name: "gnmi.platform.component.parent",
                is_counter: false,
                unit: "",
                value_spec: ValueTypeSpec::Text,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformComponentTemperature => MetricDef {
                id: self,
                name: "gnmi.platform.component.temperature",
                is_counter: false,
                unit: "Cel",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformFanSpeed => MetricDef {
                id: self,
                name: "gnmi.platform.fan.speed",
                is_counter: false,
                unit: "rpm",
                value_spec: ValueTypeSpec::NonNegDouble,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformPowerSupplyInputVoltage => MetricDef {
                id: self,
                name: "gnmi.platform.power_supply.input_voltage",
                is_counter: false,
                unit: "V",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformPowerSupplyOutputPower => MetricDef {
                id: self,
                name: "gnmi.platform.power_supply.output_power",
                is_counter: false,
                unit: "W",
                value_spec: ValueTypeSpec::Double,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformCpuUtilization => MetricDef {
                id: self,
                name: "gnmi.platform.cpu.utilization",
                is_counter: false,
                unit: "%",
                value_spec: ValueTypeSpec::NonNegDouble,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformMemoryUsed => MetricDef {
                id: self,
                name: "gnmi.platform.memory.used",
                is_counter: false,
                unit: "By",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::PlatformMemoryAvailable => MetricDef {
                id: self,
                name: "gnmi.platform.memory.available",
                is_counter: false,
                unit: "By",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::ComponentOrInterface,
            },
            Self::RoutingBgpPrefixesReceived => MetricDef {
                id: self,
                name: "gnmi.routing.bgp.prefixes_received",
                is_counter: false,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::RoutingBgpPrefixesSent => MetricDef {
                id: self,
                name: "gnmi.routing.bgp.prefixes_sent",
                is_counter: false,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::RoutingBgpUpdatesReceived => MetricDef {
                id: self,
                name: "gnmi.routing.bgp.updates_received",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::RoutingBgpUpdatesSent => MetricDef {
                id: self,
                name: "gnmi.routing.bgp.updates_sent",
                is_counter: true,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::RoutingIsisAdjacencyCount => MetricDef {
                id: self,
                name: "gnmi.routing.isis.adjacency_count",
                is_counter: false,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::RoutingOspfNeighborCount => MetricDef {
                id: self,
                name: "gnmi.routing.ospf.neighbor_count",
                is_counter: false,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
            Self::RoutingBfdSessionUp => MetricDef {
                id: self,
                name: "gnmi.routing.bfd.session_up",
                is_counter: false,
                unit: "1",
                value_spec: ValueTypeSpec::Uint64,
                required_attr: RequiredAttr::Optional,
            },
        }
    }

    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|id| id.def().name == name)
    }

    #[inline]
    pub const fn from_leaf(leaf: Leaf) -> Self {
        match leaf {
            Leaf::InOctets => Self::InterfaceInOctets,
            Leaf::OutOctets => Self::InterfaceOutOctets,
            Leaf::Mtu => Self::InterfaceMtu,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ProfilePreset {
    #[default]
    InOctetsOnly,
    StandardInterface,
    InterfaceExtended,
    #[serde(alias = "spectrum_x_roce")]
    AiFabricRocev2,
    OpticsDom,
    AiFabricFull,
    RoutingControlPlane,
    #[serde(other)]
    Custom,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum SubscriptionModeSpec {
    #[default]
    Sample,
    OnChange,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct SubscriptionSpec {
    pub path: String,
    #[serde(default)]
    pub origin: Option<String>,
    #[serde(default)]
    pub mode: SubscriptionModeSpec,
    #[serde(default)]
    pub sample_interval_ns: Option<u64>,
    #[serde(default)]
    pub heartbeat_interval_ns: Option<u64>,
    #[serde(default)]
    pub sample_interval_ms: Option<u64>,
    #[serde(default)]
    pub heartbeat_interval_ms: Option<u64>,
    #[serde(default)]
    pub suppress_redundant: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct MetricMappingSpec {
    pub gnmi_path_pattern: String,
    #[serde(default)]
    pub metric_name: Option<String>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub unit: Option<String>,
    #[serde(default)]
    pub signal: Option<String>,
    #[serde(default)]
    pub event_kind: Option<OnChangeEventKind>,
    #[serde(default)]
    pub origin: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OnChangeEventKind {
    InterfaceOperStatus,
    BgpSessionState,
    IsisAdjacencyState,
    OspfNeighborState,
    BfdSessionState,
    #[serde(alias = "wjh_hardware_drop")]
    HardwareDropWjh,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EventMappingSpec {
    pub path: String,
    pub kind: OnChangeEventKind,
    #[serde(default)]
    pub origin: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompiledKeyMatcher {
    pub elem_key: String,
    pub attr_name: &'static str,
    pub literal_value: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompiledSegment {
    pub name: String,
    pub keys: Vec<CompiledKeyMatcher>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompiledMapping {
    pub origin: Option<String>,
    pub segments: Vec<CompiledSegment>,
    pub metric: MetricId,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompiledEventMapping {
    pub origin: Option<String>,
    pub segments: Vec<CompiledSegment>,
    pub kind: OnChangeEventKind,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompiledSubscription {
    pub origin: String,
    pub segments: Vec<CompiledSegment>,
    pub mode: SubscriptionModeSpec,
    pub sample_interval_ns: u64,
    pub heartbeat_interval_ns: u64,
    pub suppress_redundant: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompiledProfile {
    pub subscriptions: Vec<CompiledSubscription>,
    pub mappings: Vec<CompiledMapping>,
    pub event_mappings: Vec<CompiledEventMapping>,
    pub active_mask: [bool; MetricId::COUNT],
    pub has_on_change: bool,
    pub has_heartbeat: bool,
    pub allow_deletes: bool,
    pub batch: BatchConfig,
    pub max_in_flight: usize,
    pub stream_window_bytes: u32,
    pub connection_window_bytes: u32,
}

impl CompiledProfile {
    pub fn from_preset(preset: ProfilePreset, default_interval: Duration) -> Result<Self> {
        Self::compile(
            Some(preset),
            &[],
            &[],
            &[],
            default_interval,
            BatchConfig::default(),
            1,
            256 * 1024,
            1024 * 1024,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn compile(
        preset: Option<ProfilePreset>,
        extra_subs: &[SubscriptionSpec],
        extra_mappings: &[MetricMappingSpec],
        extra_events: &[EventMappingSpec],
        default_interval: Duration,
        batch: BatchConfig,
        max_in_flight: usize,
        stream_window_bytes: u32,
        connection_window_bytes: u32,
    ) -> Result<Self> {
        ensure!(batch.max_points > 0, "zero max_points");
        ensure!(batch.max_bytes > 0, "zero max_bytes");
        ensure!(
            (1..=16).contains(&max_in_flight),
            "max_in_flight out of range"
        );

        let default_ns = u64::try_from(default_interval.as_nanos())?.max(1);
        let default_ms = (default_ns / 1_000_000).max(1);
        let mut raw_subs = Vec::new();
        let mut raw_maps = Vec::new();
        let mut raw_events = Vec::new();

        if let Some(p) = preset {
            extend_preset(p, default_ms, &mut raw_subs, &mut raw_maps, &mut raw_events);
        }
        raw_subs.extend(extra_subs.iter().cloned());
        raw_maps.extend(extra_mappings.iter().cloned());
        raw_events.extend(extra_events.iter().cloned());
        ensure!(
            !raw_subs.is_empty(),
            "profile requires at least one subscription"
        );

        let mut subscriptions = Vec::with_capacity(raw_subs.len());
        let mut has_on_change = false;
        let mut has_heartbeat = false;
        for sub in raw_subs {
            let (origin, segments) = parse_compiled_path(&sub.path, sub.origin.as_deref())?;
            let resolved_sample_ns = sub.sample_interval_ns.or_else(|| {
                sub.sample_interval_ms
                    .map(|ms| ms.saturating_mul(1_000_000))
            });
            let sample_interval_ns = match sub.mode {
                SubscriptionModeSpec::Sample => {
                    let ns = resolved_sample_ns.unwrap_or(default_ns);
                    ensure!(ns > 0, "SAMPLE subscription requires sample_interval > 0");
                    ns
                }
                SubscriptionModeSpec::OnChange => {
                    has_on_change = true;
                    0
                }
            };
            let heartbeat_interval_ns = sub
                .heartbeat_interval_ns
                .or_else(|| {
                    sub.heartbeat_interval_ms
                        .map(|ms| ms.saturating_mul(1_000_000))
                })
                .unwrap_or(0);
            if heartbeat_interval_ns > 0 {
                has_heartbeat = true;
            }
            subscriptions.push(CompiledSubscription {
                origin: origin.unwrap_or_else(|| "openconfig".to_owned()),
                segments,
                mode: sub.mode,
                sample_interval_ns,
                heartbeat_interval_ns,
                suppress_redundant: sub.suppress_redundant,
            });
        }

        let mut active_mask = [false; MetricId::COUNT];
        let mut mappings = Vec::with_capacity(raw_maps.len());
        let mut event_mappings = Vec::with_capacity(raw_events.len());
        for m in raw_maps {
            if m.signal.as_deref() == Some("ocsf_event")
                || (m.event_kind.is_some() && m.metric_name.is_none())
            {
                let kind = m.event_kind.ok_or_else(|| {
                    anyhow::anyhow!(
                        "ocsf_event mapping '{}' missing event_kind",
                        m.gnmi_path_pattern
                    )
                })?;
                let (origin, segments) =
                    parse_compiled_path(&m.gnmi_path_pattern, m.origin.as_deref())?;
                event_mappings.push(CompiledEventMapping {
                    origin,
                    segments,
                    kind,
                });
                continue;
            }
            let metric_name = m.metric_name.as_deref().ok_or_else(|| {
                anyhow::anyhow!(
                    "metric mapping '{}' missing metric_name",
                    m.gnmi_path_pattern
                )
            })?;
            let metric = MetricId::from_name(metric_name).ok_or_else(|| {
                anyhow::anyhow!("unsupported gNMI metric mapping '{metric_name}'")
            })?;
            let (origin, segments) =
                parse_compiled_path(&m.gnmi_path_pattern, m.origin.as_deref())?;
            active_mask[metric.index()] = true;
            mappings.push(CompiledMapping {
                origin,
                segments,
                metric,
            });
        }

        for ev in raw_events {
            let (origin, segments) = parse_compiled_path(&ev.path, ev.origin.as_deref())?;
            event_mappings.push(CompiledEventMapping {
                origin,
                segments,
                kind: ev.kind,
            });
        }

        Ok(Self {
            subscriptions,
            mappings,
            event_mappings,
            active_mask,
            has_on_change,
            has_heartbeat,
            allow_deletes: preset.is_some_and(|p| {
                !matches!(
                    p,
                    ProfilePreset::InOctetsOnly | ProfilePreset::StandardInterface
                )
            }) || !extra_mappings.is_empty()
                || !extra_events.is_empty(),
            batch,
            max_in_flight,
            stream_window_bytes,
            connection_window_bytes,
        })
    }

    pub fn build_subscribe_request(&self) -> gnmi::SubscribeRequest {
        self.build_subscribe_request_with_encoding(gnmi::Encoding::Proto)
    }

    pub fn build_subscribe_request_with_encoding(
        &self,
        encoding: gnmi::Encoding,
    ) -> gnmi::SubscribeRequest {
        let subscription = self
            .subscriptions
            .iter()
            .map(|sub| {
                let elem = sub
                    .segments
                    .iter()
                    .map(|seg| {
                        let mut key = std::collections::HashMap::new();
                        for k in &seg.keys {
                            key.insert(
                                k.elem_key.clone(),
                                k.literal_value.clone().unwrap_or_else(|| "*".to_owned()),
                            );
                        }
                        gnmi::PathElem {
                            name: seg.name.clone(),
                            key,
                        }
                    })
                    .collect();
                let mode = match sub.mode {
                    SubscriptionModeSpec::Sample => gnmi::SubscriptionMode::Sample as i32,
                    SubscriptionModeSpec::OnChange => gnmi::SubscriptionMode::OnChange as i32,
                };
                gnmi::Subscription {
                    path: Some(gnmi::Path {
                        origin: sub.origin.clone(),
                        elem,
                        ..Default::default()
                    }),
                    mode,
                    sample_interval: sub.sample_interval_ns,
                    suppress_redundant: sub.suppress_redundant,
                    heartbeat_interval: sub.heartbeat_interval_ns,
                }
            })
            .collect();
        gnmi::SubscribeRequest {
            request: Some(gnmi::subscribe_request::Request::Subscribe(
                gnmi::SubscriptionList {
                    subscription,
                    encoding: encoding as i32,
                    mode: gnmi::subscription_list::Mode::Stream as i32,
                    ..Default::default()
                },
            )),
            ..Default::default()
        }
    }

    pub fn validate_capabilities(&self, caps: &gnmi::CapabilityResponse) -> Result<()> {
        self.negotiate_capabilities(caps).map(|_| ())
    }

    pub fn negotiate_capabilities(
        &self,
        caps: &gnmi::CapabilityResponse,
    ) -> Result<gnmi::Encoding> {
        let Some(encoding) = select_supported_encoding(caps) else {
            anyhow::bail!("target lacks supported gNMI encoding (PROTO, JSON_IETF, or JSON)");
        };
        let mut need_interfaces = false;
        let mut need_qos = false;
        let mut need_transceiver = false;
        let mut need_wjh = false;
        for sub in &self.subscriptions {
            if !sub.origin.is_empty() && sub.origin != "openconfig" {
                continue;
            }
            match sub.segments.first().map(|s| s.name.as_str()) {
                Some("interfaces") => need_interfaces = true,
                Some("qos") => need_qos = true,
                Some("components") => need_transceiver = true,
                Some("system")
                    if sub
                        .segments
                        .get(1)
                        .is_some_and(|s| s.name.as_str() == "wjh") =>
                {
                    need_wjh = true;
                }
                _ => {}
            }
        }
        let has_interfaces = caps
            .supported_models
            .iter()
            .any(|m| model_matches_interfaces(&m.name));
        let has_qos = caps
            .supported_models
            .iter()
            .any(|m| model_matches_qos(&m.name));
        let has_transceiver = caps
            .supported_models
            .iter()
            .any(|m| model_matches_transceiver(&m.name));
        let has_wjh = caps
            .supported_models
            .iter()
            .any(|m| model_matches_wjh(&m.name));

        ensure!(
            !need_interfaces || has_interfaces,
            "target lacks required openconfig-interfaces model"
        );
        ensure!(
            !need_qos || has_qos,
            "target lacks required openconfig-qos model"
        );
        ensure!(
            !need_transceiver || has_transceiver,
            "target lacks required openconfig-platform-transceiver model"
        );
        ensure!(
            !need_wjh || has_wjh,
            "target lacks required what-just-happened model"
        );
        Ok(encoding)
    }
}

pub(crate) fn select_supported_encoding(caps: &gnmi::CapabilityResponse) -> Option<gnmi::Encoding> {
    if caps
        .supported_encodings
        .contains(&(gnmi::Encoding::Proto as i32))
    {
        Some(gnmi::Encoding::Proto)
    } else if caps
        .supported_encodings
        .contains(&(gnmi::Encoding::JsonIetf as i32))
    {
        Some(gnmi::Encoding::JsonIetf)
    } else if caps
        .supported_encodings
        .contains(&(gnmi::Encoding::Json as i32))
    {
        Some(gnmi::Encoding::Json)
    } else {
        None
    }
}

#[inline]
pub(crate) fn model_matches_interfaces(name: &str) -> bool {
    name.rsplit(':')
        .next()
        .unwrap_or(name)
        .eq_ignore_ascii_case("openconfig-interfaces")
}

#[inline]
pub(crate) fn model_matches_qos(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower == "openconfig-qos" || lower.contains("openconfig-qos")
}

#[inline]
pub(crate) fn model_matches_transceiver(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower == "openconfig-platform-transceiver" || lower.contains("platform-transceiver")
}

#[inline]
pub(crate) fn model_matches_wjh(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.contains("what-just-happened") || lower.contains("wjh")
}

pub(crate) fn map_attr_name(elem_name: &str, key_name: &str) -> &'static str {
    match (elem_name, key_name) {
        ("interface", "name" | "interface-id" | "id") => "interface",
        ("component", "name") => "component",
        ("channel", "index") => "channel",
        ("threshold", "severity") => "severity",
        ("queue", "name") => "queue",
        ("pfc-priority", "dot1p") => "priority",
        ("neighbor", "neighbor-address") => "neighbor",
        ("neighbor", "router-id") => "router_id",
        ("adjacency", "system-id") => "system_id",
        ("area", "identifier") => "area",
        ("level", "level-number") => "level",
        ("afi-safi", "afi-safi-name") => "afi_safi",
        ("peer", "local-discriminator") => "local_discriminator",
        ("peer", "remote-discriminator") => "remote_discriminator",
        ("peer", "remote-address") => "remote_address",
        ("network-instance", "name") => "network_instance",
        ("protocol", "identifier") => "protocol_identifier",
        ("protocol", "name") => "protocol_name",
        ("event", "id") => "event_id",
        (_, "interface") => "interface",
        (_, "component") => "component",
        (_, "queue") => "queue",
        (_, "channel") => "channel",
        (_, "severity") => "severity",
        (_, "priority" | "dot1p") => "priority",
        (_, "traffic-class" | "traffic_class") => "traffic_class",
        _ => "key",
    }
}

pub fn parse_compiled_path(
    raw: &str,
    explicit_origin: Option<&str>,
) -> Result<(Option<String>, Vec<CompiledSegment>)> {
    let (origin, path_part) = if let Some((orig, rest)) = raw.split_once(":/") {
        (Some(orig.to_owned()), rest)
    } else {
        (explicit_origin.map(str::to_owned), raw)
    };
    let trimmed = path_part.trim().trim_start_matches('/');
    ensure!(!trimmed.is_empty(), "empty gNMI path");

    let mut segments = Vec::new();
    let bytes = trimmed.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let seg_start = i;
        while i < bytes.len() && bytes[i] != b'/' && bytes[i] != b'[' {
            i += 1;
        }
        let name = trimmed[seg_start..i].trim();
        ensure!(!name.is_empty(), "empty path element name in '{raw}'");
        let mut keys = Vec::new();
        while i < bytes.len() && bytes[i] == b'[' {
            i += 1;
            let key_start = i;
            let mut bracket_depth = 1usize;
            while i < bytes.len() && bracket_depth > 0 {
                if bytes[i] == b'[' {
                    bracket_depth += 1;
                } else if bytes[i] == b']' {
                    bracket_depth -= 1;
                    if bracket_depth == 0 {
                        break;
                    }
                }
                i += 1;
            }
            ensure!(bracket_depth == 0, "unclosed '[' in '{raw}'");
            let kv = &trimmed[key_start..i];
            i += 1; // skip ']'
            let (k, v) = kv
                .split_once('=')
                .ok_or_else(|| anyhow::anyhow!("expected key=val in '{raw}'"))?;
            let k = k.trim();
            let v = v.trim();
            ensure!(
                !k.is_empty() && !v.is_empty(),
                "empty key or value in '{raw}'"
            );
            let attr_name = map_attr_name(name, k);
            keys.push(CompiledKeyMatcher {
                elem_key: k.to_owned(),
                attr_name,
                literal_value: (v != "*").then(|| v.to_owned()),
            });
        }
        segments.push(CompiledSegment {
            name: name.to_owned(),
            keys,
        });
        if i < bytes.len() {
            ensure!(bytes[i] == b'/', "expected '/' after key in '{raw}'");
            i += 1;
        }
    }
    ensure!(
        segments.len() <= projection::MAX_PATH_ELEMS,
        "path exceeds max depth {}",
        projection::MAX_PATH_ELEMS
    );
    Ok((origin, segments))
}

fn extend_preset(
    preset: ProfilePreset,
    interval_ms: u64,
    subs: &mut Vec<SubscriptionSpec>,
    maps: &mut Vec<MetricMappingSpec>,
    events: &mut Vec<EventMappingSpec>,
) {
    let add_sample = |path: &str,
                      metric: &str,
                      subs: &mut Vec<SubscriptionSpec>,
                      maps: &mut Vec<MetricMappingSpec>| {
        subs.push(SubscriptionSpec {
            path: path.to_owned(),
            origin: Some("openconfig".to_owned()),
            mode: SubscriptionModeSpec::Sample,
            sample_interval_ns: Some(interval_ms.saturating_mul(1_000_000)),
            heartbeat_interval_ns: None,
            sample_interval_ms: Some(interval_ms),
            heartbeat_interval_ms: None,
            suppress_redundant: false,
        });
        maps.push(MetricMappingSpec {
            gnmi_path_pattern: path.to_owned(),
            metric_name: Some(metric.to_owned()),
            kind: None,
            unit: None,
            signal: Some("metric".to_owned()),
            event_kind: None,
            origin: None,
        });
    };

    match preset {
        ProfilePreset::InOctetsOnly => {
            add_sample(
                "/interfaces/interface[name=*]/state/counters/in-octets",
                "gnmi.interface.in_octets",
                subs,
                maps,
            );
        }
        ProfilePreset::StandardInterface => {
            add_sample(
                "/interfaces/interface[name=*]/state/counters/in-octets",
                "gnmi.interface.in_octets",
                subs,
                maps,
            );
            add_sample(
                "/interfaces/interface[name=*]/state/counters/out-octets",
                "gnmi.interface.out_octets",
                subs,
                maps,
            );
            add_sample(
                "/interfaces/interface[name=*]/state/mtu",
                "gnmi.interface.mtu",
                subs,
                maps,
            );
        }
        ProfilePreset::InterfaceExtended => {
            extend_preset(
                ProfilePreset::StandardInterface,
                interval_ms,
                subs,
                maps,
                events,
            );
            for (leaf, metric) in [
                ("in-errors", "gnmi.interface.in_errors"),
                ("out-errors", "gnmi.interface.out_errors"),
                ("in-discards", "gnmi.interface.in_discards"),
                ("out-discards", "gnmi.interface.out_discards"),
                ("in-fcs-errors", "gnmi.interface.fcs_errors"),
            ] {
                add_sample(
                    &format!("/interfaces/interface[name=*]/state/counters/{leaf}"),
                    metric,
                    subs,
                    maps,
                );
            }
            let oper_path = "/interfaces/interface[name=*]/state/oper-status";
            subs.push(SubscriptionSpec {
                path: oper_path.to_owned(),
                origin: Some("openconfig".to_owned()),
                mode: SubscriptionModeSpec::OnChange,
                ..Default::default()
            });
            events.push(EventMappingSpec {
                path: oper_path.to_owned(),
                kind: OnChangeEventKind::InterfaceOperStatus,
                origin: None,
            });
        }
        ProfilePreset::AiFabricRocev2 => {
            extend_preset(
                ProfilePreset::InterfaceExtended,
                interval_ms,
                subs,
                maps,
                events,
            );
            for (path, metric) in [
                (
                    "/qos/interfaces/interface[interface-id=*]/output/queues/queue[name=*]/state/ecn-marked-pkts",
                    "gnmi.qos.ecn_marked",
                ),
                (
                    "/qos/interfaces/interface[interface-id=*]/pfc/pfc-priorities/pfc-priority[dot1p=*]/state/pause-frames-rx",
                    "gnmi.qos.pfc_rx",
                ),
                (
                    "/qos/interfaces/interface[interface-id=*]/pfc/pfc-priorities/pfc-priority[dot1p=*]/state/pause-frames-tx",
                    "gnmi.qos.pfc_tx",
                ),
                (
                    "/qos/interfaces/interface[interface-id=*]/roce/state/cnp-rx-pkts",
                    "gnmi.qos.cnp_rx",
                ),
                (
                    "/qos/interfaces/interface[interface-id=*]/roce/state/cnp-tx-pkts",
                    "gnmi.qos.cnp_tx",
                ),
                (
                    "/qos/interfaces/interface[interface-id=*]/output/queues/queue[name=*]/state/dropped-pkts",
                    "gnmi.qos.queue_drops",
                ),
                (
                    "/qos/interfaces/interface[interface-id=*]/output/queues/queue[name=*]/state/buffer-watermark",
                    "gnmi.qos.buffer_watermark",
                ),
            ] {
                add_sample(path, metric, subs, maps);
            }
            for (path, kind) in [
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/session-state",
                    OnChangeEventKind::BgpSessionState,
                ),
                (
                    "/system/wjh/events/event[id=*]/state/drop-reason",
                    OnChangeEventKind::HardwareDropWjh,
                ),
            ] {
                subs.push(SubscriptionSpec {
                    path: path.to_owned(),
                    origin: Some("openconfig".to_owned()),
                    mode: SubscriptionModeSpec::OnChange,
                    suppress_redundant: true,
                    ..Default::default()
                });
                events.push(EventMappingSpec {
                    path: path.to_owned(),
                    kind,
                    origin: None,
                });
            }
        }
        ProfilePreset::OpticsDom => {
            for (path, metric) in [
                (
                    "/components/component[name=*]/transceiver/physical-channels/channel[index=*]/state/output-power/instant",
                    "gnmi.transceiver.tx_power",
                ),
                (
                    "/components/component[name=*]/transceiver/physical-channels/channel[index=*]/state/input-power/instant",
                    "gnmi.transceiver.rx_power",
                ),
                (
                    "/components/component[name=*]/state/temperature/instant",
                    "gnmi.transceiver.temperature",
                ),
                (
                    "/components/component[name=*]/transceiver/state/supply-voltage/instant",
                    "gnmi.transceiver.voltage",
                ),
                (
                    "/components/component[name=*]/transceiver/physical-channels/channel[index=*]/state/laser-bias-current/instant",
                    "gnmi.transceiver.bias_current",
                ),
                (
                    "/components/component[name=*]/transceiver/state/pre-fec-ber/instant",
                    "gnmi.transceiver.pre_fec_ber",
                ),
                (
                    "/components/component[name=*]/transceiver/state/post-fec-uncorrectable-blocks",
                    "gnmi.transceiver.post_fec_uncorrectable",
                ),
                (
                    "/components/component[name=*]/transceiver/thresholds/threshold[severity=*]/state/input-power-upper",
                    "gnmi.transceiver.rx_power_threshold_high",
                ),
                (
                    "/components/component[name=*]/transceiver/thresholds/threshold[severity=*]/state/input-power-lower",
                    "gnmi.transceiver.rx_power_threshold_low",
                ),
                (
                    "/components/component[name=*]/transceiver/thresholds/threshold[severity=*]/state/output-power-upper",
                    "gnmi.transceiver.tx_power_threshold_high",
                ),
                (
                    "/components/component[name=*]/transceiver/thresholds/threshold[severity=*]/state/output-power-lower",
                    "gnmi.transceiver.tx_power_threshold_low",
                ),
                (
                    "/components/component[name=*]/transceiver/thresholds/threshold[severity=*]/state/module-temperature-upper",
                    "gnmi.transceiver.temp_threshold_high",
                ),
                (
                    "/components/component[name=*]/transceiver/state/form-factor",
                    "gnmi.transceiver.form_factor",
                ),
                (
                    "/components/component[name=*]/transceiver/state/vendor",
                    "gnmi.transceiver.vendor",
                ),
                (
                    "/components/component[name=*]/transceiver/state/vendor-part",
                    "gnmi.transceiver.part_number",
                ),
                (
                    "/components/component[name=*]/transceiver/state/serial-no",
                    "gnmi.transceiver.serial_number",
                ),
                (
                    "/components/component[name=*]/state/type",
                    "gnmi.platform.component.type",
                ),
                (
                    "/components/component[name=*]/state/part-no",
                    "gnmi.platform.component.part_no",
                ),
                (
                    "/components/component[name=*]/state/serial-no",
                    "gnmi.platform.component.serial_no",
                ),
                (
                    "/components/component[name=*]/state/mfg-name",
                    "gnmi.platform.component.mfg_name",
                ),
                (
                    "/components/component[name=*]/state/description",
                    "gnmi.platform.component.description",
                ),
                (
                    "/components/component[name=*]/state/parent",
                    "gnmi.platform.component.parent",
                ),
                (
                    "/components/component[name=*]/fan/state/speed",
                    "gnmi.platform.fan.speed",
                ),
                (
                    "/components/component[name=*]/power-supply/state/input-voltage",
                    "gnmi.platform.power_supply.input_voltage",
                ),
                (
                    "/components/component[name=*]/power-supply/state/output-power",
                    "gnmi.platform.power_supply.output_power",
                ),
                (
                    "/components/component[name=*]/cpu/utilization/state/instant",
                    "gnmi.platform.cpu.utilization",
                ),
                (
                    "/components/component[name=*]/state/memory/utilized",
                    "gnmi.platform.memory.used",
                ),
                (
                    "/components/component[name=*]/state/memory/available",
                    "gnmi.platform.memory.available",
                ),
            ] {
                add_sample(path, metric, subs, maps);
            }
        }
        ProfilePreset::AiFabricFull => {
            extend_preset(
                ProfilePreset::AiFabricRocev2,
                interval_ms,
                subs,
                maps,
                events,
            );
            extend_preset(ProfilePreset::OpticsDom, interval_ms, subs, maps, events);
        }
        ProfilePreset::RoutingControlPlane => {
            for (path, metric) in [
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/received",
                    "gnmi.routing.bgp.prefixes_received",
                ),
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/sent",
                    "gnmi.routing.bgp.prefixes_sent",
                ),
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/received/UPDATE",
                    "gnmi.routing.bgp.updates_received",
                ),
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/sent/UPDATE",
                    "gnmi.routing.bgp.updates_sent",
                ),
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/isis/interfaces/interface[interface-id=*]/levels/level[level-number=*]/adjacencies/adjacency[system-id=*]/state/count",
                    "gnmi.routing.isis.adjacency_count",
                ),
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv2/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/count",
                    "gnmi.routing.ospf.neighbor_count",
                ),
                (
                    "/bfd/interfaces/interface[id=*]/peers/peer[local-discriminator=*]/state/session-up",
                    "gnmi.routing.bfd.session_up",
                ),
            ] {
                add_sample(path, metric, subs, maps);
            }
            for (path, kind) in [
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/session-state",
                    OnChangeEventKind::BgpSessionState,
                ),
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/isis/interfaces/interface[interface-id=*]/levels/level[level-number=*]/adjacencies/adjacency[system-id=*]/state/adjacency-state",
                    OnChangeEventKind::IsisAdjacencyState,
                ),
                (
                    "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv2/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/adjacency-state",
                    OnChangeEventKind::OspfNeighborState,
                ),
                (
                    "/bfd/interfaces/interface[id=*]/peers/peer[local-discriminator=*]/state/session-state",
                    OnChangeEventKind::BfdSessionState,
                ),
            ] {
                subs.push(SubscriptionSpec {
                    path: path.to_owned(),
                    origin: Some("openconfig".to_owned()),
                    mode: SubscriptionModeSpec::OnChange,
                    suppress_redundant: true,
                    ..Default::default()
                });
                events.push(EventMappingSpec {
                    path: path.to_owned(),
                    kind,
                    origin: None,
                });
            }
        }
        ProfilePreset::Custom => {}
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CapabilitiesModel {
    pub name: String,
    pub organization: String,
    pub version: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CapabilitiesReport {
    pub endpoint: String,
    pub supported: bool,
    pub has_proto: bool,
    pub openconfig_interfaces_supported: bool,
    pub openconfig_qos: bool,
    pub openconfig_platform_transceiver: bool,
    pub wjh_supported: bool,
    pub supported_encodings: Vec<String>,
    pub supported_models: Vec<CapabilitiesModel>,
    pub gnmi_version: String,
    pub latency_ms: u64,
    pub error_code: Option<String>,
    pub error_detail: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeafSelection {
    InOctetsOnly,
    StandardInterface,
}

impl LeafSelection {
    #[inline]
    pub(crate) fn active_mask(self) -> [bool; 3] {
        match self {
            Self::InOctetsOnly => [true, false, false],
            Self::StandardInterface => [true, true, true],
        }
    }

    #[inline]
    pub(crate) fn allows(self, leaf: Leaf) -> bool {
        match self {
            Self::InOctetsOnly => leaf == Leaf::InOctets,
            Self::StandardInterface => true,
        }
    }

    #[inline]
    pub fn as_preset(self) -> ProfilePreset {
        match self {
            Self::InOctetsOnly => ProfilePreset::InOctetsOnly,
            Self::StandardInterface => ProfilePreset::StandardInterface,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Profile {
    pub leaves: LeafSelection,
    pub batch: BatchConfig,
    pub max_in_flight: usize,
    pub stream_window_bytes: u32,
    pub connection_window_bytes: u32,
}

impl Profile {
    pub fn in_octets_only() -> Self {
        Self::default()
    }

    pub fn standard_interface() -> Self {
        Self {
            leaves: LeafSelection::StandardInterface,
            ..Self::default()
        }
    }
}

impl Default for Profile {
    fn default() -> Self {
        Self {
            leaves: LeafSelection::InOctetsOnly,
            batch: BatchConfig::default(),
            max_in_flight: 1,
            stream_window_bytes: 256 * 1024,
            connection_window_bytes: 1024 * 1024,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SessionConfig {
    pub profile: Profile,
    pub connect_timeout: Duration,
    pub setup_timeout: Duration,
}

impl Default for SessionConfig {
    fn default() -> Self {
        Self {
            profile: Profile::default(),
            connect_timeout: Duration::from_secs(5),
            setup_timeout: Duration::from_secs(10),
        }
    }
}

/// Compact inline string avoiding heap allocation for short event values and attributes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SmallStr {
    Inline { len: u8, buf: [u8; 64] },
    Heap(Box<str>),
}

impl SmallStr {
    pub const fn empty() -> Self {
        Self::Inline {
            len: 0,
            buf: [0u8; 64],
        }
    }

    #[inline]
    pub fn from_text(s: &str) -> Self {
        let bytes = s.as_bytes();
        if bytes.len() <= 64 {
            let mut buf = [0u8; 64];
            buf[..bytes.len()].copy_from_slice(bytes);
            Self::Inline {
                len: bytes.len() as u8,
                buf,
            }
        } else {
            Self::Heap(s.into())
        }
    }

    #[inline]
    pub fn from_u64(v: u64) -> Self {
        let mut tmp = [0u8; 20];
        let digits = crate::batch_wire::format_u64(v, &mut tmp);
        let mut buf = [0u8; 64];
        buf[..digits.len()].copy_from_slice(digits);
        Self::Inline {
            len: digits.len() as u8,
            buf,
        }
    }

    #[inline]
    pub fn from_bool(b: bool) -> Self {
        if b {
            Self::from_text("true")
        } else {
            Self::from_text("false")
        }
    }

    #[inline]
    pub fn as_str(&self) -> &str {
        match self {
            Self::Inline { len, buf } => {
                std::str::from_utf8(&buf[..usize::from(*len)]).expect("valid UTF-8 SmallStr")
            }
            Self::Heap(s) => s.as_ref(),
        }
    }
}

impl std::ops::Deref for SmallStr {
    type Target = str;

    #[inline]
    fn deref(&self) -> &str {
        self.as_str()
    }
}

#[allow(clippy::large_enum_variant)]
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    Synchronized,
    Stored {
        sequence: u64,
        points: usize,
    },
    Gap {
        dropped_points: usize,
        reason: &'static str,
    },
    NotificationEvent {
        kind: OnChangeEventKind,
        timestamp_ns: u64,
        value: SmallStr,
        attrs: [(&'static str, SmallStr); projection::MAX_POINT_ATTRS],
        attr_len: u8,
    },
}

fn sub_path(leaf_name: &str) -> gnmi::Path {
    let mut names = vec!["interfaces", "interface", "state"];
    if leaf_name != "mtu" {
        names.push("counters");
    }
    names.push(leaf_name);
    let mut elem: Vec<_> = names
        .into_iter()
        .map(|name| gnmi::PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    elem[1].key.insert("name".into(), "*".into());
    gnmi::Path {
        origin: "openconfig".into(),
        elem,
        ..Default::default()
    }
}

pub(crate) fn build_request(interval_ns: u64, leaves: LeafSelection) -> gnmi::SubscribeRequest {
    let paths: &[&str] = match leaves {
        LeafSelection::InOctetsOnly => &["in-octets"],
        LeafSelection::StandardInterface => &["in-octets", "out-octets", "mtu"],
    };
    let subscription = paths
        .iter()
        .map(|leaf| gnmi::Subscription {
            path: Some(sub_path(leaf)),
            mode: gnmi::SubscriptionMode::Sample as i32,
            sample_interval: interval_ns,
            ..Default::default()
        })
        .collect();
    let list = gnmi::SubscriptionList {
        subscription,
        encoding: gnmi::Encoding::Proto as i32,
        mode: gnmi::subscription_list::Mode::Stream as i32,
        ..Default::default()
    };
    gnmi::SubscribeRequest {
        request: Some(gnmi::subscribe_request::Request::Subscribe(list)),
        ..Default::default()
    }
}

/// Allocate a `BytesMut` pre-promoted to `KIND_ARC` so `freeze()` -> `try_into_mut()`
/// cycles stay unique in place without allocating or freeing `Box<Shared>`.
#[inline]
pub fn alloc_promoted_buf(cap: usize) -> BytesMut {
    let mut b = BytesMut::with_capacity(cap);
    let p = b.split_off(0);
    drop(b);
    p
}

pub(crate) fn init_buf_pool(buf_cap: usize, max_in_flight: usize) -> Vec<BytesMut> {
    let pool_len = max_in_flight + 2;
    let mut pool = Vec::with_capacity(pool_len);
    for _ in 0..pool_len {
        pool.push(alloc_promoted_buf(buf_cap));
    }
    pool
}

#[inline]
pub(crate) fn sync_sleep(
    sleep: Pin<&mut Sleep>,
    armed_at: &mut Option<Instant>,
    next: Option<Instant>,
) {
    match next {
        Some(dl) if *armed_at != Some(dl) => {
            sleep.reset(dl.into());
            *armed_at = Some(dl);
        }
        None => *armed_at = None,
        _ => {}
    }
}

#[inline]
pub(crate) fn unix_nanos() -> Result<u64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)?
        .as_nanos()
        .try_into()?)
}

pub(crate) struct PendingBatch {
    pub(crate) ticket: Option<PublishTicket>,
    pub(crate) confirmed: Option<ConfirmedAck>,
    pub(crate) points: usize,
    pub(crate) body: Bytes,
    pub(crate) msg_id: [u8; 32],
    pub(crate) msg_id_len: u8,
    pub(crate) enqueued_at: Instant,
    pub(crate) first_enqueued_at: Instant,
    pub(crate) attempts: u8,
}

pub(crate) struct FailGuard<'a> {
    pub(crate) pending: &'a mut VecDeque<PendingBatch>,
    pub(crate) completed_events: &'a mut VecDeque<Event>,
    pub(crate) builder: &'a mut BatchBuilder,
    pub(crate) stats: &'a mut SessionStats,
    pub(crate) buf_pool: &'a mut Vec<BytesMut>,
    pub(crate) buf_cap: usize,
    pub(crate) publisher: &'a Publisher,
    pub(crate) generation: &'a mut u64,
    pub(crate) armed: bool,
}

impl Drop for FailGuard<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let mut unconfirmed = self.builder.len();
        self.builder.clear();
        self.completed_events.clear();
        while let Some(item) = self.pending.pop_front() {
            if item.confirmed.is_none() {
                unconfirmed = unconfirmed.saturating_add(item.points);
            }
            if let Some(ticket) = item.ticket {
                self.publisher.cancel(ticket);
            }
            recycle_buffer(self.buf_pool, item.body, self.buf_cap);
        }
        if unconfirmed > 0 {
            self.stats.dropped_points =
                self.stats.dropped_points.saturating_add(unconfirmed as u64);
            self.stats.gap_events = self.stats.gap_events.saturating_add(1);
        }
        self.stats.synchronized = false;
        *self.generation = self.generation.wrapping_add(1);
    }
}

#[inline]
pub(crate) fn recycle_buffer(pool: &mut Vec<BytesMut>, body: Bytes, cap: usize) {
    let mut buf = body
        .try_into_mut()
        .unwrap_or_else(|_| alloc_promoted_buf(cap));
    buf.clear();
    if pool.len() < pool.capacity() {
        pool.push(buf);
    }
}

pub(crate) fn count_samples(frame: &[u8]) -> usize {
    let mut n = 0usize;
    let _ = projection::visit(frame, &mut |_| {
        n += 1;
        Ok(())
    });
    n
}

pub(crate) fn count_updates_in_frame(frame: &[u8]) -> usize {
    let mut n = 0usize;
    let mut fields = crate::wire::Fields(frame);
    while let Ok(Some((tag, field))) = fields.next() {
        if tag == 1
            && let Ok(notif) = field.bytes()
        {
            let mut nf = crate::wire::Fields(notif);
            while let Ok(Some((ntag, _))) = nf.next() {
                if ntag == 4 {
                    n += 1;
                }
            }
        }
    }
    n
}
