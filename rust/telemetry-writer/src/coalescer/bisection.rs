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

//! Sans-I/O batch bisection state machine (design D13) and bounded O(1)
//! per-worker [`SeenSet`] for state-input coalescing (design D2).

use std::collections::VecDeque;
use std::hash::{Hash, Hasher};

use super::DEFAULT_SEEN_SET_CAPACITY;

/// Half-open index range `[start..end)` into a `TableBuffer::contributions` slice.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BisectionRange {
    pub start: usize,
    pub end: usize,
}

impl BisectionRange {
    #[inline]
    pub fn len(self) -> usize {
        self.end.saturating_sub(self.start)
    }

    #[inline]
    pub fn is_empty(self) -> bool {
        self.len() == 0
    }
}

/// Pure sans-I/O bisection state machine isolating poison messages from a batch
/// that StarRocks or CNPG rejected with `DataRejected`.
///
/// Healthy sub-batches are recorded in `healthy_indices`; single-message
/// failures are recorded in `poison_indices` for `TELEMETRY_DLQ_V1`.
pub struct BisectionPlan {
    pending: VecDeque<BisectionRange>,
    pub healthy_indices: Vec<usize>,
    pub poison_indices: Vec<usize>,
    pub retry_count: usize,
}

impl BisectionPlan {
    /// Creates a new bisection plan covering `total_messages` contributions.
    pub fn new(total_messages: usize) -> Self {
        let mut pending = VecDeque::new();
        if total_messages > 0 {
            pending.push_back(BisectionRange {
                start: 0,
                end: total_messages,
            });
        }
        Self {
            pending,
            healthy_indices: Vec::new(),
            poison_indices: Vec::new(),
            retry_count: 0,
        }
    }

    pub(crate) fn prepend(&mut self, range: BisectionRange) {
        self.pending.push_front(range);
    }

    /// Pops the next sub-batch range to attempt loading.
    pub fn next_range(&mut self) -> Option<BisectionRange> {
        self.pending.pop_front()
    }

    /// Records that `range` loaded successfully; all contributing messages are healthy.
    pub fn record_ok(&mut self, range: BisectionRange) {
        self.healthy_indices.extend(range.start..range.end);
    }

    /// Records that `range` failed with `DataRejected`.
    ///
    /// If `range` contains a single message, it is isolated as poison.
    /// Otherwise it is split cleanly in half and both halves are queued.
    pub fn record_data_rejected(&mut self, range: BisectionRange) {
        if range.is_empty() {
            return;
        }
        if range.len() == 1 {
            self.poison_indices.push(range.start);
            return;
        }
        let mid = range.start + range.len() / 2;
        self.pending.push_front(BisectionRange {
            start: mid,
            end: range.end,
        });
        self.pending.push_front(BisectionRange {
            start: range.start,
            end: mid,
        });
    }

    /// Records that `range` failed with a retryable (transient) error.
    ///
    /// The range is requeued unsplit at the front so the next
    /// [`next_range`](Self::next_range) retries it; transient failures say
    /// nothing about which message is bad. The caller owns backoff and any
    /// retry budget (see [`retry_count`](Self::retry_count)).
    pub fn record_retryable(&mut self, range: BisectionRange) {
        if range.is_empty() {
            return;
        }
        self.retry_count += 1;
        self.pending.push_front(range);
    }

    /// Returns `true` when every sub-batch has been classified as healthy or poison.
    pub fn is_complete(&self) -> bool {
        self.pending.is_empty()
    }
}

/// Fixed-memory, O(1) open-addressed ring-evicted seen-set used per worker to
/// suppress duplicate `ServiceCatalogObservation` and
/// `NetflowInterfaceCacheEntry` state inputs without unbounded memory growth.
///
/// Linear probing with backward-shift deletion: evicting an entry pulls later
/// members of its probe chain back, so no lookup chain is ever broken.
/// `slot_ring` maps each occupied slot to its ring position so moved entries
/// stay evictable in insertion order.
pub struct SeenSet {
    pub(super) slots: Vec<u128>,
    pub(super) slot_ring: Vec<usize>,
    pub(super) ring: Vec<usize>,
    cursor: usize,
    capacity: usize,
    len: usize,
}

impl Default for SeenSet {
    fn default() -> Self {
        Self::new(DEFAULT_SEEN_SET_CAPACITY)
    }
}

impl SeenSet {
    /// Creates a bounded seen-set holding up to `capacity` unique entries.
    pub fn new(capacity: usize) -> Self {
        let cap = capacity.max(16);
        let table_len = (cap * 2).next_power_of_two();
        Self {
            slots: vec![0u128; table_len],
            slot_ring: vec![usize::MAX; table_len],
            ring: vec![usize::MAX; cap],
            cursor: 0,
            capacity: cap,
            len: 0,
        }
    }

    /// Returns `true` if `key` is currently present in the seen-set.
    #[inline]
    pub fn contains(&self, key: u64) -> bool {
        let fp = fingerprint128(&key.to_le_bytes());
        let mask = self.slots.len() - 1;
        let mut idx = (fp as usize) & mask;
        loop {
            let slot = self.slots[idx];
            if slot == fp {
                return true;
            }
            if slot == 0 {
                return false;
            }
            idx = (idx + 1) & mask;
        }
    }

    /// Inserts a pre-hashed `u64` key and returns `true` if it was NOT previously seen.
    #[inline]
    pub fn insert_key(&mut self, key: u64) -> bool {
        self.insert_if_new(&key.to_le_bytes())
    }

    /// Inserts `key` and returns `true` if it was NOT previously seen.
    ///
    /// Evicts the oldest entry in O(1) amortized once `capacity` is reached.
    /// Uses a non-zero 128-bit double hash fingerprint to avoid heap-allocating keys.
    pub fn insert_if_new(&mut self, key: &[u8]) -> bool {
        let fp = fingerprint128(key);
        let mask = self.slots.len() - 1;
        let mut idx = (fp as usize) & mask;
        loop {
            let slot = self.slots[idx];
            if slot == fp {
                return false;
            }
            if slot == 0 {
                break;
            }
            idx = (idx + 1) & mask;
        }

        let evicted_slot = self.ring[self.cursor];
        if evicted_slot != usize::MAX {
            self.remove_slot(evicted_slot);
        }

        let mut place = (fp as usize) & mask;
        while self.slots[place] != 0 {
            place = (place + 1) & mask;
        }
        self.slots[place] = fp;
        self.slot_ring[place] = self.cursor;
        self.ring[self.cursor] = place;
        self.cursor = (self.cursor + 1) % self.capacity;
        self.len += 1;
        true
    }

    fn remove_slot(&mut self, slot: usize) {
        let mask = self.slots.len() - 1;
        self.ring[self.slot_ring[slot]] = usize::MAX;
        let mut hole = slot;
        let mut j = slot;
        loop {
            j = (j + 1) & mask;
            let fp = self.slots[j];
            if fp == 0 {
                break;
            }
            let home = (fp as usize) & mask;
            if (j.wrapping_sub(home) & mask) >= (j.wrapping_sub(hole) & mask) {
                self.slots[hole] = fp;
                let ring_pos = self.slot_ring[j];
                self.slot_ring[hole] = ring_pos;
                self.ring[ring_pos] = hole;
                hole = j;
            }
        }
        self.slots[hole] = 0;
        self.slot_ring[hole] = usize::MAX;
        self.len = self.len.saturating_sub(1);
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.len
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.capacity
    }

    pub fn clear(&mut self) {
        self.slots.fill(0);
        self.slot_ring.fill(usize::MAX);
        self.ring.fill(usize::MAX);
        self.cursor = 0;
        self.len = 0;
    }
}

#[inline]
fn fingerprint128(bytes: &[u8]) -> u128 {
    if let Ok(key) = <[u8; 8]>::try_from(bytes) {
        return (1u128 << 64) | u128::from(u64::from_le_bytes(key));
    }
    struct Fnv(u64);
    impl Hasher for Fnv {
        fn finish(&self) -> u64 {
            self.0
        }
        fn write(&mut self, bytes: &[u8]) {
            for &b in bytes {
                self.0 ^= u64::from(b);
                self.0 = self.0.wrapping_mul(0x100_0000_01b3);
            }
        }
    }
    let mut h1 = Fnv(0xcbf2_9ce4_8422_2325);
    bytes.hash(&mut h1);
    let mut h2 = Fnv(0x8422_2325_cbf2_9ce4);
    h2.write(bytes);
    h2.write(&[0xff]);
    let combined = (u128::from(h1.finish()) << 64) | u128::from(h2.finish());
    if combined == 0 { 1 } else { combined }
}
