// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Pure-Rust endpoint ownership shard store and compact binary wire codec
//! (`SRO1`) for streaming flow attribution (`serviceradar-telemetry-writer`).
//!
//! Zero external dependencies and zero BEAM/NIF coupling so flow-tier workers
//! can embed shards natively with predictable memory bounds.

mod slab;
mod store;
mod table;
mod types;
pub mod wire;

pub use store::OwnershipShard;
pub use types::{
    AddrKey, BatchSummary, EndpointKey, ExactPeerKey, KeyFamily, LeaseOp, LookupKey, LookupOutcome,
    MemoryStats, OwnedExecOwnership, OwnedOwner, OwnerExecOwnership, OwnerInput, RelaxedPeerKey,
    RemoteEndpoint, ShardConfig, ShardStats, key_bucket, normalize_ip,
};
pub use wire::{BatchHeader, WireError, WireEvent};

#[cfg(test)]
mod tests;
