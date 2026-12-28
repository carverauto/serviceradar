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

//! Wire-compatible protobuf types, frozen `v1` partitioning helpers, and
//! default settings for `serviceradar-telemetry-writer` and alert evaluation.
//!
//! Field tags and encodings match:
//! - `proto/writer/telemetry_writer.proto` (`serviceradar.writer.v1`)
//! - `proto/alerts/candidate.proto` (`serviceradar.alerts.v1`)

pub mod alerts;
pub mod partition;
pub mod writer;

use bytes::Bytes;
use prost::Message;
use thiserror::Error;

pub use alerts::{Candidate, CandidateKind};
pub use partition::{
    BLOCK_COUNT, CANDIDATE_SUBJECT_PREFIX, DEFAULT_CANDIDATE_INLINE_MAX_BYTES, DLQ_STREAM_NAME,
    HASH_VERSION, NOTIFY_SUBJECT_PREFIX, PARTITIONS_PER_BLOCK, PROMOTION_ALERT_NAMESPACE,
    STATE_INPUT_SUBJECT_PREFIX, VIRTUAL_PARTITION_COUNT, block_for_key, block_for_pair,
    block_for_partition, candidate_id_v1, candidate_subject, deterministic_uuidv7, fire_key_uuidv7,
    fire_key_uuidv7_for_event, notify_subject, state_input_subject, uuid_v7_timestamp_ms,
    virtual_partition, virtual_partition_for_pair,
};
pub use writer::{
    AdhocScanResult, AnalyticsInventoryInput, AnalyticsPredictionInput, BgpRoutingObservation,
    BmpPeerEvent, BmpPeerSessionInput, BmpRouterEvent, BmpRouterStateInput, DatasetFlushSettings,
    DeadLetterEnvelope, DeviceSnmpFact, EdgeRecordLedgerInput, ExposureDeliveryInput,
    ExposureDeliveryKind, FlushNotification, HeaderEntry, InterfaceHostObservation,
    K8sNodeSnapshotInput, K8sPublicEndpointsInput, MtrPathObservation, NetflowInterfaceCacheEntry,
    PromotionAlertRequest, ServiceCatalogObservation, StateFamily, StateInput,
    TelemetryWriterSettings, TraceSummaryRefreshRequest, TrivyReportInput, state_input,
};

/// Validation and codec errors returned by `serviceradar_telemetry_proto`.
#[derive(Debug, Error)]
pub enum ProtoError {
    #[error("block index {0} is out of range (expected 0..{BLOCK_COUNT})")]
    InvalidBlock(u32),

    #[error("virtual partition {0} is out of range (expected 0..{VIRTUAL_PARTITION_COUNT})")]
    InvalidVirtualPartition(u32),

    #[error(
        "block {block} does not match virtual partition {virtual_partition} (expected {expected})"
    )]
    BlockPartitionMismatch {
        block: u32,
        virtual_partition: u32,
        expected: u32,
    },

    #[error("state input payload is missing")]
    MissingPayload,

    #[error("state input family {family} does not match payload family {payload_family}")]
    FamilyPayloadMismatch { family: i32, payload_family: i32 },

    #[error("state input family {0} is unspecified or unknown")]
    InvalidStateFamily(i32),

    #[error("candidate_id must be 16 bytes (128-bit), got {0}")]
    InvalidCandidateIdLength(usize),

    #[error("protobuf decode error: {0}")]
    Decode(#[from] prost::DecodeError),

    #[error("protobuf encode error: {0}")]
    Encode(#[from] prost::EncodeError),
}

/// Encode any `prost::Message` into a reference-counted [`Bytes`] buffer.
pub fn encode_to_bytes<M: Message>(msg: &M) -> Bytes {
    Bytes::from(msg.encode_to_vec())
}

/// Decode a `prost::Message` from a byte slice.
pub fn decode_from_bytes<M: Message + Default>(buf: &[u8]) -> Result<M, ProtoError> {
    Ok(M::decode(buf)?)
}

#[cfg(test)]
mod tests;
