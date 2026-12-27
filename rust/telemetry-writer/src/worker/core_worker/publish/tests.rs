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

use std::time::{Duration, Instant};

use async_nats::HeaderMap;
use bytes::Bytes;
use serviceradar_telemetry_proto::{Candidate, CandidateKind};

use super::PublishAttempt;
use super::queue::{PendingPublish, PendingPublishQueue, PubKind, ReapReport};

fn synthetic_candidate(rule_id: &str, group_key: &str, block: u32, vp: u32) -> Candidate {
    Candidate {
        candidate_id: vec![1u8; 16],
        rule_id: rule_id.to_owned(),
        rule_revision: 1,
        kind: CandidateKind::Match as i32,
        group_key: group_key.to_owned(),
        group_values_json: "{}".to_owned(),
        block,
        virtual_partition: vp,
        signal_type: "log".to_owned(),
        metric_violation_increment: 0,
        recovery_match: false,
        record_id: "00000000-0000-7000-8000-000000000001".to_owned(),
        record_timestamp_ns: 1_768_478_401_000_000_000,
        inline_payload_json: String::new(),
        truncated_to_reference: true,
        stored_table: "logs".to_owned(),
        stored_record_ref: "00000000-0000-7000-8000-000000000001".to_owned(),
        rule_read_fields_json: "[]".to_owned(),
        seasonal_disposition: String::new(),
    }
}

fn state_pub(msg_idx: u32, subject: &str, now: Instant) -> PendingPublish {
    PendingPublish {
        msg_idx,
        kind: PubKind::StateInput,
        subject: subject.to_owned(),
        headers: HeaderMap::new(),
        payload: Bytes::from_static(b"state"),
        order_key: Some(format!("state:{subject}")),
        attempts: 0,
        next_attempt_at: now,
        backoff: Duration::from_millis(50),
    }
}

#[test]
fn deferred_candidate_waits_for_store_commit_and_drops_on_cancel() {
    let now = Instant::now();
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));

    // Message 1 commits -> deferred candidate moves into queued publishes.
    queue.stash_deferred_candidates(1, &[synthetic_candidate("r1", "g1", 1, 8)]);
    assert_eq!(queue.deferred_count(), 1);
    assert_eq!(queue.queued_count(), 0);
    queue.release_deferred_publications(1, now);
    assert_eq!(queue.deferred_count(), 0);
    assert_eq!(queue.queued_count(), 1);
    assert_eq!(
        queue.queued_subjects(),
        vec!["alerts.candidates.v1.b001.v0008"]
    );

    // Message 2 fails store commit / gets bisected to DLQ -> dropped, never published.
    queue.stash_deferred_candidates(2, &[synthetic_candidate("r2", "g2", 2, 16)]);
    queue.cancel_message(2);
    queue.release_deferred_publications(2, now);
    assert_eq!(queue.deferred_count(), 0);
    assert_eq!(queue.queued_count(), 1);
}

#[test]
fn publish_retry_is_bounded_and_never_commits_seen_keys_on_failure() {
    let now = Instant::now();
    let mut queue = PendingPublishQueue::with_limits(
        4,
        16,
        Duration::from_millis(200),
        Duration::from_secs(1),
    );
    let mut out = crate::transforms::TransformOutputs::with_capacity(4);
    let fresh = |out: &mut crate::transforms::TransformOutputs| {
        out.clear();
        crate::transforms::logs::rules_promo::mark_state_input_seen("observation-10", out)
    };
    assert!(fresh(&mut out));
    queue.seen.stage(10, 1, &mut out.pending_seen_keys);

    // First failure schedules backoff without exhausting or committing seen keys.
    queue.push(state_pub(11, "state.v1.service_catalog.b000", now));
    let mut r1 = ReapReport::default();
    queue.record_attempt(
        state_pub(10, "state.v1.service_catalog.b000", now),
        PublishAttempt::Failed("stream full".to_owned()),
        now,
        &mut r1,
    );
    assert!(fresh(&mut out));
    assert_eq!(queue.queued_count(), 2);

    assert_eq!(queue.queued.front().unwrap().msg_idx, 10);

    let retry_item = queue.queued.pop_front().expect("requeued item");
    assert!(retry_item.next_attempt_at > now);
    let mut r2 = ReapReport::default();
    queue.record_attempt(
        retry_item,
        PublishAttempt::NoStream,
        now + Duration::from_millis(100),
        &mut r2,
    );
    assert!(fresh(&mut out));
    for _ in 0..40 {
        let first = queue.queued.pop_front().unwrap();
        assert_eq!(first.msg_idx, 10);
        let due = first.next_attempt_at;
        queue.record_attempt(first, PublishAttempt::TimedOut, due, &mut r2);
        assert!(queue.queued.front().unwrap().next_attempt_at <= due + Duration::from_millis(200));
    }
    let first = queue.queued.pop_front().unwrap();
    queue.record_acked(first, &mut r2);
    assert!(!fresh(&mut out));
    assert_eq!(queue.queued.pop_front().unwrap().msg_idx, 11);
    assert_eq!(queue.queued_count(), 0);
}

#[test]
fn seen_keys_commit_only_when_every_state_input_is_acked() {
    let now = Instant::now();
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let mut out = crate::transforms::TransformOutputs::with_capacity(4);
    let fresh = |out: &mut crate::transforms::TransformOutputs| {
        out.clear();
        crate::transforms::logs::rules_promo::mark_state_input_seen("observation-7", out)
    };
    assert!(fresh(&mut out));
    queue.seen.stage(7, 2, &mut out.pending_seen_keys);

    let mut r1 = ReapReport::default();
    queue.record_acked(state_pub(7, "state.v1.a.b000", now), &mut r1);
    assert!(fresh(&mut out));
    assert_eq!(r1.state_inputs_published, 1);

    let mut r2 = ReapReport::default();
    queue.record_acked(state_pub(7, "state.v1.b.b000", now), &mut r2);
    assert!(!fresh(&mut out));
    assert_eq!(r2.state_inputs_published, 1);
}

#[test]
fn ledger_requires_store_commit_and_successful_addon_publication() {
    let now = Instant::now();
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let mut ledger = state_pub(4, "state.v1.edge_record_ledger.b000", now);
    ledger.kind = PubKind::Ledger { waiting_store: true };
    assert!(queue.waiting_on_dependencies(&ledger));
    queue.push(ledger);
    queue.release_deferred_publications(4, now);
    let ledger = queue.queued.pop_front().unwrap();
    let mut addon = state_pub(4, "addons.records.example.v1", now);
    addon.kind = PubKind::Republish;
    queue.push(addon);
    assert!(queue.waiting_on_dependencies(&ledger));
    let addon = queue.queued.pop_front().unwrap();
    queue.record_acked(addon, &mut ReapReport::default());
    assert!(!queue.waiting_on_dependencies(&ledger));
}

#[test]
fn large_fanout_resumes_in_order_across_store_commit() {
    let mut queue = PendingPublishQueue::with_limits(
        1, 2, Duration::from_secs(1), Duration::from_secs(1),
    );
    let mut outputs = crate::transforms::TransformOutputs::with_capacity(8);
    for i in 0..7 {
        let candidate = synthetic_candidate("rule", "group", 1, 8 + i);
        if i < 3 {
            outputs.candidates.push(candidate);
        } else {
            outputs.deferred_candidates.push(candidate);
        }
    }
    queue.source = Some((42, true));
    let now = Instant::now();
    let mut report = ReapReport::default();
    for vp in 8..15 {
        queue.fill(&mut outputs, now);
        assert!(queue.queued.len() <= 2);
        if vp == 11 {
            assert_eq!(queue.deferred_count(), 2);
            queue.release_deferred_publications(42, now);
        }
        let item = queue.queued.pop_front().unwrap();
        assert_eq!(item.subject, format!("alerts.candidates.v1.b001.v{vp:04}"));
        assert_eq!(item.kind, PubKind::Candidate);
        queue.record_acked(item, &mut report);
    }
    assert_eq!(report.acked_candidates, vec![42; 7]);
    assert!(queue.is_empty());
}

#[test]
fn missing_stream_completes_only_optional_status_delivery() {
    use crate::transforms::{RepublishRequest, TransformOutputs};
    let now = Instant::now();
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let mut report = ReapReport::default();
    for (idx, subject, expiry) in [
        (1, "serviceradar.horizon.outages.prefix", Some(i64::MAX)),
        (2, "serviceradar.horizon.bgp.anomaly", Some(i64::MAX)),
        (3, "addons.records.example.v1", None),
    ] {
        let mut outputs = TransformOutputs::default();
        outputs.republishes.push(RepublishRequest {
            subject: subject.into(),
            payload: Bytes::new(),
            headers: vec![],
            horizon_expires_us: expiry,
        });
        queue.source = Some((idx, false));
        queue.fill(&mut outputs, now);
        let item = queue.queued.pop_front().unwrap();
        queue.record_attempt(item, PublishAttempt::NoStream, now, &mut report);
    }
    assert_eq!(report.completed_republishes, [1, 2]);
    assert_eq!(queue.queued_subjects(), ["addons.records.example.v1"]);
}
