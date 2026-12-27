// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Fixed-chunk arena slab with intrusive free-list slot reuse.
//!
//! Avoids monolithic `Vec` doubling slack (at most one chunk of headroom) and
//! avoids relocating existing items during large replays. Freed slots are
//! chained through a field of the item itself, so freeing never allocates.

use std::collections::HashMap;
use std::hash::Hash;
use std::mem::size_of;

pub(crate) const EMPTY: u32 = u32::MAX;

/// An item stored in a [`ChunkSlab`]. A freed slot holds `Default::default()`
/// with one `u32` field reused as the free-list link.
pub(crate) trait SlabItem: Copy + Default {
    fn free_link(&self) -> u32;
    fn set_free_link(&mut self, next: u32);
}

pub(crate) struct ChunkSlab<T, const SHIFT: usize> {
    chunks: Vec<Vec<T>>,
    free_head: u32,
    live: usize,
}

impl<T: SlabItem, const SHIFT: usize> ChunkSlab<T, SHIFT> {
    const CHUNK_LEN: usize = 1 << SHIFT;
    const CHUNK_MASK: usize = Self::CHUNK_LEN - 1;

    pub(crate) fn new() -> Self {
        Self {
            chunks: Vec::new(),
            free_head: EMPTY,
            live: 0,
        }
    }

    #[inline]
    pub(crate) fn len(&self) -> usize {
        self.live
    }

    /// Number of slot indices ever handed out (live or freed): `0..high_water()`.
    #[inline]
    pub(crate) fn high_water(&self) -> usize {
        self.chunks.len().saturating_sub(1) * Self::CHUNK_LEN
            + self.chunks.last().map_or(0, |chunk| chunk.len())
    }

    #[inline]
    pub(crate) fn alloc(&mut self, value: T) -> u32 {
        if self.free_head != EMPTY {
            let idx = self.free_head;
            self.free_head = self.get(idx).free_link();
            *self.get_mut(idx) = value;
            self.live += 1;
            return idx;
        }
        let needs_chunk = self
            .chunks
            .last()
            .is_none_or(|chunk| chunk.len() == Self::CHUNK_LEN);
        if needs_chunk {
            self.chunks.push(Vec::with_capacity(Self::CHUNK_LEN));
        }
        let chunk_idx = self.chunks.len() - 1;
        let chunk = &mut self.chunks[chunk_idx];
        let offset = chunk.len();
        chunk.push(value);
        self.live += 1;
        ((chunk_idx << SHIFT) | offset) as u32
    }

    #[inline]
    pub(crate) fn get(&self, idx: u32) -> &T {
        let idx = idx as usize;
        &self.chunks[idx >> SHIFT][idx & Self::CHUNK_MASK]
    }

    #[inline]
    pub(crate) fn get_mut(&mut self, idx: u32) -> &mut T {
        let idx = idx as usize;
        &mut self.chunks[idx >> SHIFT][idx & Self::CHUNK_MASK]
    }

    #[inline]
    pub(crate) fn free(&mut self, idx: u32) {
        let mut cleared = T::default();
        cleared.set_free_link(self.free_head);
        *self.get_mut(idx) = cleared;
        self.free_head = idx;
        self.live -= 1;
    }

    /// Bytes the next `alloc` would add to `allocated_bytes`.
    pub(crate) fn alloc_growth_bytes(&self) -> usize {
        if self.free_head != EMPTY {
            return 0;
        }
        let needs_chunk = self
            .chunks
            .last()
            .is_none_or(|chunk| chunk.len() == Self::CHUNK_LEN);
        if !needs_chunk {
            return 0;
        }
        Self::CHUNK_LEN * size_of::<T>()
            + vec_growth_bytes::<Vec<T>>(self.chunks.len(), self.chunks.capacity(), 1)
    }

    /// Every chunk is allocated with exactly `CHUNK_LEN` capacity and never
    /// grows, so this is constant time.
    pub(crate) fn allocated_bytes(&self) -> usize {
        self.chunks.capacity() * size_of::<Vec<T>>()
            + self.chunks.len() * Self::CHUNK_LEN * size_of::<T>()
    }
}

/// Capacity bytes a `Vec<T>` adds when `additional` elements are pushed,
/// following the standard library's amortized growth rule.
pub(crate) fn vec_growth_bytes<T>(len: usize, cap: usize, additional: usize) -> usize {
    let elem = size_of::<T>();
    let required = len.saturating_add(additional);
    if elem == 0 || required <= cap {
        return 0;
    }
    let min_cap = if elem == 1 {
        8
    } else if elem <= 1024 {
        4
    } else {
        1
    };
    let new_cap = required.max(cap.saturating_mul(2)).max(min_cap);
    (new_cap - cap) * elem
}

/// Width of a swiss-table control group, which pads the bucket array and
/// trails the control bytes.
const MAP_GROUP_BYTES: usize = 16;

/// Bucket count of a std `HashMap`/`HashSet` whose `capacity()` is `cap`.
fn map_buckets(cap: usize) -> usize {
    if cap == 0 {
        0
    } else if cap < 8 {
        (cap + 1).next_power_of_two()
    } else {
        (cap / 7 * 8).next_power_of_two()
    }
}

/// Estimated heap bytes of a std `HashMap`/`HashSet` with `capacity()` `cap`
/// holding entries of type `T` (`(K, V)` for a map): every bucket, including
/// unused ones, at `T`'s aligned size, padded to a control group, plus one
/// control byte per bucket and a trailing control group.
pub(crate) fn map_alloc_bytes<T>(cap: usize) -> usize {
    let buckets = map_buckets(cap);
    if buckets == 0 {
        return 0;
    }
    (buckets * size_of::<T>()).next_multiple_of(MAP_GROUP_BYTES) + buckets + MAP_GROUP_BYTES
}

/// Bytes `map_alloc_bytes` grows by when one new entry is inserted into a
/// std `HashMap`/`HashSet` holding `len` entries with `capacity()` `cap`,
/// whose largest observed `capacity()` is `peak`.
///
/// Deletions can leave tombstones that lower `capacity()` without releasing
/// buckets, so the bucket count follows `peak`. A full table is assumed to
/// resize rather than rehash in place.
pub(crate) fn map_growth_bytes<T>(len: usize, cap: usize, peak: usize) -> usize {
    if len < cap {
        return 0;
    }
    let want = len.max(peak) + 1;
    let buckets = if want < 4 {
        4
    } else if want < 8 {
        8
    } else {
        (want * 8 / 7).next_power_of_two()
    };
    let new_cap = if buckets < 8 {
        buckets - 1
    } else {
        buckets / 8 * 7
    };
    map_alloc_bytes::<T>(new_cap) - map_alloc_bytes::<T>(peak)
}

/// A std `HashMap` that supports removal and records its capacity
/// high-water mark, so its bucket allocation is never underestimated after
/// tombstones lower `capacity()`.
pub(crate) struct PeakMap<K, V> {
    map: HashMap<K, V>,
    peak: usize,
}

impl<K: Eq + Hash + Copy, V> PeakMap<K, V> {
    pub(crate) fn new() -> Self {
        Self {
            map: HashMap::new(),
            peak: 0,
        }
    }

    #[inline]
    fn observe(&mut self) {
        self.peak = self.peak.max(self.map.capacity());
    }

    #[inline]
    pub(crate) fn len(&self) -> usize {
        self.map.len()
    }

    #[inline]
    pub(crate) fn get(&self, key: &K) -> Option<&V> {
        self.map.get(key)
    }

    #[inline]
    pub(crate) fn get_mut(&mut self, key: &K) -> Option<&mut V> {
        self.map.get_mut(key)
    }

    #[inline]
    pub(crate) fn contains_key(&self, key: &K) -> bool {
        self.map.contains_key(key)
    }

    pub(crate) fn insert(&mut self, key: K, value: V) -> Option<V> {
        let old = self.map.insert(key, value);
        self.observe();
        old
    }

    pub(crate) fn get_or_insert_with(&mut self, key: K, value: impl FnOnce() -> V) -> &mut V {
        if let std::collections::hash_map::Entry::Vacant(e) = self.map.entry(key) {
            e.insert(value());
            self.observe();
        }
        self.map.get_mut(&key).expect("entry was just ensured")
    }

    #[inline]
    pub(crate) fn remove(&mut self, key: &K) -> Option<V> {
        self.map.remove(key)
    }

    pub(crate) fn values(&self) -> impl Iterator<Item = &V> {
        self.map.values()
    }

    pub(crate) fn iter_mut(&mut self) -> impl Iterator<Item = (&K, &mut V)> {
        self.map.iter_mut()
    }

    pub(crate) fn retain(&mut self, keep: impl FnMut(&K, &mut V) -> bool) {
        self.map.retain(keep);
    }

    /// Estimated heap bytes of the bucket allocation.
    pub(crate) fn alloc_bytes(&self) -> usize {
        map_alloc_bytes::<(K, V)>(self.peak)
    }

    /// Bytes `alloc_bytes` grows by when a new key is inserted.
    pub(crate) fn insert_growth_bytes(&self) -> usize {
        map_growth_bytes::<(K, V)>(self.map.len(), self.map.capacity(), self.peak)
    }
}
