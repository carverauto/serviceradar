// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! JetStream subject and durable naming helpers for the 128-block sharded scorer.

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serviceradar_telemetry_proto::partition::{BLOCK_COUNT, block_for_key};
use sha2::{Digest as _, Sha256};

/// Maximum raw key length encoded verbatim via URL-safe base64 before hashing.
/// Keeps NATS subjects comfortably bounded even for high-dimension series keys.
const MAX_INLINE_SAFE_KEY_LEN: usize = 96;

/// Maps `device_id` deterministically to block `0..128` using the frozen `v1`
/// partition hash shared with `gnmi-collector` and `telemetry-writer`.
#[inline]
pub fn block_for_device(device_id: &str) -> u16 {
    u16::from(block_for_key(device_id))
}

/// Pull consumer filter subject for one owned block on stream `metrics`.
pub fn gnmi_block_filter(block_id: u16) -> String {
    debug_assert!(block_id < u16::from(BLOCK_COUNT));
    format!("metrics.v1.b{block_id:03}.gnmi.>")
}

/// Durable consumer name for one owned block on stream `metrics`.
pub fn block_durable_name(consumer_base: &str, block_id: u16) -> String {
    debug_assert!(block_id < u16::from(BLOCK_COUNT));
    format!("{consumer_base}-gnmi-b{block_id:03}")
}

/// Encodes an arbitrary identifier into a single NATS-safe subject token
/// (no `.`, `*`, `>`, `/`, or whitespace).
pub fn safe_key(raw: &str) -> String {
    if raw.is_empty() {
        return "unknown".to_owned();
    }
    if raw.len() <= MAX_INLINE_SAFE_KEY_LEN {
        URL_SAFE_NO_PAD.encode(raw.as_bytes())
    } else {
        hex::encode(&Sha256::digest(raw.as_bytes())[..16])
    }
}

/// Output subject for prediction findings and rollups consumed by
/// `telemetry-writer`'s `edge_prediction.rs`.
pub fn prediction_subject(block_id: u16, key: &str) -> String {
    debug_assert!(block_id < u16::from(BLOCK_COUNT));
    format!(
        "signals.analytics.predictions.v1.b{block_id:03}.edge.{}",
        safe_key(key)
    )
}
