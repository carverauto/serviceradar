// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! ServiceRadar gNMI streaming telemetry collector native agent add-on.
//!
//! Runs co-located with `serviceradar-agent` as a go-plugin sidecar, receiving
//! configuration and health probes over `addon.v1.AddonService` while driving
//! [`serviceradar_gnmi_collector::runtime::CollectorDaemon`] for edge gNMI
//! collection, dial-out ingestion, and fenced NATS lease ownership.

pub mod addon;
pub mod config;

pub use addon::GnmiCollectorAddon;
