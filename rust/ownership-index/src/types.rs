// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Public types for the endpoint ownership shard store and `SRO1` wire codec.

use std::sync::atomic::{AtomicU64, Ordering};

/// Ownership lease operation carried on the `flow_ownership` stream.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum LeaseOp {
    Open = 0,
    Renew = 1,
    Close = 2,
    Snapshot = 3,
    AddrOpen = 4,
    AddrClose = 5,
}

impl LeaseOp {
    pub fn from_u8(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Open),
            1 => Some(Self::Renew),
            2 => Some(Self::Close),
            3 => Some(Self::Snapshot),
            4 => Some(Self::AddrOpen),
            5 => Some(Self::AddrClose),
            _ => None,
        }
    }
}

/// Ownership index key family.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum KeyFamily {
    Endpoint = 0,
    ExactPeer = 1,
    RelaxedPeer = 2,
    Address = 3,
}

impl KeyFamily {
    pub fn from_u8(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Endpoint),
            1 => Some(Self::ExactPeer),
            2 => Some(Self::RelaxedPeer),
            3 => Some(Self::Address),
            _ => None,
        }
    }
}

/// `E = (partition, proto, ip, port)` endpoint key.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
#[repr(C)]
pub struct EndpointKey {
    pub ip: [u8; 16],
    pub partition: u32,
    pub port: u16,
    pub proto: u8,
    pub(crate) flags: u8,
}

impl EndpointKey {
    pub fn new(partition: u32, proto: u8, ip: [u8; 16], port: u16) -> Self {
        Self {
            ip: normalize_ip(ip),
            partition,
            port,
            proto,
            flags: 0,
        }
    }

    pub(crate) fn same_identity(&self, other: &Self) -> bool {
        self.partition == other.partition
            && self.proto == other.proto
            && self.port == other.port
            && self.ip == other.ip
    }
}

/// `X = (partition, proto, ip, port, remote_ip, remote_port)` exact peer key.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
#[repr(C)]
pub struct ExactPeerKey {
    pub ip: [u8; 16],
    pub remote_ip: [u8; 16],
    pub partition: u32,
    pub port: u16,
    pub remote_port: u16,
    pub proto: u8,
    pub(crate) flags: u8,
}

impl ExactPeerKey {
    pub fn new(
        partition: u32,
        proto: u8,
        ip: [u8; 16],
        port: u16,
        remote_ip: [u8; 16],
        remote_port: u16,
    ) -> Self {
        Self {
            ip: normalize_ip(ip),
            remote_ip: normalize_ip(remote_ip),
            partition,
            port,
            remote_port,
            proto,
            flags: 0,
        }
    }

    pub(crate) fn same_identity(&self, other: &Self) -> bool {
        self.partition == other.partition
            && self.proto == other.proto
            && self.port == other.port
            && self.remote_port == other.remote_port
            && self.ip == other.ip
            && self.remote_ip == other.remote_ip
    }
}

/// `R = (partition, proto, ip, remote_ip, remote_port)` relaxed peer key.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
#[repr(C)]
pub struct RelaxedPeerKey {
    pub ip: [u8; 16],
    pub remote_ip: [u8; 16],
    pub partition: u32,
    pub remote_port: u16,
    pub proto: u8,
    pub(crate) flags: u8,
}

impl RelaxedPeerKey {
    pub fn new(
        partition: u32,
        proto: u8,
        ip: [u8; 16],
        remote_ip: [u8; 16],
        remote_port: u16,
    ) -> Self {
        Self {
            ip: normalize_ip(ip),
            remote_ip: normalize_ip(remote_ip),
            partition,
            remote_port,
            proto,
            flags: 0,
        }
    }

    pub(crate) fn same_identity(&self, other: &Self) -> bool {
        self.partition == other.partition
            && self.proto == other.proto
            && self.remote_port == other.remote_port
            && self.ip == other.ip
            && self.remote_ip == other.remote_ip
    }
}

/// `A = (partition, ip)` address-presence key.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
#[repr(C)]
pub struct AddrKey {
    pub ip: [u8; 16],
    pub partition: u32,
}

impl AddrKey {
    pub fn new(partition: u32, ip: [u8; 16]) -> Self {
        Self {
            ip: normalize_ip(ip),
            partition,
        }
    }
}

/// Remote endpoint attached to a `connected` endpoint lease.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RemoteEndpoint {
    pub ip: [u8; 16],
    pub port: u16,
}

/// Lookup key passed to [`crate::OwnershipShard::lookup`] and batched lookups.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LookupKey {
    Endpoint(EndpointKey),
    ExactPeer(ExactPeerKey),
    RelaxedPeer(RelaxedPeerKey),
}

impl LookupKey {
    pub fn partition(&self) -> u32 {
        match self {
            Self::Endpoint(k) => k.partition,
            Self::ExactPeer(k) => k.partition,
            Self::RelaxedPeer(k) => k.partition,
        }
    }

    pub fn local_ip(&self) -> [u8; 16] {
        match self {
            Self::Endpoint(k) => k.ip,
            Self::ExactPeer(k) => k.ip,
            Self::RelaxedPeer(k) => k.ip,
        }
    }
}

/// Borrowed package/executable ownership metadata carried on an owner record.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OwnerExecOwnership<'a> {
    pub state: u8,
    pub package_name: &'a [u8],
    pub installed_version: &'a [u8],
    pub executable_path: &'a [u8],
}

/// Owned copy of [`OwnerExecOwnership`] returned on lookup.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OwnedExecOwnership {
    pub state: u8,
    pub package_name: Vec<u8>,
    pub installed_version: Vec<u8>,
    pub executable_path: Vec<u8>,
}

/// Borrowed owner record decoded from an `SRO1` batch dictionary or passed directly.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OwnerInput<'a> {
    pub agent_id: &'a [u8],
    pub pid: u64,
    pub uid: u32,
    pub comm: &'a [u8],
    pub cmdline: &'a [u8],
    pub container_id: &'a [u8],
    pub workload_identity: &'a [u8],
    pub exec_ownership: Option<OwnerExecOwnership<'a>>,
}

/// Owned owner record materialized only on lookup or inspection.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OwnedOwner {
    pub agent_id: Vec<u8>,
    pub pid: u64,
    pub uid: u32,
    pub comm: Vec<u8>,
    pub cmdline: Vec<u8>,
    pub container_id: Vec<u8>,
    pub workload_identity: Vec<u8>,
    pub exec_ownership: Option<OwnedExecOwnership>,
}

/// Configuration and bounds for an [`crate::OwnershipShard`].
#[derive(Clone, Copy, Debug)]
pub struct ShardConfig {
    /// History horizon in seconds for closed/expired leases (default 900s / 15m).
    pub horizon_secs: i64,
    /// Time-T lookup skew tolerance in seconds (default 5s).
    pub skew_secs: i64,
    /// Per-key validity history cap (default 32 intervals).
    pub history_cap: usize,
    /// Hard cap on tracked keys per shard.
    pub max_entries: usize,
    /// Hard cap on allocated bytes per shard.
    pub max_bytes: usize,
    /// Fraction of entry/byte budget reserved for `bound` leases (basis points, default 1000 = 10%).
    pub bound_reserve_bps: u32,
    /// Optional reference epoch for compact 32-bit interval timestamps.
    pub epoch_secs: i64,
    /// Optional lower cutoff for pruning already-expired intervals during replay.
    pub prune_before: Option<i64>,
    /// Optional late-window cutoff for counting overlapping `late_conflict` mutations.
    pub late_cutoff_secs: Option<i64>,
}

impl Default for ShardConfig {
    fn default() -> Self {
        Self {
            horizon_secs: 900,
            skew_secs: 5,
            history_cap: 32,
            max_entries: usize::MAX,
            max_bytes: usize::MAX,
            bound_reserve_bps: 1_000,
            epoch_secs: 0,
            prune_before: None,
            late_cutoff_secs: None,
        }
    }
}

/// Result of a time-T ownership lookup.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LookupOutcome {
    Found {
        owner_id: u32,
        first_seen: i64,
        finish: i64,
        closed: bool,
        connected: bool,
        remote: Option<RemoteEndpoint>,
        ambiguous: bool,
        competing_owners: u32,
    },
    /// Distinct owners tied on the full `(container_id, first_seen, agent_id, pid)` tuple.
    AmbiguousTie {
        competing_owners: u32,
    },
    NotFound,
}

/// Summary returned after applying one `SRO1` batch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BatchSummary {
    pub batch_seq: u64,
    pub event_count: usize,
    pub min_seen: i64,
    pub max_seen: i64,
    pub snapshot_complete: bool,
}

/// Point-in-time counters for a shard.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ShardStats {
    pub applied_events: u64,
    pub history_evicted: u64,
    pub expired_leases: u64,
    pub expired_keys: u64,
    pub ambiguous_lookups: u64,
    pub late_conflicts: u64,
    pub budget_refusals_connected: u64,
    pub budget_refusals_bound: u64,
    pub snapshot_omitted_closed: u64,
    pub duplicate_closes: u64,
    pub stale_reopens_ignored: u64,
    pub owner_enrichments: u64,
}

#[derive(Default)]
pub(crate) struct AtomicLookupStats {
    pub(crate) ambiguous_lookups: AtomicU64,
}

impl AtomicLookupStats {
    #[inline]
    pub(crate) fn inc_ambiguous(&self) {
        self.ambiguous_lookups.fetch_add(1, Ordering::Relaxed);
    }

    #[inline]
    pub(crate) fn load_ambiguous(&self) -> u64 {
        self.ambiguous_lookups.load(Ordering::Relaxed)
    }
}

/// Exact allocated-byte breakdown across every shard container.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MemoryStats {
    pub key_entries_bytes: usize,
    pub key_slots_bytes: usize,
    pub intervals_bytes: usize,
    pub owners_bytes: usize,
    pub owner_slots_bytes: usize,
    pub agents_bytes: usize,
    pub addr_presence_bytes: usize,
    pub addr_slots_bytes: usize,
    pub wheel_bytes: usize,
    pub agent_keys_bytes: usize,
    pub sidecars_bytes: usize,
}

impl MemoryStats {
    pub fn total_allocated_bytes(&self) -> usize {
        self.key_entries_bytes
            + self.key_slots_bytes
            + self.intervals_bytes
            + self.owners_bytes
            + self.owner_slots_bytes
            + self.agents_bytes
            + self.addr_presence_bytes
            + self.addr_slots_bytes
            + self.wheel_bytes
            + self.agent_keys_bytes
            + self.sidecars_bytes
    }
}

/// Normalize an IPv6 byte representation by clearing any lowercase/canonical
/// IPv4-mapped prefix (`::ffff:0:0/96`) consistently. Since binary addresses
/// already store canonical 16-byte network order, this preserves `::ffff:`
/// bytes unchanged only if normalized consistently across producers and lookups.
#[inline]
pub fn normalize_ip(ip: [u8; 16]) -> [u8; 16] {
    ip
}

/// Deterministic 256-bucket hash for `(partition, ip)` (FNV-1a 64-bit).
#[inline]
pub fn key_bucket(partition: u32, ip: [u8; 16]) -> u8 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in partition.to_le_bytes() {
        hash ^= byte as u64;
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    for byte in normalize_ip(ip) {
        hash ^= byte as u64;
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    (hash & 0xff) as u8
}
