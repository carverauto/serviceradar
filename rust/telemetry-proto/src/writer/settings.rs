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

use std::collections::BTreeMap;

use prost::Message;
use serde::{Deserialize, Serialize};

use crate::partition::DEFAULT_CANDIDATE_INLINE_MAX_BYTES;

/// Per-dataset coalescer flush limits.
#[derive(Clone, PartialEq, Eq, Message, Serialize, Deserialize)]
pub struct DatasetFlushSettings {
    #[prost(string, tag = "1")]
    pub dataset: String,
    #[prost(uint32, tag = "2")]
    pub max_rows: u32,
    #[prost(uint64, tag = "3")]
    pub max_bytes: u64,
    #[prost(uint64, tag = "4")]
    pub max_age_ms: u64,
}

/// Dynamic runtime settings for `serviceradar-telemetry-writer`.
///
/// [`Default::default`] returns small-install defaults matching `design.md` D11
/// and `scale-alert-evaluation-pipeline` D8/D11. Wire encoding uses strict
/// proto3 zero defaults (non-zero defaults such as `10_000` are always written
/// on the wire) for full interoperability with `protoc`-generated codecs.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TelemetryWriterSettings {
    pub version: u64,
    pub dataset_flush: Vec<DatasetFlushSettings>,
    pub default_flush_max_rows: u32,
    pub default_flush_max_bytes: u64,
    pub default_flush_max_age_ms: u64,
    pub load_concurrency_min: u32,
    pub load_concurrency_max: u32,
    pub load_concurrency_increase_after_successes: u32,
    pub in_flight_budget_messages: u32,
    pub in_flight_budget_bytes: u64,
    pub bucket_counts: BTreeMap<String, u32>,
    pub candidate_inline_max_bytes: u64,
    pub starrocks_enabled: bool,
    pub ack_wait_ms: u64,
    pub progress_interval_ms: u64,
    pub pull_batch_size: u32,
    pub pull_max_bytes: u64,
    pub pull_expires_ms: u64,
    pub publish_retry_backoff_max_ms: u64,
}

#[derive(Clone, PartialEq, Eq, Message)]
struct RawTelemetryWriterSettings {
    #[prost(uint64, tag = "1")]
    version: u64,
    #[prost(message, repeated, tag = "2")]
    dataset_flush: Vec<DatasetFlushSettings>,
    #[prost(uint32, tag = "3")]
    default_flush_max_rows: u32,
    #[prost(uint64, tag = "4")]
    default_flush_max_bytes: u64,
    #[prost(uint64, tag = "5")]
    default_flush_max_age_ms: u64,
    #[prost(uint32, tag = "6")]
    load_concurrency_min: u32,
    #[prost(uint32, tag = "7")]
    load_concurrency_max: u32,
    #[prost(uint32, tag = "8")]
    load_concurrency_increase_after_successes: u32,
    #[prost(uint32, tag = "9")]
    in_flight_budget_messages: u32,
    #[prost(uint64, tag = "10")]
    in_flight_budget_bytes: u64,
    #[prost(btree_map = "string, uint32", tag = "11")]
    bucket_counts: BTreeMap<String, u32>,
    #[prost(uint64, tag = "12")]
    candidate_inline_max_bytes: u64,
    #[prost(bool, tag = "13")]
    starrocks_enabled: bool,
    #[prost(uint64, tag = "14")]
    ack_wait_ms: u64,
    #[prost(uint64, tag = "15")]
    progress_interval_ms: u64,
    #[prost(uint32, tag = "16")]
    pull_batch_size: u32,
    #[prost(uint64, tag = "17")]
    pull_max_bytes: u64,
    #[prost(uint64, tag = "18")]
    pull_expires_ms: u64,
    #[prost(uint64, tag = "19")]
    publish_retry_backoff_max_ms: u64,
}

impl From<&TelemetryWriterSettings> for RawTelemetryWriterSettings {
    fn from(s: &TelemetryWriterSettings) -> Self {
        Self::from(s.clone())
    }
}

impl From<TelemetryWriterSettings> for RawTelemetryWriterSettings {
    fn from(s: TelemetryWriterSettings) -> Self {
        Self {
            version: s.version,
            dataset_flush: s.dataset_flush,
            default_flush_max_rows: s.default_flush_max_rows,
            default_flush_max_bytes: s.default_flush_max_bytes,
            default_flush_max_age_ms: s.default_flush_max_age_ms,
            load_concurrency_min: s.load_concurrency_min,
            load_concurrency_max: s.load_concurrency_max,
            load_concurrency_increase_after_successes: s.load_concurrency_increase_after_successes,
            in_flight_budget_messages: s.in_flight_budget_messages,
            in_flight_budget_bytes: s.in_flight_budget_bytes,
            bucket_counts: s.bucket_counts,
            candidate_inline_max_bytes: s.candidate_inline_max_bytes,
            starrocks_enabled: s.starrocks_enabled,
            ack_wait_ms: s.ack_wait_ms,
            progress_interval_ms: s.progress_interval_ms,
            pull_batch_size: s.pull_batch_size,
            pull_max_bytes: s.pull_max_bytes,
            pull_expires_ms: s.pull_expires_ms,
            publish_retry_backoff_max_ms: s.publish_retry_backoff_max_ms,
        }
    }
}

impl From<RawTelemetryWriterSettings> for TelemetryWriterSettings {
    fn from(r: RawTelemetryWriterSettings) -> Self {
        Self {
            version: r.version,
            dataset_flush: r.dataset_flush,
            default_flush_max_rows: r.default_flush_max_rows,
            default_flush_max_bytes: r.default_flush_max_bytes,
            default_flush_max_age_ms: r.default_flush_max_age_ms,
            load_concurrency_min: r.load_concurrency_min,
            load_concurrency_max: r.load_concurrency_max,
            load_concurrency_increase_after_successes: r.load_concurrency_increase_after_successes,
            in_flight_budget_messages: r.in_flight_budget_messages,
            in_flight_budget_bytes: r.in_flight_budget_bytes,
            bucket_counts: r.bucket_counts,
            candidate_inline_max_bytes: r.candidate_inline_max_bytes,
            starrocks_enabled: r.starrocks_enabled,
            ack_wait_ms: r.ack_wait_ms,
            progress_interval_ms: r.progress_interval_ms,
            pull_batch_size: r.pull_batch_size,
            pull_max_bytes: r.pull_max_bytes,
            pull_expires_ms: r.pull_expires_ms,
            publish_retry_backoff_max_ms: r.publish_retry_backoff_max_ms,
        }
    }
}

impl std::fmt::Debug for TelemetryWriterSettings {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        RawTelemetryWriterSettings::from(self).fmt(f)
    }
}

impl Message for TelemetryWriterSettings {
    fn encode_raw(&self, buf: &mut impl prost::bytes::BufMut) {
        RawTelemetryWriterSettings::from(self).encode_raw(buf);
    }

    fn merge_field(
        &mut self,
        tag: u32,
        wire_type: prost::encoding::WireType,
        buf: &mut impl prost::bytes::Buf,
        ctx: prost::encoding::DecodeContext,
    ) -> Result<(), prost::DecodeError> {
        let mut raw = RawTelemetryWriterSettings::from(std::mem::take(self));
        let merged = raw.merge_field(tag, wire_type, buf, ctx);
        *self = raw.into();
        merged
    }

    fn encoded_len(&self) -> usize {
        RawTelemetryWriterSettings::from(self).encoded_len()
    }

    fn clear(&mut self) {
        *self = Self::default();
    }
}

impl Default for TelemetryWriterSettings {
    fn default() -> Self {
        Self {
            version: 0,
            dataset_flush: Vec::new(),
            default_flush_max_rows: 10_000,
            default_flush_max_bytes: 8 * 1024 * 1024,
            default_flush_max_age_ms: 5_000,
            load_concurrency_min: 1,
            load_concurrency_max: 4,
            load_concurrency_increase_after_successes: 8,
            in_flight_budget_messages: 4_096,
            in_flight_budget_bytes: 32 * 1024 * 1024,
            bucket_counts: BTreeMap::new(),
            candidate_inline_max_bytes: DEFAULT_CANDIDATE_INLINE_MAX_BYTES,
            starrocks_enabled: false,
            ack_wait_ms: 15_000,
            progress_interval_ms: 5_000,
            pull_batch_size: 256,
            pull_max_bytes: 8 * 1024 * 1024,
            pull_expires_ms: 5_000,
            publish_retry_backoff_max_ms: 5_000,
        }
    }
}

impl TelemetryWriterSettings {
    /// Returns the effective flush limits for `dataset`, falling back to defaults.
    pub fn flush_for(&self, dataset: &str) -> DatasetFlushSettings {
        if let Some(cfg) = self
            .dataset_flush
            .iter()
            .find(|entry| entry.dataset == dataset)
        {
            return cfg.clone();
        }
        DatasetFlushSettings {
            dataset: dataset.to_owned(),
            max_rows: self.default_flush_max_rows,
            max_bytes: self.default_flush_max_bytes,
            max_age_ms: self.default_flush_max_age_ms,
        }
    }

    /// Returns the configured StarRocks bucket count for future partitions of `dataset`.
    pub fn bucket_count_for(&self, dataset: &str) -> Option<u32> {
        self.bucket_counts.get(dataset).copied()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decoding_many_repeated_entries_round_trips() {
        let dataset_flush: Vec<DatasetFlushSettings> = (0..5_000)
            .map(|i| DatasetFlushSettings {
                dataset: format!("dataset_{i}"),
                max_rows: i,
                max_bytes: u64::from(i) * 1024,
                max_age_ms: 1_000,
            })
            .collect();
        let bucket_counts: BTreeMap<String, u32> = (0..5_000)
            .map(|i| (format!("dataset_{i}"), i % 64 + 1))
            .collect();
        let settings = TelemetryWriterSettings {
            version: 9,
            dataset_flush,
            bucket_counts,
            ..TelemetryWriterSettings::default()
        };

        let decoded = TelemetryWriterSettings::decode(settings.encode_to_vec().as_slice()).unwrap();
        assert_eq!(decoded, settings);
    }

    #[test]
    fn a_failed_field_merge_keeps_previously_decoded_fields() {
        let mut settings = TelemetryWriterSettings {
            version: 4,
            bucket_counts: BTreeMap::from([("logs".to_owned(), 8)]),
            ..TelemetryWriterSettings::default()
        };
        let mut truncated: &[u8] = &[0x5A, 0x05, 0x01];
        let tag_and_wire = prost::encoding::decode_key(&mut truncated).unwrap();
        let result = settings.merge_field(
            tag_and_wire.0,
            tag_and_wire.1,
            &mut truncated,
            prost::encoding::DecodeContext::default(),
        );
        assert!(result.is_err());
        assert_eq!(settings.version, 4);
        assert_eq!(settings.bucket_count_for("logs"), Some(8));
    }
}
