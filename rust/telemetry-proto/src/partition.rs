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

//! Frozen `v1` partitioning, subject formatting, candidate ids, and UUIDv7 fire keys.
//!
//! Layout (`openspec/changes/scale-alert-evaluation-pipeline/design.md` D2):
//! - 1,024 virtual partitions (`0..1024`), frozen under hash version `v1`.
//! - 128 blocks (`0..128`), each holding 8 consecutive virtual partitions.

use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::alerts::CandidateKind;
use crate::writer::StateFamily;

/// Frozen hash version tag.
pub const HASH_VERSION: &str = "v1";

/// Total number of virtual partitions under hash version `v1`.
pub const VIRTUAL_PARTITION_COUNT: u16 = 1024;

/// Total number of blocks in layout `v1`.
pub const BLOCK_COUNT: u8 = 128;

/// Number of consecutive virtual partitions per block (`1024 / 128`).
pub const PARTITIONS_PER_BLOCK: u16 = VIRTUAL_PARTITION_COUNT / (BLOCK_COUNT as u16);

/// Default inline candidate size ceiling (512 KiB).
pub const DEFAULT_CANDIDATE_INLINE_MAX_BYTES: u64 = 512 * 1024;

/// Subject prefix for alert candidates.
pub const CANDIDATE_SUBJECT_PREFIX: &str = "alerts.candidates.v1";

/// Subject prefix for core-owned state inputs on `STATE_V1`.
pub const STATE_INPUT_SUBJECT_PREFIX: &str = "state.v1";

/// Subject prefix for best-effort plain-NATS flush notifications.
pub const NOTIFY_SUBJECT_PREFIX: &str = "notify.v1";

/// JetStream stream name for writer dead letters.
pub const DLQ_STREAM_NAME: &str = "TELEMETRY_DLQ_V1";

/// Fixed UUID namespace for ServiceRadar promotion-alert fire keys.
///
/// Computed once as UUIDv5(NAMESPACE_OID, b"serviceradar.promotion_alert.fire_key.v1")
/// and frozen here so Rust and Elixir derive identical UUIDs.
pub const PROMOTION_ALERT_NAMESPACE: Uuid = Uuid::from_bytes([
    0xb0, 0x6a, 0x7d, 0xe9, 0xf7, 0xea, 0x57, 0x31, 0xb2, 0x98, 0x57, 0x37, 0xfa, 0x0d, 0xc4, 0xdb,
]);

/// Computes the frozen `v1` virtual partition in `0..1024` for a single key.
pub fn virtual_partition(key: &str) -> u16 {
    let mut hasher = Sha256::new();
    hasher.update(b"v1\0");
    hasher.update(key.as_bytes());
    let digest = hasher.finalize();
    let head = u64::from_be_bytes([
        digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
    ]);
    (head % u64::from(VIRTUAL_PARTITION_COUNT)) as u16
}

/// Computes the frozen `v1` virtual partition in `0..1024` for `(rule_id, group_key)`.
///
/// Both components are length-prefixed (`u32` BE) so `("ab", "c")` and `("a", "bc")`
/// never collide before hashing.
pub fn virtual_partition_for_pair(rule_id: &str, group_key: &str) -> u16 {
    let mut hasher = Sha256::new();
    hasher.update(b"v1\0");
    hasher.update((rule_id.len() as u32).to_be_bytes());
    hasher.update(rule_id.as_bytes());
    hasher.update((group_key.len() as u32).to_be_bytes());
    hasher.update(group_key.as_bytes());
    let digest = hasher.finalize();
    let head = u64::from_be_bytes([
        digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
    ]);
    (head % u64::from(VIRTUAL_PARTITION_COUNT)) as u16
}

/// Maps a virtual partition (`0..1024`) to its block (`0..128`).
pub fn block_for_partition(vp: u16) -> u8 {
    debug_assert!(vp < VIRTUAL_PARTITION_COUNT);
    ((vp % VIRTUAL_PARTITION_COUNT) / PARTITIONS_PER_BLOCK) as u8
}

/// Maps a single routing key to its block (`0..128`) under frozen hash `v1`.
pub fn block_for_key(key: &str) -> u8 {
    block_for_partition(virtual_partition(key))
}

/// Maps `(rule_id, group_key)` to its block (`0..128`) under frozen hash `v1`.
pub fn block_for_pair(rule_id: &str, group_key: &str) -> u8 {
    block_for_partition(virtual_partition_for_pair(rule_id, group_key))
}

/// Computes the 128-bit candidate id for `(rule_id, source_key, kind)`.
pub fn candidate_id_v1(rule_id: &str, source_key: &str, kind: CandidateKind) -> [u8; 16] {
    let mut hasher = Sha256::new();
    hasher.update(b"v1\0cand\0");
    hasher.update((rule_id.len() as u32).to_be_bytes());
    hasher.update(rule_id.as_bytes());
    hasher.update((source_key.len() as u32).to_be_bytes());
    hasher.update(source_key.as_bytes());
    hasher.update([kind as u8]);
    let digest = hasher.finalize();
    let mut id = [0u8; 16];
    id.copy_from_slice(&digest[..16]);
    id
}

/// Formats the `STATE_V1` subject `state.v1.<family>.b<block>`.
pub fn state_input_subject(family: StateFamily, block: u8) -> String {
    debug_assert!(block < BLOCK_COUNT);
    format!(
        "{STATE_INPUT_SUBJECT_PREFIX}.{}.b{:03}",
        family.subject_token(),
        block % BLOCK_COUNT
    )
}

/// Formats the candidate subject `alerts.candidates.v1.b<block>.v<vp>`.
pub fn candidate_subject(block: u8, vp: u16) -> String {
    debug_assert!(block < BLOCK_COUNT);
    debug_assert!(vp < VIRTUAL_PARTITION_COUNT);
    format!(
        "{CANDIDATE_SUBJECT_PREFIX}.b{:03}.v{:04}",
        block % BLOCK_COUNT,
        vp % VIRTUAL_PARTITION_COUNT
    )
}

/// Formats the plain-NATS flush notification subject `notify.v1.<dataset>`.
pub fn notify_subject(dataset: &str) -> String {
    format!("{NOTIFY_SUBJECT_PREFIX}.{dataset}")
}

/// Extracts the 48-bit Unix millisecond timestamp from an RFC 9562 UUIDv7.
///
/// Returns `None` if `uuid`'s version nibble is not `7`.
pub fn uuid_v7_timestamp_ms(uuid: &Uuid) -> Option<u64> {
    let bytes = uuid.as_bytes();
    if (bytes[6] >> 4) != 7 {
        return None;
    }
    Some(u64::from_be_bytes([
        0, 0, bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
    ]))
}

fn finish_deterministic_uuidv7(timestamp_ms: u64, hasher: Sha256) -> Uuid {
    let digest = hasher.finalize();
    let ts = timestamp_ms.to_be_bytes();
    let mut bytes = [0u8; 16];
    bytes[..6].copy_from_slice(&ts[2..8]);
    bytes[6..16].copy_from_slice(&digest[..10]);
    // Set version to 7 (0b0111_xxxx) and variant to RFC 4122 / 9562 (0b10xx_xxxx).
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    Uuid::from_bytes(bytes)
}

/// Computes a deterministic, time-ordered RFC 9562 UUIDv7 from
/// `(timestamp_ms, namespace, name)` using SHA-256 with zero heap allocation.
pub fn deterministic_uuidv7(timestamp_ms: u64, namespace: Uuid, name: &[u8]) -> Uuid {
    let mut hasher = Sha256::new();
    hasher.update(namespace.as_bytes());
    hasher.update(name);
    finish_deterministic_uuidv7(timestamp_ms, hasher)
}

/// Computes the deterministic promotion-alert fire key UUIDv7 from
/// `(timestamp_ms, rule_id, event_id)`.
pub fn fire_key_uuidv7(timestamp_ms: u64, rule_id: &str, event_id: &str) -> Uuid {
    let mut hasher = Sha256::new();
    hasher.update(PROMOTION_ALERT_NAMESPACE.as_bytes());
    hasher.update((rule_id.len() as u32).to_be_bytes());
    hasher.update(rule_id.as_bytes());
    hasher.update((event_id.len() as u32).to_be_bytes());
    hasher.update(event_id.as_bytes());
    finish_deterministic_uuidv7(timestamp_ms, hasher)
}

/// Computes the deterministic promotion-alert fire key UUIDv7 for `(rule_id, event_id)`,
/// preferring the timestamp embedded in `event_id` when it parses as a UUIDv7.
pub fn fire_key_uuidv7_for_event(rule_id: &str, event_id: &str, fallback_ts_ms: u64) -> Uuid {
    let ts_ms = Uuid::parse_str(event_id)
        .ok()
        .and_then(|u| uuid_v7_timestamp_ms(&u))
        .unwrap_or(fallback_ts_ms);
    fire_key_uuidv7(ts_ms, rule_id, event_id)
}

/// Computes the deterministic incident alert fire key UUIDv7 from
/// `(timestamp_ms, rule_id, group_key, incident_seq)`.
pub fn incident_fire_key_uuidv7(
    timestamp_ms: u64,
    rule_id: &str,
    group_key: &str,
    incident_seq: u64,
) -> Uuid {
    let mut hasher = Sha256::new();
    hasher.update(PROMOTION_ALERT_NAMESPACE.as_bytes());
    hasher.update((rule_id.len() as u32).to_be_bytes());
    hasher.update(rule_id.as_bytes());
    hasher.update((group_key.len() as u32).to_be_bytes());
    hasher.update(group_key.as_bytes());
    hasher.update(incident_seq.to_be_bytes());
    finish_deterministic_uuidv7(timestamp_ms, hasher)
}
