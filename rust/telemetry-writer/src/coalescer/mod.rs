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

//! Pure sans-I/O coalescing, multi-table/candidate/state-input ack gating,
//! batch bisection on `DataRejected`, and bounded O(1) `SeenSet` dedup.
//!
//! Design reference: `openspec/changes/add-rust-telemetry-writer/design.md`
//! (D2, D5, D13).

mod bisection;
#[cfg(test)]
mod tests;

use std::collections::{HashMap, HashSet, VecDeque};
use std::time::{Duration, Instant};

use bytes::Bytes;
use jetstream_pull::{AckHandle, DlqPubAckProof};
use serviceradar_cnpg_copy::{PG_BINARY_COPY_HEADER, PG_BINARY_COPY_TRAILER};
use serviceradar_telemetry_proto::DatasetFlushSettings;

use crate::arena::SinkFormat;
use crate::tables::TableId;

pub use bisection::{BisectionPlan, BisectionRange, SeenSet};

/// Default bounded capacity for per-worker [`SeenSet`] deduplication.
pub const DEFAULT_SEEN_SET_CAPACITY: usize = 65_536;

// ---------------------------------------------------------------------------
// Multi-table / candidate / state-input acknowledgement tracker
// ---------------------------------------------------------------------------

/// Per-message acknowledgement readiness state.
pub struct MessageState {
    pub handle: AckHandle,
    pub pending_table_loads: u32,
    pub pending_candidate_acks: u32,
    pub pending_state_acks: u32,
    pub dead_lettered: bool,
    pub sealed: bool,
}

impl MessageState {
    /// Returns `true` when all table loads, candidate PubAcks, and state-input
    /// PubAcks derived from this message have completed.
    #[inline]
    pub fn is_ack_ready(&self) -> bool {
        self.sealed
            && !self.dead_lettered
            && self.pending_table_loads == 0
            && self.pending_candidate_acks == 0
            && self.pending_state_acks == 0
    }
}

/// Tracks in-flight source messages by dense `msg_idx` (`u32`).
///
/// A message becomes ack-ready strictly when ALL three pending counters
/// (`pending_table_loads`, `pending_candidate_acks`, `pending_state_acks`)
/// reach zero AND [`seal`](Self::seal) has been called after transform fan-out
/// finishes (preventing premature acks during partial registration).
pub struct MessageBatchTracker {
    next_id: u32,
    entries: HashMap<u32, MessageState>,
    ack_ready: VecDeque<AckHandle>,
}

impl Default for MessageBatchTracker {
    fn default() -> Self {
        Self::new()
    }
}

impl MessageBatchTracker {
    pub fn new() -> Self {
        Self {
            next_id: 1,
            entries: HashMap::new(),
            ack_ready: VecDeque::new(),
        }
    }

    /// Registers a pulled source message and returns its `msg_idx`, skipping
    /// ids still held by in-flight messages after the `u32` counter wraps.
    pub fn register(&mut self, handle: AckHandle) -> u32 {
        let mut id = self.next_id;
        while self.entries.contains_key(&id) {
            id = id.wrapping_add(1).max(1);
        }
        self.next_id = id.wrapping_add(1).max(1);
        self.entries.insert(
            id,
            MessageState {
                handle,
                pending_table_loads: 0,
                pending_candidate_acks: 0,
                pending_state_acks: 0,
                dead_lettered: false,
                sealed: false,
            },
        );
        id
    }

    /// Adds `count` pending table load units to `msg_idx`.
    pub fn add_table_loads(&mut self, msg_idx: u32, count: u32) {
        if let Some(entry) = self.entries.get_mut(&msg_idx) {
            entry.pending_table_loads = entry.pending_table_loads.saturating_add(count);
        }
    }

    /// Adds `count` pending candidate PubAck units to `msg_idx`.
    pub fn add_candidate_acks(&mut self, msg_idx: u32, count: u32) {
        if let Some(entry) = self.entries.get_mut(&msg_idx) {
            entry.pending_candidate_acks = entry.pending_candidate_acks.saturating_add(count);
        }
    }

    /// Adds `count` pending state-input PubAck units to `msg_idx`.
    pub fn add_state_acks(&mut self, msg_idx: u32, count: u32) {
        if let Some(entry) = self.entries.get_mut(&msg_idx) {
            entry.pending_state_acks = entry.pending_state_acks.saturating_add(count);
        }
    }

    /// Marks transform fan-out complete for `msg_idx`. If no pending work
    /// remains (e.g. an ack-unstored record), it becomes ack-ready immediately.
    pub fn seal(&mut self, msg_idx: u32) {
        if let Some(entry) = self.entries.get_mut(&msg_idx) {
            entry.sealed = true;
        }
        self.maybe_complete(msg_idx);
    }

    /// Marks one table load complete for `msg_idx`.
    pub fn complete_table_load(&mut self, msg_idx: u32) {
        if let Some(entry) = self.entries.get_mut(&msg_idx) {
            entry.pending_table_loads = entry.pending_table_loads.saturating_sub(1);
        }
        self.maybe_complete(msg_idx);
    }

    /// Marks one candidate PubAck complete for `msg_idx`.
    pub fn complete_candidate_ack(&mut self, msg_idx: u32) {
        if let Some(entry) = self.entries.get_mut(&msg_idx) {
            entry.pending_candidate_acks = entry.pending_candidate_acks.saturating_sub(1);
        }
        self.maybe_complete(msg_idx);
    }

    /// Marks one state-input PubAck complete for `msg_idx`.
    pub fn complete_state_ack(&mut self, msg_idx: u32) {
        if let Some(entry) = self.entries.get_mut(&msg_idx) {
            entry.pending_state_acks = entry.pending_state_acks.saturating_sub(1);
        }
        self.maybe_complete(msg_idx);
    }

    /// Marks a message as being dead-lettered so it can never become ack-ready,
    /// and returns its still-held handle for building the DLQ record.
    ///
    /// The handle stays tracked (and is returned by
    /// [`drain_all_held`](Self::drain_all_held)) until
    /// [`take_after_dlq`](Self::take_after_dlq) is given the DLQ publish proof,
    /// so a failed DLQ publish loses nothing.
    pub fn mark_dead_lettered(&mut self, msg_idx: u32) -> Option<&AckHandle> {
        let entry = self.entries.get_mut(&msg_idx)?;
        entry.dead_lettered = true;
        Some(&entry.handle)
    }

    /// Removes and returns a dead-lettered message's handle once its DLQ copy
    /// is confirmed by `proof`. Returns `None` for an unknown message or one
    /// not marked via [`mark_dead_lettered`](Self::mark_dead_lettered).
    pub fn take_after_dlq(&mut self, msg_idx: u32, _proof: &DlqPubAckProof) -> Option<AckHandle> {
        if !self.entries.get(&msg_idx)?.dead_lettered {
            return None;
        }
        self.entries.remove(&msg_idx).map(|s| s.handle)
    }

    /// Pops the next ack-ready source message handle.
    pub fn pop_ack_ready(&mut self) -> Option<AckHandle> {
        self.ack_ready.pop_front()
    }

    /// Drains every remaining held handle (used during graceful SIGTERM `-NAK` handoff).
    pub fn drain_all_held(&mut self) -> Vec<AckHandle> {
        let mut out: Vec<AckHandle> = self.ack_ready.drain(..).collect();
        out.extend(self.entries.drain().map(|(_, s)| s.handle));
        out
    }

    /// Number of tracked messages still waiting on loads/publishes.
    pub fn pending_count(&self) -> usize {
        self.entries.len()
    }

    /// Number of handles ready to be `+ACK`ed.
    pub fn ready_count(&self) -> usize {
        self.ack_ready.len()
    }

    /// Inspects the state of a tracked message (useful for unit tests and diagnostics).
    pub fn get(&self, msg_idx: u32) -> Option<&MessageState> {
        self.entries.get(&msg_idx)
    }

    fn maybe_complete(&mut self, msg_idx: u32) {
        let ready = self
            .entries
            .get(&msg_idx)
            .is_some_and(MessageState::is_ack_ready);
        if ready && let Some(state) = self.entries.remove(&msg_idx) {
            self.ack_ready.push_back(state.handle);
        }
    }
}

// ---------------------------------------------------------------------------
// Per-table coalescer preserving per-message byte slices for bisection
// ---------------------------------------------------------------------------

/// Preserved encoded rows contributed by a single source message to a table load.
#[derive(Debug, Clone)]
pub struct MessageContribution {
    pub msg_idx: u32,
    pub row_count: usize,
    pub bytes: Bytes,
}

/// Immutable batch produced by [`TableCoalescer::take_batch`].
///
/// Keeps per-message contributions separate so a `DataRejected` response can be
/// bisected via [`BisectionPlan`] without re-decoding or re-encoding any row.
#[derive(Debug, Clone)]
pub struct TableBuffer {
    pub table: TableId,
    pub format: SinkFormat,
    pub contributions: Vec<MessageContribution>,
    pub row_count: usize,
    pub byte_len: usize,
    pub first_enqueued_at: Instant,
}

impl TableBuffer {
    /// Materializes the contiguous wire body for all contributions in order.
    pub fn materialize(&self) -> Vec<u8> {
        self.materialize_range(BisectionRange {
            start: 0,
            end: self.contributions.len(),
        })
    }

    /// Materializes a slice range `[range.start..range.end]` of contributions.
    ///
    /// For [`SinkFormat::CnpgBinaryCopy`] the tuples are wrapped in exactly one
    /// `PGCOPY` header and `0xFFFF` trailer, forming a complete binary COPY body.
    pub fn materialize_range(&self, range: BisectionRange) -> Vec<u8> {
        let slice = &self.contributions[range.start..range.end];
        let total: usize = slice.iter().map(|c| c.bytes.len()).sum();
        let framed = self.format == SinkFormat::CnpgBinaryCopy;
        let framing = if framed {
            PG_BINARY_COPY_HEADER.len() + PG_BINARY_COPY_TRAILER.len()
        } else {
            0
        };
        let mut out = Vec::with_capacity(total + framing);
        if framed {
            out.extend_from_slice(&PG_BINARY_COPY_HEADER);
        }
        for c in slice {
            out.extend_from_slice(&c.bytes);
        }
        if framed {
            out.extend_from_slice(&PG_BINARY_COPY_TRAILER);
        }
        out
    }

    /// Returns the distinct `msg_idx` values in `range`, in first-seen order.
    pub fn message_ids_in(&self, range: BisectionRange) -> Vec<u32> {
        let mut seen = HashSet::new();
        self.contributions[range.start..range.end]
            .iter()
            .map(|c| c.msg_idx)
            .filter(|id| seen.insert(*id))
            .collect()
    }
}

/// Per-table sans-I/O coalescer that signals when to flush based on row count,
/// byte size, or age against [`DatasetFlushSettings`].
pub struct TableCoalescer {
    table: TableId,
    format: SinkFormat,
    contributions: Vec<MessageContribution>,
    row_count: usize,
    byte_len: usize,
    first_enqueued_at: Option<Instant>,
}

impl TableCoalescer {
    /// Creates a coalescer for StarRocks CSV loads; use
    /// [`with_format`](Self::with_format) for any other sink format.
    pub fn new(table: TableId) -> Self {
        Self::with_format(table, SinkFormat::StarRocksCsv)
    }

    /// Creates a coalescer whose batches are framed for `format`.
    pub fn with_format(table: TableId, format: SinkFormat) -> Self {
        Self {
            table,
            format,
            contributions: Vec::new(),
            row_count: 0,
            byte_len: 0,
            first_enqueued_at: None,
        }
    }

    #[inline]
    pub fn table(&self) -> TableId {
        self.table
    }

    #[inline]
    pub fn format(&self) -> SinkFormat {
        self.format
    }

    #[inline]
    pub fn row_count(&self) -> usize {
        self.row_count
    }

    #[inline]
    pub fn byte_len(&self) -> usize {
        self.byte_len
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.contributions.is_empty()
    }

    /// Appends one source message's pre-encoded rows for this table.
    pub fn push(&mut self, msg_idx: u32, row_count: usize, bytes: Bytes, now: Instant) {
        if bytes.is_empty() || row_count == 0 {
            return;
        }
        if self.first_enqueued_at.is_none() {
            self.first_enqueued_at = Some(now);
        }
        self.row_count += row_count;
        self.byte_len += bytes.len();
        self.contributions.push(MessageContribution {
            msg_idx,
            row_count,
            bytes,
        });
    }

    /// Returns `true` when any flush threshold (rows, bytes, or max age) is met.
    pub fn should_flush(&self, now: Instant, settings: &DatasetFlushSettings) -> bool {
        let Some(first) = self.first_enqueued_at else {
            return false;
        };
        if settings.max_rows > 0 && self.row_count >= settings.max_rows as usize {
            return true;
        }
        if settings.max_bytes > 0 && self.byte_len >= settings.max_bytes as usize {
            return true;
        }
        if settings.max_age_ms > 0 {
            let max_age = Duration::from_millis(settings.max_age_ms);
            if now.saturating_duration_since(first) >= max_age {
                return true;
            }
        }
        false
    }

    /// Takes the accumulated batch and resets the coalescer for reuse.
    pub fn take_batch(&mut self) -> Option<TableBuffer> {
        let first_enqueued_at = self.first_enqueued_at.take()?;
        let contributions = std::mem::take(&mut self.contributions);
        let row_count = self.row_count;
        let byte_len = self.byte_len;
        self.row_count = 0;
        self.byte_len = 0;
        Some(TableBuffer {
            table: self.table,
            format: self.format,
            contributions,
            row_count,
            byte_len,
            first_enqueued_at,
        })
    }
}
