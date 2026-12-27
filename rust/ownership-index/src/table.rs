// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Compact open-addressing `u32` slot table with tombstone-free backward-shift
//! deletion. Load factor is capped at 80% for predictable probe lengths.

use crate::slab::EMPTY;
use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::mem::size_of;

pub(crate) struct SlotTable {
    slots: Vec<u32>,
    len: usize,
    seed: u64,
}

impl SlotTable {
    pub(crate) fn new() -> Self {
        let seed = RandomState::new().build_hasher().finish();
        Self {
            slots: Vec::new(),
            len: 0,
            seed,
        }
    }

    #[inline]
    pub(crate) fn seed(&self) -> u64 {
        self.seed
    }

    #[inline]
    pub(crate) fn allocated_bytes(&self) -> usize {
        self.slots.capacity() * size_of::<u32>()
    }

    #[inline]
    pub(crate) fn find(&self, hash: u64, mut eq: impl FnMut(u32) -> bool) -> Option<u32> {
        let cap = self.slots.len();
        if cap == 0 {
            return None;
        }
        let mask = cap - 1;
        let mut pos = (hash as usize) & mask;
        loop {
            let slot = self.slots[pos];
            if slot == EMPTY {
                return None;
            }
            if eq(slot) {
                return Some(slot);
            }
            pos = (pos + 1) & mask;
        }
    }

    #[inline]
    pub(crate) fn insert(&mut self, hash: u64, value: u32, hash_of: impl FnMut(u32) -> u64) {
        if self.slots.is_empty() || (self.len + 1) * 10 > self.slots.len() * 8 {
            let new_cap = if self.slots.is_empty() {
                64
            } else {
                self.slots.len() * 2
            };
            self.rehash(new_cap, hash_of);
        }
        let mask = self.slots.len() - 1;
        let mut pos = (hash as usize) & mask;
        while self.slots[pos] != EMPTY {
            pos = (pos + 1) & mask;
        }
        self.slots[pos] = value;
        self.len += 1;
    }

    pub(crate) fn remove(
        &mut self,
        hash: u64,
        mut eq: impl FnMut(u32) -> bool,
        mut hash_of: impl FnMut(u32) -> u64,
    ) -> Option<u32> {
        let cap = self.slots.len();
        if cap == 0 {
            return None;
        }
        let mask = cap - 1;
        let mut pos = (hash as usize) & mask;
        let removed = loop {
            let slot = self.slots[pos];
            if slot == EMPTY {
                return None;
            }
            if eq(slot) {
                break slot;
            }
            pos = (pos + 1) & mask;
        };

        // Backward-shift deletion keeps probe chains contiguous without tombstones.
        let mut hole = pos;
        let mut scan = (pos + 1) & mask;
        loop {
            let slot = self.slots[scan];
            if slot == EMPTY {
                self.slots[hole] = EMPTY;
                break;
            }
            let ideal = (hash_of(slot) as usize) & mask;
            let dist_scan = scan.wrapping_sub(ideal) & mask;
            let dist_hole = hole.wrapping_sub(ideal) & mask;
            if dist_hole < dist_scan {
                self.slots[hole] = slot;
                hole = scan;
            }
            scan = (scan + 1) & mask;
        }
        self.len -= 1;
        Some(removed)
    }

    pub(crate) fn projected_growth_bytes(&self) -> usize {
        if self.slots.is_empty() {
            64 * size_of::<u32>()
        } else if (self.len + 1) * 10 > self.slots.len() * 8 {
            self.slots.len() * size_of::<u32>()
        } else {
            0
        }
    }

    fn rehash(&mut self, new_cap: usize, mut hash_of: impl FnMut(u32) -> u64) {
        let mut next = vec![EMPTY; new_cap];
        let mask = new_cap - 1;
        for &slot in &self.slots {
            if slot == EMPTY {
                continue;
            }
            let mut pos = (hash_of(slot) as usize) & mask;
            while next[pos] != EMPTY {
                pos = (pos + 1) & mask;
            }
            next[pos] = slot;
        }
        self.slots = next;
    }
}

#[inline]
pub(crate) fn mix64(mut x: u64) -> u64 {
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}

#[inline]
pub(crate) fn hash_bytes(seed: u64, bytes: &[u8]) -> u64 {
    let mut h = seed ^ (bytes.len() as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let word = u64::from_le_bytes(chunk.try_into().unwrap());
        h = (h ^ word).wrapping_mul(0x517c_c1b7_2722_0a95);
    }
    let rem = chunks.remainder();
    if !rem.is_empty() {
        let mut tail = [0u8; 8];
        tail[..rem.len()].copy_from_slice(rem);
        h = (h ^ u64::from_le_bytes(tail)).wrapping_mul(0x517c_c1b7_2722_0a95);
    }
    mix64(h)
}

#[inline]
pub(crate) fn hash_ip(mut h: u64, ip: &[u8; 16]) -> u64 {
    let lo = u64::from_le_bytes(ip[..8].try_into().unwrap());
    let hi = u64::from_le_bytes(ip[8..].try_into().unwrap());
    h = (h ^ lo).wrapping_mul(0x517c_c1b7_2722_0a95);
    h = (h ^ hi).wrapping_mul(0x9e37_79b9_7f4a_7c15);
    h
}
