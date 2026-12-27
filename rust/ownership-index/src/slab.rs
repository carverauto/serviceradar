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
