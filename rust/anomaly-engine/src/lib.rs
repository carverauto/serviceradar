// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Transport-neutral anomaly detection engine shared between the edge add-on
//! (`serviceradar-anomaly-addon`) and central JetStream anomaly scoring.
//!
//! This crate owns metric classification, series/seasonal identity keys,
//! cumulative-counter rate normalization, stateful rolling/seasonal/CUSUM
//! evaluation, checkpointing, and OCSF v1.7.0 Detection Finding payload
//! construction. It intentionally excludes gRPC, `addon-sdk`, `tonic`, and
//! `tokio`.

#![recursion_limit = "256"]

pub mod engine;
pub mod identity;
pub mod metrics_classify;
pub mod verdict;

#[cfg(test)]
mod tests;
