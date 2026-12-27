// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Compact in-memory endpoint ownership shard store.
//!
//! Layout choices target <= 200 bytes/key even at depth 3.3 history reuse:
//! - Three typed flat key slabs (`Endpoint`, `ExactPeer`, `RelaxedPeer`) avoid
//!   padding smaller keys up to the 5-tuple size.
//! - Open-addressing `u32` slot tables cap load at 80% with zero tombstones.
//! - `IntervalNode` is exactly 24 bytes in a fixed-chunk slab (no per-key
//!   `Vec` headers or malloc metadata, and no monolithic doubling reallocs).
//! - Owners are interned once into a contiguous byte arena; `agent_id` strings
//!   are interned separately for deterministic tie-breaking and snapshots.
//! - A single lazy hashed timing wheel node per key handles both TTL expiry
//!   and history-horizon eviction without scanning the index.

use crate::slab::{ChunkSlab, EMPTY};
use crate::table::{SlotTable, hash_bytes, hash_ip, mix64};
use crate::types::{
    AddrKey, AtomicLookupStats, BatchSummary, EndpointKey, ExactPeerKey, LeaseOp, LookupKey,
    LookupOutcome, MemoryStats, OwnedOwner, OwnerInput, RelaxedPeerKey, RemoteEndpoint,
    ShardConfig, ShardStats,
};
use crate::wire::{
    EventKey, Reader, WireError, WireEvent, decode_owner_canonical, write_owner_canonical,
};
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::mem::size_of;

const SLAB_SHIFT: usize = 14; // 16,384 entries per chunk
const WHEEL_SLOTS: usize = 16_384; // 4.55 hours at 1-second resolution
const WHEEL_MASK: usize = WHEEL_SLOTS - 1;

const KEY_FLAG_WHEEL_QUEUED: u8 = 1 << 0;
const KEY_FLAG_HAS_ACTIVE: u8 = 1 << 1;

const KEY_FAMILY_SHIFT: u32 = 30;
const KEY_SLOT_MASK: u32 = (1 << KEY_FAMILY_SHIFT) - 1;
const KEY_FAM_ENDPOINT: u32 = 0;
const KEY_FAM_EXACT: u32 = 1;
const KEY_FAM_RELAXED: u32 = 2;

const OWNER_ID_MASK: u32 = (1 << 29) - 1;
const INTERVAL_FLAG_CLOSED: u32 = 1 << 29;
const INTERVAL_FLAG_CONNECTED: u32 = 1 << 30;
const INTERVAL_FLAG_HAS_REMOTE: u32 = 1 << 31;

const ADDR_SOCKET_MASK: u32 = 0x00ff_ffff;
const ADDR_LEASE_SHIFT: u32 = 24;
const ADDR_LEASE_MAX: u32 = 0xff;

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct EndpointEntry {
    key: EndpointKey,
    hist_head: u32,
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct ExactPeerEntry {
    key: ExactPeerKey,
    hist_head: u32,
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct RelaxedPeerEntry {
    key: RelaxedPeerKey,
    hist_head: u32,
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct AddrEntry {
    key: AddrKey,
    /// High 8 bits: address lease count; low 24 bits: active socket key count.
    refs: u32,
}

#[derive(Clone, Copy)]
#[repr(C)]
struct IntervalNode {
    lease_id: u64,
    first: i32,
    finish: i32,
    /// Bits 0..28: owner_id; bit 29: closed; bit 30: connected; bit 31: has_remote.
    owner_meta: u32,
    next: u32,
}

impl Default for IntervalNode {
    fn default() -> Self {
        Self {
            lease_id: 0,
            first: 0,
            finish: 0,
            owner_meta: 0,
            next: EMPTY,
        }
    }
}

impl IntervalNode {
    #[inline]
    fn owner_id(&self) -> u32 {
        self.owner_meta & OWNER_ID_MASK
    }

    #[inline]
    fn is_closed(&self) -> bool {
        (self.owner_meta & INTERVAL_FLAG_CLOSED) != 0
    }

    #[inline]
    fn set_closed(&mut self) {
        self.owner_meta |= INTERVAL_FLAG_CLOSED;
    }

    #[inline]
    fn is_connected(&self) -> bool {
        (self.owner_meta & INTERVAL_FLAG_CONNECTED) != 0
    }

    #[inline]
    fn has_remote(&self) -> bool {
        (self.owner_meta & INTERVAL_FLAG_HAS_REMOTE) != 0
    }

    #[inline]
    fn set_owner_id(&mut self, owner_id: u32) {
        self.owner_meta = (self.owner_meta & !OWNER_ID_MASK) | (owner_id & OWNER_ID_MASK);
    }
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct WheelNode {
    key_ref: u32,
    next: u32,
}

struct ExpiryWheel {
    slots: Vec<u32>,
    nodes: ChunkSlab<WheelNode, SLAB_SHIFT>,
    last_now: Option<i64>,
}

impl ExpiryWheel {
    fn new() -> Self {
        Self {
            slots: vec![EMPTY; WHEEL_SLOTS],
            nodes: ChunkSlab::new(),
            last_now: None,
        }
    }

    #[inline]
    fn slot_for(time: i64) -> usize {
        (time.rem_euclid(WHEEL_SLOTS as i64)) as usize & WHEEL_MASK
    }

    #[inline]
    fn push(&mut self, key_ref: u32, at: i64) {
        let slot = Self::slot_for(at);
        let head = self.slots[slot];
        let node = self.nodes.alloc(WheelNode {
            key_ref,
            next: head,
        });
        self.slots[slot] = node;
    }

    fn drain_slot(&mut self, slot: usize, out: &mut Vec<u32>) {
        let mut cur = self.slots[slot];
        self.slots[slot] = EMPTY;
        while cur != EMPTY {
            let node = *self.nodes.get(cur);
            self.nodes.free(cur);
            out.push(node.key_ref);
            cur = node.next;
        }
    }

    fn allocated_bytes(&self) -> usize {
        self.slots.capacity() * size_of::<u32>() + self.nodes.allocated_bytes()
    }
}

#[derive(Clone, Copy)]
struct OwnerMeta {
    offset: u32,
    len: u32,
    agent_idx: u32,
    flags: u32,
    pid: u64,
}

const OWNER_FLAG_HAS_CONTAINER: u32 = 1 << 0;

struct OwnerTable {
    arena: Vec<u8>,
    meta: Vec<OwnerMeta>,
    idx: SlotTable,
    agents: Vec<Box<[u8]>>,
    agent_idx: HashMap<Box<[u8]>, u32>,
    workload_cache: HashMap<(u32, u32, Box<[u8]>), Box<[u8]>>,
    scratch: Vec<u8>,
}

impl OwnerTable {
    fn new() -> Self {
        Self {
            arena: Vec::new(),
            meta: Vec::new(),
            idx: SlotTable::new(),
            agents: Vec::new(),
            agent_idx: HashMap::new(),
            workload_cache: HashMap::new(),
            scratch: Vec::with_capacity(512),
        }
    }

    fn intern_agent(&mut self, agent_id: &[u8]) -> u32 {
        if let Some(&id) = self.agent_idx.get(agent_id) {
            return id;
        }
        let id = self.agents.len() as u32;
        let owned: Box<[u8]> = agent_id.into();
        self.agents.push(owned.clone());
        self.agent_idx.insert(owned, id);
        id
    }

    fn agent_bytes(&self, agent_idx: u32) -> &[u8] {
        &self.agents[agent_idx as usize]
    }

    fn put_workload_identity(
        &mut self,
        partition: u32,
        agent_id: &[u8],
        container_id: &[u8],
        workload_identity: &[u8],
    ) {
        let agent_idx = self.intern_agent(agent_id);
        self.workload_cache.insert(
            (partition, agent_idx, container_id.into()),
            workload_identity.into(),
        );
    }

    fn intern(&mut self, partition: u32, input: &OwnerInput<'_>) -> Result<u32, &'static str> {
        let agent_idx = self.intern_agent(input.agent_id);
        let mut effective = *input;
        if effective.workload_identity.is_empty() && !effective.container_id.is_empty() {
            if let Some(cached) =
                self.workload_cache
                    .get(&(partition, agent_idx, effective.container_id.into()))
            {
                // Temporarily copy bytes via a separate buffer so scratch can encode.
                let mut resolved = Vec::with_capacity(512);
                let mut updated = effective;
                updated.workload_identity = cached.as_ref();
                write_owner_canonical(&mut resolved, &updated).map_err(|_| "owner_encode_error")?;
                return self.intern_encoded(&resolved, agent_idx, input);
            }
        }
        effective.workload_identity = input.workload_identity;
        self.scratch.clear();
        write_owner_canonical(&mut self.scratch, &effective).map_err(|_| "owner_encode_error")?;
        let hash = hash_bytes(self.idx.seed(), &self.scratch);
        let arena = &self.arena;
        let meta = &self.meta;
        let scratch = &self.scratch;
        if let Some(existing) = self.idx.find(hash, |slot| {
            let m = meta[slot as usize];
            let start = m.offset as usize;
            let end = start + m.len as usize;
            &arena[start..end] == scratch.as_slice()
        }) {
            return Ok(existing);
        }
        let id = self.meta.len() as u32;
        if id > OWNER_ID_MASK {
            return Err("owner_table_full");
        }
        let offset = u32::try_from(self.arena.len()).map_err(|_| "owner_arena_full")?;
        let len = u32::try_from(self.scratch.len()).map_err(|_| "owner_too_large")?;
        self.arena.extend_from_slice(&self.scratch);
        let flags = if input.container_id.is_empty() {
            0
        } else {
            OWNER_FLAG_HAS_CONTAINER
        };
        self.meta.push(OwnerMeta {
            offset,
            len,
            agent_idx,
            flags,
            pid: input.pid,
        });
        let seed = self.idx.seed();
        let arena = &self.arena;
        let meta = &self.meta;
        self.idx.insert(hash, id, |slot| {
            let m = meta[slot as usize];
            let start = m.offset as usize;
            let end = start + m.len as usize;
            hash_bytes(seed, &arena[start..end])
        });
        Ok(id)
    }

    fn intern_encoded(
        &mut self,
        encoded: &[u8],
        agent_idx: u32,
        input: &OwnerInput<'_>,
    ) -> Result<u32, &'static str> {
        let hash = hash_bytes(self.idx.seed(), encoded);
        let arena = &self.arena;
        let meta = &self.meta;
        if let Some(existing) = self.idx.find(hash, |slot| {
            let m = meta[slot as usize];
            let start = m.offset as usize;
            let end = start + m.len as usize;
            &arena[start..end] == encoded
        }) {
            return Ok(existing);
        }
        let id = self.meta.len() as u32;
        if id > OWNER_ID_MASK {
            return Err("owner_table_full");
        }
        let offset = u32::try_from(self.arena.len()).map_err(|_| "owner_arena_full")?;
        let len = u32::try_from(encoded.len()).map_err(|_| "owner_too_large")?;
        self.arena.extend_from_slice(encoded);
        let flags = if input.container_id.is_empty() {
            0
        } else {
            OWNER_FLAG_HAS_CONTAINER
        };
        self.meta.push(OwnerMeta {
            offset,
            len,
            agent_idx,
            flags,
            pid: input.pid,
        });
        let seed = self.idx.seed();
        let arena = &self.arena;
        let meta = &self.meta;
        self.idx.insert(hash, id, |slot| {
            let m = meta[slot as usize];
            let start = m.offset as usize;
            let end = start + m.len as usize;
            hash_bytes(seed, &arena[start..end])
        });
        Ok(id)
    }

    #[inline]
    fn meta(&self, owner_id: u32) -> OwnerMeta {
        self.meta[owner_id as usize]
    }

    fn decode(&self, owner_id: u32) -> Option<OwnedOwner> {
        let m = *self.meta.get(owner_id as usize)?;
        let start = m.offset as usize;
        let end = start + m.len as usize;
        decode_owner_canonical(&self.arena[start..end]).ok()
    }

    fn owners_bytes(&self) -> usize {
        self.arena.capacity()
            + self.meta.capacity() * size_of::<OwnerMeta>()
            + self.scratch.capacity()
    }

    fn agents_bytes(&self) -> usize {
        let vec_bytes = self.agents.capacity() * size_of::<Box<[u8]>>()
            + self.agents.iter().map(|a| a.len()).sum::<usize>();
        let map_bytes = self.agent_idx.capacity() * (size_of::<Box<[u8]>>() + size_of::<u32>() + 1)
            + self.agent_idx.keys().map(|k| k.len()).sum::<usize>();
        let wl_bytes = self.workload_cache.capacity()
            * (size_of::<(u32, u32, Box<[u8]>)>() + size_of::<Box<[u8]>>() + 1)
            + self
                .workload_cache
                .iter()
                .map(|(k, v)| k.2.len() + v.len())
                .sum::<usize>();
        vec_bytes + map_bytes + wl_bytes
    }
}

struct AgentKeys {
    keys: Vec<u32>,
    active_estimate: usize,
}

impl AgentKeys {
    fn new() -> Self {
        Self {
            keys: Vec::new(),
            active_estimate: 0,
        }
    }
}

struct SnapshotSession {
    snapshot_time: i64,
    seen: HashSet<u32>,
}

/// Pure-Rust ownership shard store covering endpoint, exact-peer, relaxed-peer
/// and address-presence keys, time-bounded validity histories, interned owners,
/// lazy timing-wheel expiry, and `SNAPSHOT` omission closure.
pub struct OwnershipShard {
    config: ShardConfig,
    endpoints: ChunkSlab<EndpointEntry, SLAB_SHIFT>,
    endpoint_idx: SlotTable,
    exact_peers: ChunkSlab<ExactPeerEntry, SLAB_SHIFT>,
    exact_peer_idx: SlotTable,
    relaxed_peers: ChunkSlab<RelaxedPeerEntry, SLAB_SHIFT>,
    relaxed_peer_idx: SlotTable,
    intervals: ChunkSlab<IntervalNode, SLAB_SHIFT>,
    wide_times: HashMap<u32, (i64, i64)>,
    connected_remotes: HashMap<u32, RemoteEndpoint>,
    addr_presence: ChunkSlab<AddrEntry, SLAB_SHIFT>,
    addr_idx: SlotTable,
    owners: OwnerTable,
    wheel: ExpiryWheel,
    agent_keys: HashMap<u32, AgentKeys>,
    snapshots: HashMap<u32, SnapshotSession>,
    stats: ShardStats,
    lookup_stats: AtomicLookupStats,
    batch_owner_ids: Vec<u32>,
    batch_agent_ids: Vec<u32>,
}

impl OwnershipShard {
    pub fn new(config: ShardConfig) -> Self {
        Self {
            config,
            endpoints: ChunkSlab::new(),
            endpoint_idx: SlotTable::new(),
            exact_peers: ChunkSlab::new(),
            exact_peer_idx: SlotTable::new(),
            relaxed_peers: ChunkSlab::new(),
            relaxed_peer_idx: SlotTable::new(),
            intervals: ChunkSlab::new(),
            wide_times: HashMap::new(),
            connected_remotes: HashMap::new(),
            addr_presence: ChunkSlab::new(),
            addr_idx: SlotTable::new(),
            owners: OwnerTable::new(),
            wheel: ExpiryWheel::new(),
            agent_keys: HashMap::new(),
            snapshots: HashMap::new(),
            stats: ShardStats::default(),
            lookup_stats: AtomicLookupStats::default(),
            batch_owner_ids: Vec::with_capacity(64),
            batch_agent_ids: Vec::with_capacity(64),
        }
    }

    #[inline]
    pub fn key_count(&self) -> usize {
        self.endpoints.len() + self.exact_peers.len() + self.relaxed_peers.len()
    }

    #[inline]
    pub fn owner_count(&self) -> usize {
        self.owners.meta.len()
    }

    #[inline]
    pub fn interval_count(&self) -> usize {
        self.intervals.len()
    }

    pub fn stats(&self) -> ShardStats {
        let mut s = self.stats;
        s.ambiguous_lookups = self.lookup_stats.load_ambiguous();
        s
    }

    pub fn memory_stats(&self) -> MemoryStats {
        let key_entries_bytes = self.endpoints.allocated_bytes()
            + self.exact_peers.allocated_bytes()
            + self.relaxed_peers.allocated_bytes();
        let key_slots_bytes = self.endpoint_idx.allocated_bytes()
            + self.exact_peer_idx.allocated_bytes()
            + self.relaxed_peer_idx.allocated_bytes();
        let agent_keys_bytes = self.agent_keys.capacity()
            * (size_of::<u32>() + size_of::<AgentKeys>() + 1)
            + self
                .agent_keys
                .values()
                .map(|ak| ak.keys.capacity() * size_of::<u32>())
                .sum::<usize>();
        let sidecars_bytes = self.wide_times.capacity()
            * (size_of::<u32>() + size_of::<(i64, i64)>() + 1)
            + self.connected_remotes.capacity()
                * (size_of::<u32>() + size_of::<RemoteEndpoint>() + 1)
            + self.batch_owner_ids.capacity() * size_of::<u32>()
            + self.batch_agent_ids.capacity() * size_of::<u32>();
        MemoryStats {
            key_entries_bytes,
            key_slots_bytes,
            intervals_bytes: self.intervals.allocated_bytes(),
            owners_bytes: self.owners.owners_bytes(),
            owner_slots_bytes: self.owners.idx.allocated_bytes(),
            agents_bytes: self.owners.agents_bytes(),
            addr_presence_bytes: self.addr_presence.allocated_bytes(),
            addr_slots_bytes: self.addr_idx.allocated_bytes(),
            wheel_bytes: self.wheel.allocated_bytes(),
            agent_keys_bytes,
            sidecars_bytes,
        }
    }

    pub fn owner(&self, owner_id: u32) -> Option<OwnedOwner> {
        self.owners.decode(owner_id)
    }

    pub fn put_workload_identity(
        &mut self,
        partition: u32,
        agent_id: &[u8],
        container_id: &[u8],
        workload_identity: &[u8],
    ) {
        self.owners
            .put_workload_identity(partition, agent_id, container_id, workload_identity);
    }

    pub fn set_late_cutoff(&mut self, cutoff_secs: Option<i64>) {
        self.config.late_cutoff_secs = cutoff_secs;
    }

    pub fn is_address_monitored(&self, partition: u32, ip: [u8; 16]) -> bool {
        let key = AddrKey::new(partition, ip);
        let hash = hash_addr(self.addr_idx.seed(), &key);
        let slab = &self.addr_presence;
        self.addr_idx
            .find(hash, |slot| {
                let entry = slab.get(slot);
                entry.key.partition == key.partition && entry.key.ip == key.ip
            })
            .is_some_and(|slot| slab.get(slot).refs != 0)
    }

    pub fn begin_snapshot(&mut self, agent_id: &[u8], snapshot_time: i64) {
        let agent_idx = self.owners.intern_agent(agent_id);
        self.snapshots.insert(
            agent_idx,
            SnapshotSession {
                snapshot_time,
                seen: HashSet::new(),
            },
        );
    }

    pub fn complete_snapshot(&mut self, agent_id: &[u8]) -> u64 {
        let agent_idx = match self.owners.agent_idx.get(agent_id) {
            Some(&id) => id,
            None => return 0,
        };
        let session = match self.snapshots.remove(&agent_idx) {
            Some(s) => s,
            None => return 0,
        };
        let snapshot_time = session.snapshot_time;
        let tracked = match self.agent_keys.remove(&agent_idx) {
            Some(t) => t.keys,
            None => return 0,
        };

        let mut closed_count = 0u64;
        let mut retained = Vec::new();
        let mut visited = HashSet::new();

        for key_ref in tracked {
            if !visited.insert(key_ref) {
                continue;
            }
            if !self.key_exists(key_ref) {
                continue;
            }
            let was_active = self.key_has_active(key_ref);
            let mut still_active_for_agent = false;
            let mut closed_any = false;
            let mut cur = self.key_head(key_ref);
            let mut earliest_event: Option<i64> = None;

            while cur != EMPTY {
                let node = *self.intervals.get(cur);
                let (first, mut finish) = self.get_times(cur, &node);
                let owner_agent = self.owners.meta(node.owner_id()).agent_idx;
                let mut closed = node.is_closed();

                if owner_agent == agent_idx && !closed {
                    if !session.seen.contains(&key_ref)
                        && first <= snapshot_time
                        && snapshot_time < finish
                    {
                        finish = snapshot_time;
                        closed = true;
                        closed_any = true;
                        self.set_times(cur, first, finish);
                        self.intervals.get_mut(cur).set_closed();
                        closed_count += 1;
                    } else {
                        still_active_for_agent = true;
                    }
                }
                let next_at = if closed {
                    finish.saturating_add(self.config.horizon_secs)
                } else {
                    finish
                };
                earliest_event = Some(match earliest_event {
                    Some(prev) => prev.min(next_at),
                    None => next_at,
                });
                cur = node.next;
            }

            if closed_any {
                let now_active = self.recompute_has_active(key_ref);
                if was_active && !now_active {
                    let (part, ip) = self.key_partition_ip(key_ref);
                    self.addr_dec_socket(part, ip);
                }
                if let Some(at) = earliest_event {
                    self.ensure_queued(key_ref, at);
                }
            }
            if still_active_for_agent {
                retained.push(key_ref);
            }
        }

        if !retained.is_empty() {
            let active_estimate = retained.len();
            self.agent_keys.insert(
                agent_idx,
                AgentKeys {
                    keys: retained,
                    active_estimate,
                },
            );
        }
        self.stats.snapshot_omitted_closed += closed_count;
        closed_count
    }

    /// Decode and apply one `SRO1` wire batch with zero per-event heap allocation.
    pub fn apply_wire_batch(&mut self, buf: &[u8]) -> Result<BatchSummary, String> {
        let mut reader = Reader::new(buf);
        let header = reader.read_header().map_err(|e| e.to_string())?;

        // Decode owner dictionary once; borrow slices until we intern against the
        // first event's partition (single partition per owner in typical batches).
        let mut raw_owners = Vec::with_capacity(header.owner_count as usize);
        for _ in 0..header.owner_count {
            raw_owners.push(reader.read_owner().map_err(|e| e.to_string())?);
        }

        self.batch_owner_ids.clear();
        self.batch_agent_ids.clear();
        self.batch_owner_ids.reserve(raw_owners.len());
        self.batch_agent_ids.reserve(raw_owners.len());

        // Fast path: intern all owners under the default partition 1 if no workload
        // cache exists; otherwise lazily resolve per event partition.
        let use_cache = !self.owners.workload_cache.is_empty();
        if !use_cache {
            for owner in &raw_owners {
                let id = self.owners.intern(0, owner).map_err(|e| e.to_string())?;
                let agent_idx = self.owners.meta(id).agent_idx;
                self.batch_owner_ids.push(id);
                self.batch_agent_ids.push(agent_idx);
            }
        } else {
            self.batch_owner_ids.resize(raw_owners.len(), EMPTY);
            self.batch_agent_ids.resize(raw_owners.len(), EMPTY);
        }

        let mut min_seen = i64::MAX;
        let mut max_seen = i64::MIN;

        for _ in 0..header.event_count {
            let ev = reader
                .read_event(header.owner_count)
                .map_err(|e| e.to_string())?;
            if ev.last_seen < min_seen {
                min_seen = ev.last_seen;
            }
            if ev.last_seen > max_seen {
                max_seen = ev.last_seen;
            }
            let (owner_id, agent_idx) = if matches!(ev.op, LeaseOp::AddrOpen | LeaseOp::AddrClose) {
                (0, 0)
            } else if !use_cache {
                (
                    self.batch_owner_ids[ev.owner_idx as usize],
                    self.batch_agent_ids[ev.owner_idx as usize],
                )
            } else {
                let part = event_partition(&ev.key);
                let owner = &raw_owners[ev.owner_idx as usize];
                let id = self.owners.intern(part, owner).map_err(|e| e.to_string())?;
                let a = self.owners.meta(id).agent_idx;
                (id, a)
            };
            self.apply_decoded_event(&ev, owner_id, agent_idx)?;
        }

        if reader.remaining() != 0 {
            return Err(WireError::TrailingBytes.to_string());
        }

        if header.event_count == 0 {
            min_seen = 0;
            max_seen = 0;
        }

        Ok(BatchSummary {
            batch_seq: header.batch_seq,
            event_count: header.event_count as usize,
            min_seen,
            max_seen,
            snapshot_complete: header.snapshot_complete(),
        })
    }

    /// Apply a single structured event (used by direct Rust callers and tests).
    pub fn apply_event(&mut self, owner: &OwnerInput<'_>, ev: &WireEvent) -> Result<bool, String> {
        let (owner_id, agent_idx) = if matches!(ev.op, LeaseOp::AddrOpen | LeaseOp::AddrClose) {
            (0, 0)
        } else {
            let part = event_partition(&ev.key);
            let id = self.owners.intern(part, owner).map_err(|e| e.to_string())?;
            let a = self.owners.meta(id).agent_idx;
            (id, a)
        };
        self.apply_decoded_event(ev, owner_id, agent_idx)
    }

    fn apply_decoded_event(
        &mut self,
        ev: &WireEvent,
        owner_id: u32,
        agent_idx: u32,
    ) -> Result<bool, String> {
        self.stats.applied_events += 1;
        match ev.op {
            LeaseOp::AddrOpen => {
                if let EventKey::Address(k) = ev.key {
                    self.addr_inc_lease(k.partition, k.ip);
                }
                return Ok(true);
            }
            LeaseOp::AddrClose => {
                if let EventKey::Address(k) = ev.key {
                    self.addr_dec_lease(k.partition, k.ip);
                }
                return Ok(true);
            }
            _ => {}
        }

        let finish = if ev.closed {
            ev.last_seen.max(ev.first_seen)
        } else {
            ev.last_seen.saturating_add(ev.ttl_seconds as i64)
        };

        let prune_cutoff = self
            .config
            .prune_before
            .unwrap_or_else(|| -self.config.horizon_secs);
        if finish < prune_cutoff {
            return Ok(true);
        }

        let (key_ref, is_new_key) = match self.find_key_event(&ev.key) {
            Some(kr) => (kr, false),
            None => {
                if !self.allow_budget(ev.connected, true) {
                    return Ok(false);
                }
                (self.insert_key_event(&ev.key), true)
            }
        };

        if ev.op == LeaseOp::Snapshot
            && let Some(session) = self.snapshots.get_mut(&agent_idx)
        {
            session.seen.insert(key_ref);
        }

        let was_active = !is_new_key && self.key_has_active(key_ref);
        let head = self.key_head(key_ref);
        let mut count = 0usize;
        let mut found_idx = EMPTY;
        let mut cur = head;

        while cur != EMPTY {
            let node = *self.intervals.get(cur);
            if node.lease_id == ev.lease_id {
                found_idx = cur;
                break;
            }
            count += 1;
            cur = node.next;
        }

        let mut added_active_for_agent = false;
        let mut closed_for_agent = false;

        if found_idx != EMPTY {
            let mut node = *self.intervals.get(found_idx);
            let (existing_first, existing_finish) = self.get_times(found_idx, &node);
            if existing_first != ev.first_seen {
                return Err("lease_id_first_seen_mismatch".into());
            }
            let existing_owner = node.owner_id();
            if existing_owner != owner_id {
                let old_meta = self.owners.meta(existing_owner);
                let new_meta = self.owners.meta(owner_id);
                if ev.op == LeaseOp::Open
                    && old_meta.agent_idx == new_meta.agent_idx
                    && old_meta.pid == new_meta.pid
                {
                    node.set_owner_id(owner_id);
                    self.stats.owner_enrichments += 1;
                } else {
                    return Err("lease_id_owner_mismatch".into());
                }
            }

            let was_node_closed = node.is_closed();
            let new_finish = if was_node_closed {
                if ev.closed {
                    self.stats.duplicate_closes += 1;
                } else {
                    self.stats.stale_reopens_ignored += 1;
                }
                existing_finish
            } else if ev.closed {
                node.set_closed();
                closed_for_agent = true;
                if let Some(cutoff) = self.config.late_cutoff_secs
                    && existing_first <= cutoff
                    && finish < existing_finish
                {
                    self.stats.late_conflicts += 1;
                }
                finish
            } else {
                existing_finish.max(finish)
            };

            *self.intervals.get_mut(found_idx) = node;
            self.set_times(found_idx, existing_first, new_finish);
            if let Some(remote) = ev.remote {
                self.connected_remotes.insert(found_idx, remote);
                self.intervals.get_mut(found_idx).owner_meta |= INTERVAL_FLAG_HAS_REMOTE;
            }
        } else {
            if !self.allow_budget(ev.connected, false) {
                if is_new_key {
                    self.remove_empty_key(key_ref);
                }
                return Ok(false);
            }

            if count >= self.config.history_cap && self.config.history_cap > 0 {
                let evict_cutoff =
                    prune_cutoff.max(ev.last_seen.saturating_sub(self.config.horizon_secs));
                self.evict_one_interval(key_ref, evict_cutoff);
            }

            // Check overlap with a different owner for late-conflict accounting.
            if count > 0
                && let Some(cutoff) = self.config.late_cutoff_secs
                && ev.first_seen <= cutoff
            {
                let mut scan = self.key_head(key_ref);
                while scan != EMPTY {
                    let n = *self.intervals.get(scan);
                    if n.owner_id() != owner_id {
                        let (nf, nfin) = self.get_times(scan, &n);
                        if ev.first_seen < nfin && nf < finish {
                            self.stats.late_conflicts += 1;
                            break;
                        }
                    }
                    scan = n.next;
                }
            }

            let mut owner_meta = owner_id & OWNER_ID_MASK;
            if ev.closed {
                owner_meta |= INTERVAL_FLAG_CLOSED;
            }
            if ev.connected {
                owner_meta |= INTERVAL_FLAG_CONNECTED;
            }
            if ev.remote.is_some() {
                owner_meta |= INTERVAL_FLAG_HAS_REMOTE;
            }
            let (first_i32, finish_i32, is_wide) = self.pack_times(ev.first_seen, finish);
            let old_head = self.key_head(key_ref);
            let idx = self.intervals.alloc(IntervalNode {
                lease_id: ev.lease_id,
                first: first_i32,
                finish: finish_i32,
                owner_meta,
                next: old_head,
            });
            if is_wide {
                self.wide_times.insert(idx, (ev.first_seen, finish));
            }
            if let Some(remote) = ev.remote {
                self.connected_remotes.insert(idx, remote);
            }
            self.set_key_head(key_ref, idx);
            if !ev.closed {
                added_active_for_agent = true;
            }
        }

        let now_active = if ev.closed {
            self.recompute_has_active(key_ref)
        } else {
            self.set_key_flag(key_ref, KEY_FLAG_HAS_ACTIVE, true);
            true
        };

        if !was_active && now_active {
            let (part, ip) = self.key_partition_ip(key_ref);
            self.addr_inc_socket(part, ip);
        } else if was_active && !now_active {
            let (part, ip) = self.key_partition_ip(key_ref);
            self.addr_dec_socket(part, ip);
        }

        if added_active_for_agent {
            self.track_agent_key(agent_idx, key_ref);
        } else if closed_for_agent {
            self.note_agent_key_closed(agent_idx);
        }

        let wheel_at = if ev.closed {
            finish.saturating_add(self.config.horizon_secs)
        } else {
            finish
        };
        self.ensure_queued(key_ref, wheel_at);
        Ok(true)
    }

    /// Time-T lookup using the configured skew tolerance.
    #[inline]
    pub fn lookup(&self, key: &LookupKey, time: i64) -> LookupOutcome {
        self.lookup_with_skew(key, time, self.config.skew_secs)
    }

    /// Time-T lookup with an explicit skew tolerance (`0` for exact boundaries).
    pub fn lookup_with_skew(&self, key: &LookupKey, time: i64, skew: i64) -> LookupOutcome {
        let Some(key_ref) = self.find_lookup_key(key) else {
            return LookupOutcome::NotFound;
        };
        let mut cur = self.key_head(key_ref);
        let mut best: Option<(u32, i64, i64, bool, bool, Option<RemoteEndpoint>)> = None;
        let mut tied = false;
        let mut seen_inline = [EMPTY; 8];
        let mut seen_len = 0usize;
        let mut seen_overflow: Vec<u32> = Vec::new();

        while cur != EMPTY {
            let node = *self.intervals.get(cur);
            let (first, finish) = self.get_times(cur, &node);
            if first.saturating_sub(skew) <= time && time < finish.saturating_add(skew) {
                let owner_id = node.owner_id();
                let already_seen = if seen_len <= seen_inline.len() {
                    seen_inline[..seen_len].contains(&owner_id)
                } else {
                    seen_inline.contains(&owner_id) || seen_overflow.contains(&owner_id)
                };
                if !already_seen {
                    if seen_len < seen_inline.len() {
                        seen_inline[seen_len] = owner_id;
                    } else {
                        seen_overflow.push(owner_id);
                    }
                    seen_len += 1;
                }
                let remote = if node.has_remote() {
                    self.connected_remotes.get(&cur).copied()
                } else {
                    None
                };
                match best {
                    None => {
                        best = Some((
                            owner_id,
                            first,
                            finish,
                            node.is_closed(),
                            node.is_connected(),
                            remote,
                        ));
                    }
                    Some((best_owner, best_first, _, _, _, _)) => {
                        if best_owner != owner_id {
                            match self.compare_owner_order(owner_id, first, best_owner, best_first)
                            {
                                Ordering::Greater => {
                                    best = Some((
                                        owner_id,
                                        first,
                                        finish,
                                        node.is_closed(),
                                        node.is_connected(),
                                        remote,
                                    ));
                                    tied = false;
                                }
                                Ordering::Equal => {
                                    tied = true;
                                }
                                Ordering::Less => {}
                            }
                        }
                    }
                }
            }
            cur = node.next;
        }

        let Some((owner_id, first_seen, finish, closed, connected, remote)) = best else {
            return LookupOutcome::NotFound;
        };
        if seen_len > 1 {
            self.lookup_stats.inc_ambiguous();
        }
        let competing = seen_len.saturating_sub(1) as u32;
        if tied {
            LookupOutcome::AmbiguousTie {
                competing_owners: competing,
            }
        } else {
            LookupOutcome::Found {
                owner_id,
                first_seen,
                finish,
                closed,
                connected,
                remote,
                ambiguous: seen_len > 1,
                competing_owners: competing,
            }
        }
    }

    /// Batched lookup reusing the caller's output buffer.
    pub fn lookup_batch(
        &self,
        queries: &[(LookupKey, i64)],
        skew: i64,
        out: &mut Vec<LookupOutcome>,
    ) {
        out.clear();
        out.reserve(queries.len());
        for (key, time) in queries {
            out.push(self.lookup_with_skew(key, *time, skew));
        }
    }

    /// Current validity history depth for a key (0 if absent).
    pub fn history_depth(&self, key: &LookupKey) -> usize {
        let Some(key_ref) = self.find_lookup_key(key) else {
            return 0;
        };
        let mut depth = 0usize;
        let mut cur = self.key_head(key_ref);
        while cur != EMPTY {
            depth += 1;
            cur = self.intervals.get(cur).next;
        }
        depth
    }

    /// Advance logical clock through `now_secs`, expiring leases and dropping
    /// intervals past the history horizon using the lazy timing wheel.
    pub fn advance_time(&mut self, now_secs: i64) {
        let mut due = Vec::new();
        match self.wheel.last_now {
            Some(prev) if now_secs < prev => return,
            Some(prev) if now_secs - prev < WHEEL_SLOTS as i64 => {
                for tick in (prev + 1)..=now_secs {
                    self.wheel.drain_slot(ExpiryWheel::slot_for(tick), &mut due);
                }
            }
            _ => {
                for slot in 0..WHEEL_SLOTS {
                    self.wheel.drain_slot(slot, &mut due);
                }
            }
        }
        self.wheel.last_now = Some(now_secs);

        let horizon = self.config.horizon_secs;
        for key_ref in due {
            if !self.key_exists(key_ref) {
                continue;
            }
            self.set_key_flag(key_ref, KEY_FLAG_WHEEL_QUEUED, false);
            let was_active = self.key_has_active(key_ref);
            let mut prev = EMPTY;
            let mut cur = self.key_head(key_ref);
            let mut earliest_next: Option<i64> = None;

            while cur != EMPTY {
                let mut node = *self.intervals.get(cur);
                let next = node.next;
                let (_first, finish) = self.get_times(cur, &node);
                let mut closed = node.is_closed();

                if !closed && finish <= now_secs {
                    closed = true;
                    node.set_closed();
                    self.intervals.get_mut(cur).set_closed();
                    self.stats.expired_leases += 1;
                    let agent_idx = self.owners.meta(node.owner_id()).agent_idx;
                    self.note_agent_key_closed(agent_idx);
                }

                if closed && finish.saturating_add(horizon) <= now_secs {
                    if prev == EMPTY {
                        self.set_key_head(key_ref, next);
                    } else {
                        self.intervals.get_mut(prev).next = next;
                    }
                    if node.has_remote() {
                        self.connected_remotes.remove(&cur);
                    }
                    self.wide_times.remove(&cur);
                    self.intervals.free(cur);
                    cur = next;
                    continue;
                }

                let event_at = if closed {
                    finish.saturating_add(horizon)
                } else {
                    finish
                };
                earliest_next = Some(match earliest_next {
                    Some(existing) => existing.min(event_at),
                    None => event_at,
                });
                prev = cur;
                cur = next;
            }

            let now_active = self.recompute_has_active(key_ref);
            if was_active && !now_active {
                let (part, ip) = self.key_partition_ip(key_ref);
                self.addr_dec_socket(part, ip);
            }

            if self.key_head(key_ref) == EMPTY {
                self.remove_empty_key(key_ref);
                self.stats.expired_keys += 1;
            } else if let Some(at) = earliest_next {
                self.ensure_queued(key_ref, at);
            }
        }
    }

    fn compare_owner_order(
        &self,
        owner_a: u32,
        first_a: i64,
        owner_b: u32,
        first_b: i64,
    ) -> Ordering {
        let ma = self.owners.meta(owner_a);
        let mb = self.owners.meta(owner_b);
        let ca = (ma.flags & OWNER_FLAG_HAS_CONTAINER) != 0;
        let cb = (mb.flags & OWNER_FLAG_HAS_CONTAINER) != 0;
        match ca.cmp(&cb) {
            Ordering::Equal => {}
            ord => return ord,
        }
        match first_a.cmp(&first_b) {
            Ordering::Equal => {}
            ord => return ord,
        }
        // Smaller agent_id and smaller pid win (reverse cmp so Greater means winner).
        match self
            .owners
            .agent_bytes(mb.agent_idx)
            .cmp(self.owners.agent_bytes(ma.agent_idx))
        {
            Ordering::Equal => {}
            ord => return ord,
        }
        mb.pid.cmp(&ma.pid)
    }

    fn allow_budget(&mut self, connected: bool, is_new_key: bool) -> bool {
        if self.config.max_entries == usize::MAX && self.config.max_bytes == usize::MAX {
            return true;
        }
        let reserve_entries = if connected && self.config.max_entries != usize::MAX {
            (self.config.max_entries as u128 * self.config.bound_reserve_bps as u128 / 10_000)
                as usize
        } else {
            0
        };
        let entry_limit = self.config.max_entries.saturating_sub(reserve_entries);
        let projected_entries = self.key_count() + usize::from(is_new_key);
        if projected_entries > entry_limit {
            if connected {
                self.stats.budget_refusals_connected += 1;
            } else {
                self.stats.budget_refusals_bound += 1;
            }
            return false;
        }

        if self.config.max_bytes != usize::MAX {
            let reserve_bytes = if connected {
                (self.config.max_bytes as u128 * self.config.bound_reserve_bps as u128 / 10_000)
                    as usize
            } else {
                0
            };
            let byte_limit = self.config.max_bytes.saturating_sub(reserve_bytes);
            let growth = if is_new_key {
                size_of::<ExactPeerEntry>()
                    + size_of::<IntervalNode>()
                    + self.endpoint_idx.projected_growth_bytes()
            } else {
                size_of::<IntervalNode>()
            };
            if self
                .memory_stats()
                .total_allocated_bytes()
                .saturating_add(growth)
                > byte_limit
            {
                if connected {
                    self.stats.budget_refusals_connected += 1;
                } else {
                    self.stats.budget_refusals_bound += 1;
                }
                return false;
            }
        }
        true
    }

    fn evict_one_interval(&mut self, key_ref: u32, prune_cutoff: i64) {
        let mut prev = EMPTY;
        let mut cur = self.key_head(key_ref);
        let mut victim_beyond: Option<(u32, u32, i64)> = None;
        let mut victim_any: Option<(u32, u32, i64, i64)> = None;

        while cur != EMPTY {
            let node = *self.intervals.get(cur);
            let (first, finish) = self.get_times(cur, &node);
            if finish < prune_cutoff {
                match victim_beyond {
                    None => victim_beyond = Some((prev, cur, finish)),
                    Some((_, _, bf)) if finish < bf => victim_beyond = Some((prev, cur, finish)),
                    _ => {}
                }
            }
            match victim_any {
                None => victim_any = Some((prev, cur, finish, first)),
                Some((_, _, bf, bfirst)) if (finish, first) < (bf, bfirst) => {
                    victim_any = Some((prev, cur, finish, first));
                }
                _ => {}
            }
            prev = cur;
            cur = node.next;
        }

        let (v_prev, v_idx, counted) = if let Some((p, idx, _)) = victim_beyond {
            (p, idx, false)
        } else if let Some((p, idx, _, _)) = victim_any {
            (p, idx, true)
        } else {
            return;
        };

        let victim = *self.intervals.get(v_idx);
        if v_prev == EMPTY {
            self.set_key_head(key_ref, victim.next);
        } else {
            self.intervals.get_mut(v_prev).next = victim.next;
        }
        if victim.has_remote() {
            self.connected_remotes.remove(&v_idx);
        }
        self.wide_times.remove(&v_idx);
        self.intervals.free(v_idx);
        if counted {
            self.stats.history_evicted += 1;
        }
    }

    fn track_agent_key(&mut self, agent_idx: u32, key_ref: u32) {
        let entry = self
            .agent_keys
            .entry(agent_idx)
            .or_insert_with(AgentKeys::new);
        entry.keys.push(key_ref);
        entry.active_estimate += 1;
    }

    fn note_agent_key_closed(&mut self, agent_idx: u32) {
        let should_compact = if let Some(entry) = self.agent_keys.get_mut(&agent_idx) {
            entry.active_estimate = entry.active_estimate.saturating_sub(1);
            entry.keys.len() > entry.active_estimate.saturating_mul(2).saturating_add(128)
        } else {
            false
        };
        if should_compact {
            self.compact_agent_keys(agent_idx);
        }
    }

    fn compact_agent_keys(&mut self, agent_idx: u32) {
        let Some(mut entry) = self.agent_keys.remove(&agent_idx) else {
            return;
        };
        let mut seen = HashSet::new();
        let mut retained = Vec::with_capacity(entry.active_estimate);
        for key_ref in entry.keys.drain(..) {
            if !seen.insert(key_ref) || !self.key_exists(key_ref) {
                continue;
            }
            let mut cur = self.key_head(key_ref);
            let mut active = false;
            while cur != EMPTY {
                let node = self.intervals.get(cur);
                if !node.is_closed() && self.owners.meta(node.owner_id()).agent_idx == agent_idx {
                    active = true;
                    break;
                }
                cur = node.next;
            }
            if active {
                retained.push(key_ref);
            }
        }
        if !retained.is_empty() {
            let active_estimate = retained.len();
            self.agent_keys.insert(
                agent_idx,
                AgentKeys {
                    keys: retained,
                    active_estimate,
                },
            );
        }
    }

    #[inline]
    fn pack_times(&self, first: i64, finish: i64) -> (i32, i32, bool) {
        let f_off = first.checked_sub(self.config.epoch_secs);
        let e_off = finish.checked_sub(self.config.epoch_secs);
        if let (Some(fo), Some(eo)) = (f_off, e_off)
            && let (Ok(fi), Ok(ei)) = (i32::try_from(fo), i32::try_from(eo))
            && !(fi == i32::MIN && ei == i32::MIN)
        {
            return (fi, ei, false);
        }
        (i32::MIN, i32::MIN, true)
    }

    #[inline]
    fn get_times(&self, idx: u32, node: &IntervalNode) -> (i64, i64) {
        if node.first == i32::MIN
            && node.finish == i32::MIN
            && let Some(&pair) = self.wide_times.get(&idx)
        {
            return pair;
        }
        (
            self.config.epoch_secs + node.first as i64,
            self.config.epoch_secs + node.finish as i64,
        )
    }

    #[inline]
    fn set_times(&mut self, idx: u32, first: i64, finish: i64) {
        let (fi, ei, wide) = self.pack_times(first, finish);
        let node = self.intervals.get_mut(idx);
        node.first = fi;
        node.finish = ei;
        if wide {
            self.wide_times.insert(idx, (first, finish));
        } else {
            self.wide_times.remove(&idx);
        }
    }

    #[inline]
    fn pack_key_ref(family: u32, slot: u32) -> u32 {
        (family << KEY_FAMILY_SHIFT) | (slot & KEY_SLOT_MASK)
    }

    #[inline]
    fn unpack_key_ref(key_ref: u32) -> (u32, u32) {
        (key_ref >> KEY_FAMILY_SHIFT, key_ref & KEY_SLOT_MASK)
    }

    fn find_key_event(&self, key: &EventKey) -> Option<u32> {
        match key {
            EventKey::Endpoint(k) => self.find_endpoint(k),
            EventKey::ExactPeer(k) => self.find_exact(k),
            EventKey::RelaxedPeer(k) => self.find_relaxed(k),
            EventKey::Address(_) => None,
        }
    }

    fn find_lookup_key(&self, key: &LookupKey) -> Option<u32> {
        match key {
            LookupKey::Endpoint(k) => self.find_endpoint(k),
            LookupKey::ExactPeer(k) => self.find_exact(k),
            LookupKey::RelaxedPeer(k) => self.find_relaxed(k),
        }
    }

    #[inline]
    fn find_endpoint(&self, k: &EndpointKey) -> Option<u32> {
        let h = hash_endpoint(self.endpoint_idx.seed(), k);
        let slab = &self.endpoints;
        self.endpoint_idx
            .find(h, |slot| slab.get(slot).key.same_identity(k))
            .map(|slot| Self::pack_key_ref(KEY_FAM_ENDPOINT, slot))
    }

    #[inline]
    fn find_exact(&self, k: &ExactPeerKey) -> Option<u32> {
        let h = hash_exact(self.exact_peer_idx.seed(), k);
        let slab = &self.exact_peers;
        self.exact_peer_idx
            .find(h, |slot| slab.get(slot).key.same_identity(k))
            .map(|slot| Self::pack_key_ref(KEY_FAM_EXACT, slot))
    }

    #[inline]
    fn find_relaxed(&self, k: &RelaxedPeerKey) -> Option<u32> {
        let h = hash_relaxed(self.relaxed_peer_idx.seed(), k);
        let slab = &self.relaxed_peers;
        self.relaxed_peer_idx
            .find(h, |slot| slab.get(slot).key.same_identity(k))
            .map(|slot| Self::pack_key_ref(KEY_FAM_RELAXED, slot))
    }

    fn insert_key_event(&mut self, key: &EventKey) -> u32 {
        match *key {
            EventKey::Endpoint(k) => {
                let slot = self.endpoints.alloc(EndpointEntry {
                    key: k,
                    hist_head: EMPTY,
                });
                let seed = self.endpoint_idx.seed();
                let h = hash_endpoint(seed, &k);
                let slab = &self.endpoints;
                self.endpoint_idx
                    .insert(h, slot, |s| hash_endpoint(seed, &slab.get(s).key));
                Self::pack_key_ref(KEY_FAM_ENDPOINT, slot)
            }
            EventKey::ExactPeer(k) => {
                let slot = self.exact_peers.alloc(ExactPeerEntry {
                    key: k,
                    hist_head: EMPTY,
                });
                let seed = self.exact_peer_idx.seed();
                let h = hash_exact(seed, &k);
                let slab = &self.exact_peers;
                self.exact_peer_idx
                    .insert(h, slot, |s| hash_exact(seed, &slab.get(s).key));
                Self::pack_key_ref(KEY_FAM_EXACT, slot)
            }
            EventKey::RelaxedPeer(k) => {
                let slot = self.relaxed_peers.alloc(RelaxedPeerEntry {
                    key: k,
                    hist_head: EMPTY,
                });
                let seed = self.relaxed_peer_idx.seed();
                let h = hash_relaxed(seed, &k);
                let slab = &self.relaxed_peers;
                self.relaxed_peer_idx
                    .insert(h, slot, |s| hash_relaxed(seed, &slab.get(s).key));
                Self::pack_key_ref(KEY_FAM_RELAXED, slot)
            }
            EventKey::Address(_) => unreachable!("address events handled before key insert"),
        }
    }

    fn remove_empty_key(&mut self, key_ref: u32) {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        match fam {
            KEY_FAM_ENDPOINT => {
                let k = self.endpoints.get(slot).key;
                let seed = self.endpoint_idx.seed();
                let h = hash_endpoint(seed, &k);
                let slab = &self.endpoints;
                self.endpoint_idx.remove(
                    h,
                    |s| s == slot,
                    |s| hash_endpoint(seed, &slab.get(s).key),
                );
                self.endpoints.free(slot);
            }
            KEY_FAM_EXACT => {
                let k = self.exact_peers.get(slot).key;
                let seed = self.exact_peer_idx.seed();
                let h = hash_exact(seed, &k);
                let slab = &self.exact_peers;
                self.exact_peer_idx.remove(
                    h,
                    |s| s == slot,
                    |s| hash_exact(seed, &slab.get(s).key),
                );
                self.exact_peers.free(slot);
            }
            _ => {
                let k = self.relaxed_peers.get(slot).key;
                let seed = self.relaxed_peer_idx.seed();
                let h = hash_relaxed(seed, &k);
                let slab = &self.relaxed_peers;
                self.relaxed_peer_idx.remove(
                    h,
                    |s| s == slot,
                    |s| hash_relaxed(seed, &slab.get(s).key),
                );
                self.relaxed_peers.free(slot);
            }
        }
    }

    #[inline]
    fn key_exists(&self, key_ref: u32) -> bool {
        self.key_head(key_ref) != EMPTY
    }

    #[inline]
    fn key_head(&self, key_ref: u32) -> u32 {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        match fam {
            KEY_FAM_ENDPOINT => self.endpoints.get(slot).hist_head,
            KEY_FAM_EXACT => self.exact_peers.get(slot).hist_head,
            _ => self.relaxed_peers.get(slot).hist_head,
        }
    }

    #[inline]
    fn set_key_head(&mut self, key_ref: u32, head: u32) {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        match fam {
            KEY_FAM_ENDPOINT => self.endpoints.get_mut(slot).hist_head = head,
            KEY_FAM_EXACT => self.exact_peers.get_mut(slot).hist_head = head,
            _ => self.relaxed_peers.get_mut(slot).hist_head = head,
        }
    }

    #[inline]
    fn key_flags(&self, key_ref: u32) -> u8 {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        match fam {
            KEY_FAM_ENDPOINT => self.endpoints.get(slot).key.flags,
            KEY_FAM_EXACT => self.exact_peers.get(slot).key.flags,
            _ => self.relaxed_peers.get(slot).key.flags,
        }
    }

    #[inline]
    fn set_key_flag(&mut self, key_ref: u32, flag: u8, on: bool) {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        let flags = match fam {
            KEY_FAM_ENDPOINT => &mut self.endpoints.get_mut(slot).key.flags,
            KEY_FAM_EXACT => &mut self.exact_peers.get_mut(slot).key.flags,
            _ => &mut self.relaxed_peers.get_mut(slot).key.flags,
        };
        if on {
            *flags |= flag;
        } else {
            *flags &= !flag;
        }
    }

    #[inline]
    fn key_has_active(&self, key_ref: u32) -> bool {
        (self.key_flags(key_ref) & KEY_FLAG_HAS_ACTIVE) != 0
    }

    fn recompute_has_active(&mut self, key_ref: u32) -> bool {
        let mut cur = self.key_head(key_ref);
        let mut active = false;
        while cur != EMPTY {
            let node = self.intervals.get(cur);
            if !node.is_closed() {
                active = true;
                break;
            }
            cur = node.next;
        }
        self.set_key_flag(key_ref, KEY_FLAG_HAS_ACTIVE, active);
        active
    }

    #[inline]
    fn key_partition_ip(&self, key_ref: u32) -> (u32, [u8; 16]) {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        match fam {
            KEY_FAM_ENDPOINT => {
                let k = &self.endpoints.get(slot).key;
                (k.partition, k.ip)
            }
            KEY_FAM_EXACT => {
                let k = &self.exact_peers.get(slot).key;
                (k.partition, k.ip)
            }
            _ => {
                let k = &self.relaxed_peers.get(slot).key;
                (k.partition, k.ip)
            }
        }
    }

    #[inline]
    fn ensure_queued(&mut self, key_ref: u32, at: i64) {
        if (self.key_flags(key_ref) & KEY_FLAG_WHEEL_QUEUED) == 0 {
            self.set_key_flag(key_ref, KEY_FLAG_WHEEL_QUEUED, true);
            self.wheel.push(key_ref, at);
        }
    }

    fn addr_inc_socket(&mut self, partition: u32, ip: [u8; 16]) {
        let key = AddrKey::new(partition, ip);
        let h = hash_addr(self.addr_idx.seed(), &key);
        let slab = &self.addr_presence;
        if let Some(slot) = self.addr_idx.find(h, |s| {
            let e = slab.get(s);
            e.key.partition == key.partition && e.key.ip == key.ip
        }) {
            let refs = &mut self.addr_presence.get_mut(slot).refs;
            let sock = *refs & ADDR_SOCKET_MASK;
            if sock < ADDR_SOCKET_MASK {
                *refs = (*refs & !ADDR_SOCKET_MASK) | (sock + 1);
            }
            return;
        }
        let slot = self.addr_presence.alloc(AddrEntry { key, refs: 1 });
        let seed = self.addr_idx.seed();
        let slab = &self.addr_presence;
        self.addr_idx
            .insert(h, slot, |s| hash_addr(seed, &slab.get(s).key));
    }

    fn addr_dec_socket(&mut self, partition: u32, ip: [u8; 16]) {
        let key = AddrKey::new(partition, ip);
        let seed = self.addr_idx.seed();
        let h = hash_addr(seed, &key);
        let slab = &self.addr_presence;
        let Some(slot) = self.addr_idx.find(h, |s| {
            let e = slab.get(s);
            e.key.partition == key.partition && e.key.ip == key.ip
        }) else {
            return;
        };
        let refs = self.addr_presence.get(slot).refs;
        let sock = (refs & ADDR_SOCKET_MASK).saturating_sub(1);
        let next = (refs & !ADDR_SOCKET_MASK) | sock;
        if next == 0 {
            let slab = &self.addr_presence;
            self.addr_idx
                .remove(h, |s| s == slot, |s| hash_addr(seed, &slab.get(s).key));
            self.addr_presence.free(slot);
        } else {
            self.addr_presence.get_mut(slot).refs = next;
        }
    }

    fn addr_inc_lease(&mut self, partition: u32, ip: [u8; 16]) {
        let key = AddrKey::new(partition, ip);
        let h = hash_addr(self.addr_idx.seed(), &key);
        let slab = &self.addr_presence;
        if let Some(slot) = self.addr_idx.find(h, |s| {
            let e = slab.get(s);
            e.key.partition == key.partition && e.key.ip == key.ip
        }) {
            let refs = &mut self.addr_presence.get_mut(slot).refs;
            let leases = *refs >> ADDR_LEASE_SHIFT;
            if leases < ADDR_LEASE_MAX {
                *refs = (*refs & ADDR_SOCKET_MASK) | ((leases + 1) << ADDR_LEASE_SHIFT);
            }
            return;
        }
        let slot = self.addr_presence.alloc(AddrEntry {
            key,
            refs: 1 << ADDR_LEASE_SHIFT,
        });
        let seed = self.addr_idx.seed();
        let slab = &self.addr_presence;
        self.addr_idx
            .insert(h, slot, |s| hash_addr(seed, &slab.get(s).key));
    }

    fn addr_dec_lease(&mut self, partition: u32, ip: [u8; 16]) {
        let key = AddrKey::new(partition, ip);
        let seed = self.addr_idx.seed();
        let h = hash_addr(seed, &key);
        let slab = &self.addr_presence;
        let Some(slot) = self.addr_idx.find(h, |s| {
            let e = slab.get(s);
            e.key.partition == key.partition && e.key.ip == key.ip
        }) else {
            return;
        };
        let refs = self.addr_presence.get(slot).refs;
        let leases = (refs >> ADDR_LEASE_SHIFT).saturating_sub(1);
        let next = (refs & ADDR_SOCKET_MASK) | (leases << ADDR_LEASE_SHIFT);
        if next == 0 {
            let slab = &self.addr_presence;
            self.addr_idx
                .remove(h, |s| s == slot, |s| hash_addr(seed, &slab.get(s).key));
            self.addr_presence.free(slot);
        } else {
            self.addr_presence.get_mut(slot).refs = next;
        }
    }
}

#[inline]
fn event_partition(key: &EventKey) -> u32 {
    match key {
        EventKey::Endpoint(k) => k.partition,
        EventKey::ExactPeer(k) => k.partition,
        EventKey::RelaxedPeer(k) => k.partition,
        EventKey::Address(k) => k.partition,
    }
}

#[inline]
fn hash_endpoint(seed: u64, k: &EndpointKey) -> u64 {
    let mut h = hash_ip(seed, &k.ip);
    h ^= (k.partition as u64) | ((k.port as u64) << 32) | ((k.proto as u64) << 48);
    mix64(h)
}

#[inline]
fn hash_exact(seed: u64, k: &ExactPeerKey) -> u64 {
    let mut h = hash_ip(seed, &k.ip);
    h = hash_ip(h, &k.remote_ip);
    h ^= (k.partition as u64)
        | ((k.port as u64) << 32)
        | ((k.remote_port as u64) << 48) ^ ((k.proto as u64) << 56);
    mix64(h)
}

#[inline]
fn hash_relaxed(seed: u64, k: &RelaxedPeerKey) -> u64 {
    let mut h = hash_ip(seed, &k.ip);
    h = hash_ip(h, &k.remote_ip);
    h ^= (k.partition as u64) | ((k.remote_port as u64) << 32) | ((k.proto as u64) << 48);
    mix64(h)
}

#[inline]
fn hash_addr(seed: u64, k: &AddrKey) -> u64 {
    let h = hash_ip(seed, &k.ip) ^ (k.partition as u64);
    mix64(h)
}
