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

use crate::{
    BLOCK_COUNT, PROMOTION_ALERT_NAMESPACE, StateFamily, VIRTUAL_PARTITION_COUNT, block_for_key,
    block_for_pair, block_for_partition, candidate_subject, deterministic_uuidv7, fire_key_uuidv7,
    fire_key_uuidv7_for_event, incident_fire_key_uuidv7, state_input_subject, uuid_v7_timestamp_ms,
    virtual_partition, virtual_partition_for_pair,
};

#[test]
fn frozen_v1_partition_golden_vectors_and_bounds() {
    // Boundary mapping across all 1,024 virtual partitions -> 128 blocks.
    assert_eq!(block_for_partition(0), 0);
    assert_eq!(block_for_partition(7), 0);
    assert_eq!(block_for_partition(8), 1);
    assert_eq!(block_for_partition(1015), 126);
    assert_eq!(block_for_partition(1016), 127);
    assert_eq!(block_for_partition(1023), 127);

    for vp in 0..VIRTUAL_PARTITION_COUNT {
        let block = block_for_partition(vp);
        assert!(block < BLOCK_COUNT);
        assert_eq!(block, (vp / 8) as u8);
    }

    // Golden vectors for frozen v1 hash (verified independently with SHA-256).
    let key_cases = [
        ("sr:synthetic-dev-000001", 890u16, 111u8),
        ("sr:synthetic-dev-000002", 650u16, 81u8),
        ("host000001.example.com", 234u16, 29u8),
    ];
    for (key, expected_vp, expected_block) in key_cases {
        let vp = virtual_partition(key);
        assert_eq!(vp, expected_vp, "vp mismatch for {key}");
        assert_eq!(
            block_for_key(key),
            expected_block,
            "block mismatch for {key}"
        );
        assert_eq!(block_for_partition(vp), expected_block);
    }

    // Length-prefixing prevents boundary ambiguity between (rule_id, group_key).
    assert_eq!(
        virtual_partition_for_pair("rule-42", "dev:sr:synthetic-dev-000001"),
        678
    );
    assert_eq!(block_for_pair("rule-42", "dev:sr:synthetic-dev-000001"), 84);
    assert_eq!(virtual_partition_for_pair("ab", "c"), 413);
    assert_eq!(virtual_partition_for_pair("a", "bc"), 928);

    assert_eq!(
        state_input_subject(StateFamily::PromotionAlert, 7),
        "state.v1.promotion_alert.b007"
    );
    assert_eq!(
        state_input_subject(StateFamily::EdgeRecordLedger, 127),
        "state.v1.edge_record_ledger.b127"
    );
    assert_eq!(
        candidate_subject(17, 139),
        "alerts.candidates.v1.b017.v0139"
    );
}

#[test]
fn uuidv7_determinism_timestamp_ordering_and_fire_keys() {
    let ts_a = 1_765_500_000_123u64;
    let ts_b = 1_765_500_000_456u64;

    let d1 = deterministic_uuidv7(ts_a, PROMOTION_ALERT_NAMESPACE, b"sample-name");
    let d2 = deterministic_uuidv7(ts_a, PROMOTION_ALERT_NAMESPACE, b"sample-name");
    let d_later = deterministic_uuidv7(ts_b, PROMOTION_ALERT_NAMESPACE, b"sample-name");
    assert_eq!(d1, d2);
    assert_eq!(d1.get_version_num(), 7);
    assert_eq!(d1.get_variant(), uuid::Variant::RFC4122);
    assert_eq!(uuid_v7_timestamp_ms(&d1), Some(ts_a));
    assert_eq!(uuid_v7_timestamp_ms(&d_later), Some(ts_b));
    assert!(d1.as_bytes() < d_later.as_bytes());
    assert_eq!(uuid_v7_timestamp_ms(&PROMOTION_ALERT_NAMESPACE), None);

    // Determinism, collision resistance, and timestamp extraction for promotion & incident fire keys.
    let k1 = fire_key_uuidv7(ts_a, "promo-rule-1", "event-1");
    let k2 = fire_key_uuidv7(ts_a, "promo-rule-1", "event-1");
    let k3 = fire_key_uuidv7(ts_a, "promo-rule-1", "event-2");
    let k4 = fire_key_uuidv7(ts_a, "promo-rule-1e", "vent-1");
    assert_eq!(k1, k2);
    assert_eq!(k1.get_version_num(), 7);
    assert_eq!(k1.get_variant(), uuid::Variant::RFC4122);
    assert_eq!(uuid_v7_timestamp_ms(&k1), Some(ts_a));
    assert_ne!(k1, k3);
    assert_ne!(k1, k4);
    assert_eq!(
        k1.to_string(),
        "019b1000-177b-7574-b64c-489b9a9fc950",
        "update golden vector only if layout changes"
    );

    // fire_key_uuidv7_for_event uses embedded UUIDv7 timestamp when present, else fallback.
    let evt_v7 = d_later.to_string();
    assert_eq!(
        fire_key_uuidv7_for_event("promo-rule-1", &evt_v7, ts_a),
        fire_key_uuidv7(ts_b, "promo-rule-1", &evt_v7)
    );
    assert_eq!(
        fire_key_uuidv7_for_event("promo-rule-1", "not-a-uuid", ts_a),
        fire_key_uuidv7(ts_a, "promo-rule-1", "not-a-uuid")
    );

    // Verify Uuid::parse_str rejects invalid input cleanly and non-v7 UUIDs fall back.
    let ns_str = PROMOTION_ALERT_NAMESPACE.to_string();
    assert_eq!(
        fire_key_uuidv7_for_event("promo-rule-1", &ns_str, ts_a),
        fire_key_uuidv7(ts_a, "promo-rule-1", &ns_str)
    );

    // Also guard against accidental prefix match with deterministic_uuidv7 framing.
    let mut framed = Vec::new();
    framed.extend_from_slice(&(b"promo-rule-1".len() as u32).to_be_bytes());
    framed.extend_from_slice(b"promo-rule-1");
    framed.extend_from_slice(&(b"event-1".len() as u32).to_be_bytes());
    framed.extend_from_slice(b"event-1");
    assert_eq!(
        k1,
        deterministic_uuidv7(ts_a, PROMOTION_ALERT_NAMESPACE, &framed)
    );

    let inc1 = incident_fire_key_uuidv7(ts_a, "rule-1", "grp-1", 1);
    let inc2 = incident_fire_key_uuidv7(ts_a, "rule-1", "grp-1", 2);
    let inc_later = incident_fire_key_uuidv7(ts_b, "rule-1", "grp-1", 1);
    assert_eq!(inc1, incident_fire_key_uuidv7(ts_a, "rule-1", "grp-1", 1));
    assert_ne!(inc1, inc2);
    assert_eq!(inc1.get_version_num(), 7);
    assert_eq!(inc1.get_variant(), uuid::Variant::RFC4122);
    assert!(inc1.as_bytes() < inc_later.as_bytes());
}
