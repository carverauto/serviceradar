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

use serviceradar_telemetry_proto::Candidate;
use serviceradar_telemetry_writer::{sealed, worker::PendingPublishQueue};

#[test]
fn blocked_reference_candidates_are_never_due_before_commit_and_poll_without_allocating() {
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    for id in 0..4096 {
        let candidate = Candidate {
            rule_id: "example".into(),
            group_key: format!("host{id}.example.com"),
            truncated_to_reference: true,
            ..Default::default()
        };
        queue.stash_deferred_candidates(id, &[candidate]);
        sealed(|| assert!(!black_box(&queue).has_due(Instant::now())));
    }
    let now = Instant::now();
    sealed(|| {
        for _ in 0..4096 {
            assert!(!black_box(&queue).has_due(now));
        }
        for id in (0..4096).rev() {
            queue.release_deferred_publications(id);
            assert!(queue.has_due(now));
        }
    });
}
