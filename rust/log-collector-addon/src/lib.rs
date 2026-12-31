// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! ServiceRadar unified log collector native agent add-on.
//!
//! Runs co-located with `serviceradar-agent` as a go-plugin sidecar, receiving
//! configuration and health probes over `addon.v1.AddonService` while driving
//! [`serviceradar_log_collector::run_with_shutdown`] for syslog (Flowgger) and
//! OTEL collection with optional Zen ruleset following.

pub mod addon;
pub mod config;

pub use addon::LogCollectorAddon;
