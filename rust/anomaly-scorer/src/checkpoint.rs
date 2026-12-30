// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Atomic per-block detector checkpoint persistence with staleness bounds.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serviceradar_anomaly_engine::engine::{DetectorEngine, EngineCheckpoint};
use tracing::{debug, warn};

/// Returns the checkpoint file path for `block_id` under `dir`.
pub fn block_checkpoint_path(dir: &Path, block_id: u16) -> PathBuf {
    dir.join(format!("block-{block_id:03}.json"))
}

/// Atomically writes a block checkpoint using write-temp-then-rename so a crash
/// mid-write never leaves a torn file.
pub fn save_block_checkpoint(
    dir: &Path,
    block_id: u16,
    engine: &DetectorEngine,
) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    let target = block_checkpoint_path(dir, block_id);
    let tmp = dir.join(format!("block-{block_id:03}.json.tmp"));
    let checkpoint = engine.export_checkpoint();
    let payload = serde_json::to_vec(&checkpoint).map_err(std::io::Error::other)?;
    std::fs::write(&tmp, &payload)?;
    std::fs::rename(&tmp, &target)?;
    debug!(
        block_id,
        series = checkpoint.series.len(),
        counters = checkpoint.counters.len(),
        path = %target.display(),
        "saved anomaly scorer block checkpoint"
    );
    Ok(())
}

/// Loads a per-block checkpoint if present and valid, reseeding only series and
/// counters within `max_age_ns` of `now_unix_nano`. Returns the count of series
/// restored (`0` if missing, corrupt, or expired).
pub fn load_block_checkpoint(
    dir: &Path,
    block_id: u16,
    engine: &mut DetectorEngine,
    now_unix_nano: u64,
    max_age_ns: u64,
) -> usize {
    let target = block_checkpoint_path(dir, block_id);
    let data = match std::fs::read(&target) {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return 0,
        Err(err) => {
            warn!(block_id, path = %target.display(), error = %err, "failed to read block checkpoint");
            return 0;
        }
    };
    let checkpoint: EngineCheckpoint = match serde_json::from_slice(&data) {
        Ok(cp) => cp,
        Err(err) => {
            warn!(block_id, path = %target.display(), error = %err, "ignoring corrupt block checkpoint");
            return 0;
        }
    };
    let restored = engine.restore_checkpoint(checkpoint, now_unix_nano, max_age_ns);
    debug!(
        block_id,
        restored,
        path = %target.display(),
        "loaded anomaly scorer block checkpoint"
    );
    restored
}

/// Wall-clock timestamp in Unix nanoseconds.
pub fn now_unix_nano() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0)
}
