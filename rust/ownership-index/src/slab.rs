// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Fixed-chunk arena slab with free-list slot reuse.
//!
//! Avoids monolithic `Vec` doubling slack (at most one chunk of headroom) and
//! avoids relocating existing items during large replays.

use std::mem::size_of;

pub(crate) const EMPTY: u32 = u32::MAX;

pub(crate) struct ChunkSlab<T, const SHIFT: usize> {
    chunks: Vec<Vec<T>>,
    free: Vec<u32>,
    live: usize,
}

impl<T: Copy + Default, const SHIFT: usize> ChunkSlab<T, SHIFT> {
    const CHUNK_LEN: usize = 1 << SHIFT;
    const CHUNK_MASK: usize = Self::CHUNK_LEN - 1;

    pub(crate) fn new() -> Self {
        Self {
            chunks: Vec::new(),
            free: Vec::new(),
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
        if let Some(idx) = self.free.pop() {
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
        *self.get_mut(idx) = T::default();
        self.free.push(idx);
        self.live -= 1;
    }

    /// Bytes the next `alloc` would add to `allocated_bytes`.
    pub(crate) fn alloc_growth_bytes(&self) -> usize {
        if !self.free.is_empty() {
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

    /// Bytes the next `free` would add to `allocated_bytes`.
    pub(crate) fn free_growth_bytes(&self) -> usize {
        vec_growth_bytes::<u32>(self.free.len(), self.free.capacity(), 1)
    }

    pub(crate) fn allocated_bytes(&self) -> usize {
        let outer = self.chunks.capacity() * size_of::<Vec<T>>();
        let inner: usize = self
            .chunks
            .iter()
            .map(|chunk| chunk.capacity() * size_of::<T>())
            .sum();
        outer + inner + self.free.capacity() * size_of::<u32>()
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

/// Accounted bytes a `HashMap`/`HashSet` adds when one new entry is inserted,
/// measured as `capacity() * entry_bytes` before and after the resize.
pub(crate) fn map_growth_bytes(len: usize, cap: usize, entry_bytes: usize) -> usize {
    if len < cap {
        return 0;
    }
    let want = cap + 1;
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
    new_cap.saturating_sub(cap) * entry_bytes
}
