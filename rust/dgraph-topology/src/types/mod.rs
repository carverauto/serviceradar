/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

mod canonical_edge;
mod canonical_graph;
mod external;
mod writes;

pub use canonical_edge::{CanonicalEdge, NeighbourhoodEdge, link_key};
pub use canonical_graph::{CanonicalDevice, CanonicalGraph, TopologyView};
pub use external::{
    BlastRadiusResult, DEFAULT_EGRESS_TARGETS_LIMIT, EgressClaim, EgressDeviceRef,
    EgressTopologyResult, ExternalEdgeKind, ExternalEdgeRef, ExternalEdgeWrite,
    ExternalEgressTargetsResult, ExternalNodeKind, ExternalNodeRef, ExternalNodeWrite,
    ExternalPruneItem, ExternalPrunePage, ExternalPrunePhase, ExternalSnapshotWrite,
    ExternalStatusPatch, ExternalUpsertStats, MAX_EGRESS_TARGETS_LIMIT, MultiHopTraceResult,
    clamp_max_hops, clamp_query_limit,
};
pub use writes::{
    ChangeWrite, DeviceWrite, EdgeKind, EdgeWrite, HOSTED_PROJECTION_INGESTORS, HopWrite,
    InterfaceWrite, MtrMetrics, PrefixWrite, validate_hosted_ingestor,
};
