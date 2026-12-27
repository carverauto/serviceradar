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

//! Zero-dependency RFC 9562 UUIDv7 generator built from `SystemTime` and
//! `uuid::Uuid::new_v4()` entropy (no extra Cargo feature or dependency).

use std::time::{SystemTime, UNIX_EPOCH};

use uuid::Uuid;

/// Mints a time-ordered RFC 9562 UUIDv7 from the current Unix millisecond
/// timestamp and CSPRNG random bytes.
pub(crate) fn new_uuid_v7() -> Uuid {
    let ts_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    uuid_v7_from_parts(ts_ms, *Uuid::new_v4().as_bytes())
}

fn uuid_v7_from_parts(ts_ms: u64, mut random_bytes: [u8; 16]) -> Uuid {
    random_bytes[..6].copy_from_slice(&ts_ms.to_be_bytes()[2..8]);
    random_bytes[6] = (random_bytes[6] & 0x0f) | 0x70;
    random_bytes[8] = (random_bytes[8] & 0x3f) | 0x80;
    Uuid::from_bytes(random_bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mints_valid_rfc9562_uuidv7() {
        let id = new_uuid_v7();
        let bytes = id.as_bytes();
        assert_eq!(bytes[6] >> 4, 7);
        assert_eq!(bytes[8] >> 6, 0b10);
        assert_eq!(id.get_version_num(), 7);
    }

    #[test]
    fn orders_lexicographically_by_timestamp_ms() {
        let a = uuid_v7_from_parts(1_765_500_000_100, [0xff; 16]);
        let b = uuid_v7_from_parts(1_765_500_000_101, [0x00; 16]);
        assert_eq!(a.get_version_num(), 7);
        assert_eq!(b.get_version_num(), 7);
        assert!(a.to_string() < b.to_string());
    }
}
