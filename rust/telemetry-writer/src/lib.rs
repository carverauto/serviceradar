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

//! Core engine and thread-per-core shared-nothing runtime for
//! `serviceradar-telemetry-writer`.
//!
//! Design reference: `openspec/changes/add-rust-telemetry-writer/design.md`
//! (D1-D13). Hot-path encoding follows Longshore's zero-allocation
//! steady-state discipline: pre-allocated worker-local arenas, stack
//! formatters writing directly into the StarRocks/CNPG load buffer,
//! pure sans-I/O transforms, and a thread-local [`alloc_guard::AllocGuard`]
//! to prove steady-state paths never touch the heap.

pub mod alloc_guard;
pub mod arena;
pub mod coalescer;
pub mod tables;
pub mod transforms;
pub mod worker;

pub use alloc_guard::{AllocGuard, sealed};
pub use arena::{ArenaError, RowError, ScratchArena, SinkFormat, TableRowSink};
pub use coalescer::{
    BisectionPlan, BisectionRange, MessageBatchTracker, MessageState, SeenSet, TableBuffer,
    TableCoalescer,
};
pub use tables::{DatasetId, TableId};
pub use transforms::{
    LeafSourceInfo, MessageView, RepublishRequest, TransformError, TransformOutcome,
    TransformOutputs,
};
pub use worker::{
    CnpgConfig, CutoverGate, HealthProbeState, SnapshotEpochs, WorkerHealthSnapshot, WorkerMetrics,
    WorkerPool, WriterConfig,
};

#[cfg(test)]
mod tests;

#[allow(dead_code)]
mod update_capnp {
    include!("../../../elixir/serviceradar_srql/native/srql_nif/schemas/update_capnp.rs");
}

mod arancini {
    include!("../../../elixir/serviceradar_srql/native/srql_nif/src/arancini.rs");
}

#[cfg(test)]
mod test_nats;
