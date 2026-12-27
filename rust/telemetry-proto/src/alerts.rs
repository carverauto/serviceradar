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

//! Wire-compatible types for `proto/alerts/candidate.proto` (`serviceradar.alerts.v1`).

use prost::{Enumeration, Message};
use serde::{Deserialize, Serialize};

use crate::ProtoError;
use crate::partition::{BLOCK_COUNT, VIRTUAL_PARTITION_COUNT, block_for_partition};

/// Distinguishes regular rule matches, recovery matches, and ordered controls.
#[derive(
    Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Enumeration, Serialize, Deserialize,
)]
#[repr(i32)]
pub enum CandidateKind {
    Unspecified = 0,
    Match = 1,
    RecoveryMatch = 2,
    Control = 3,
}

/// Alert candidate published to `alerts.candidates.v1.b<block>.v<vp>`.
///
/// Mirrors `serviceradar.alerts.v1.Candidate` in `proto/alerts/candidate.proto`.
#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct Candidate {
    /// 128-bit deterministic candidate id derived from `(rule_id, source_key, kind)`.
    #[prost(bytes = "vec", tag = "1")]
    pub candidate_id: Vec<u8>,

    #[prost(string, tag = "2")]
    pub rule_id: String,

    #[prost(uint64, tag = "3")]
    pub rule_revision: u64,

    #[prost(enumeration = "CandidateKind", tag = "4")]
    pub kind: i32,

    #[prost(string, tag = "5")]
    pub group_key: String,

    #[prost(string, tag = "6")]
    pub group_values_json: String,

    /// Block index in `[0, 127]`, equal to `virtual_partition / 8`.
    #[prost(uint32, tag = "7")]
    pub block: u32,

    /// Virtual partition index in `[0, 1023]` computed via frozen hash `v1`.
    #[prost(uint32, tag = "8")]
    pub virtual_partition: u32,

    #[prost(string, tag = "9")]
    pub signal_type: String,

    #[prost(int64, tag = "10")]
    pub metric_violation_increment: i64,

    #[prost(bool, tag = "11")]
    pub recovery_match: bool,

    #[prost(string, tag = "12")]
    pub record_id: String,

    #[prost(int64, tag = "13")]
    pub record_timestamp_ns: i64,

    #[prost(string, tag = "14")]
    pub inline_payload_json: String,

    /// True when the encoded candidate exceeded `candidate_inline_max_bytes`
    /// and the evaluator must complete it from `(stored_table, stored_record_ref)`.
    #[prost(bool, tag = "15")]
    pub truncated_to_reference: bool,

    #[prost(string, tag = "16")]
    pub stored_table: String,

    #[prost(string, tag = "17")]
    pub stored_record_ref: String,

    #[prost(string, tag = "18")]
    pub rule_read_fields_json: String,

    #[prost(string, tag = "19")]
    pub seasonal_disposition: String,
}

impl Candidate {
    /// Returns the typed [`CandidateKind`] enum value.
    pub fn kind_enum(&self) -> CandidateKind {
        CandidateKind::try_from(self.kind).unwrap_or(CandidateKind::Unspecified)
    }

    /// Validates invariants on routing coordinates and candidate identity.
    pub fn validate(&self) -> Result<(), ProtoError> {
        if self.candidate_id.len() != 16 {
            return Err(ProtoError::InvalidCandidateIdLength(
                self.candidate_id.len(),
            ));
        }
        if self.virtual_partition >= u32::from(VIRTUAL_PARTITION_COUNT) {
            return Err(ProtoError::InvalidVirtualPartition(self.virtual_partition));
        }
        if self.block >= u32::from(BLOCK_COUNT) {
            return Err(ProtoError::InvalidBlock(self.block));
        }
        let expected_block = u32::from(block_for_partition(self.virtual_partition as u16));
        if self.block != expected_block {
            return Err(ProtoError::BlockPartitionMismatch {
                block: self.block,
                virtual_partition: self.virtual_partition,
                expected: expected_block,
            });
        }
        Ok(())
    }
}
