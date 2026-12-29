// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Rust gNMI client, collector daemon, and native metrics projection.

#![forbid(unsafe_code)]

pub mod gnmi_ext {
    tonic::include_proto!("gnmi_ext");
}
pub mod gnmi {
    tonic::include_proto!("gnmi");
}
pub mod grpctunnel {
    tonic::include_proto!("grpctunnel");
}

pub mod batch;
mod batch_wire;
pub mod client;
pub mod config;
pub mod credentials;
pub mod desired;
pub mod dialout;
mod grpc_frame;
pub mod leases;
pub mod ocsf;
pub mod projection;
pub mod runtime;
mod wire;

pub use client::{Subscription, build_capabilities_report, probe_capabilities};
pub use config::{
    CapabilitiesModel, CapabilitiesReport, CompiledProfile, Event, EventMappingSpec, LeafSelection,
    MetricId, MetricMappingSpec, OnChangeEventKind, Profile, ProfilePreset, SessionConfig,
    SubscriptionModeSpec, SubscriptionSpec,
};
pub use grpc_frame::GrpcAuthMetadata;
