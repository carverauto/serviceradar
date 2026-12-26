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

//! Contiguous zero-copy-handoff per-table coalescing buffers and per-batch
//! `NotifyRelay` summary metadata.

use std::collections::HashSet;
use std::time::{Duration, Instant};

use bytes::{Bytes, BytesMut};
use serde_json::{Map, Value};
use serviceradar_cnpg_copy::{PG_BINARY_COPY_HEADER, PG_BINARY_COPY_TRAILER};
use serviceradar_telemetry_proto::DatasetFlushSettings;

use super::bisection::BisectionRange;
use crate::arena::{SinkFormat, TableRowSink};
use crate::tables::{DatasetId, TableId};

/// Default pre-allocated byte capacity per table coalescer.
pub const DEFAULT_COALESCER_BYTES: usize = 64 * 1024;
/// Default pre-allocated contribution-slot capacity per table coalescer.
pub const DEFAULT_COALESCER_CONTRIBUTIONS: usize = 256;
/// Maximum distinct device UIDs carried in one availability flush notification.
pub const MAX_AVAILABILITY_SUMMARY_UIDS: usize = 512;
/// Maximum event rows carried in one events flush notification.
pub const MAX_EVENT_SUMMARY_ROWS: usize = 16;

/// One MTR trace's `NotifyRelay` metadata tagged with its source `msg_idx`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MtrSummaryEntry {
    pub msg_idx: u32,
    pub command_id: Option<String>,
    pub target: Option<String>,
    pub agent_id: Option<String>,
}

/// Bounded per-batch summary metadata serialized into `FlushNotification.summary_json`.
///
/// Unused tables stay on [`BatchSummary::None`] with zero allocation.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum BatchSummary {
    #[default]
    None,
    Mtr {
        entries: Vec<MtrSummaryEntry>,
    },
    Availability {
        device_uids: Vec<(u32, String)>,
    },
    Events {
        event_count: u64,
        rows: Vec<(u32, Value)>,
    },
}

impl BatchSummary {
    /// Serializes summary metadata after commit, omitting contributions from
    /// any message excluded by `healthy_ids` (e.g. isolated poison rows).
    pub fn to_json(&self, stored_rows: u64, healthy_ids: Option<&HashSet<u32>>) -> String {
        let allowed = |id: u32| healthy_ids.is_none_or(|set| set.contains(&id));
        match self {
            Self::None => String::new(),
            Self::Mtr { entries } => {
                let Some(entry) = entries.iter().rev().find(|e| allowed(e.msg_idx)) else {
                    return String::new();
                };
                let mut map = Map::new();
                if let Some(v) = &entry.command_id {
                    map.insert("command_id".to_owned(), Value::String(v.clone()));
                }
                if let Some(v) = &entry.target {
                    map.insert("target".to_owned(), Value::String(v.clone()));
                }
                if let Some(v) = &entry.agent_id {
                    map.insert("agent_id".to_owned(), Value::String(v.clone()));
                }
                Value::Object(map).to_string()
            }
            Self::Availability { device_uids } => {
                let mut seen = HashSet::new();
                let uids: Vec<Value> = device_uids
                    .iter()
                    .filter(|(id, uid)| allowed(*id) && seen.insert(uid.as_str()))
                    .map(|(_, uid)| Value::String(uid.clone()))
                    .collect();
                if uids.is_empty() {
                    return String::new();
                }
                let mut map = Map::new();
                map.insert("device_uids".to_owned(), Value::Array(uids));
                Value::Object(map).to_string()
            }
            Self::Events { event_count, rows } => {
                let filtered: Vec<Value> = rows
                    .iter()
                    .filter(|(id, _)| allowed(*id))
                    .map(|(_, v)| v.clone())
                    .collect();
                let mut map = Map::new();
                map.insert(
                    "event_count".to_owned(),
                    Value::from(stored_rows.max(*event_count)),
                );
                if !filtered.is_empty() {
                    map.insert("rows".to_owned(), Value::Array(filtered));
                }
                Value::Object(map).to_string()
            }
        }
    }
}

/// Byte span inside [`TableBuffer::data`] contributed by one source message.
///
/// `Copy` and allocation-free: bisection isolates poisoned messages without
/// per-message `Bytes` or `Vec` heap allocations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MessageContribution {
    pub dataset: DatasetId,
    pub msg_idx: u32,
    pub row_count: usize,
    pub start: usize,
    pub end: usize,
}

/// Immutable batch produced by [`TableCoalescer::take_batch`].
///
/// Keeps per-message spans separate so a `DataRejected` response can be
/// bisected via [`super::BisectionPlan`] without re-decoding or re-encoding any row.
#[derive(Debug, Clone)]
pub struct TableBuffer {
    pub table: TableId,
    pub format: SinkFormat,
    pub data: Bytes,
    pub contributions: Vec<MessageContribution>,
    pub row_count: usize,
    pub byte_len: usize,
    pub first_enqueued_at: Instant,
    pub summary: BatchSummary,
}

impl TableBuffer {
    /// Materializes the contiguous wire body for all contributions in order.
    pub fn materialize(&self) -> Vec<u8> {
        self.materialize_range(BisectionRange {
            start: 0,
            end: self.contributions.len(),
        })
    }

    /// Returns the wire body for `[range.start..range.end]` as `Bytes`.
    ///
    /// Full batches (including CNPG binary `COPY`) and CSV/NDJSON sub-ranges
    /// are O(1) zero-copy `Bytes` clones/slices. Only CNPG sub-ranges copy to
    /// attach a fresh `PGCOPY` header and `0xFFFF` trailer.
    pub fn materialize_range_bytes(&self, range: BisectionRange) -> Bytes {
        if range.start == 0 && range.end == self.contributions.len() {
            return self.data.clone();
        }
        let slice = &self.contributions[range.start..range.end];
        if slice.is_empty() {
            return Bytes::new();
        }
        let start = slice[0].start;
        let end = slice[slice.len() - 1].end;
        if self.format != SinkFormat::CnpgBinaryCopy {
            return self.data.slice(start..end);
        }
        let framing = PG_BINARY_COPY_HEADER.len() + PG_BINARY_COPY_TRAILER.len();
        let mut out = Vec::with_capacity((end - start) + framing);
        out.extend_from_slice(&PG_BINARY_COPY_HEADER);
        out.extend_from_slice(&self.data[start..end]);
        out.extend_from_slice(&PG_BINARY_COPY_TRAILER);
        Bytes::from(out)
    }

    /// Materializes a slice range `[range.start..range.end]` into a `Vec<u8>`.
    ///
    /// For [`SinkFormat::CnpgBinaryCopy`] the tuples are wrapped in exactly one
    /// `PGCOPY` header and `0xFFFF` trailer.
    pub fn materialize_range(&self, range: BisectionRange) -> Vec<u8> {
        self.materialize_range_bytes(range).to_vec()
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

/// Per-table sans-I/O coalescer that appends encoded sink rows directly into a
/// pre-allocated contiguous buffer and signals when to flush against
/// [`DatasetFlushSettings`].
pub struct TableCoalescer {
    table: TableId,
    format: SinkFormat,
    data: BytesMut,
    contributions: Vec<MessageContribution>,
    byte_capacity: usize,
    contribution_capacity: usize,
    row_count: usize,
    byte_len: usize,
    first_enqueued_at: Option<Instant>,
    summary: BatchSummary,
}

impl TableCoalescer {
    /// Creates a coalescer for StarRocks CSV loads; use
    /// [`with_format`](Self::with_format) for any other sink format.
    pub fn new(table: TableId) -> Self {
        Self::with_format(table, SinkFormat::StarRocksCsv)
    }

    /// Creates a coalescer whose batches are framed for `format`.
    pub fn with_format(table: TableId, format: SinkFormat) -> Self {
        Self::with_capacity(
            table,
            format,
            DEFAULT_COALESCER_BYTES,
            DEFAULT_COALESCER_CONTRIBUTIONS,
        )
    }

    /// Creates a coalescer with explicit pre-allocated buffer and span capacities.
    pub fn with_capacity(
        table: TableId,
        format: SinkFormat,
        byte_capacity: usize,
        contribution_capacity: usize,
    ) -> Self {
        Self {
            table,
            format,
            data: BytesMut::with_capacity(byte_capacity),
            contributions: Vec::with_capacity(contribution_capacity),
            byte_capacity,
            contribution_capacity,
            row_count: 0,
            byte_len: 0,
            first_enqueued_at: None,
            summary: BatchSummary::None,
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

    /// Appends one source message's pre-encoded rows without intermediate `Vec`/`Bytes`.
    #[inline]
    pub fn push_slice(&mut self, dataset: DatasetId, msg_idx: u32, row_count: usize, bytes: &[u8], now: Instant) {
        if bytes.is_empty() || row_count == 0 {
            return;
        }
        if self.first_enqueued_at.is_none() {
            self.first_enqueued_at = Some(now);
            if self.format == SinkFormat::CnpgBinaryCopy {
                self.data.extend_from_slice(&PG_BINARY_COPY_HEADER);
            }
        }
        let start = self.data.len();
        self.data.extend_from_slice(bytes);
        let end = self.data.len();
        self.row_count += row_count;
        self.byte_len += bytes.len();
        self.contributions.push(MessageContribution {
            dataset,
            msg_idx,
            row_count,
            start,
            end,
        });
    }

    /// Appends one source message's pre-encoded rows for this table.
    #[inline]
    pub fn push(&mut self, msg_idx: u32, row_count: usize, bytes: Bytes, now: Instant) {
        self.push_slice(DatasetId::Default, msg_idx, row_count, &bytes, now);
    }

    /// Records MTR notification metadata for the current batch (poison-safe via `msg_idx`).
    pub fn record_mtr_summary(
        &mut self,
        msg_idx: u32,
        command_id: Option<String>,
        target: Option<String>,
        agent_id: Option<String>,
    ) {
        if command_id.is_none() && target.is_none() && agent_id.is_none() {
            return;
        }
        let entry = MtrSummaryEntry {
            msg_idx,
            command_id,
            target,
            agent_id,
        };
        match &mut self.summary {
            BatchSummary::Mtr { entries } => {
                if entries.len() < 64 {
                    entries.push(entry);
                } else {
                    *entries.last_mut().expect("non-empty") = entry;
                }
            }
            _ => {
                self.summary = BatchSummary::Mtr {
                    entries: vec![entry],
                }
            }
        }
    }

    /// Records a device UID for an availability-transition batch notification.
    pub fn record_availability_uid(&mut self, msg_idx: u32, device_uid: String) {
        if device_uid.is_empty() {
            return;
        }
        match &mut self.summary {
            BatchSummary::Availability { device_uids } => {
                if device_uids.len() < MAX_AVAILABILITY_SUMMARY_UIDS {
                    device_uids.push((msg_idx, device_uid));
                }
            }
            _ => {
                self.summary = BatchSummary::Availability {
                    device_uids: vec![(msg_idx, device_uid)],
                };
            }
        }
    }

    /// Records event count and an optional bounded summary row for `events` notifications.
    pub fn record_event_summary(&mut self, msg_idx: u32, count: u64, row: Option<Value>) {
        match &mut self.summary {
            BatchSummary::Events { event_count, rows } => {
                *event_count = event_count.saturating_add(count);
                if let Some(r) = row
                    && rows.len() < MAX_EVENT_SUMMARY_ROWS
                {
                    rows.push((msg_idx, r));
                }
            }
            _ => {
                let mut rows = Vec::new();
                if let Some(r) = row {
                    rows.push((msg_idx, r));
                }
                self.summary = BatchSummary::Events {
                    event_count: count,
                    rows,
                };
            }
        }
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
        if self.format == SinkFormat::CnpgBinaryCopy {
            self.data.extend_from_slice(&PG_BINARY_COPY_TRAILER);
        }
        let data = self.data.split().freeze();
        if self.data.capacity() < self.byte_capacity {
            self.data.reserve(self.byte_capacity);
        }
        let contributions = std::mem::replace(
            &mut self.contributions,
            Vec::with_capacity(self.contribution_capacity),
        );
        let summary = std::mem::take(&mut self.summary);
        let row_count = self.row_count;
        let byte_len = self.byte_len;
        self.row_count = 0;
        self.byte_len = 0;
        Some(TableBuffer {
            table: self.table,
            format: self.format,
            data,
            contributions,
            row_count,
            byte_len,
            first_enqueued_at,
            summary,
        })
    }

    /// Clears buffered bytes, spans, and summary while retaining pre-allocated capacity.
    #[inline]
    pub fn clear_reuse(&mut self) {
        self.data.clear();
        self.contributions.clear();
        self.row_count = 0;
        self.byte_len = 0;
        self.first_enqueued_at = None;
        self.summary = BatchSummary::None;
    }
}

/// Appends every non-empty, non-discarded sink directly into its matching
/// coalescer with zero per-message `Vec`/`Bytes` allocations, clears every sink
/// for reuse, and returns the number of table loads added.
#[inline]
pub fn handoff_sinks_to_coalescers(
    dataset: DatasetId,
    msg_idx: u32,
    sinks: &mut [TableRowSink],
    coalescers: &mut [TableCoalescer],
    now: Instant,
) -> u32 {
    let mut count = 0u32;
    for sink in sinks.iter_mut() {
        if !sink.is_empty() && !sink.discards_rows() {
            let idx = sink.table().index();
            if let Some(coalescer) = coalescers.get_mut(idx) {
                coalescer.push_slice(dataset, msg_idx, sink.row_count(), sink.bytes(), now);
                count += 1;
            }
        }
        sink.clear_reuse();
    }
    count
}
