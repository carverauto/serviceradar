// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! ServiceRadar SNMP trap receiver native agent add-on.
//!
//! Runs co-located with `serviceradar-agent` as a go-plugin sidecar, receiving
//! configuration and health probes over `addon.v1.AddonService` while driving
//! [`serviceradar_trapd::run_with_shutdown`] for UDP trap ingestion, disk
//! spooling, JetStream publishing, optional MIB hot-reload, and optional mTLS
//! gRPC status endpoints.

pub mod addon;
pub mod config;

pub use addon::TrapdAddon;
