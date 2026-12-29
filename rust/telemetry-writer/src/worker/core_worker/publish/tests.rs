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
        msg_id: String::new(),
        encoded: Vec::new(),
        headers: HeaderMap::new(),
        payload: Bytes::from_static(b"state"),
        order_key: Some(format!("state:{subject}").into()),
        attempts: 0,
        next_attempt_at: now,
        backoff: Duration::from_millis(50),
    }
}

#[test]
fn deferred_candidate_waits_for_store_commit_and_drops_on_cancel() {
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    for id in 1..=3 {
        queue.enqueue_candidate(
            id,
            &synthetic_candidate("r1", "g1", 1, 8),
            true,
            Instant::now(),
        );
    }
    let now = Instant::now();
    queue.release_deferred_publications(3);
    assert!(!queue.has_due(now));
    queue.release_deferred_publications(1);
    let first = queue.pop_due(now).unwrap();
    assert_eq!(first.subject, "alerts.candidates.v1.b001.v0008");
    assert_eq!(first.msg_idx, 1);
    queue.record_acked(first, &mut ReapReport::default());
    assert!(!queue.has_due(now));
    queue.cancel_message(2);
    queue.release_deferred_publications(2);
    let third = queue.pop_due(now).unwrap();
    assert_eq!(third.msg_idx, 3);
    queue.record_acked(third, &mut ReapReport::default());
    assert_eq!(queue.pending_bytes(), 0);
    assert!(queue.is_empty());
}

#[test]
fn publish_retry_is_bounded_and_never_commits_seen_keys_on_failure() {
    let now = Instant::now();
    let mut queue =
        PendingPublishQueue::with_limits(4, 16, Duration::from_millis(200), Duration::from_secs(1));
    let mut out = crate::transforms::TransformOutputs::with_capacity(4);
    let fresh = |out: &mut crate::transforms::TransformOutputs| {
        out.clear();
        crate::transforms::logs::rules_promo::mark_state_input_seen("observation-10", out)
    };
    assert!(fresh(&mut out));
    queue.seen.stage(10, 1, &mut out.pending_seen_keys);

    // First failure schedules backoff without exhausting or committing seen keys.
    queue.push(state_pub(10, "state.v1.service_catalog.b000", now));
    let first = queue.pop_due(now).unwrap();
    queue.push(state_pub(11, "state.v1.service_catalog.b000", now));
    let mut r1 = ReapReport::default();
    queue.record_attempt(
        first,
        PublishAttempt::Failed("stream full".to_owned()),
        now,
        &mut r1,
    );
    assert!(fresh(&mut out));
    assert!(!queue.has_due(now));
    let retry_item = queue.pop_due(now + Duration::from_millis(100)).unwrap();
    assert_eq!(retry_item.msg_idx, 10);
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
        let first = queue.pop_due(queue.schedule.next().unwrap()).unwrap();
        assert_eq!(first.msg_idx, 10);
        let due = first.next_attempt_at;
        queue.record_attempt(first, PublishAttempt::TimedOut, due, &mut r2);
        assert!(queue.schedule.next().unwrap() <= due + Duration::from_millis(200));
    }
    let first = queue.pop_due(queue.schedule.next().unwrap()).unwrap();
    queue.record_acked(first, &mut r2);
    assert!(!fresh(&mut out));
    let next = queue.pop_due(now).unwrap();
    assert_eq!(next.msg_idx, 11);
    queue.record_acked(next, &mut r2);
    assert!(queue.is_empty());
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
    queue.push(state_pub(7, "state.v1.a.b000", now));
    let item = queue.pop_due(now).unwrap();
    queue.record_acked(item, &mut r1);
    assert!(fresh(&mut out));
    assert_eq!(r1.state_inputs_published, 1);

    let mut r2 = ReapReport::default();
    queue.push(state_pub(7, "state.v1.b.b000", now));
    let item = queue.pop_due(now).unwrap();
    queue.record_acked(item, &mut r2);
    assert!(!fresh(&mut out));
    assert_eq!(r2.state_inputs_published, 1);
}

#[test]
fn ledger_requires_store_commit_and_successful_addon_publication() {
    let now = Instant::now();
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    for store_first in [true, false] {
        let mut report = ReapReport::default();
        for _ in 0..2 {
            let mut addon = state_pub(4, "addons.records.example.v1", now);
            addon.kind = PubKind::Republish;
            addon.order_key = None;
            queue.push(addon);
        }
        let mut ledger = state_pub(4, "state.v1.edge_record_ledger.b000", now);
        ledger.kind = PubKind::DeferredState {
            waiting_store: true,
        };
        queue.push(ledger);
        let first = queue.pop_due(now).unwrap();
        let second = queue.pop_due(now).unwrap();
        if store_first {
            queue.release_deferred_publications(4);
        }
        queue.record_acked(first, &mut report);
        assert!(!queue.has_due(now));
        queue.record_attempt(second, PublishAttempt::TimedOut, now, &mut report);
        assert!(!queue.has_due(now));
        let retry = queue.pop_due(now + Duration::from_secs(1)).unwrap();
        assert_eq!(retry.kind, PubKind::Republish);
        queue.record_acked(retry, &mut report);
        if !store_first {
            assert!(!queue.has_due(now));
            queue.release_deferred_publications(4);
        }
        let ledger = queue.pop_due(now).unwrap();
        assert_eq!(
            ledger.kind,
            PubKind::DeferredState {
                waiting_store: false
            }
        );
        queue.record_acked(ledger, &mut report);
        assert!(queue.is_empty());
    }
}

#[test]
fn large_fanout_resumes_in_order_across_store_commit() {
    let mut queue =
        PendingPublishQueue::with_limits(1, 2, Duration::from_secs(1), Duration::from_secs(1));
    let mut outputs = crate::transforms::TransformOutputs::with_capacity(8);
    for i in 0..7 {
        let candidate = synthetic_candidate("rule", "group", 1, 8 + i);
        if i < 3 {
            outputs.candidates.push(candidate);
        } else {
            outputs.deferred_candidates.push(candidate);
        }
    }
    queue.stage_outputs(42, true, &mut outputs);
    let now = Instant::now();
    let mut report = ReapReport::default();
    for vp in 8..15 {
        queue.fill(&mut outputs, now);
        assert!(queue.schedule.pending <= 2);
        if vp == 11 {
            assert_eq!(queue.schedule.pending, 2);
            assert!(!queue.has_due(Instant::now()));
            queue.release_deferred_publications(42);
        }
        let item = queue.pop_due(Instant::now()).unwrap();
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
        queue.stage_outputs(idx, false, &mut outputs);
        queue.fill(&mut outputs, now);
        let item = queue.pop_due(Instant::now()).unwrap();
        queue.record_attempt(item, PublishAttempt::NoStream, now, &mut report);
    }
    assert_eq!(report.completed_republishes, [1, 2]);
    let retry = queue.pop_due(now + Duration::from_secs(1)).unwrap();
    assert_eq!(retry.subject, "addons.records.example.v1");
    assert!(!queue.has_due(now + Duration::from_secs(1)));
}

#[test]
fn trace_refresh_requires_store_commit_then_puback() {
    use crate::transforms::{TransformOutputs, logs::rules_promo::mark_state_input_seen};
    use serviceradar_telemetry_proto::{StateFamily, StateInput};
    let mut queue =
        PendingPublishQueue::with_limits(2, 8, Duration::from_secs(1), Duration::from_secs(1));
    let mut out = TransformOutputs::default();
    let now = Instant::now();
    let key = "trace-refresh-example-minute";
    for id in [1, 2] {
        assert!(mark_state_input_seen(key, &mut out));
        assert!(!mark_state_input_seen(key, &mut out));
        out.state_inputs.push(StateInput {
            family: StateFamily::TraceSummaryRefresh as i32,
            idempotency_key: key.into(),
            ..Default::default()
        });
        queue.stage_outputs(id, true, &mut out);
        queue.fill(&mut out, now);
        assert!(queue.pop_due(now).is_none());
        if id == 1 {
            queue.cancel_message(id);
            queue.release_deferred_publications(id);
            assert!(queue.is_empty());
        }
    }
    queue.release_deferred_publications(2);
    let refresh = queue.pop_due(now).unwrap();
    assert_eq!(refresh.msg_idx, 2);
    assert!(mark_state_input_seen(key, &mut out));
    out.clear();
    queue.record_acked(refresh, &mut ReapReport::default());
    assert!(!mark_state_input_seen(key, &mut out));
}

#[test]
fn oversized_candidate_runs_alone_and_keeps_store_barrier() {
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let mut out = crate::transforms::TransformOutputs::default();
    let mut candidate = synthetic_candidate("rule", "group", 1, 8);
    candidate.rule_read_fields_json = "x".repeat(16 * 1024 * 1024);
    out.deferred_candidates.push(candidate);
    out.deferred_candidates
        .push(synthetic_candidate("rule", "group", 1, 9));
    let now = Instant::now();
    queue.stage_outputs(5, true, &mut out);
    queue.fill(&mut out, now);
    assert!(queue.pending_bytes() > 16 * 1024 * 1024);
    assert_eq!(out.deferred_candidates.len(), 1);
    assert!(!queue.has_due(now));
    queue.release_deferred_publications(5);
    for vp in [8, 9] {
        queue.fill(&mut out, now);
        let item = queue.pop_due(now).unwrap();
        assert_eq!(item.subject, format!("alerts.candidates.v1.b001.v{vp:04}"));
        queue.complete(item);
        assert_eq!(queue.pending_bytes(), 0);
    }
    assert!(queue.is_empty());
}
