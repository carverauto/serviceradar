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

use std::hint::black_box;
use std::time::{Duration, Instant};

use prost::Message;
use serviceradar_telemetry_proto::{Candidate, StateFamily, StateInput};
use serviceradar_telemetry_writer::{sealed, worker::PendingPublishQueue};

#[test]
fn each_store_commit_releases_exactly_its_source_without_allocating() {
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let candidates: Vec<_> = (0..4096u32)
        .map(|id| {
            let candidate = Candidate {
                candidate_id: id.to_be_bytes().repeat(4),
                rule_id: "example".into(),
                group_key: format!("host{id:04}.example.com"),
                truncated_to_reference: true,
                ..Default::default()
            };
            let bytes = candidate.encode_to_vec();
            let header = hex::encode(&candidate.candidate_id);
            (candidate, bytes, header)
        })
        .collect();
    let mut cycle = || {
        let now = Instant::now();
        for (id, (candidate, _, _)) in candidates.iter().enumerate() {
            queue.enqueue_candidate(id as u32, candidate, true, now);
            assert!(black_box(&mut queue).pop_due(now).is_none());
        }
        for (id, (_, bytes, header)) in candidates.iter().enumerate().rev() {
            assert!(!queue.has_due(now));
            queue.release_deferred_publications(id as u32);
            let item = queue.pop_due(now).expect("committed candidate");
            assert_eq!(item.msg_idx, id as u32);
            assert_eq!(item.subject, "alerts.candidates.v1.b000.v0000");
            assert_eq!(&item.msg_id, header);
            assert_eq!(&item.encoded, bytes);
            queue.complete(item);
        }
        assert!(queue.is_empty());
    };
    cycle();
    sealed(cycle);
}

#[test]
fn inline_candidates_and_ordered_state_reuse_slots_after_ack() {
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let candidate = Candidate {
        candidate_id: vec![0xab; 16],
        rule_id: "example".into(),
        group_key: "example.com".into(),
        ..Default::default()
    };
    let input = StateInput {
        family: StateFamily::ServiceCatalog as i32,
        idempotency_key: "example-service".into(),
        block: 7,
        ..Default::default()
    };
    let bytes = input.encode_to_vec();
    let mut cycle = || {
        let now = Instant::now();
        queue.enqueue_candidate(1, &candidate, false, now);
        let item = queue.pop_due(now).unwrap();
        assert_eq!(item.msg_id, "abababababababababababababababab");
        queue.complete(item);
        for id in 2..5 {
            queue.enqueue_state(id, &input, false, now);
        }
        for id in 2..5 {
            let item = queue.pop_due(now).unwrap();
            assert_eq!(item.msg_idx, id);
            assert_eq!(item.subject, "state.v1.service_catalog.b007");
            assert_eq!(item.msg_id, "example-service");
            assert_eq!(item.encoded, bytes);
            assert!(!queue.has_due(now));
            queue.complete(item);
        }
        assert!(queue.is_empty());
    };
    cycle();
    sealed(cycle);
}
