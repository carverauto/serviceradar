// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Compact in-memory endpoint ownership shard store.
//!
//! Layout choices target <= 200 bytes/key even at depth 3.3 history reuse:
//! - Three typed flat key slabs (`Endpoint`, `ExactPeer`, `RelaxedPeer`) avoid
//!   padding smaller keys up to the 5-tuple size.
//! - Open-addressing `u32` slot tables cap load at 80% with zero tombstones.
//! - `IntervalNode` is exactly 28 bytes in a fixed-chunk slab (no per-key
//!   `Vec` headers or malloc metadata, and no monolithic doubling reallocs).
//!   Connected remotes are interned and reference-counted, so an interval
//!   carries only a `u32` remote index.
//! - Slab free lists are intrusive, so closing, expiring and evicting never
//!   allocate.
//! - Owners are interned once into a contiguous byte arena; `agent_id` strings
//!   are interned separately for deterministic tie-breaking and snapshots.
//! - A lazy hashed timing wheel links each key at most once through
//!   doubly-linked fields in its key entry, so moving a deadline earlier is an
//!   in-place relink. It handles both TTL expiry and history-horizon eviction;
//!   only the first clock advance scans the index.
//! - Natural TTL expiry is tracked apart from explicit closure, so a delayed
//!   renewal or close reconciles to the same history as a replay.
//! - Address leases are tracked per `(agent, partition, ip, lease_id)` and feed
//!   the same address-presence entries as active socket keys.
//! - Every event's allocation growth is projected before any mutation, so a
//!   budget refusal leaves the shard unchanged.

use crate::slab::{
    ChunkSlab, EMPTY, PeakMap, SlabItem, map_alloc_bytes, map_growth_bytes, vec_growth_bytes,
};
use crate::table::{SlotTable, hash_bytes, hash_ip, mix64};
use crate::types::{
    AddrKey, AtomicLookupStats, BatchSummary, EndpointKey, ExactPeerKey, LeaseOp, LookupKey,
    LookupOutcome, MemoryStats, OwnedOwner, OwnerInput, RelaxedPeerKey, RemoteEndpoint,
    ShardConfig, ShardStats,
};
use crate::wire::{
    EventKey, Reader, WireEvent, canonical_owner_len, decode_owner_canonical, validate_batch,
    write_owner_canonical,
};
use std::cmp::{Ordering, Reverse};
use std::collections::{BinaryHeap, HashMap, HashSet};
use std::mem::size_of;

const SLAB_SHIFT: usize = 14; // 16,384 entries per chunk
const REMOTE_SHIFT: usize = 10; // 1,024 interned remotes per chunk
const WHEEL_SLOTS: usize = 16_384; // 4.55 hours at 1-second resolution
const WHEEL_MASK: usize = WHEEL_SLOTS - 1;
/// Furthest a key is queued ahead of the clock; a later deadline is reached
/// through intermediate wakeups that requeue the key.
const MAX_WHEEL_DELAY: i64 = 1 << 30;

const KEY_FLAG_WHEEL_QUEUED: u8 = 1 << 0;
const KEY_FLAG_HAS_ACTIVE: u8 = 1 << 1;

const KEY_FAMILY_SHIFT: u32 = 30;
const KEY_SLOT_MASK: u32 = (1 << KEY_FAMILY_SHIFT) - 1;
const KEY_FAM_ENDPOINT: u32 = 0;
const KEY_FAM_EXACT: u32 = 1;
const KEY_FAM_RELAXED: u32 = 2;

const OWNER_ID_MASK: u32 = (1 << 27) - 1;
const INTERVAL_FLAG_REMOTE_UNORDERED: u32 = 1 << 27;
const INTERVAL_FLAG_OWNER_UNORDERED: u32 = 1 << 28;
const INTERVAL_FLAG_CLOSED: u32 = 1 << 29;
const INTERVAL_FLAG_CONNECTED: u32 = 1 << 30;
const INTERVAL_FLAG_EXPIRED: u32 = 1 << 31;

const ADDR_LEASE_FLAG: u32 = 1 << 31;
const ADDR_SOCKET_MASK: u32 = !ADDR_LEASE_FLAG;

type SeenEntry = (u32, u64);
type SeenAddrEntry = (AddrKey, u64);
type AgentIdxEntry = (Box<[u8]>, u32);
type WorkloadKey = (u32, u32, Box<[u8]>);
type WorkloadEntry = (WorkloadKey, Box<[u8]>);
type AddrExpiry = Reverse<(i64, u32, [u8; 16])>;

/// Per-key history head, queued expiry deadline (the absolute time truncated
/// to 32 bits, always within `MAX_WHEEL_DELAY` of the clock) and timing-wheel
/// links. A freed key slot keeps `hist_head == EMPTY` and chains
/// the slab free list through `wheel_next`.
#[derive(Clone, Copy)]
#[repr(C)]
struct KeyMeta {
    hist_head: u32,
    deadline: i32,
    wheel_next: u32,
    wheel_prev: u32,
}

impl Default for KeyMeta {
    fn default() -> Self {
        Self {
            hist_head: EMPTY,
            deadline: 0,
            wheel_next: EMPTY,
            wheel_prev: EMPTY,
        }
    }
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct EndpointEntry {
    key: EndpointKey,
    meta: KeyMeta,
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct ExactPeerEntry {
    key: ExactPeerKey,
    meta: KeyMeta,
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct RelaxedPeerEntry {
    key: RelaxedPeerKey,
    meta: KeyMeta,
}

macro_rules! key_slab_item {
    ($($ty:ty),*) => {$(
        impl SlabItem for $ty {
            #[inline]
            fn free_link(&self) -> u32 {
                self.meta.wheel_next
            }
            #[inline]
            fn set_free_link(&mut self, next: u32) {
                self.meta.wheel_next = next;
            }
        }
    )*};
}
key_slab_item!(EndpointEntry, ExactPeerEntry, RelaxedPeerEntry);

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct AddrEntry {
    key: AddrKey,
    /// Bit 31: an address lease is active; low 31 bits: active socket key count.
    refs: u32,
}

impl SlabItem for AddrEntry {
    #[inline]
    fn free_link(&self) -> u32 {
        self.refs
    }
    #[inline]
    fn set_free_link(&mut self, next: u32) {
        self.refs = next;
    }
}

#[derive(Clone, Copy)]
#[repr(C)]
struct IntervalNode {
    lease_lo: u32,
    lease_hi: u32,
    first: i32,
    finish: i32,
    /// Bits 0..26: owner_id; bits 27/28: remote/owner observation no longer
    /// ordered by validity; bit 29: closed; bit 30: connected; bit 31: expired.
    owner_meta: u32,
    remote: u32,
    next: u32,
}

impl Default for IntervalNode {
    fn default() -> Self {
        Self {
            lease_lo: 0,
            lease_hi: 0,
            first: 0,
            finish: 0,
            owner_meta: 0,
            remote: EMPTY,
            next: EMPTY,
        }
    }
}

impl SlabItem for IntervalNode {
    #[inline]
    fn free_link(&self) -> u32 {
        self.next
    }
    #[inline]
    fn set_free_link(&mut self, next: u32) {
        self.next = next;
    }
}

impl IntervalNode {
    #[inline]
    fn lease_id(&self) -> u64 {
        ((self.lease_hi as u64) << 32) | self.lease_lo as u64
    }

    #[inline]
    fn owner_id(&self) -> u32 {
        self.owner_meta & OWNER_ID_MASK
    }

    /// Explicitly closed by `CLOSE` or `SNAPSHOT` omission: terminal.
    #[inline]
    fn is_closed(&self) -> bool {
        (self.owner_meta & INTERVAL_FLAG_CLOSED) != 0
    }

    #[inline]
    fn set_closed(&mut self) {
        self.owner_meta |= INTERVAL_FLAG_CLOSED;
    }

    /// Ended by TTL expiry; a later renewal may extend it again.
    #[inline]
    fn is_expired(&self) -> bool {
        (self.owner_meta & INTERVAL_FLAG_EXPIRED) != 0
    }

    #[inline]
    fn set_expired(&mut self, expired: bool) {
        if expired {
            self.owner_meta |= INTERVAL_FLAG_EXPIRED;
        } else {
            self.owner_meta &= !INTERVAL_FLAG_EXPIRED;
        }
    }

    #[inline]
    fn is_active(&self) -> bool {
        (self.owner_meta & (INTERVAL_FLAG_CLOSED | INTERVAL_FLAG_EXPIRED)) == 0
    }

    #[inline]
    fn is_connected(&self) -> bool {
        (self.owner_meta & INTERVAL_FLAG_CONNECTED) != 0
    }

    #[inline]
    fn is_wide(&self) -> bool {
        self.first == i32::MIN && self.finish == i32::MIN
    }

    /// A metadata-free renewal extended validity past the field's last
    /// observation, so validity no longer orders it.
    #[inline]
    fn unordered(&self, flag: u32) -> bool {
        (self.owner_meta & flag) != 0
    }

    #[inline]
    fn set_unordered(&mut self, flag: u32, unordered: bool) {
        if unordered {
            self.owner_meta |= flag;
        } else {
            self.owner_meta &= !flag;
        }
    }

    #[inline]
    fn set_owner_id(&mut self, owner_id: u32) {
        self.owner_meta = (self.owner_meta & !OWNER_ID_MASK) | (owner_id & OWNER_ID_MASK);
    }
}

/// Hashed timing wheel: one list head per slot, linked through `KeyMeta`.
struct ExpiryWheel {
    slots: Vec<u32>,
    last_now: Option<i64>,
}

impl ExpiryWheel {
    fn new() -> Self {
        Self {
            slots: vec![EMPTY; WHEEL_SLOTS],
            last_now: None,
        }
    }

    #[inline]
    fn slot_for(time: i64) -> usize {
        (time.rem_euclid(WHEEL_SLOTS as i64)) as usize & WHEEL_MASK
    }

    #[inline]
    fn take_slot(&mut self, slot: usize) -> u32 {
        std::mem::replace(&mut self.slots[slot], EMPTY)
    }

    fn allocated_bytes(&self) -> usize {
        self.slots.capacity() * size_of::<u32>()
    }
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct RemoteEntry {
    ip: [u8; 16],
    port: u16,
    refs: u32,
}

impl SlabItem for RemoteEntry {
    #[inline]
    fn free_link(&self) -> u32 {
        self.refs
    }
    #[inline]
    fn set_free_link(&mut self, next: u32) {
        self.refs = next;
    }
}

/// Interned, reference-counted connected remote endpoints.
struct RemoteTable {
    entries: ChunkSlab<RemoteEntry, REMOTE_SHIFT>,
    idx: SlotTable,
}

impl RemoteTable {
    fn new() -> Self {
        Self {
            entries: ChunkSlab::new(),
            idx: SlotTable::new(),
        }
    }

    fn find(&self, remote: &RemoteEndpoint) -> Option<u32> {
        let h = hash_remote(self.idx.seed(), &remote.ip, remote.port);
        let entries = &self.entries;
        self.idx.find(h, |slot| {
            let e = entries.get(slot);
            e.ip == remote.ip && e.port == remote.port
        })
    }

    fn insert_growth(&self, remote: &RemoteEndpoint) -> usize {
        if self.find(remote).is_some() {
            0
        } else {
            self.entries.alloc_growth_bytes() + self.idx.projected_growth_bytes()
        }
    }

    fn acquire(&mut self, remote: RemoteEndpoint) -> u32 {
        if let Some(slot) = self.find(&remote) {
            self.entries.get_mut(slot).refs += 1;
            return slot;
        }
        let slot = self.entries.alloc(RemoteEntry {
            ip: remote.ip,
            port: remote.port,
            refs: 1,
        });
        let seed = self.idx.seed();
        let h = hash_remote(seed, &remote.ip, remote.port);
        let entries = &self.entries;
        self.idx.insert(h, slot, |s| {
            let e = entries.get(s);
            hash_remote(seed, &e.ip, e.port)
        });
        slot
    }

    fn release(&mut self, slot: u32) {
        let entry = self.entries.get_mut(slot);
        entry.refs -= 1;
        if entry.refs != 0 {
            return;
        }
        let seed = self.idx.seed();
        let h = hash_remote(seed, &entry.ip, entry.port);
        let entries = &self.entries;
        self.idx.remove(
            h,
            |s| s == slot,
            |s| {
                let e = entries.get(s);
                hash_remote(seed, &e.ip, e.port)
            },
        );
        self.entries.free(slot);
    }

    #[inline]
    fn get(&self, slot: u32) -> RemoteEndpoint {
        let e = self.entries.get(slot);
        RemoteEndpoint {
            ip: e.ip,
            port: e.port,
        }
    }

    fn allocated_bytes(&self) -> usize {
        self.entries.allocated_bytes() + self.idx.allocated_bytes()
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
const OWNER_RICHNESS_SHIFT: u32 = 8;

/// How many optional owner metadata fields an owner carries.
fn owner_richness(input: &OwnerInput<'_>) -> u32 {
    [
        !input.comm.is_empty(),
        !input.cmdline.is_empty(),
        !input.container_id.is_empty(),
        !input.workload_identity.is_empty(),
        input.exec_ownership.is_some(),
    ]
    .into_iter()
    .map(u32::from)
    .sum()
}
const OWNER_SCRATCH_BYTES: usize = 512;

/// Result of resolving an owner against the interned table without inserting.
struct OwnerLookup {
    id: Option<u32>,
    hash: u64,
    len: usize,
}

/// Batch-local cache of an owner dictionary entry's resolved id.
#[derive(Clone, Copy)]
struct OwnerSlot {
    id: u32,
    partition: u32,
}

type WorkloadCache = HashMap<WorkloadKey, Box<[u8]>>;

struct OwnerTable {
    arena: Vec<u8>,
    meta: Vec<OwnerMeta>,
    idx: SlotTable,
    agents: Vec<Box<[u8]>>,
    agent_idx: HashMap<Box<[u8]>, u32>,
    workload_cache: WorkloadCache,
    scratch: Vec<u8>,
    /// Running total of the boxed agent ids and workload cache keys/values,
    /// so admission never traverses them.
    entry_bytes: usize,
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
            scratch: Vec::with_capacity(OWNER_SCRATCH_BYTES),
            entry_bytes: 0,
        }
    }

    #[inline]
    fn find_agent(&self, agent_id: &[u8]) -> Option<u32> {
        self.agent_idx.get(agent_id).copied()
    }

    fn intern_agent(&mut self, agent_id: &[u8]) -> u32 {
        if let Some(id) = self.find_agent(agent_id) {
            return id;
        }
        let id = self.agents.len() as u32;
        self.entry_bytes += 2 * agent_id.len();
        let owned: Box<[u8]> = agent_id.into();
        self.agents.push(owned.clone());
        self.agent_idx.insert(owned, id);
        id
    }

    fn agent_growth(&self, agent_id: &[u8]) -> usize {
        if self.find_agent(agent_id).is_some() {
            return 0;
        }
        vec_growth_bytes::<Box<[u8]>>(self.agents.len(), self.agents.capacity(), 1)
            + map_growth_bytes::<AgentIdxEntry>(
                self.agent_idx.len(),
                self.agent_idx.capacity(),
                self.agent_idx.capacity(),
            )
            + 2 * agent_id.len()
    }

    fn agent_bytes(&self, agent_idx: u32) -> &[u8] {
        &self.agents[agent_idx as usize]
    }

    /// Bytes `put_workload_identity` would add.
    fn workload_growth(
        &self,
        partition: u32,
        agent_id: &[u8],
        container_id: &[u8],
        workload_identity: &[u8],
    ) -> usize {
        let existing = self.find_agent(agent_id).and_then(|a| {
            self.workload_cache
                .get(&(partition, a, container_id.into()))
        });
        match existing {
            Some(old) => workload_identity.len().saturating_sub(old.len()),
            None => {
                self.agent_growth(agent_id)
                    + map_growth_bytes::<WorkloadEntry>(
                        self.workload_cache.len(),
                        self.workload_cache.capacity(),
                        self.workload_cache.capacity(),
                    )
                    + container_id.len()
                    + workload_identity.len()
            }
        }
    }

    fn put_workload_identity(
        &mut self,
        partition: u32,
        agent_id: &[u8],
        container_id: &[u8],
        workload_identity: &[u8],
    ) {
        let agent_idx = self.intern_agent(agent_id);
        let old = self.workload_cache.insert(
            (partition, agent_idx, container_id.into()),
            workload_identity.into(),
        );
        self.entry_bytes += workload_identity.len();
        match old {
            Some(old) => self.entry_bytes -= old.len(),
            None => self.entry_bytes += container_id.len(),
        }
    }

    /// The owner as interned: an event-supplied workload identity takes
    /// precedence, otherwise the cached identity for its container applies.
    fn effective<'a>(
        cache: &'a WorkloadCache,
        partition: u32,
        agent_idx: Option<u32>,
        input: &OwnerInput<'a>,
    ) -> OwnerInput<'a> {
        let mut effective = *input;
        if effective.workload_identity.is_empty()
            && !effective.container_id.is_empty()
            && let Some(agent_idx) = agent_idx
            && let Some(cached) = cache.get(&(partition, agent_idx, input.container_id.into()))
        {
            effective.workload_identity = cached;
        }
        effective
    }

    #[inline]
    fn encoded(&self, owner_id: u32) -> &[u8] {
        let m = self.meta[owner_id as usize];
        let start = m.offset as usize;
        &self.arena[start..start + m.len as usize]
    }

    /// Resolve an owner to its interned id, if present, without inserting.
    fn lookup(&mut self, partition: u32, input: &OwnerInput<'_>) -> Result<OwnerLookup, String> {
        let agent_idx = self.find_agent(input.agent_id);
        let effective = Self::effective(&self.workload_cache, partition, agent_idx, input);
        let len = canonical_owner_len(&effective);
        let mut scratch = std::mem::take(&mut self.scratch);
        let mut oversized = Vec::new();
        let buf = if len <= scratch.capacity() {
            scratch.clear();
            &mut scratch
        } else {
            oversized.reserve_exact(len);
            &mut oversized
        };
        let encoded = write_owner_canonical(buf, &effective).map_err(|e| e.to_string());
        let result = encoded.map(|()| {
            let hash = hash_bytes(self.idx.seed(), buf);
            let id = self
                .idx
                .find(hash, |slot| self.encoded(slot) == buf.as_slice());
            OwnerLookup { id, hash, len }
        });
        self.scratch = scratch;
        result
    }

    /// Bytes `insert` would add for an owner that `lookup` did not find.
    fn insert_growth(&self, input: &OwnerInput<'_>, len: usize) -> usize {
        vec_growth_bytes::<u8>(self.arena.len(), self.arena.capacity(), len)
            + vec_growth_bytes::<OwnerMeta>(self.meta.len(), self.meta.capacity(), 1)
            + self.idx.projected_growth_bytes()
            + self.agent_growth(input.agent_id)
    }

    /// Insert an owner that `lookup` did not find.
    fn insert(
        &mut self,
        partition: u32,
        input: &OwnerInput<'_>,
        lookup: &OwnerLookup,
    ) -> Result<u32, String> {
        let id = self.meta.len() as u32;
        if id > OWNER_ID_MASK {
            return Err("owner_table_full".into());
        }
        let offset = u32::try_from(self.arena.len()).map_err(|_| "owner_arena_full")?;
        let len = u32::try_from(lookup.len).map_err(|_| "owner_too_large")?;
        let agent_idx = self.intern_agent(input.agent_id);
        let effective = Self::effective(&self.workload_cache, partition, Some(agent_idx), input);
        self.arena.reserve(lookup.len);
        if let Err(e) = write_owner_canonical(&mut self.arena, &effective) {
            self.arena.truncate(offset as usize);
            return Err(e.to_string());
        }
        let flags = if input.container_id.is_empty() {
            0
        } else {
            OWNER_FLAG_HAS_CONTAINER
        } | (owner_richness(&effective) << OWNER_RICHNESS_SHIFT);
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
        self.idx.insert(lookup.hash, id, |slot| {
            let m = meta[slot as usize];
            let start = m.offset as usize;
            hash_bytes(seed, &arena[start..start + m.len as usize])
        });
        Ok(id)
    }

    #[inline]
    fn meta(&self, owner_id: u32) -> OwnerMeta {
        self.meta[owner_id as usize]
    }

    fn decode(&self, owner_id: u32) -> Option<OwnedOwner> {
        if owner_id as usize >= self.meta.len() {
            return None;
        }
        decode_owner_canonical(self.encoded(owner_id)).ok()
    }

    fn owners_bytes(&self) -> usize {
        self.arena.capacity()
            + self.meta.capacity() * size_of::<OwnerMeta>()
            + self.scratch.capacity()
    }

    fn agents_bytes(&self) -> usize {
        let vec_bytes = self.agents.capacity() * size_of::<Box<[u8]>>()
            + self.agents.iter().map(|a| a.len()).sum::<usize>();
        let map_bytes = map_alloc_bytes::<AgentIdxEntry>(self.agent_idx.capacity())
            + self.agent_idx.keys().map(|k| k.len()).sum::<usize>();
        let wl_bytes = map_alloc_bytes::<WorkloadEntry>(self.workload_cache.capacity())
            + self
                .workload_cache
                .iter()
                .map(|(k, v)| k.2.len() + v.len())
                .sum::<usize>();
        vec_bytes + map_bytes + wl_bytes
    }

    /// `owners_bytes + idx + agents_bytes` from running totals, without
    /// traversing agents or workload entries.
    fn accounted_bytes(&self) -> usize {
        self.owners_bytes()
            + self.idx.allocated_bytes()
            + self.agents.capacity() * size_of::<Box<[u8]>>()
            + map_alloc_bytes::<AgentIdxEntry>(self.agent_idx.capacity())
            + map_alloc_bytes::<WorkloadEntry>(self.workload_cache.capacity())
            + self.entry_bytes
    }
}

struct AgentKeys {
    keys: Vec<u32>,
    tracked_estimate: usize,
}

impl AgentKeys {
    fn new() -> Self {
        Self {
            keys: Vec::new(),
            tracked_estimate: 0,
        }
    }
}

struct SnapshotSession {
    snapshot_time: i64,
    seen: HashSet<(u32, u64)>,
    seen_addrs: HashSet<(AddrKey, u64)>,
    /// A reported member was refused or rejected, so `seen` is not the full
    /// report and omission closure must not run.
    incomplete: bool,
}

impl SnapshotSession {
    fn heap_bytes(&self) -> usize {
        map_alloc_bytes::<SeenEntry>(self.seen.capacity())
            + map_alloc_bytes::<SeenAddrEntry>(self.seen_addrs.capacity())
    }
}

#[derive(Clone, Copy)]
struct AddrLease {
    lease_id: u64,
    first: i64,
    finish: i64,
    agent_idx: u32,
    /// Explicitly closed by `ADDR_CLOSE` or `SNAPSHOT` omission: terminal.
    closed: bool,
    /// Ended by TTL expiry; a later renewal may extend it again.
    expired: bool,
}

impl AddrLease {
    #[inline]
    fn is_active(&self) -> bool {
        !self.closed && !self.expired
    }
}

struct AddrLeaseSet {
    leases: Vec<AddrLease>,
    /// Deadline of the live `addr_expiry` entry; older heap entries are stale.
    scheduled: Option<i64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct AddrLeaseId {
    key: AddrKey,
    agent_idx: u32,
    lease_id: u64,
}

/// `(agent_idx, key identity, lease_id)`; see `reported_members`.
type Member = (u32, EventKey, u64);

/// `(cap, owner_at, remote_at, pre_cap_finish)`; see `omission_caps`.
type OmissionCap = (i64, i64, i64, i64);

#[derive(Clone, Copy, Debug)]
struct EvictedClose {
    lease_id: u64,
    agent_idx: u32,
    pid: u64,
    first: i64,
    close_finish: i64,
    expires_at: i64,
}

#[derive(Clone, Copy, Debug)]
struct EvictedAddrClose {
    lease_id: u64,
    agent_idx: u32,
    first: i64,
    close_finish: i64,
    expires_at: i64,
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
    wide_times: PeakMap<u32, (i64, i64)>,
    /// Sparse earliest omitting snapshot time for expired-but-in-horizon socket
    /// intervals, with the `last_seen` that supplied the current owner and the
    /// current remote (`i64::MIN` when unknown) and the interval's finish when
    /// the cap was set; retired when the interval closes or is freed.
    omission_caps: PeakMap<u32, OmissionCap>,
    /// Sparse `last_seen` that supplied the current owner and remote of an
    /// uncapped socket interval, kept only once a later event changed either
    /// (`i64::MIN` for the one it did not). Moves into the omission cap.
    enrichment_times: PeakMap<u32, (i64, i64)>,
    /// Sparse latest completed snapshot that reported a lease no longer
    /// retained because `history_cap` evicted or refused it, keyed by agent,
    /// key identity and lease id; retired when the snapshot leaves the horizon.
    reported_members: PeakMap<Member, i64>,
    /// Sparse earliest omitting snapshot time for expired-but-in-horizon
    /// address leases, retired when the lease closes, is evicted, or expires.
    addr_omission_caps: PeakMap<AddrLeaseId, i64>,
    /// Sorted in-horizon completed snapshot times per agent. A fresh lease
    /// the agent last saw before one of them is treated as omitted by the
    /// earliest such snapshot.
    snapshot_watermarks: PeakMap<u32, Vec<i64>>,
    /// Sparse tombstones for closed socket leases evicted inside the horizon by
    /// `history_cap`, bounded per key to `history_cap` and retired at horizon.
    evicted_closes: PeakMap<u32, Vec<EvictedClose>>,
    /// Sparse tombstones for closed address leases evicted inside the horizon by
    /// `history_cap`, bounded per address to `history_cap` and retired at horizon.
    addr_evicted_closes: PeakMap<AddrKey, Vec<EvictedAddrClose>>,
    remotes: RemoteTable,
    addr_presence: ChunkSlab<AddrEntry, SLAB_SHIFT>,
    addr_idx: SlotTable,
    addr_leases: PeakMap<AddrKey, AddrLeaseSet>,
    addr_expiry: BinaryHeap<AddrExpiry>,
    owners: OwnerTable,
    wheel: ExpiryWheel,
    agent_keys: PeakMap<u32, AgentKeys>,
    snapshots: PeakMap<u32, SnapshotSession>,
    /// Running total of per-entry heap bytes (agent key vectors, snapshot seen
    /// sets, address lease vectors, evicted-close vectors), so admission never
    /// traverses them.
    entry_bytes: usize,
    stats: ShardStats,
    /// Until the clock reaches this time, terminal or omission evidence
    /// refused by the byte budget, overwritten by the bounded tombstone set,
    /// or discarded with its key may be missing, so fresh non-close leases
    /// first seen before it minus the horizon are refused.
    evicted_close_refusal_floor: i64,
    lookup_stats: AtomicLookupStats,
}

/// History-cap rank, ascending from the first interval to evict:
/// `(in_horizon, finish, first, has_container, Reverse(agent_id), Reverse(pid),
/// Reverse(lease_id))`, the tail matching the lookup winner order.
type CapRank<'a> = (
    bool,
    i64,
    i64,
    bool,
    Reverse<&'a [u8]>,
    Reverse<u64>,
    Reverse<u64>,
);

/// Address history-cap rank, ascending from the first lease to evict:
/// `(in_horizon, finish, first, Reverse(agent_id), Reverse(lease_id))`.
type AddrCapRank<'a> = (bool, i64, i64, Reverse<&'a [u8]>, Reverse<u64>);

fn addr_cap_rank(
    cutoff: i64,
    finish: i64,
    first: i64,
    agent_id: &[u8],
    lease_id: u64,
) -> AddrCapRank<'_> {
    (
        finish >= cutoff,
        finish,
        first,
        Reverse(agent_id),
        Reverse(lease_id),
    )
}

/// Lookup candidate: the best-ranked qualifying interval seen so far.
#[derive(Clone, Copy)]
struct Candidate {
    owner_id: u32,
    lease_id: u64,
    first: i64,
    finish: i64,
    closed: bool,
    connected: bool,
    remote: u32,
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
            wide_times: PeakMap::new(),
            omission_caps: PeakMap::new(),
            enrichment_times: PeakMap::new(),
            reported_members: PeakMap::new(),
            snapshot_watermarks: PeakMap::new(),
            addr_omission_caps: PeakMap::new(),
            evicted_closes: PeakMap::new(),
            addr_evicted_closes: PeakMap::new(),
            remotes: RemoteTable::new(),
            addr_presence: ChunkSlab::new(),
            addr_idx: SlotTable::new(),
            addr_leases: PeakMap::new(),
            addr_expiry: BinaryHeap::new(),
            owners: OwnerTable::new(),
            wheel: ExpiryWheel::new(),
            agent_keys: PeakMap::new(),
            snapshots: PeakMap::new(),
            entry_bytes: 0,
            stats: ShardStats::default(),
            evicted_close_refusal_floor: i64::MIN,
            lookup_stats: AtomicLookupStats::default(),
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
        let agent_keys_bytes = self.agent_keys.alloc_bytes()
            + self
                .agent_keys
                .values()
                .map(|ak| ak.keys.capacity() * size_of::<u32>())
                .sum::<usize>()
            + self.snapshots.alloc_bytes()
            + self
                .snapshots
                .values()
                .map(SnapshotSession::heap_bytes)
                .sum::<usize>();
        let addr_presence_bytes = self.addr_presence.allocated_bytes()
            + self.addr_leases.alloc_bytes()
            + self
                .addr_leases
                .values()
                .map(|s| s.leases.capacity() * size_of::<AddrLease>())
                .sum::<usize>()
            + self.addr_expiry.capacity() * size_of::<AddrExpiry>();
        let sidecars_bytes = self.wide_times.alloc_bytes()
            + self.omission_caps.alloc_bytes()
            + self.enrichment_times.alloc_bytes()
            + self.reported_members.alloc_bytes()
            + self.addr_omission_caps.alloc_bytes()
            + self.snapshot_watermarks.alloc_bytes()
            + self
                .snapshot_watermarks
                .values()
                .map(|v| v.capacity() * size_of::<i64>())
                .sum::<usize>()
            + self.evicted_closes.alloc_bytes()
            + self
                .evicted_closes
                .values()
                .map(|v| v.capacity() * size_of::<EvictedClose>())
                .sum::<usize>()
            + self.addr_evicted_closes.alloc_bytes()
            + self
                .addr_evicted_closes
                .values()
                .map(|v| v.capacity() * size_of::<EvictedAddrClose>())
                .sum::<usize>()
            + self.remotes.allocated_bytes();
        MemoryStats {
            key_entries_bytes,
            key_slots_bytes,
            intervals_bytes: self.intervals.allocated_bytes(),
            owners_bytes: self.owners.owners_bytes(),
            owner_slots_bytes: self.owners.idx.allocated_bytes(),
            agents_bytes: self.owners.agents_bytes(),
            addr_presence_bytes,
            addr_slots_bytes: self.addr_idx.allocated_bytes(),
            wheel_bytes: self.wheel.allocated_bytes(),
            agent_keys_bytes,
            sidecars_bytes,
        }
    }

    /// Total allocated bytes from running totals: equal to
    /// `memory_stats().total_allocated_bytes()` without traversing per-entry
    /// collections. Byte admission uses this.
    pub(crate) fn accounted_bytes(&self) -> usize {
        self.endpoints.allocated_bytes()
            + self.exact_peers.allocated_bytes()
            + self.relaxed_peers.allocated_bytes()
            + self.endpoint_idx.allocated_bytes()
            + self.exact_peer_idx.allocated_bytes()
            + self.relaxed_peer_idx.allocated_bytes()
            + self.intervals.allocated_bytes()
            + self.owners.accounted_bytes()
            + self.addr_presence.allocated_bytes()
            + self.addr_idx.allocated_bytes()
            + self.addr_leases.alloc_bytes()
            + self.addr_expiry.capacity() * size_of::<AddrExpiry>()
            + self.wheel.allocated_bytes()
            + self.agent_keys.alloc_bytes()
            + self.snapshots.alloc_bytes()
            + self.wide_times.alloc_bytes()
            + self.omission_caps.alloc_bytes()
            + self.enrichment_times.alloc_bytes()
            + self.reported_members.alloc_bytes()
            + self.addr_omission_caps.alloc_bytes()
            + self.snapshot_watermarks.alloc_bytes()
            + self.evicted_closes.alloc_bytes()
            + self.addr_evicted_closes.alloc_bytes()
            + self.remotes.allocated_bytes()
            + self.entry_bytes
    }

    pub fn owner(&self, owner_id: u32) -> Option<OwnedOwner> {
        self.owners.decode(owner_id)
    }

    /// Cache a container's workload identity. Returns `false`, storing
    /// nothing, when the entry would exceed the byte budget.
    pub fn put_workload_identity(
        &mut self,
        partition: u32,
        agent_id: &[u8],
        container_id: &[u8],
        workload_identity: &[u8],
    ) -> bool {
        let growth =
            self.owners
                .workload_growth(partition, agent_id, container_id, workload_identity);
        if !self.admit(false, false, growth) {
            return false;
        }
        self.owners
            .put_workload_identity(partition, agent_id, container_id, workload_identity);
        true
    }

    pub fn set_late_cutoff(&mut self, cutoff_secs: Option<i64>) {
        self.config.late_cutoff_secs = cutoff_secs;
    }

    pub fn is_address_monitored(&self, partition: u32, ip: [u8; 16]) -> bool {
        self.addr_find(&AddrKey::new(partition, ip))
            .is_some_and(|slot| self.addr_presence.get(slot).refs != 0)
    }

    /// Open a `SNAPSHOT` session for an agent, reserving its snapshot
    /// watermark. Returns `false`, opening nothing, when the session would
    /// exceed the byte budget.
    pub fn begin_snapshot(&mut self, agent_id: &[u8], snapshot_time: i64) -> bool {
        let agent = self.owners.find_agent(agent_id);
        let cutoff = self.evidence_cutoff(self.prune_cutoff());
        let mut needs_slot = snapshot_time >= cutoff;
        if let Some(times) = agent.and_then(|a| self.snapshot_watermarks.get_mut(&a)) {
            times.retain(|&t| t >= cutoff);
            needs_slot &= times.binary_search(&snapshot_time).is_err();
        }
        let session_growth = match agent {
            Some(agent_idx) if self.snapshots.contains_key(&agent_idx) => 0,
            _ => self.snapshots.insert_growth_bytes(),
        };
        let slot = usize::from(needs_slot);
        let watermark_growth = match agent.and_then(|a| self.snapshot_watermarks.get(&a)) {
            Some(times) => vec_growth_bytes::<i64>(times.len(), times.capacity(), slot),
            None => {
                self.snapshot_watermarks.insert_growth_bytes() + vec_growth_bytes::<i64>(0, 0, slot)
            }
        };
        let growth = self.owners.agent_growth(agent_id) + session_growth + watermark_growth;
        if !self.admit(false, false, growth) {
            return false;
        }
        let agent_idx = self.owners.intern_agent(agent_id);
        let times = self
            .snapshot_watermarks
            .get_or_insert_with(agent_idx, Vec::new);
        let before = times.capacity();
        times.reserve(slot);
        self.entry_bytes += (times.capacity() - before) * size_of::<i64>();
        let replaced = self.snapshots.insert(
            agent_idx,
            SnapshotSession {
                snapshot_time,
                seen: HashSet::new(),
                seen_addrs: HashSet::new(),
                incomplete: false,
            },
        );
        if let Some(old) = replaced {
            self.entry_bytes -= old.heap_bytes();
        }
        true
    }

    /// Close the agent's leases that the snapshot omitted, returning how many
    /// were closed. An omitted lease already closed later than the snapshot
    /// is shortened to the snapshot time, never reopened. An incomplete
    /// snapshot, where a reported member was refused or rejected, closes
    /// nothing and is counted in `incomplete_snapshots`. Closure works in
    /// place; recording omission bounds for already-expired leases allocates
    /// sparse caps only within `max_bytes`, while the session stays charged,
    /// and otherwise closes the lease at its finish and raises the refusal
    /// floor without allocating. A complete snapshot also advances the
    /// agent's snapshot watermark.
    pub fn complete_snapshot(&mut self, agent_id: &[u8]) -> u64 {
        let Some(agent_idx) = self.owners.find_agent(agent_id) else {
            return 0;
        };
        let Some(session) = self.snapshots.remove(&agent_idx) else {
            return 0;
        };
        if session.incomplete {
            self.entry_bytes -= session.heap_bytes();
            self.stats.incomplete_snapshots += 1;
            return 0;
        }
        let snapshot_time = session.snapshot_time;
        let horizon = self.config.horizon_secs;
        let mut closed_count = self.close_omitted_addr_leases(agent_idx, &session);
        let mut keys = self
            .agent_keys
            .get_mut(&agent_idx)
            .map(|entry| std::mem::take(&mut entry.keys))
            .unwrap_or_default();
        keys.sort_unstable();
        keys.dedup();

        keys.retain(|&key_ref| {
            if !self.key_exists(key_ref) {
                return false;
            }
            let was_active = self.key_has_active(key_ref);
            let mut tracked = false;
            let mut closed_any = false;
            let mut cur = self.key_head(key_ref);
            let mut earliest_event: Option<i64> = None;

            while cur != EMPTY {
                let node = *self.intervals.get(cur);
                let (first, mut finish) = self.get_times(cur, &node);
                let mut ended = !node.is_active();

                if self.owners.meta(node.owner_id()).agent_idx == agent_idx {
                    tracked = true;
                    if !session.seen.contains(&(key_ref, node.lease_id()))
                        && first <= snapshot_time
                        && (self.reported_members.len() == 0
                            || self
                                .reported_members
                                .get(&(agent_idx, self.stored_key(key_ref), node.lease_id()))
                                .is_none_or(|&at| at < snapshot_time))
                    {
                        if snapshot_time <= finish {
                            self.note_late_conflict(
                                key_ref,
                                node.owner_id(),
                                snapshot_time,
                                finish,
                                true,
                            );
                            self.set_times(cur, first, snapshot_time);
                            self.intervals.get_mut(cur).set_closed();
                            self.omission_caps.remove(&cur);
                            if !node.is_closed() && (snapshot_time < finish || !node.is_expired()) {
                                closed_count += 1;
                            }
                            finish = snapshot_time;
                            ended = true;
                            closed_any = true;
                        } else if !node.is_closed() || self.omission_caps.contains_key(&cur) {
                            if !self.record_omission_cap(cur, snapshot_time) {
                                ended = true;
                            }
                            closed_any = true;
                        }
                    }
                }
                let next_at = if ended {
                    self.omission_boundary(cur, finish).saturating_add(horizon)
                } else {
                    finish
                };
                earliest_event = Some(earliest_event.map_or(next_at, |prev| prev.min(next_at)));
                cur = node.next;
            }

            if closed_any {
                let now_active = self.recompute_has_active(key_ref);
                self.sync_presence(key_ref, was_active, now_active);
                if let Some(at) = earliest_event {
                    self.ensure_queued(key_ref, at);
                }
            }
            tracked
        });

        self.restore_agent_keys(agent_idx, keys);
        let cutoff = self.evidence_cutoff(self.prune_cutoff());
        if let Some(times) = self.snapshot_watermarks.get_mut(&agent_idx) {
            times.retain(|&t| t >= cutoff);
            if snapshot_time >= cutoff
                && let Err(pos) = times.binary_search(&snapshot_time)
            {
                times.insert(pos, snapshot_time);
            }
        }
        self.entry_bytes -= session.heap_bytes();
        self.stats.snapshot_omitted_closed += closed_count;
        closed_count
    }

    /// Validate and apply one `SRO1` wire batch. A malformed frame is rejected
    /// before any owner is interned or any event is applied.
    pub fn apply_wire_batch(&mut self, buf: &[u8]) -> Result<BatchSummary, String> {
        let (header, min_seen, max_seen) = validate_batch(buf).map_err(|e| e.to_string())?;

        let mut reader = Reader::new(buf);
        reader.read_header().map_err(|e| e.to_string())?;
        let mut owners = Vec::with_capacity(header.owner_count as usize);
        for _ in 0..header.owner_count {
            owners.push(reader.read_owner().map_err(|e| e.to_string())?);
        }
        let mut slots = vec![
            OwnerSlot {
                id: EMPTY,
                partition: 0,
            };
            owners.len()
        ];

        for _ in 0..header.event_count {
            let ev = reader
                .read_event(header.owner_count)
                .map_err(|e| e.to_string())?;
            let idx = ev.owner_idx as usize;
            self.apply_validated(&owners[idx], &ev, Some(&mut slots[idx]))?;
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
        ev.validate().map_err(|e| e.to_string())?;
        self.apply_validated(owner, ev, None)
    }

    /// Apply a validated event. A `SNAPSHOT` member that is refused or
    /// rejected marks its agent's open snapshot session incomplete, so the
    /// unrecorded member is never closed as omitted.
    fn apply_validated(
        &mut self,
        owner: &OwnerInput<'_>,
        ev: &WireEvent,
        cache: Option<&mut OwnerSlot>,
    ) -> Result<bool, String> {
        let result = self.apply_one(owner, ev, cache);
        if ev.op == LeaseOp::Snapshot
            && !ev.closed
            && result != Ok(true)
            && let Some(agent_idx) = self.owners.find_agent(owner.agent_id)
            && let Some(session) = self.snapshots.get_mut(&agent_idx)
        {
            session.incomplete = true;
        }
        result
    }

    fn apply_one(
        &mut self,
        owner: &OwnerInput<'_>,
        ev: &WireEvent,
        cache: Option<&mut OwnerSlot>,
    ) -> Result<bool, String> {
        self.stats.applied_events += 1;
        if let EventKey::Address(key) = ev.key {
            return self.apply_address(owner, ev, key);
        }

        let partition = event_partition(&ev.key);
        let finish = if ev.closed {
            ev.last_seen.max(ev.first_seen)
        } else {
            ev.last_seen.saturating_add(ev.ttl_seconds as i64)
        };

        let key_ref = self.find_key_event(&ev.key);
        let mut count = 0usize;
        if let Some(kr) = key_ref {
            let mut cur = self.key_head(kr);
            while cur != EMPTY {
                let node = *self.intervals.get(cur);
                if node.lease_id() == ev.lease_id {
                    return self.update_lease(kr, cur, owner, ev, finish, partition, cache);
                }
                count += 1;
                cur = node.next;
            }
        }

        if let Some(kr) = key_ref
            && let Some(entries) = self.evicted_closes.get_mut(&kr)
            && let Some(entry) = entries.iter_mut().find(|e| e.lease_id == ev.lease_id)
        {
            if entry.first != ev.first_seen {
                return Err("lease_id_first_seen_mismatch".into());
            }
            if self.owners.find_agent(owner.agent_id) != Some(entry.agent_idx)
                || owner.pid != entry.pid
            {
                return Err("lease_id_owner_mismatch".into());
            }
            if !ev.closed {
                self.stats.stale_reopens_ignored += 1;
                return Ok(true);
            }
            self.stats.duplicate_closes += 1;
            if finish < entry.close_finish {
                entry.close_finish = finish;
                entry.expires_at = finish.saturating_add(self.config.horizon_secs);
                let expires_at = entry.expires_at;
                self.ensure_queued(kr, expires_at);
            }
            return Ok(true);
        }

        let reported = !ev.closed && ev.op == LeaseOp::Snapshot;
        let reported_at = self.reported_member(owner.agent_id, ev);
        let (closed, finish, omitted_at) =
            self.omitted_by_snapshot(owner.agent_id, ev, ev.closed, finish, reported_at);
        let ev = &WireEvent { closed, ..*ev };
        let prune_cutoff = self.prune_cutoff();
        if finish < prune_cutoff {
            return Ok(true);
        }
        self.insert_lease(
            key_ref,
            count,
            owner,
            ev,
            finish,
            omitted_at,
            reported,
            partition,
            prune_cutoff,
            cache,
        )
    }

    /// Apply an event to an existing interval of the same lease.
    ///
    /// An explicitly closed interval is terminal: only an earlier close
    /// shortens it, so close order does not matter. A TTL-expired interval is
    /// extended by a renewal (and becomes active again when the extension
    /// passes the clock) or truncated by a delayed close, matching a replay of
    /// the same events. Owner enrichment and remote changes apply only from an
    /// event at least as new as the interval's current finish, so a redelivered
    /// older event never overwrites newer metadata.
    #[allow(clippy::too_many_arguments)]
    fn update_lease(
        &mut self,
        key_ref: u32,
        idx: u32,
        owner: &OwnerInput<'_>,
        ev: &WireEvent,
        finish: i64,
        partition: u32,
        mut cache: Option<&mut OwnerSlot>,
    ) -> Result<bool, String> {
        let mut node = *self.intervals.get(idx);
        let (first, old_finish) = self.get_times(idx, &node);
        if first != ev.first_seen {
            return Err("lease_id_first_seen_mismatch".into());
        }
        let existing_owner = node.owner_id();
        let existing = self.owners.meta(existing_owner);
        if self.owners.find_agent(owner.agent_id) != Some(existing.agent_idx)
            || owner.pid != existing.pid
        {
            return Err("lease_id_owner_mismatch".into());
        }
        let agent_idx = existing.agent_idx;
        let mark =
            !ev.closed && ev.op == LeaseOp::Snapshot && self.snapshots.contains_key(&agent_idx);
        let (cap, owner_at, remote_at, pre_cap_finish) = match self.omission_caps.get(&idx) {
            Some(&(cap, owner_at, remote_at, pre)) => {
                (Some(cap), Some(owner_at), Some(remote_at), pre)
            }
            None => self
                .enrichment_times
                .get(&idx)
                .map_or((None, None, None, i64::MIN), |&(owner_at, remote_at)| {
                    (None, Some(owner_at), Some(remote_at), i64::MIN)
                }),
        };
        let extends_close = ev.closed && (!node.is_closed() || cap.is_some());
        if ev.closed {
            if !extends_close {
                self.stats.duplicate_closes += 1;
                if finish >= old_finish {
                    return Ok(true);
                }
            }
        } else if cap.map_or(node.is_closed(), |c| ev.last_seen >= c) {
            self.stats.stale_reopens_ignored += 1;
            return self.mark_reported_member(mark, ev.connected, agent_idx, key_ref, ev.lease_id);
        }

        let was_expired = node.is_expired();
        let omission_cap = if ev.closed { None } else { cap };
        let clamped_by_snapshot = omission_cap.is_some();
        let effective_finish = omission_cap.map_or(finish, |cap| finish.min(cap));
        let close_now = ev.closed || clamped_by_snapshot;
        let new_finish = if extends_close {
            cap.map_or(finish, |c| finish.min(c))
        } else if ev.closed {
            finish.min(old_finish)
        } else {
            old_finish.max(effective_finish)
        };
        let fresh = !ev.closed && effective_finish >= old_finish;
        let capped_fresh = |gains: bool, loses: bool, at: Option<i64>, flag: u32| match at {
            _ if ev.closed => false,
            _ if gains => true,
            None | Some(i64::MIN) if node.unordered(flag) => ev.last_seen >= first,
            None => fresh,
            Some(_) if loses => false,
            Some(i64::MIN) if cap.is_none() => fresh,
            Some(i64::MIN) => finish >= pre_cap_finish,
            Some(at) => ev.last_seen >= at,
        };
        let had = existing.flags >> OWNER_RICHNESS_SHIFT;
        let has = owner_richness(&OwnerTable::effective(
            &self.owners.workload_cache,
            partition,
            Some(agent_idx),
            owner,
        ));
        let owner_fresh = capped_fresh(
            has > had,
            has < had,
            owner_at,
            INTERVAL_FLAG_OWNER_UNORDERED,
        );
        let remote_fresh = capped_fresh(
            ev.remote.is_some() && node.remote == EMPTY,
            ev.remote.is_none() && node.remote != EMPTY,
            remote_at,
            INTERVAL_FLAG_REMOTE_UNORDERED,
        );
        let owner_seen = owner_fresh && ev.op == LeaseOp::Open;
        let remote_seen = remote_fresh && ev.remote.is_some();
        let owner_late = owner_seen && node.unordered(INTERVAL_FLAG_OWNER_UNORDERED);
        let remote_late = remote_seen && node.unordered(INTERVAL_FLAG_REMOTE_UNORDERED);
        let implied_seen = old_finish.saturating_sub(finish - ev.last_seen);
        let unorders = |carried: bool, at: Option<i64>, flag: u32| {
            cap.is_none()
                && !ev.closed
                && !carried
                && finish > old_finish
                && at.is_none_or(|t| t == i64::MIN)
                && !node.unordered(flag)
        };
        let owner_unordered = unorders(
            ev.op == LeaseOp::Open,
            owner_at,
            INTERVAL_FLAG_OWNER_UNORDERED,
        );
        let remote_unordered = unorders(
            ev.remote.is_some() || node.remote == EMPTY,
            remote_at,
            INTERVAL_FLAG_REMOTE_UNORDERED,
        );
        let pins = (owner_unordered || remote_unordered) && implied_seen > first;
        let reactivate =
            was_expired && !close_now && self.wheel.last_now.is_none_or(|now| new_finish > now);
        let enrichment = if owner_fresh && ev.op == LeaseOp::Open {
            Some(self.lookup_owner(owner, partition, cache.as_deref_mut())?)
        } else {
            None
        };
        let new_remote = if remote_fresh {
            ev.remote
                .filter(|r| node.remote == EMPTY || self.remotes.get(node.remote) != *r)
        } else {
            None
        };

        if self.budget_bounded() {
            let mut growth = 0usize;
            if let Some(lookup) = &enrichment
                && lookup.id.is_none()
            {
                growth += self.owners.insert_growth(owner, lookup.len);
            }
            if let Some(remote) = &new_remote {
                growth += self.remotes.insert_growth(remote);
            }
            if !node.is_wide() && self.pack_times(first, new_finish).2 {
                growth += self.wide_growth();
            }
            if mark {
                growth += self.seen_growth(agent_idx, (key_ref, ev.lease_id));
            }
            if reactivate && !self.key_has_active(key_ref) {
                growth += self.presence_growth(&ev.key);
            }
            if cap.is_none()
                && !self.enrichment_times.contains_key(&idx)
                && (pins
                    || (ev.last_seen > first
                        && (new_remote.is_some()
                            || owner_late
                            || remote_late
                            || enrichment
                                .as_ref()
                                .is_some_and(|l| l.id != Some(existing_owner)))))
            {
                growth += self.enrichment_times.insert_growth_bytes();
            }
            if !self.admit(ev.connected, false, growth) {
                return Ok(false);
            }
        }

        let mut owner_changed = false;
        if let Some(lookup) = enrichment {
            let owner_id = match lookup.id {
                Some(id) => id,
                None => self.insert_owner(partition, owner, &lookup, cache)?,
            };
            if owner_id != existing_owner {
                node.set_owner_id(owner_id);
                self.stats.owner_enrichments += 1;
                owner_changed = true;
            }
        }
        if cap.is_none()
            && (owner_seen || remote_seen)
            && (self.enrichment_times.contains_key(&idx)
                || (ev.last_seen > first
                    && (owner_changed || new_remote.is_some() || owner_late || remote_late)))
        {
            let at = self
                .enrichment_times
                .get_or_insert_with(idx, || (i64::MIN, i64::MIN));
            if owner_seen {
                at.0 = ev.last_seen;
            }
            if remote_seen {
                at.1 = ev.last_seen;
            }
        }
        if pins {
            let at = self
                .enrichment_times
                .get_or_insert_with(idx, || (i64::MIN, i64::MIN));
            if owner_unordered {
                at.0 = implied_seen;
            }
            if remote_unordered {
                at.1 = implied_seen;
            }
        }
        for (flag, seen, unordered) in [
            (INTERVAL_FLAG_OWNER_UNORDERED, owner_seen, owner_unordered),
            (
                INTERVAL_FLAG_REMOTE_UNORDERED,
                remote_seen,
                remote_unordered,
            ),
        ] {
            let ordered = seen && finish >= old_finish;
            node.set_unordered(
                flag,
                !ordered && (node.unordered(flag) || (unordered && !pins)),
            );
        }
        if extends_close {
            if new_finish > old_finish {
                self.note_late_conflict(key_ref, node.owner_id(), old_finish, new_finish, false);
            } else {
                self.note_late_conflict(key_ref, node.owner_id(), new_finish, old_finish, true);
            }
            node.set_closed();
            self.omission_caps.remove(&idx);
        } else if ev.closed {
            self.note_late_conflict(key_ref, node.owner_id(), new_finish, old_finish, true);
        } else if clamped_by_snapshot {
            if new_finish > old_finish {
                self.note_late_conflict(key_ref, node.owner_id(), old_finish, new_finish, false);
            }
            if !node.is_closed() {
                self.stats.snapshot_omitted_closed += 1;
            }
            node.set_closed();
            if let Some((_, owner_at, remote_at, _)) = self.omission_caps.get_mut(&idx) {
                if owner_seen {
                    *owner_at = ev.last_seen;
                }
                if remote_seen {
                    *remote_at = ev.last_seen;
                }
            }
        } else if new_finish > old_finish {
            self.note_late_conflict(key_ref, node.owner_id(), old_finish, new_finish, false);
        }
        if reactivate {
            node.set_expired(false);
        }
        if let Some(remote) = new_remote {
            let acquired = self.remotes.acquire(remote);
            if node.remote != EMPTY {
                self.remotes.release(node.remote);
            }
            node.remote = acquired;
        }

        let was_active = self.key_has_active(key_ref);
        *self.intervals.get_mut(idx) = node;
        self.set_times(idx, first, new_finish);
        let now_active = self.recompute_has_active(key_ref);
        self.sync_presence(key_ref, was_active, now_active);
        if mark {
            self.mark_seen(agent_idx, key_ref, ev.lease_id);
        }
        let deadline = if node.is_active() {
            new_finish
        } else {
            new_finish.saturating_add(self.config.horizon_secs)
        };
        self.ensure_queued(key_ref, deadline);
        Ok(true)
    }

    #[allow(clippy::too_many_arguments)]
    fn insert_lease(
        &mut self,
        key_ref: Option<u32>,
        count: usize,
        owner: &OwnerInput<'_>,
        ev: &WireEvent,
        finish: i64,
        omitted_at: Option<i64>,
        reported: bool,
        partition: u32,
        prune_cutoff: i64,
        mut cache: Option<&mut OwnerSlot>,
    ) -> Result<bool, String> {
        if !ev.closed && self.stale_open_refused(ev.first_seen) {
            if ev.connected {
                self.stats.budget_refusals_connected += 1;
            } else {
                self.stats.budget_refusals_bound += 1;
            }
            return Ok(false);
        }
        let expired = !ev.closed && self.wheel.last_now.is_some_and(|now| finish <= now);
        let mut victim = None;
        let cap_cutoff = self.evidence_cutoff(prune_cutoff);
        if let Some(kr) = key_ref
            && self.config.history_cap > 0
            && count >= self.config.history_cap
        {
            let incoming: CapRank<'_> = (
                finish >= cap_cutoff,
                finish,
                ev.first_seen,
                !owner.container_id.is_empty(),
                Reverse(owner.agent_id),
                Reverse(owner.pid),
                Reverse(ev.lease_id),
            );
            match self.cap_victim(kr, cap_cutoff, incoming) {
                Ok(found) => victim = Some(found),
                Err(in_horizon) => {
                    if in_horizon && ev.closed {
                        return Ok(self.record_rejected_close(kr, owner, ev, finish, cap_cutoff));
                    }
                    if in_horizon {
                        self.stats.history_evicted += 1;
                        return Ok(self.record_refused_member(owner.agent_id, ev));
                    }
                    return Ok(true);
                }
            }
        }
        let victim_tombstone = match (key_ref, victim) {
            (Some(kr), Some((_, idx, true))) => {
                let node = *self.intervals.get(idx);
                let (first, finish) = self.get_times(idx, &node);
                let meta = self.owners.meta(node.owner_id());
                if node.is_closed() || self.omission_caps.contains_key(&idx) {
                    let close_finish = self.omission_boundary(idx, finish);
                    Some((
                        kr,
                        EvictedClose {
                            lease_id: node.lease_id(),
                            agent_idx: meta.agent_idx,
                            pid: meta.pid,
                            first,
                            close_finish,
                            expires_at: close_finish.saturating_add(self.config.horizon_secs),
                        },
                    ))
                } else {
                    None
                }
            }
            _ => None,
        };
        let victim_report = match (key_ref, victim) {
            (Some(kr), Some((_, idx, true))) if victim_tombstone.is_none() => {
                let node = *self.intervals.get(idx);
                let (first, finish) = self.get_times(idx, &node);
                let agent_idx = self.owners.meta(node.owner_id()).agent_idx;
                let session = self
                    .snapshots
                    .get(&agent_idx)
                    .filter(|s| s.seen.contains(&(kr, node.lease_id())))
                    .map(|s| s.snapshot_time);
                self.reported_snapshot(agent_idx, first, finish, cap_cutoff)
                    .max(session)
                    .map(|at| ((agent_idx, self.stored_key(kr), node.lease_id()), at))
            }
            _ => None,
        };

        let lookup = self.lookup_owner(owner, partition, cache.as_deref_mut())?;
        let known_agent = lookup
            .id
            .map(|id| self.owners.meta(id).agent_idx)
            .or_else(|| self.owners.find_agent(owner.agent_id));
        let mark = reported && known_agent.is_some_and(|a| self.snapshots.contains_key(&a));
        let victim_idx = victim.map_or(EMPTY, |(_, idx, _)| idx);
        let tracked = match (key_ref, known_agent) {
            (Some(kr), Some(agent_idx)) => self.key_holds_agent(kr, agent_idx, victim_idx),
            _ => false,
        };

        if self.budget_bounded() {
            let mut growth = match key_ref {
                None => self.new_key_growth(&ev.key),
                Some(_) => 0,
            };
            if victim.is_none() {
                growth += self.intervals.alloc_growth_bytes();
            }
            if lookup.id.is_none() {
                growth += self.owners.insert_growth(owner, lookup.len);
            }
            if let Some(remote) = &ev.remote {
                growth += self.remotes.insert_growth(remote);
            }
            if self.pack_times(ev.first_seen, finish).2 {
                growth += self.wide_growth();
            }
            if !tracked {
                growth += self.track_growth(known_agent);
            }
            if !ev.closed && !expired && key_ref.is_none_or(|kr| !self.key_has_active(kr)) {
                growth += self.presence_growth(&ev.key);
            }
            if mark && let Some(agent_idx) = known_agent {
                growth += self.seen_growth(agent_idx, (key_ref.unwrap_or(EMPTY), ev.lease_id));
            }
            if let Some((kr, _)) = victim_tombstone {
                growth += self.evicted_close_growth(kr);
            }
            if let Some((member, _)) = victim_report {
                growth += self.reported_member_growth(member);
            }
            if omitted_at.is_some() {
                growth += self.omission_caps.insert_growth_bytes();
            }
            if !self.admit(ev.connected, key_ref.is_none(), growth) {
                if ev.closed {
                    self.raise_refusal_floor(finish.saturating_add(self.config.horizon_secs));
                }
                return Ok(false);
            }
        }

        let owner_id = match lookup.id {
            Some(id) => id,
            None => self.insert_owner(partition, owner, &lookup, cache)?,
        };
        let agent_idx = self.owners.meta(owner_id).agent_idx;
        let kr = match key_ref {
            Some(kr) => kr,
            None => self.insert_key_event(&ev.key),
        };
        let was_active = key_ref.is_some() && self.key_has_active(kr);

        self.note_late_conflict(kr, owner_id, ev.first_seen, finish, false);

        if let Some((prev, idx, in_horizon)) = victim {
            let evicted_agent = self
                .owners
                .meta(self.intervals.get(idx).owner_id())
                .agent_idx;
            self.unlink(kr, prev, idx);
            self.free_interval(idx);
            self.note_agent_interval_freed(kr, evicted_agent);
            if in_horizon {
                self.stats.history_evicted += 1;
            }
        }
        let tombstone_expires =
            victim_tombstone.map(|(tkr, entry)| self.record_evicted_close(tkr, entry, cap_cutoff));
        if let Some((member, at)) = victim_report {
            self.note_reported_member(member, at);
        }

        let mut owner_meta = owner_id & OWNER_ID_MASK;
        if ev.closed {
            owner_meta |= INTERVAL_FLAG_CLOSED;
        }
        if expired {
            owner_meta |= INTERVAL_FLAG_EXPIRED;
            self.stats.expired_leases += 1;
        }
        if ev.connected {
            owner_meta |= INTERVAL_FLAG_CONNECTED;
        }
        if ev.op != LeaseOp::Open {
            owner_meta |= INTERVAL_FLAG_OWNER_UNORDERED;
        }
        let remote = ev.remote.map_or(EMPTY, |r| self.remotes.acquire(r));
        let (first_i32, finish_i32, is_wide) = self.pack_times(ev.first_seen, finish);
        let old_head = self.key_head(kr);
        let idx = self.intervals.alloc(IntervalNode {
            lease_lo: ev.lease_id as u32,
            lease_hi: (ev.lease_id >> 32) as u32,
            first: first_i32,
            finish: finish_i32,
            owner_meta,
            remote,
            next: old_head,
        });
        if is_wide {
            self.wide_times.insert(idx, (ev.first_seen, finish));
        }
        self.set_key_head(kr, idx);
        if let Some(snapshot_time) = omitted_at
            && self.record_omission_cap(idx, snapshot_time)
            && let Some((_, owner_at, remote_at, _)) = self.omission_caps.get_mut(&idx)
        {
            if ev.op == LeaseOp::Open {
                *owner_at = ev.last_seen;
            }
            if ev.remote.is_some() {
                *remote_at = ev.last_seen;
            }
        }

        let now_active = self.recompute_has_active(kr);
        self.sync_presence(kr, was_active, now_active);
        if !tracked {
            self.track_agent_key(agent_idx, kr);
        }
        if mark {
            self.mark_seen(agent_idx, kr, ev.lease_id);
        }
        let mut deadline = if !self.intervals.get(idx).is_active() {
            finish.saturating_add(self.config.horizon_secs)
        } else {
            finish
        };
        if let Some(expires_at) = tombstone_expires {
            deadline = deadline.min(expires_at);
        }
        self.ensure_queued(kr, deadline);
        Ok(true)
    }

    /// Apply an address lease event. Like socket leases, an explicit close is
    /// terminal and retained even when it arrives before its open (only an
    /// earlier close shortens it), a TTL-expired lease can still be renewed
    /// or truncated by a delayed close, and each address retains at most
    /// `history_cap` leases.
    fn apply_address(
        &mut self,
        owner: &OwnerInput<'_>,
        ev: &WireEvent,
        key: AddrKey,
    ) -> Result<bool, String> {
        let closing = ev.op == LeaseOp::AddrClose || ev.closed;
        let finish = if closing {
            ev.last_seen.max(ev.first_seen)
        } else {
            ev.last_seen.saturating_add(ev.ttl_seconds as i64)
        };
        let agent = self.owners.find_agent(owner.agent_id);
        let found = agent.and_then(|agent_idx| {
            self.addr_leases.get(&key).and_then(|set| {
                set.leases
                    .iter()
                    .position(|l| l.lease_id == ev.lease_id && l.agent_idx == agent_idx)
            })
        });
        let mark = !closing
            && ev.op == LeaseOp::Snapshot
            && agent.is_some_and(|a| self.snapshots.contains_key(&a));
        let seen_growth = match agent {
            Some(agent_idx) if mark => self.seen_addr_growth(agent_idx, (key, ev.lease_id)),
            _ => 0,
        };
        let presence_growth = if self.addr_find(&key).is_none() {
            self.addr_presence.alloc_growth_bytes() + self.addr_idx.projected_growth_bytes()
        } else {
            0
        };

        if let (Some(pos), Some(agent_idx)) = (found, agent) {
            let lease = self.addr_leases.get(&key).expect("found lease set").leases[pos];
            if lease.first != ev.first_seen {
                return Err("lease_id_first_seen_mismatch".into());
            }
            let lease_id_key = AddrLeaseId {
                key,
                agent_idx,
                lease_id: ev.lease_id,
            };
            let cap = self.addr_omission_caps.get(&lease_id_key).copied();
            let extends_close = closing && (!lease.closed || cap.is_some());
            if closing {
                if !extends_close {
                    self.stats.duplicate_closes += 1;
                    if finish >= lease.finish {
                        return Ok(true);
                    }
                }
            } else if cap.map_or(lease.closed, |c| ev.last_seen >= c) {
                self.stats.stale_reopens_ignored += 1;
                return Ok(self.mark_reported_addr_member(mark, agent_idx, key, ev.lease_id));
            }
            let omission_cap = if closing { None } else { cap };
            let clamped_by_snapshot = omission_cap.is_some();
            let effective_finish = omission_cap.map_or(finish, |cap| finish.min(cap));
            let close_now = closing || clamped_by_snapshot;
            let new_finish = if extends_close {
                cap.map_or(finish, |c| finish.min(c))
            } else if closing {
                finish.min(lease.finish)
            } else {
                lease.finish.max(effective_finish)
            };
            let reactivate = lease.expired
                && !close_now
                && self.wheel.last_now.is_none_or(|now| new_finish > now);
            if self.budget_bounded() {
                let growth = seen_growth + if reactivate { presence_growth } else { 0 };
                if !self.admit(false, false, growth) {
                    return Ok(false);
                }
            }
            if let Some(set) = self.addr_leases.get_mut(&key) {
                let lease = &mut set.leases[pos];
                lease.finish = new_finish;
                if close_now {
                    lease.closed = true;
                } else if reactivate {
                    lease.expired = false;
                }
            }
            if extends_close {
                self.addr_omission_caps.remove(&lease_id_key);
            } else if clamped_by_snapshot && !lease.closed {
                self.stats.snapshot_omitted_closed += 1;
            }
            if mark {
                self.mark_seen_addr(agent_idx, key, ev.lease_id);
            }
            self.refresh_addr(key);
            return Ok(true);
        }

        if let Some(agent_idx) = agent
            && let Some(entries) = self.addr_evicted_closes.get_mut(&key)
            && let Some(entry) = entries
                .iter_mut()
                .find(|e| e.lease_id == ev.lease_id && e.agent_idx == agent_idx)
        {
            if entry.first != ev.first_seen {
                return Err("lease_id_first_seen_mismatch".into());
            }
            if !closing {
                self.stats.stale_reopens_ignored += 1;
                return Ok(true);
            }
            self.stats.duplicate_closes += 1;
            if finish < entry.close_finish {
                entry.close_finish = finish;
                entry.expires_at = finish.saturating_add(self.config.horizon_secs);
                self.refresh_addr(key);
            }
            return Ok(true);
        }

        let reported_at = self.reported_member(owner.agent_id, ev);
        let (closing, finish, omitted_at) =
            self.omitted_by_snapshot(owner.agent_id, ev, closing, finish, reported_at);
        let prune_cutoff = self.prune_cutoff();
        if finish < prune_cutoff {
            return Ok(true);
        }

        if !closing && self.stale_open_refused(ev.first_seen) {
            self.stats.budget_refusals_bound += 1;
            return Ok(false);
        }
        let expired = !closing && self.wheel.last_now.is_some_and(|now| finish <= now);
        let mut replace = None;
        let cap_cutoff = self.evidence_cutoff(prune_cutoff);
        if self.config.history_cap > 0
            && let Some(set) = self.addr_leases.get(&key)
            && set.leases.len() >= self.config.history_cap
        {
            let incoming = addr_cap_rank(
                cap_cutoff,
                finish,
                ev.first_seen,
                owner.agent_id,
                ev.lease_id,
            );
            let victim = set
                .leases
                .iter()
                .enumerate()
                .map(|(pos, l)| {
                    let agent = self.owners.agent_bytes(l.agent_idx);
                    (
                        addr_cap_rank(cap_cutoff, l.finish, l.first, agent, l.lease_id),
                        pos,
                    )
                })
                .min();
            match victim {
                Some((rank, pos)) if rank <= incoming => {
                    let boundary =
                        addr_omission_boundary(&self.addr_omission_caps, key, &set.leases[pos]);
                    replace = Some((pos, boundary >= cap_cutoff));
                }
                _ if incoming.0 && closing => {
                    return Ok(self.record_rejected_addr_close(key, owner, ev, finish, cap_cutoff));
                }
                _ => {
                    if incoming.0 {
                        self.stats.history_evicted += 1;
                        return Ok(self.record_refused_member(owner.agent_id, ev));
                    }
                    return Ok(true);
                }
            }
        }
        let evicted_addr_tombstone = match replace {
            Some((pos, true)) => self.addr_leases.get(&key).and_then(|set| {
                let evicted = set.leases[pos];
                let close_finish = addr_omission_boundary(&self.addr_omission_caps, key, &evicted);
                let omitted = self.addr_omission_caps.contains_key(&AddrLeaseId {
                    key,
                    agent_idx: evicted.agent_idx,
                    lease_id: evicted.lease_id,
                });
                (evicted.closed || omitted).then_some(EvictedAddrClose {
                    lease_id: evicted.lease_id,
                    agent_idx: evicted.agent_idx,
                    first: evicted.first,
                    close_finish,
                    expires_at: close_finish.saturating_add(self.config.horizon_secs),
                })
            }),
            _ => None,
        };
        let evicted_addr_report = match replace {
            Some((pos, true)) if evicted_addr_tombstone.is_none() => {
                self.addr_leases.get(&key).and_then(|set| {
                    let evicted = set.leases[pos];
                    let session = self
                        .snapshots
                        .get(&evicted.agent_idx)
                        .filter(|s| s.seen_addrs.contains(&(key, evicted.lease_id)))
                        .map(|s| s.snapshot_time);
                    self.reported_snapshot(
                        evicted.agent_idx,
                        evicted.first,
                        evicted.finish,
                        cap_cutoff,
                    )
                    .max(session)
                    .map(|at| {
                        (
                            (evicted.agent_idx, EventKey::Address(key), evicted.lease_id),
                            at,
                        )
                    })
                })
            }
            _ => None,
        };

        let new_set = !self.addr_leases.contains_key(&key);
        if self.budget_bounded() {
            let mut growth = self.owners.agent_growth(owner.agent_id) + seen_growth;
            growth += match self.addr_leases.get(&key) {
                Some(_) if replace.is_some() => 0,
                Some(set) => {
                    vec_growth_bytes::<AddrLease>(set.leases.len(), set.leases.capacity(), 1)
                }
                None => {
                    self.addr_leases.insert_growth_bytes()
                        + vec_growth_bytes::<AddrLease>(0, 0, 1)
                        + self.addr_heap_growth()
                }
            };
            if evicted_addr_tombstone.is_some() {
                growth += self.addr_evicted_close_growth(key);
            }
            if let Some((member, _)) = evicted_addr_report {
                growth += self.reported_member_growth(member);
            }
            if !closing && !expired {
                growth += presence_growth;
            }
            if omitted_at.is_some() {
                growth += self.addr_omission_caps.insert_growth_bytes();
            }
            if !self.admit(false, new_set, growth) {
                if closing {
                    self.raise_refusal_floor(finish.saturating_add(self.config.horizon_secs));
                }
                return Ok(false);
            }
        }

        let agent_idx = self.owners.intern_agent(owner.agent_id);
        let lease = AddrLease {
            lease_id: ev.lease_id,
            first: ev.first_seen,
            finish,
            agent_idx,
            closed: closing,
            expired,
        };
        if expired {
            self.stats.expired_leases += 1;
        }
        let evicted_cap_id = {
            let leases = &mut self
                .addr_leases
                .get_or_insert_with(key, || AddrLeaseSet {
                    leases: Vec::new(),
                    scheduled: None,
                })
                .leases;
            match replace {
                Some((pos, in_horizon)) => {
                    let evicted = leases[pos];
                    leases[pos] = lease;
                    if in_horizon {
                        self.stats.history_evicted += 1;
                    }
                    Some(AddrLeaseId {
                        key,
                        agent_idx: evicted.agent_idx,
                        lease_id: evicted.lease_id,
                    })
                }
                None => {
                    let before = leases.capacity();
                    leases.push(lease);
                    self.entry_bytes += (leases.capacity() - before) * size_of::<AddrLease>();
                    None
                }
            }
        };
        if let Some(id) = evicted_cap_id {
            self.addr_omission_caps.remove(&id);
        }
        if let Some(entry) = evicted_addr_tombstone {
            self.record_evicted_addr_close(key, entry, cap_cutoff);
        }
        if let Some((member, at)) = evicted_addr_report {
            self.note_reported_member(member, at);
        }
        if mark {
            self.mark_seen_addr(agent_idx, key, ev.lease_id);
        }
        if let Some(snapshot_time) = omitted_at {
            let id = AddrLeaseId {
                key,
                agent_idx,
                lease_id: ev.lease_id,
            };
            if self.admit(false, false, self.addr_omission_caps.insert_growth_bytes()) {
                self.addr_omission_caps.insert(id, snapshot_time);
            } else {
                if let Some(lease) = self.addr_leases.get_mut(&key).and_then(|set| {
                    set.leases
                        .iter_mut()
                        .find(|l| l.lease_id == ev.lease_id && l.agent_idx == agent_idx)
                }) {
                    lease.closed = true;
                }
                self.raise_refusal_floor(snapshot_time.saturating_add(self.config.horizon_secs));
            }
        }
        self.refresh_addr(key);
        Ok(true)
    }

    /// Time-T lookup using the configured skew tolerance.
    #[inline]
    pub fn lookup(&self, key: &LookupKey, time: i64) -> LookupOutcome {
        self.lookup_with_skew(key, time, self.config.skew_secs)
    }

    /// Time-T lookup with an explicit skew tolerance (`0` for exact boundaries).
    ///
    /// Every qualifying interval is ranked before owners are counted, so the
    /// winner and ambiguity do not depend on history order.
    pub fn lookup_with_skew(&self, key: &LookupKey, time: i64, skew: i64) -> LookupOutcome {
        let Some(key_ref) = self.find_lookup_key(key) else {
            return LookupOutcome::NotFound;
        };
        let mut cur = self.key_head(key_ref);
        let mut best: Option<Candidate> = None;
        let mut tied = false;
        let mut seen_inline = [EMPTY; 8];
        let mut seen_len = 0usize;
        let mut seen_overflow: Vec<u32> = Vec::new();

        while cur != EMPTY {
            let node = *self.intervals.get(cur);
            let (first, finish) = self.get_times(cur, &node);
            if first.saturating_sub(skew) <= time && time < finish.saturating_add(skew) {
                let owner_id = node.owner_id();
                let inline_len = seen_len.min(seen_inline.len());
                if !seen_inline[..inline_len].contains(&owner_id)
                    && !seen_overflow.contains(&owner_id)
                {
                    if seen_len < seen_inline.len() {
                        seen_inline[seen_len] = owner_id;
                    } else {
                        seen_overflow.push(owner_id);
                    }
                    seen_len += 1;
                }
                let candidate = Candidate {
                    owner_id,
                    lease_id: node.lease_id(),
                    first,
                    finish,
                    closed: node.is_closed(),
                    connected: node.is_connected(),
                    remote: node.remote,
                };
                match best {
                    None => best = Some(candidate),
                    Some(current) => {
                        match self.compare_owner_order(
                            owner_id,
                            first,
                            current.owner_id,
                            current.first,
                        ) {
                            Ordering::Greater => {
                                best = Some(candidate);
                                tied = false;
                            }
                            Ordering::Equal if owner_id != current.owner_id => tied = true,
                            Ordering::Equal if candidate.lease_id < current.lease_id => {
                                best = Some(candidate);
                            }
                            _ => {}
                        }
                    }
                }
            }
            cur = node.next;
        }

        let Some(best) = best else {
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
                owner_id: best.owner_id,
                first_seen: best.first,
                finish: best.finish,
                closed: best.closed,
                connected: best.connected,
                remote: (best.remote != EMPTY).then(|| self.remotes.get(best.remote)),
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
    ///
    /// The first call, or a jump of a full wheel rotation, rescans every key;
    /// otherwise only the slots for the elapsed ticks are drained.
    pub fn advance_time(&mut self, now_secs: i64) {
        if self.reported_members.len() > 0 && self.wheel.last_now.is_none_or(|prev| now_secs > prev)
        {
            let cutoff = self
                .prune_cutoff()
                .max(now_secs.saturating_sub(self.config.horizon_secs));
            self.reported_members.retain(|_, at| *at >= cutoff);
        }
        match self.wheel.last_now {
            Some(prev) if now_secs < prev => return,
            Some(prev) if now_secs - prev < WHEEL_SLOTS as i64 => {
                self.wheel.last_now = Some(now_secs);
                for tick in (prev + 1)..=now_secs {
                    let mut cur = self.wheel.take_slot(ExpiryWheel::slot_for(tick));
                    while cur != EMPTY {
                        let next = self.key_meta(cur).wheel_next;
                        self.expire_due(cur, tick, now_secs);
                        cur = next;
                    }
                }
            }
            _ => {
                self.wheel.last_now = Some(now_secs);
                self.wheel.slots.fill(EMPTY);
                let families = [
                    (KEY_FAM_ENDPOINT, self.endpoints.high_water()),
                    (KEY_FAM_EXACT, self.exact_peers.high_water()),
                    (KEY_FAM_RELAXED, self.relaxed_peers.high_water()),
                ];
                for (family, high_water) in families {
                    for slot in 0..high_water as u32 {
                        let key_ref = Self::pack_key_ref(family, slot);
                        if self.key_exists(key_ref) {
                            self.expire_key(key_ref, now_secs);
                        }
                    }
                }
            }
        }
        self.expire_addr_leases(now_secs);
    }

    /// Handle a key detached from the wheel slot drained at `tick`. A key
    /// queued for a later rotation of the same slot is linked back in place.
    fn expire_due(&mut self, key_ref: u32, tick: i64, now_secs: i64) {
        self.set_key_flag(key_ref, KEY_FLAG_WHEEL_QUEUED, false);
        let deadline = self.key_deadline(key_ref);
        if deadline > tick {
            self.wheel_link(key_ref, deadline);
            return;
        }
        self.expire_key(key_ref, now_secs);
    }

    /// Expire and evict a key's intervals. The key must not be linked in the
    /// wheel: it was just drained, or the full rescan cleared every slot.
    fn expire_key(&mut self, key_ref: u32, now_secs: i64) {
        let horizon = self.config.horizon_secs;
        self.set_key_flag(key_ref, KEY_FLAG_WHEEL_QUEUED, false);
        let was_active = self.key_has_active(key_ref);
        let mut prev = EMPTY;
        let mut cur = self.key_head(key_ref);
        let mut earliest_next: Option<i64> = None;

        while cur != EMPTY {
            let mut node = *self.intervals.get(cur);
            let next = node.next;
            let (_first, finish) = self.get_times(cur, &node);

            if node.is_active() && finish <= now_secs {
                node.set_expired(true);
                self.intervals.get_mut(cur).set_expired(true);
                self.stats.expired_leases += 1;
            }

            let event_at = if node.is_active() {
                finish
            } else {
                self.omission_boundary(cur, finish).saturating_add(horizon)
            };
            if event_at <= now_secs {
                self.unlink(key_ref, prev, cur);
                self.free_interval(cur);
                let agent_idx = self.owners.meta(node.owner_id()).agent_idx;
                self.note_agent_interval_freed(key_ref, agent_idx);
                cur = next;
                continue;
            }

            earliest_next = Some(earliest_next.map_or(event_at, |e| e.min(event_at)));
            prev = cur;
            cur = next;
        }

        if let Some(entries) = self.evicted_closes.get_mut(&key_ref) {
            entries.retain(|e| e.expires_at > now_secs);
            if entries.is_empty() {
                if let Some(v) = self.evicted_closes.remove(&key_ref) {
                    self.entry_bytes -= v.capacity() * size_of::<EvictedClose>();
                }
            } else if let Some(min_at) = entries.iter().map(|e| e.expires_at).min() {
                earliest_next = Some(earliest_next.map_or(min_at, |e| e.min(min_at)));
            }
        }

        let now_active = self.recompute_has_active(key_ref);
        self.sync_presence(key_ref, was_active, now_active);

        if self.key_head(key_ref) == EMPTY {
            self.remove_empty_key(key_ref);
            self.stats.expired_keys += 1;
        } else if let Some(at) = earliest_next {
            self.ensure_queued(key_ref, at);
        }
    }

    fn expire_addr_leases(&mut self, now_secs: i64) {
        let horizon = self.config.horizon_secs;
        while let Some(&Reverse((at, partition, ip))) = self.addr_expiry.peek() {
            if at > now_secs {
                break;
            }
            self.addr_expiry.pop();
            let key = AddrKey { ip, partition };
            let Some(set) = self.addr_leases.get_mut(&key) else {
                continue;
            };
            if set.scheduled != Some(at) {
                continue;
            }
            set.scheduled = None;
            for lease in set.leases.iter_mut() {
                if lease.is_active() && lease.finish <= now_secs {
                    lease.expired = true;
                    self.stats.expired_leases += 1;
                }
            }
            let mut i = 0;
            while i < set.leases.len() {
                if addr_lease_next_event(&self.addr_omission_caps, key, &set.leases[i], horizon)
                    <= now_secs
                {
                    let removed = set.leases.swap_remove(i);
                    self.addr_omission_caps.remove(&AddrLeaseId {
                        key,
                        agent_idx: removed.agent_idx,
                        lease_id: removed.lease_id,
                    });
                } else {
                    i += 1;
                }
            }
            if let Some(entries) = self.addr_evicted_closes.get_mut(&key) {
                entries.retain(|e| e.expires_at > now_secs);
                if entries.is_empty()
                    && let Some(v) = self.addr_evicted_closes.remove(&key)
                {
                    self.entry_bytes -= v.capacity() * size_of::<EvictedAddrClose>();
                }
            }
            self.refresh_addr(key);
        }
    }

    /// Close the agent's omitted address leases in place. A set whose next
    /// event moves earlier has its live `addr_expiry` entry rewritten and the
    /// heap rebuilt in place. Only an omission cap for an already-expired
    /// lease allocates, within `max_bytes`; a refused cap closes the lease at
    /// its finish and raises the refusal floor instead.
    fn close_omitted_addr_leases(&mut self, agent_idx: u32, session: &SnapshotSession) -> u64 {
        let snapshot_time = session.snapshot_time;
        let horizon = self.config.horizon_secs;
        let mut room = self.byte_room();
        let mut closed = 0u64;
        let mut rescheduled = false;
        let Self {
            addr_leases,
            addr_presence,
            addr_idx,
            addr_omission_caps,
            stats,
            evicted_close_refusal_floor,
            reported_members,
            ..
        } = self;
        for (key, set) in addr_leases.iter_mut() {
            let mut changed = false;
            for lease in set.leases.iter_mut() {
                if lease.agent_idx != agent_idx
                    || session.seen_addrs.contains(&(*key, lease.lease_id))
                    || lease.first > snapshot_time
                    || reported_members
                        .get(&(agent_idx, EventKey::Address(*key), lease.lease_id))
                        .is_some_and(|&at| at >= snapshot_time)
                {
                    continue;
                }
                let id = AddrLeaseId {
                    key: *key,
                    agent_idx,
                    lease_id: lease.lease_id,
                };
                if snapshot_time <= lease.finish {
                    if !lease.closed && (snapshot_time < lease.finish || !lease.expired) {
                        closed += 1;
                    }
                    lease.closed = true;
                    lease.finish = snapshot_time;
                    changed = true;
                    addr_omission_caps.remove(&id);
                } else if let Some(cap) = addr_omission_caps.get_mut(&id) {
                    if snapshot_time < *cap {
                        *cap = snapshot_time;
                        changed = true;
                    }
                } else if !lease.closed {
                    let growth = addr_omission_caps.insert_growth_bytes();
                    if growth <= room {
                        room -= growth;
                        addr_omission_caps.insert(id, snapshot_time);
                    } else {
                        lease.closed = true;
                        changed = true;
                        stats.budget_refusals_bound += 1;
                        *evicted_close_refusal_floor = (*evicted_close_refusal_floor)
                            .max(snapshot_time.saturating_add(horizon));
                    }
                }
            }
            if !changed {
                continue;
            }
            if !set.leases.iter().any(AddrLease::is_active) {
                addr_update_in(addr_presence, addr_idx, *key, |refs| {
                    refs & ADDR_SOCKET_MASK
                });
            }
            if let Some(next) = set
                .leases
                .iter()
                .map(|l| addr_lease_next_event(&*addr_omission_caps, *key, l, horizon))
                .min()
                && set.scheduled.is_some_and(|scheduled| next < scheduled)
            {
                set.scheduled = Some(next);
                rescheduled = true;
            }
        }
        if rescheduled {
            let mut entries = std::mem::take(&mut self.addr_expiry).into_vec();
            for Reverse((due, partition, ip)) in entries.iter_mut() {
                if let Some(scheduled) = self
                    .addr_leases
                    .get(&AddrKey::new(*partition, *ip))
                    .and_then(|set| set.scheduled)
                    && scheduled < *due
                {
                    *due = scheduled;
                }
            }
            self.addr_expiry = BinaryHeap::from(entries);
        }
        closed
    }

    /// Re-derive an address's lease presence from its lease set and schedule
    /// the set's next expiry or horizon event.
    ///
    /// A set owns at most one live `addr_expiry` entry; superseded entries are
    /// stale. Moving a set earlier compacts stale entries out of a full heap
    /// first, which always frees the set's own superseded entry, so the push
    /// never grows the heap.
    fn refresh_addr(&mut self, key: AddrKey) {
        let horizon = self.config.horizon_secs;
        let mut active = false;
        let mut remove = false;
        let mut push = None;
        let evicted_min = self
            .addr_evicted_closes
            .get(&key)
            .and_then(|v| v.iter().map(|e| e.expires_at).min());
        let caps = &self.addr_omission_caps;
        if let Some(set) = self.addr_leases.get_mut(&key) {
            active = set.leases.iter().any(AddrLease::is_active);
            let next_at = set
                .leases
                .iter()
                .map(|l| addr_lease_next_event(caps, key, l, horizon))
                .min()
                .map(|at| evicted_min.map_or(at, |e| at.min(e)));
            match next_at {
                None => remove = true,
                Some(at) if set.scheduled.is_none_or(|scheduled| at < scheduled) => {
                    push = Some((at, set.scheduled.is_some()));
                    set.scheduled = Some(at);
                }
                Some(_) => {}
            }
        }
        if remove {
            if let Some(set) = self.addr_leases.remove(&key) {
                self.entry_bytes -= set.leases.capacity() * size_of::<AddrLease>();
            }
            if let Some(v) = self.addr_evicted_closes.remove(&key) {
                self.entry_bytes -= v.capacity() * size_of::<EvictedAddrClose>();
                if let Some(until) = v.iter().map(|e| e.expires_at).max() {
                    self.raise_refusal_floor(until);
                }
            }
        }
        if let Some((at, supersedes)) = push {
            if supersedes && self.addr_expiry.len() == self.addr_expiry.capacity() {
                let leases = &self.addr_leases;
                self.addr_expiry.retain(|Reverse((due, partition, ip))| {
                    leases
                        .get(&AddrKey::new(*partition, *ip))
                        .is_some_and(|set| set.scheduled == Some(*due))
                });
            }
            self.addr_expiry.push(Reverse((at, key.partition, key.ip)));
        }
        self.addr_update(key, |refs| {
            if active {
                refs | ADDR_LEASE_FLAG
            } else {
                refs & ADDR_SOCKET_MASK
            }
        });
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

    #[inline]
    fn budget_bounded(&self) -> bool {
        self.config.max_entries != usize::MAX || self.config.max_bytes != usize::MAX
    }

    /// Admit an event whose projected allocation growth is `growth` bytes,
    /// refusing `connected` leases before they reach the `bound` reserve.
    fn admit(&mut self, connected: bool, new_key: bool, growth: usize) -> bool {
        if !self.budget_bounded() {
            return true;
        }
        let reserve = |limit: usize| {
            if connected && limit != usize::MAX {
                (limit as u128 * self.config.bound_reserve_bps as u128 / 10_000) as usize
            } else {
                0
            }
        };
        let entry_limit = self
            .config
            .max_entries
            .saturating_sub(reserve(self.config.max_entries));
        let entries_ok = !new_key || self.entry_count() < entry_limit;
        let byte_limit = self
            .config
            .max_bytes
            .saturating_sub(reserve(self.config.max_bytes));
        let bytes_ok = growth == 0
            || self.config.max_bytes == usize::MAX
            || self.accounted_bytes().saturating_add(growth) <= byte_limit;
        if entries_ok && bytes_ok {
            return true;
        }
        if connected {
            self.stats.budget_refusals_connected += 1;
        } else {
            self.stats.budget_refusals_bound += 1;
        }
        false
    }

    /// Entries counted against `max_entries`: socket keys plus independently
    /// tracked address-lease keys. Address presence derived from socket keys
    /// is not counted again.
    #[inline]
    fn entry_count(&self) -> usize {
        self.key_count() + self.addr_leases.len()
    }

    fn new_key_growth(&self, key: &EventKey) -> usize {
        let (slab, slots) = match key {
            EventKey::Endpoint(_) => (
                self.endpoints.alloc_growth_bytes(),
                self.endpoint_idx.projected_growth_bytes(),
            ),
            EventKey::ExactPeer(_) => (
                self.exact_peers.alloc_growth_bytes(),
                self.exact_peer_idx.projected_growth_bytes(),
            ),
            EventKey::RelaxedPeer(_) => (
                self.relaxed_peers.alloc_growth_bytes(),
                self.relaxed_peer_idx.projected_growth_bytes(),
            ),
            EventKey::Address(_) => (0, 0),
        };
        slab + slots
    }

    fn track_growth(&self, agent_idx: Option<u32>) -> usize {
        match agent_idx.and_then(|a| self.agent_keys.get(&a)) {
            Some(entry) => vec_growth_bytes::<u32>(entry.keys.len(), entry.keys.capacity(), 1),
            None => self.agent_keys.insert_growth_bytes() + vec_growth_bytes::<u32>(0, 0, 1),
        }
    }

    fn presence_growth(&self, key: &EventKey) -> usize {
        let (partition, ip) = event_partition_ip(key);
        if self.addr_find(&AddrKey::new(partition, ip)).is_some() {
            0
        } else {
            self.addr_presence.alloc_growth_bytes() + self.addr_idx.projected_growth_bytes()
        }
    }

    #[inline]
    fn wide_growth(&self) -> usize {
        self.wide_times.insert_growth_bytes()
    }

    fn seen_growth(&self, agent_idx: u32, member: SeenEntry) -> usize {
        self.snapshots
            .get(&agent_idx)
            .filter(|s| !s.seen.contains(&member))
            .map_or(0, |s| {
                map_growth_bytes::<SeenEntry>(s.seen.len(), s.seen.capacity(), s.seen.capacity())
            })
    }

    fn seen_addr_growth(&self, agent_idx: u32, member: SeenAddrEntry) -> usize {
        let session = self.snapshots.get(&agent_idx);
        session
            .filter(|s| !s.seen_addrs.contains(&member))
            .map_or(0, |s| {
                map_growth_bytes::<SeenAddrEntry>(
                    s.seen_addrs.len(),
                    s.seen_addrs.capacity(),
                    s.seen_addrs.capacity(),
                )
            })
    }

    #[inline]
    fn addr_heap_growth(&self) -> usize {
        vec_growth_bytes::<AddrExpiry>(self.addr_expiry.len(), self.addr_expiry.capacity(), 1)
    }

    /// Record a reported `SNAPSHOT` member of an existing lease whose
    /// lifecycle the event does not change. Returns `Ok(false)` when refused.
    fn mark_reported_member(
        &mut self,
        mark: bool,
        connected: bool,
        agent_idx: u32,
        key_ref: u32,
        lease_id: u64,
    ) -> Result<bool, String> {
        if mark {
            let growth = self.seen_growth(agent_idx, (key_ref, lease_id));
            if !self.admit(connected, false, growth) {
                return Ok(false);
            }
            self.mark_seen(agent_idx, key_ref, lease_id);
        }
        Ok(true)
    }

    fn mark_reported_addr_member(
        &mut self,
        mark: bool,
        agent_idx: u32,
        key: AddrKey,
        lease_id: u64,
    ) -> bool {
        if mark {
            let growth = self.seen_addr_growth(agent_idx, (key, lease_id));
            if !self.admit(false, false, growth) {
                return false;
            }
            self.mark_seen_addr(agent_idx, key, lease_id);
        }
        true
    }

    fn mark_seen(&mut self, agent_idx: u32, key_ref: u32, lease_id: u64) {
        if let Some(session) = self.snapshots.get_mut(&agent_idx) {
            let before = session.heap_bytes();
            session.seen.insert((key_ref, lease_id));
            self.entry_bytes += session.heap_bytes() - before;
        }
    }

    fn mark_seen_addr(&mut self, agent_idx: u32, key: AddrKey, lease_id: u64) {
        if let Some(session) = self.snapshots.get_mut(&agent_idx) {
            let before = session.heap_bytes();
            session.seen_addrs.insert((key, lease_id));
            self.entry_bytes += session.heap_bytes() - before;
        }
    }

    fn lookup_owner(
        &mut self,
        owner: &OwnerInput<'_>,
        partition: u32,
        cache: Option<&mut OwnerSlot>,
    ) -> Result<OwnerLookup, String> {
        if let Some(slot) = &cache
            && slot.id != EMPTY
            && slot.partition == partition
        {
            return Ok(OwnerLookup {
                id: Some(slot.id),
                hash: 0,
                len: 0,
            });
        }
        let lookup = self.owners.lookup(partition, owner)?;
        if let (Some(id), Some(slot)) = (lookup.id, cache) {
            *slot = OwnerSlot { id, partition };
        }
        Ok(lookup)
    }

    fn insert_owner(
        &mut self,
        partition: u32,
        owner: &OwnerInput<'_>,
        lookup: &OwnerLookup,
        cache: Option<&mut OwnerSlot>,
    ) -> Result<u32, String> {
        let id = self.owners.insert(partition, owner, lookup)?;
        if let Some(slot) = cache {
            *slot = OwnerSlot { id, partition };
        }
        Ok(id)
    }

    #[inline]
    fn prune_cutoff(&self) -> i64 {
        self.config
            .prune_before
            .unwrap_or_else(|| -self.config.horizon_secs)
    }

    /// Apply the earliest in-horizon completed snapshot of the agent that
    /// omitted a fresh lease: one after it was last seen, or for a terminal
    /// event one at or after it was first seen, never one at or before
    /// `reported_at`, the latest snapshot that reported an evicted lease. A
    /// lease valid through the snapshot ends there, and an open lease keeps
    /// the snapshot time as its omission cap. A non-close lease the refusal
    /// floor refuses is left unchanged.
    fn omitted_by_snapshot(
        &self,
        agent_id: &[u8],
        ev: &WireEvent,
        closed: bool,
        finish: i64,
        reported_at: Option<i64>,
    ) -> (bool, i64, Option<i64>) {
        if self.snapshot_watermarks.len() == 0
            || (!closed && self.stale_open_refused(ev.first_seen))
        {
            return (closed, finish, None);
        }
        let seen = if closed {
            ev.first_seen.saturating_sub(1)
        } else {
            ev.last_seen
        };
        let after = seen
            .max(self.evidence_cutoff(self.prune_cutoff()).saturating_sub(1))
            .max(reported_at.unwrap_or(i64::MIN));
        let omitted_at = self
            .owners
            .find_agent(agent_id)
            .and_then(|a| self.snapshot_watermarks.get(&a))
            .and_then(|times| times.get(times.partition_point(|&t| t <= after)).copied());
        match omitted_at {
            Some(t) if t <= finish => (true, t, (!closed).then_some(t)),
            Some(t) if !closed => (false, finish, Some(t)),
            _ => (closed, finish, None),
        }
    }

    /// The latest completed snapshot of the agent at or after `cutoff` that a
    /// retained open lease valid over `[first, finish)` was reported in: a
    /// snapshot omitting it would have ended it there.
    fn reported_snapshot(
        &self,
        agent_idx: u32,
        first: i64,
        finish: i64,
        cutoff: i64,
    ) -> Option<i64> {
        let times = self.snapshot_watermarks.get(&agent_idx)?;
        times[..times.partition_point(|&t| t < finish)]
            .last()
            .copied()
            .filter(|&t| t >= first.max(cutoff))
    }

    /// The latest completed snapshot recorded as reporting a lease that is no
    /// longer retained.
    fn reported_member(&self, agent_id: &[u8], ev: &WireEvent) -> Option<i64> {
        if self.reported_members.len() == 0 {
            return None;
        }
        let agent_idx = self.owners.find_agent(agent_id)?;
        self.reported_members
            .get(&(agent_idx, member_key(ev.key), ev.lease_id))
            .copied()
    }

    /// The identity of a stored socket key, as `reported_members` keys it.
    fn stored_key(&self, key_ref: u32) -> EventKey {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        member_key(match fam {
            KEY_FAM_ENDPOINT => EventKey::Endpoint(self.endpoints.get(slot).key),
            KEY_FAM_EXACT => EventKey::ExactPeer(self.exact_peers.get(slot).key),
            _ => EventKey::RelaxedPeer(self.relaxed_peers.get(slot).key),
        })
    }

    fn reported_member_growth(&self, member: Member) -> usize {
        if self.reported_members.contains_key(&member) {
            0
        } else {
            self.reported_members.insert_growth_bytes()
        }
    }

    fn note_reported_member(&mut self, member: Member, at: i64) {
        let latest = self.reported_members.get_or_insert_with(member, || at);
        *latest = (*latest).max(at);
    }

    /// Record the snapshot membership of a non-close event that `history_cap`
    /// refused: the open snapshot session it reports in, or the latest
    /// completed snapshot it was valid at. Returns `false` when the byte
    /// budget refuses it.
    fn record_refused_member(&mut self, agent_id: &[u8], ev: &WireEvent) -> bool {
        let Some(agent_idx) = self.owners.find_agent(agent_id) else {
            return true;
        };
        let session = self
            .snapshots
            .get(&agent_idx)
            .filter(|_| ev.op == LeaseOp::Snapshot)
            .map(|s| s.snapshot_time);
        let cutoff = self.evidence_cutoff(self.prune_cutoff());
        let completed = self.reported_snapshot(
            agent_idx,
            ev.first_seen,
            ev.last_seen.saturating_add(1),
            cutoff,
        );
        let Some(at) = completed.max(session) else {
            return true;
        };
        let member = (agent_idx, member_key(ev.key), ev.lease_id);
        if !self.admit(ev.connected, false, self.reported_member_growth(member)) {
            return false;
        }
        self.note_reported_member(member, at);
        true
    }

    /// The oldest terminal boundary still inside the horizon of the shard
    /// clock, or of the replay prune cutoff before the clock starts.
    fn evidence_cutoff(&self, prune_cutoff: i64) -> i64 {
        self.wheel.last_now.map_or(prune_cutoff, |now| {
            prune_cutoff.max(now.saturating_sub(self.config.horizon_secs))
        })
    }

    /// Choose the history-cap victim: intervals already past `cutoff` first,
    /// then the oldest by `(finish, first)`, then the interval a lookup would
    /// rank lowest by owner order and lease id. The victim's flag reports
    /// whether its terminal boundary, including any omission cap, is still in
    /// the horizon. Returns `Err(in_horizon)` when the `incoming` interval
    /// itself ranks lowest and must be dropped.
    fn cap_victim<'a>(
        &'a self,
        key_ref: u32,
        cutoff: i64,
        incoming: CapRank<'a>,
    ) -> Result<(u32, u32, bool), bool> {
        let mut prev = EMPTY;
        let mut cur = self.key_head(key_ref);
        let mut victim: Option<(u32, u32, CapRank<'a>)> = None;
        while cur != EMPTY {
            let node = *self.intervals.get(cur);
            let (first, finish) = self.get_times(cur, &node);
            let meta = self.owners.meta(node.owner_id());
            let rank = (
                finish >= cutoff,
                finish,
                first,
                (meta.flags & OWNER_FLAG_HAS_CONTAINER) != 0,
                Reverse(self.owners.agent_bytes(meta.agent_idx)),
                Reverse(meta.pid),
                Reverse(node.lease_id()),
            );
            if victim.as_ref().is_none_or(|(_, _, best)| rank < *best) {
                victim = Some((prev, cur, rank));
            }
            prev = cur;
            cur = node.next;
        }
        match victim {
            Some((prev, idx, rank)) if rank <= incoming => {
                let (_, finish) = self.get_times(idx, self.intervals.get(idx));
                Ok((prev, idx, self.omission_boundary(idx, finish) >= cutoff))
            }
            _ => Err(incoming.0),
        }
    }

    /// An interval's finish extended to its omission cap, if any.
    fn omission_boundary(&self, idx: u32, finish: i64) -> i64 {
        if self.omission_caps.len() == 0 {
            return finish;
        }
        self.omission_caps
            .get(&idx)
            .map_or(finish, |&(cap, _, _, _)| cap.max(finish))
    }

    /// Count a `late_conflict` when validity changes over `[start, end)` at or
    /// before the late cutoff. A delayed `CLOSE` or omission snapshot shrinking
    /// validity counts even for a single owner; extensions and insertions
    /// require an overlapping competing owner.
    fn note_late_conflict(
        &mut self,
        key_ref: u32,
        owner_id: u32,
        start: i64,
        end: i64,
        shrinking: bool,
    ) {
        let Some(cutoff) = self.config.late_cutoff_secs else {
            return;
        };
        let end = end.min(cutoff.saturating_add(1));
        if start >= end {
            return;
        }
        if shrinking {
            self.stats.late_conflicts += 1;
            return;
        }
        let mut cur = self.key_head(key_ref);
        while cur != EMPTY {
            let node = *self.intervals.get(cur);
            if node.owner_id() != owner_id {
                let (first, finish) = self.get_times(cur, &node);
                if first < end && start < finish {
                    self.stats.late_conflicts += 1;
                    return;
                }
            }
            cur = node.next;
        }
    }

    fn unlink(&mut self, key_ref: u32, prev: u32, idx: u32) {
        let next = self.intervals.get(idx).next;
        if prev == EMPTY {
            self.set_key_head(key_ref, next);
        } else {
            self.intervals.get_mut(prev).next = next;
        }
    }

    fn free_interval(&mut self, idx: u32) {
        let node = *self.intervals.get(idx);
        if node.remote != EMPTY {
            self.remotes.release(node.remote);
        }
        if node.is_wide() {
            self.wide_times.remove(&idx);
        }
        self.omission_caps.remove(&idx);
        self.enrichment_times.remove(&idx);
        self.intervals.free(idx);
    }

    /// Record the earliest omitting snapshot for an omitted, not yet renewed
    /// lease. When the byte budget refuses the cap, the lease is closed in
    /// place at its current finish instead, and `false` is returned.
    fn record_omission_cap(&mut self, idx: u32, snapshot_time: i64) -> bool {
        if let Some((cap, _, _, _)) = self.omission_caps.get_mut(&idx) {
            if snapshot_time < *cap {
                *cap = snapshot_time;
            }
            return true;
        }
        let growth = self.omission_caps.insert_growth_bytes();
        if !self.admit(false, false, growth) {
            self.intervals.get_mut(idx).set_closed();
            self.raise_refusal_floor(snapshot_time.saturating_add(self.config.horizon_secs));
            return false;
        }
        let node = *self.intervals.get(idx);
        let (_, finish) = self.get_times(idx, &node);
        let (owner_at, remote_at) = self
            .enrichment_times
            .remove(&idx)
            .unwrap_or((i64::MIN, i64::MIN));
        self.omission_caps
            .insert(idx, (snapshot_time, owner_at, remote_at, finish));
        true
    }

    /// Bytes a non-connected allocation may still grow before `max_bytes`.
    fn byte_room(&self) -> usize {
        if self.config.max_bytes == usize::MAX {
            usize::MAX
        } else {
            self.config.max_bytes.saturating_sub(self.accounted_bytes())
        }
    }

    fn evicted_close_growth(&self, key_ref: u32) -> usize {
        let cap = self.config.history_cap;
        match self.evicted_closes.get(&key_ref) {
            None => {
                self.evicted_closes.insert_growth_bytes()
                    + vec_growth_bytes::<EvictedClose>(0, 0, 1)
            }
            Some(v) if v.len() >= cap => 0,
            Some(v) => vec_growth_bytes::<EvictedClose>(v.len(), v.capacity(), 1),
        }
    }

    fn record_evicted_close(&mut self, key_ref: u32, entry: EvictedClose, cutoff: i64) -> i64 {
        let cap = self.config.history_cap.max(1);
        let entries = self.evicted_closes.get_or_insert_with(key_ref, Vec::new);
        if entries.len() >= cap {
            entries.retain(|e| e.close_finish >= cutoff);
        }
        if entries.len() >= cap {
            if let Some(pos) = entries
                .iter()
                .enumerate()
                .min_by_key(|(_, e)| (e.close_finish, e.first, Reverse(e.lease_id)))
                .map(|(pos, _)| pos)
            {
                let dropped = std::mem::replace(&mut entries[pos], entry).expires_at;
                self.raise_refusal_floor(dropped);
            }
        } else {
            let before = entries.capacity();
            entries.push(entry);
            self.entry_bytes += (entries.capacity() - before) * size_of::<EvictedClose>();
        }
        entry.expires_at
    }

    /// Keep the terminal evidence of an in-horizon closed socket event that
    /// ranks below every retained interval, so a redelivered `OPEN` of the
    /// same lease cannot later outrank them. Returns `false` when refused.
    fn record_rejected_close(
        &mut self,
        key_ref: u32,
        owner: &OwnerInput<'_>,
        ev: &WireEvent,
        finish: i64,
        cutoff: i64,
    ) -> bool {
        let growth = self.owners.agent_growth(owner.agent_id) + self.evicted_close_growth(key_ref);
        if !self.admit(ev.connected, false, growth) {
            self.raise_refusal_floor(finish.saturating_add(self.config.horizon_secs));
            return false;
        }
        let agent_idx = self.owners.intern_agent(owner.agent_id);
        let expires_at = self.record_evicted_close(
            key_ref,
            EvictedClose {
                lease_id: ev.lease_id,
                agent_idx,
                pid: owner.pid,
                first: ev.first_seen,
                close_finish: finish,
                expires_at: finish.saturating_add(self.config.horizon_secs),
            },
            cutoff,
        );
        self.stats.history_evicted += 1;
        self.ensure_queued(key_ref, expires_at);
        true
    }

    /// Record that terminal evidence expiring at `until` was dropped.
    fn raise_refusal_floor(&mut self, until: i64) {
        self.evicted_close_refusal_floor = self.evicted_close_refusal_floor.max(until);
    }

    /// Whether a fresh non-close lease first seen at `first_seen` must be
    /// refused because it may be a stale `OPEN` of a lease whose terminal
    /// evidence was dropped and would still be inside the horizon.
    fn stale_open_refused(&self, first_seen: i64) -> bool {
        let floor = self.evicted_close_refusal_floor;
        floor != i64::MIN
            && first_seen <= floor.saturating_sub(self.config.horizon_secs)
            && self.wheel.last_now.is_none_or(|now| now < floor)
    }

    /// Address counterpart of [`Self::record_rejected_close`].
    fn record_rejected_addr_close(
        &mut self,
        key: AddrKey,
        owner: &OwnerInput<'_>,
        ev: &WireEvent,
        finish: i64,
        cutoff: i64,
    ) -> bool {
        let growth = self.owners.agent_growth(owner.agent_id) + self.addr_evicted_close_growth(key);
        if !self.admit(false, false, growth) {
            self.raise_refusal_floor(finish.saturating_add(self.config.horizon_secs));
            return false;
        }
        let agent_idx = self.owners.intern_agent(owner.agent_id);
        self.record_evicted_addr_close(
            key,
            EvictedAddrClose {
                lease_id: ev.lease_id,
                agent_idx,
                first: ev.first_seen,
                close_finish: finish,
                expires_at: finish.saturating_add(self.config.horizon_secs),
            },
            cutoff,
        );
        self.stats.history_evicted += 1;
        self.refresh_addr(key);
        true
    }

    fn addr_evicted_close_growth(&self, key: AddrKey) -> usize {
        let cap = self.config.history_cap;
        match self.addr_evicted_closes.get(&key) {
            None => {
                self.addr_evicted_closes.insert_growth_bytes()
                    + vec_growth_bytes::<EvictedAddrClose>(0, 0, 1)
            }
            Some(v) if v.len() >= cap => 0,
            Some(v) => vec_growth_bytes::<EvictedAddrClose>(v.len(), v.capacity(), 1),
        }
    }

    fn record_evicted_addr_close(&mut self, key: AddrKey, entry: EvictedAddrClose, cutoff: i64) {
        let cap = self.config.history_cap.max(1);
        let entries = self.addr_evicted_closes.get_or_insert_with(key, Vec::new);
        if entries.len() >= cap {
            entries.retain(|e| e.close_finish >= cutoff);
        }
        if entries.len() >= cap {
            if let Some(pos) = entries
                .iter()
                .enumerate()
                .min_by_key(|(_, e)| (e.close_finish, e.first, Reverse(e.lease_id)))
                .map(|(pos, _)| pos)
            {
                let dropped = std::mem::replace(&mut entries[pos], entry).expires_at;
                self.raise_refusal_floor(dropped);
            }
        } else {
            let before = entries.capacity();
            entries.push(entry);
            self.entry_bytes += (entries.capacity() - before) * size_of::<EvictedAddrClose>();
        }
    }

    fn track_agent_key(&mut self, agent_idx: u32, key_ref: u32) {
        let entry = self
            .agent_keys
            .get_or_insert_with(agent_idx, AgentKeys::new);
        let before = entry.keys.capacity();
        entry.keys.push(key_ref);
        entry.tracked_estimate += 1;
        self.entry_bytes += (entry.keys.capacity() - before) * size_of::<u32>();
    }

    /// Account for a freed interval of `agent_idx` at `key_ref`, which stops
    /// tracking the key for that agent once it holds none of its intervals.
    fn note_agent_interval_freed(&mut self, key_ref: u32, agent_idx: u32) {
        if self.key_holds_agent(key_ref, agent_idx, EMPTY) {
            return;
        }
        let should_compact = if let Some(entry) = self.agent_keys.get_mut(&agent_idx) {
            entry.tracked_estimate = entry.tracked_estimate.saturating_sub(1);
            entry.keys.len() > entry.tracked_estimate.saturating_mul(2).saturating_add(128)
        } else {
            false
        };
        if should_compact {
            self.compact_agent_keys(agent_idx);
        }
    }

    /// Drop duplicate keys, and keys no longer holding any of the agent's
    /// retained intervals, from its tracked keys, in place and without
    /// allocating.
    fn compact_agent_keys(&mut self, agent_idx: u32) {
        let Some(entry) = self.agent_keys.get_mut(&agent_idx) else {
            return;
        };
        let mut keys = std::mem::take(&mut entry.keys);
        keys.sort_unstable();
        keys.dedup();
        keys.retain(|&key_ref| self.key_holds_agent(key_ref, agent_idx, EMPTY));
        self.restore_agent_keys(agent_idx, keys);
    }

    /// Put back an agent's tracked keys taken out with `mem::take`, removing
    /// the entry (and its accounted capacity) when none remain.
    fn restore_agent_keys(&mut self, agent_idx: u32, keys: Vec<u32>) {
        if keys.is_empty() {
            self.entry_bytes -= keys.capacity() * size_of::<u32>();
            self.agent_keys.remove(&agent_idx);
        } else if let Some(entry) = self.agent_keys.get_mut(&agent_idx) {
            entry.tracked_estimate = keys.len();
            entry.keys = keys;
        }
    }

    /// Whether a key retains an interval of `agent_idx` other than
    /// `skip`, whatever its state: an agent tracks every key where a delayed
    /// close or snapshot can still change its history.
    fn key_holds_agent(&self, key_ref: u32, agent_idx: u32, skip: u32) -> bool {
        let mut cur = self.key_head(key_ref);
        while cur != EMPTY {
            let node = self.intervals.get(cur);
            if cur != skip && self.owners.meta(node.owner_id()).agent_idx == agent_idx {
                return true;
            }
            cur = node.next;
        }
        false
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
        if node.is_wide()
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
        let was_wide = node.is_wide();
        node.first = fi;
        node.finish = ei;
        if wide {
            self.wide_times.insert(idx, (first, finish));
        } else if was_wide {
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

    /// Insert a socket key. Callers pass only socket families.
    fn insert_key_event(&mut self, key: &EventKey) -> u32 {
        match *key {
            EventKey::Endpoint(k) => {
                let slot = self.endpoints.alloc(EndpointEntry {
                    key: k,
                    meta: KeyMeta::default(),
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
                    meta: KeyMeta::default(),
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
                    meta: KeyMeta::default(),
                });
                let seed = self.relaxed_peer_idx.seed();
                let h = hash_relaxed(seed, &k);
                let slab = &self.relaxed_peers;
                self.relaxed_peer_idx
                    .insert(h, slot, |s| hash_relaxed(seed, &slab.get(s).key));
                Self::pack_key_ref(KEY_FAM_RELAXED, slot)
            }
            EventKey::Address(_) => unreachable!("address events never insert socket keys"),
        }
    }

    fn remove_empty_key(&mut self, key_ref: u32) {
        if let Some(v) = self.evicted_closes.remove(&key_ref) {
            self.entry_bytes -= v.capacity() * size_of::<EvictedClose>();
            if let Some(until) = v.iter().map(|e| e.expires_at).max() {
                self.raise_refusal_floor(until);
            }
        }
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
    fn key_meta(&self, key_ref: u32) -> &KeyMeta {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        match fam {
            KEY_FAM_ENDPOINT => &self.endpoints.get(slot).meta,
            KEY_FAM_EXACT => &self.exact_peers.get(slot).meta,
            _ => &self.relaxed_peers.get(slot).meta,
        }
    }

    #[inline]
    fn key_meta_mut(&mut self, key_ref: u32) -> &mut KeyMeta {
        let (fam, slot) = Self::unpack_key_ref(key_ref);
        match fam {
            KEY_FAM_ENDPOINT => &mut self.endpoints.get_mut(slot).meta,
            KEY_FAM_EXACT => &mut self.exact_peers.get_mut(slot).meta,
            _ => &mut self.relaxed_peers.get_mut(slot).meta,
        }
    }

    #[inline]
    fn key_head(&self, key_ref: u32) -> u32 {
        self.key_meta(key_ref).hist_head
    }

    #[inline]
    fn set_key_head(&mut self, key_ref: u32, head: u32) {
        self.key_meta_mut(key_ref).hist_head = head;
    }

    /// The queued deadline, recovered from its 32-bit truncation relative to
    /// the clock.
    #[inline]
    fn key_deadline(&self, key_ref: u32) -> i64 {
        let now = self.wheel.last_now.unwrap_or(0);
        now.saturating_add(self.key_meta(key_ref).deadline.wrapping_sub(now as i32) as i64)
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
            if node.is_active() {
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

    fn sync_presence(&mut self, key_ref: u32, was_active: bool, now_active: bool) {
        if was_active == now_active {
            return;
        }
        let (partition, ip) = self.key_partition_ip(key_ref);
        self.addr_update(AddrKey::new(partition, ip), |refs| {
            let sockets = refs & ADDR_SOCKET_MASK;
            let sockets = if now_active {
                sockets.saturating_add(1).min(ADDR_SOCKET_MASK)
            } else {
                sockets.saturating_sub(1)
            };
            (refs & ADDR_LEASE_FLAG) | sockets
        });
    }

    /// Queue `key_ref` for its next expiry event, relinking an already
    /// queued key in place when the event moves earlier. A later event is left
    /// to the existing link: when it fires, `expire_key` requeues the key.
    /// Deadlines behind the clock fire on the next tick, and deadlines beyond
    /// `MAX_WHEEL_DELAY` wake the key early to be requeued. Before the clock
    /// is initialized nothing is queued: the first `advance_time` rescans
    /// every key and queues each one.
    fn ensure_queued(&mut self, key_ref: u32, at: i64) {
        let Some(now) = self.wheel.last_now else {
            return;
        };
        let at = at.clamp(now.saturating_add(1), now.saturating_add(MAX_WHEEL_DELAY));
        if (self.key_flags(key_ref) & KEY_FLAG_WHEEL_QUEUED) != 0 {
            if at >= self.key_deadline(key_ref) {
                return;
            }
            self.wheel_unlink(key_ref);
        }
        self.wheel_link(key_ref, at);
    }

    /// Link an unqueued key at the head of the wheel slot for `at`.
    fn wheel_link(&mut self, key_ref: u32, at: i64) {
        let slot = ExpiryWheel::slot_for(at);
        let head = self.wheel.slots[slot];
        let deadline = at as i32;
        let meta = self.key_meta_mut(key_ref);
        meta.deadline = deadline;
        meta.wheel_next = head;
        meta.wheel_prev = EMPTY;
        if head != EMPTY {
            self.key_meta_mut(head).wheel_prev = key_ref;
        }
        self.wheel.slots[slot] = key_ref;
        self.set_key_flag(key_ref, KEY_FLAG_WHEEL_QUEUED, true);
    }

    /// Unlink a queued key from its wheel slot.
    fn wheel_unlink(&mut self, key_ref: u32) {
        let KeyMeta {
            wheel_next,
            wheel_prev,
            ..
        } = *self.key_meta(key_ref);
        if wheel_prev == EMPTY {
            let slot = ExpiryWheel::slot_for(self.key_deadline(key_ref));
            self.wheel.slots[slot] = wheel_next;
        } else {
            self.key_meta_mut(wheel_prev).wheel_next = wheel_next;
        }
        if wheel_next != EMPTY {
            self.key_meta_mut(wheel_next).wheel_prev = wheel_prev;
        }
        self.set_key_flag(key_ref, KEY_FLAG_WHEEL_QUEUED, false);
    }

    fn addr_find(&self, key: &AddrKey) -> Option<u32> {
        let h = hash_addr(self.addr_idx.seed(), key);
        let slab = &self.addr_presence;
        self.addr_idx.find(h, |s| {
            let e = slab.get(s);
            e.key.partition == key.partition && e.key.ip == key.ip
        })
    }

    /// Apply `update` to an address-presence entry, creating it when the result
    /// is non-zero and removing it when the result is zero.
    fn addr_update(&mut self, key: AddrKey, update: impl FnOnce(u32) -> u32) {
        addr_update_in(&mut self.addr_presence, &mut self.addr_idx, key, update);
    }
}

/// An address lease's next event, keeping an omitted lease until its
/// omission cap leaves the history horizon.
fn addr_lease_next_event(
    caps: &PeakMap<AddrLeaseId, i64>,
    key: AddrKey,
    lease: &AddrLease,
    horizon: i64,
) -> i64 {
    if lease.is_active() {
        return lease.finish;
    }
    addr_omission_boundary(caps, key, lease).saturating_add(horizon)
}

/// An address lease's finish extended to its omission cap, if any.
/// A key with its non-identity flags cleared.
fn member_key(key: EventKey) -> EventKey {
    match key {
        EventKey::Endpoint(k) => EventKey::Endpoint(EndpointKey { flags: 0, ..k }),
        EventKey::ExactPeer(k) => EventKey::ExactPeer(ExactPeerKey { flags: 0, ..k }),
        EventKey::RelaxedPeer(k) => EventKey::RelaxedPeer(RelaxedPeerKey { flags: 0, ..k }),
        EventKey::Address(k) => EventKey::Address(k),
    }
}

fn addr_omission_boundary(
    caps: &PeakMap<AddrLeaseId, i64>,
    key: AddrKey,
    lease: &AddrLease,
) -> i64 {
    if caps.len() == 0 {
        return lease.finish;
    }
    caps.get(&AddrLeaseId {
        key,
        agent_idx: lease.agent_idx,
        lease_id: lease.lease_id,
    })
    .map_or(lease.finish, |&cap| cap.max(lease.finish))
}

fn addr_update_in(
    presence: &mut ChunkSlab<AddrEntry, SLAB_SHIFT>,
    idx: &mut SlotTable,
    key: AddrKey,
    update: impl FnOnce(u32) -> u32,
) {
    let seed = idx.seed();
    let h = hash_addr(seed, &key);
    let found = idx.find(h, |s| {
        let e = presence.get(s);
        e.key.partition == key.partition && e.key.ip == key.ip
    });
    match found {
        Some(slot) => {
            let next = update(presence.get(slot).refs);
            if next == 0 {
                idx.remove(h, |s| s == slot, |s| hash_addr(seed, &presence.get(s).key));
                presence.free(slot);
            } else {
                presence.get_mut(slot).refs = next;
            }
        }
        None => {
            let refs = update(0);
            if refs == 0 {
                return;
            }
            let slot = presence.alloc(AddrEntry { key, refs });
            idx.insert(h, slot, |s| hash_addr(seed, &presence.get(s).key));
        }
    }
}

#[inline]
fn event_partition(key: &EventKey) -> u32 {
    event_partition_ip(key).0
}

#[inline]
fn event_partition_ip(key: &EventKey) -> (u32, [u8; 16]) {
    match key {
        EventKey::Endpoint(k) => (k.partition, k.ip),
        EventKey::ExactPeer(k) => (k.partition, k.ip),
        EventKey::RelaxedPeer(k) => (k.partition, k.ip),
        EventKey::Address(k) => (k.partition, k.ip),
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

#[inline]
fn hash_remote(seed: u64, ip: &[u8; 16], port: u16) -> u64 {
    mix64(hash_ip(seed, ip) ^ port as u64)
}
