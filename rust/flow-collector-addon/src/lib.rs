// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! ServiceRadar flow collector native agent add-on.
//!
//! Runs co-located with `serviceradar-agent` as a go-plugin sidecar, receiving
//! configuration and health probes over `addon.v1.AddonService` while driving
//! [`serviceradar_flow_collector::run_with_shutdown_and_drain`] for NetFlow,
//! sFlow, and IPFIX ingestion into JetStream.

pub mod addon;
pub mod config;

pub use addon::FlowCollectorAddon;
