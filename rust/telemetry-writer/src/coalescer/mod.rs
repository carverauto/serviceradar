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
mod buffer;
#[cfg(test)]
mod tests;

use std::collections::{HashMap, VecDeque};

use jetstream_pull::{AckHandle, DlqPubAckProof};

pub use bisection::{BisectionPlan, BisectionRange, SeenSet};
pub use buffer::{
    BatchSummary, DEFAULT_COALESCER_BYTES, DEFAULT_COALESCER_CONTRIBUTIONS,
    MAX_AVAILABILITY_SUMMARY_UIDS, MAX_EVENT_SUMMARY_ROWS, MessageContribution, MtrSummaryEntry,
    TableBuffer, TableCoalescer, handoff_sinks_to_coalescers,
};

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

    pub(crate) fn retire_after_nak(&mut self, msg_idx: u32) {
        self.entries.remove(&msg_idx);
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
