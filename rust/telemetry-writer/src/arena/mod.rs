// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Zero-allocation steady-state scratch arena, stack formatters, and direct
//! StarRocks CSV / NDJSON / PostgreSQL binary COPY row sinks.

mod cnpg_field;
mod cnpg_plan;
mod formatters;
mod pg_array;
mod row_error;
mod simd_scan;
mod sink;
mod sink_fast;
#[cfg(test)]
mod tests;

use std::sync::Arc;

use snapshot_client::{
    FlowAppRulesSnapshot, NetworkTriesSnapshot, OuiTableSnapshot, SnapshotEntry, SnapshotSlot,
};
use thiserror::Error;
use zstd::zstd_safe::{self, DCtx, DParameter, InBuffer, OutBuffer, ResetDirective};

/// Per-worker lock-free cache for an immutable [`SnapshotSlot`] entry,
/// refreshed only when `(slot_id, active_version)` changes.
pub(crate) struct SnapshotCache<T> {
    slot_id: u64,
    version: u64,
    entry: Option<Arc<SnapshotEntry<T>>>,
}

impl<T> Default for SnapshotCache<T> {
    fn default() -> Self {
        Self {
            slot_id: 0,
            version: 0,
            entry: None,
        }
    }
}

impl<T> SnapshotCache<T> {
    #[inline]
    pub(crate) fn get(&mut self, slot: &SnapshotSlot<T>) -> Option<&SnapshotEntry<T>> {
        let ver = slot.active_version();
        if ver == 0 {
            return None;
        }
        let id = slot.slot_id();
        if self.slot_id != id || self.version != ver {
            self.entry = slot.load();
            self.slot_id = id;
            self.version = ver;
        }
        self.entry.as_deref()
    }
}

pub(crate) use formatters::{datetime_bytes, decimal_bytes, for_each_json_fragment};
pub use formatters::{
    write_bool, write_csv_field, write_datetime_micros, write_f64, write_i64,
    write_json_escaped_str, write_json_raw_single_line, write_u64, write_uuid_lower,
};
pub use row_error::{FieldFault, RejectedRow, RowError};
pub use sink::{RowSlice, SinkFormat, TableRowSink};

/// Default cap for zstd-decompressed payloads (16 MiB).
pub const DEFAULT_MAX_DECOMPRESSED_BYTES: usize = 16 * 1024 * 1024;

/// Maximum zstd window log accepted when decompressing untrusted payloads (16 MiB).
const MAX_ZSTD_WINDOW_LOG: u32 = 24;

/// StarRocks delimited CSV column separator (`\x1f`, ASCII Unit Separator).
pub const CSV_COLUMN_SEP: u8 = 0x1f;
/// StarRocks delimited CSV row delimiter (`\x1e`, ASCII Record Separator).
pub const CSV_ROW_DELIM: u8 = 0x1e;
/// StarRocks CSV NULL literal.
pub const CSV_NULL_LITERAL: &[u8] = b"\\N";

/// Errors produced by [`ScratchArena`] or [`TableRowSink`].
#[derive(Debug, Error)]
pub enum ArenaError {
    #[error("zstd payload exceeds maximum decompressed size ({limit} bytes)")]
    DecompressLimitExceeded { limit: usize },

    #[error("zstd decompression failed: {0}")]
    Zstd(String),

    #[error("invalid UTF-8 while encoding field")]
    InvalidUtf8,
}

/// Worker-local reusable scratch buffers and zstd decompression context.
///
/// Allocated once per worker thread at startup and cleared between messages
/// without freeing backing storage.
pub struct ScratchArena {
    pub decompress_buf: Vec<u8>,
    pub max_decompressed_bytes: usize,
    pub scratch_str: String,
    pub(crate) collector_fields: String,
    pub(crate) event_record: serviceradar_rule_index::RecordArena,
    pub(crate) metric_metadata: String,
    pub(crate) metric_series: Vec<Option<crate::transforms::metrics::Series>>,
    pub(crate) oui_cache: SnapshotCache<OuiTableSnapshot>,
    pub(crate) app_rules_cache: SnapshotCache<FlowAppRulesSnapshot>,
    pub(crate) network_tries_cache: SnapshotCache<NetworkTriesSnapshot>,
    pub scratch_bytes: Vec<u8>,
    pub(crate) event_endpoints: Vec<u8>,
    dctx: DCtx<'static>,
}

impl ScratchArena {
    /// Creates a new arena pre-allocated for steady-state processing.
    pub fn new(max_decompressed_bytes: usize) -> Self {
        let cap = max_decompressed_bytes.min(256 * 1024);
        let mut dctx = DCtx::create();
        let _ = dctx.set_parameter(DParameter::WindowLogMax(MAX_ZSTD_WINDOW_LOG));
        Self {
            decompress_buf: Vec::with_capacity(cap),
            max_decompressed_bytes,
            scratch_str: String::with_capacity(4096),
            collector_fields: String::new(),
            event_record: Default::default(),
            metric_metadata: String::with_capacity(1024),
            metric_series: (0..256).map(|_| None).collect(),
            oui_cache: SnapshotCache::default(),
            app_rules_cache: SnapshotCache::default(),
            network_tries_cache: SnapshotCache::default(),
            scratch_bytes: Vec::with_capacity(4096),
            event_endpoints: Vec::with_capacity(256),
            dctx,
        }
    }

    /// Creates an arena with [`DEFAULT_MAX_DECOMPRESSED_BYTES`].
    pub fn with_defaults() -> Self {
        Self::new(DEFAULT_MAX_DECOMPRESSED_BYTES)
    }

    /// Resets transient string/byte scratch buffers without releasing capacity.
    #[inline]
    pub fn reset_scratch(&mut self) {
        self.scratch_str.clear();
        self.scratch_bytes.clear();
        self.event_endpoints.clear();
    }

    /// Decompresses a single zstd frame into `self.decompress_buf`.
    ///
    /// Output of exactly `self.max_decompressed_bytes` is accepted (including
    /// frames whose checksum trails the last output byte); one byte more is
    /// rejected, and the buffer never grows past the limit.
    pub fn decompress_zstd(&mut self, compressed: &[u8]) -> Result<&[u8], ArenaError> {
        let max = self.max_decompressed_bytes;
        let limit_err = ArenaError::DecompressLimitExceeded { limit: max };
        if let Ok(Some(declared)) = zstd_safe::get_frame_content_size(compressed)
            && declared > max as u64
        {
            return Err(limit_err);
        }

        self.dctx
            .reset(ResetDirective::SessionOnly)
            .map_err(|code| ArenaError::Zstd(zstd_safe::get_error_name(code).to_owned()))?;
        self.decompress_buf.clear();

        let mut input = InBuffer::around(compressed);
        loop {
            let written = self.decompress_buf.len();
            let capacity = self.decompress_buf.capacity();
            if written == capacity && written < max {
                let extra = capacity.max(4096).min(max - written);
                self.decompress_buf.reserve_exact(extra);
            }
            let in_before = input.pos();
            let hint = {
                let mut output = OutBuffer::around_pos(&mut self.decompress_buf, written);
                self.dctx
                    .decompress_stream(&mut output, &mut input)
                    .map_err(|code| ArenaError::Zstd(zstd_safe::get_error_name(code).to_owned()))?
            };
            let produced = self.decompress_buf.len();
            if produced > max {
                return Err(limit_err);
            }
            if hint == 0 {
                break;
            }
            if produced == written && input.pos() == in_before {
                if produced >= max {
                    return Err(limit_err);
                }
                return Err(ArenaError::Zstd("truncated zstd frame".to_owned()));
            }
        }

        Ok(&self.decompress_buf)
    }
}
