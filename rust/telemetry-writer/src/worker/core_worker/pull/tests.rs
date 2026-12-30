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

use jetstream_pull::PullCapacity;

use super::budget::{
    PullBudgetUsage, binding_is_eligible, build_bindings, busy_pull_caps, idle_pull_caps,
    pull_grant_for_binding,
};
use crate::tables::DatasetId;
use crate::worker::routing::DEFAULT_CONSUMER_BASE;

#[test]
fn build_bindings_uses_per_block_durables_for_ordered_streams_and_shared_for_unordered() {
    let bindings = build_bindings(
        DEFAULT_CONSUMER_BASE,
        &[DatasetId::Logs, DatasetId::K8sNodes],
        &[2, 7],
    );
    let ordered: Vec<_> = bindings
        .iter()
        .filter(|b| b.binding.dataset == DatasetId::Logs)
        .collect();
    assert_eq!(ordered.len(), 2);
    assert_eq!(ordered[0].lease_block_id, Some(2));
    assert_eq!(ordered[0].durable, "serviceradar-event-writer-logs-b002");
    assert_eq!(ordered[1].lease_block_id, Some(7));
    assert_eq!(ordered[1].durable, "serviceradar-event-writer-logs-b007");

    let unordered: Vec<_> = bindings
        .iter()
        .filter(|b| b.binding.dataset == DatasetId::K8sNodes)
        .collect();
    assert_eq!(unordered.len(), 1);
    assert_eq!(unordered[0].lease_block_id, None);
    assert_eq!(unordered[0].durable, "serviceradar-event-writer-k8s-nodes");

    let empty_ordered = build_bindings(DEFAULT_CONSUMER_BASE, &[DatasetId::Logs], &[]);
    assert!(
        empty_ordered.is_empty(),
        "must never fabricate substitute block IDs when assigned_blocks is empty"
    );
}

#[test]
fn binding_eligibility_gates_ordered_streams_on_held_lease_and_cutover() {
    let bindings = build_bindings(
        DEFAULT_CONSUMER_BASE,
        &[DatasetId::SnmpTraps, DatasetId::K8sNodes],
        &[0, 1],
    );
    assert!(
        build_bindings(DEFAULT_CONSUMER_BASE, &[DatasetId::SnmpTraps], &[5]).is_empty(),
        "single-leased SnmpTraps must bind only on block 0"
    );
    for dataset in [DatasetId::EdgeRecord, DatasetId::EdgeRecordRecovery] {
        let edge = build_bindings(DEFAULT_CONSUMER_BASE, &[dataset], &[0, 1]);
        assert_eq!(edge.len(), 1);
        assert_eq!(edge[0].lease_block_id, Some(0));
        assert!(!binding_is_eligible(&edge[0], false, true));
        assert!(!binding_is_eligible(&edge[0], true, false));
        assert!(binding_is_eligible(&edge[0], true, true));
    }
    let trap = &bindings[0];
    assert_eq!(trap.durable, "serviceradar-event-writer-snmp-traps");
    assert_eq!(trap.lease_block_id, Some(0));
    let k8s = &bindings[1];

    // Cutover closed blocks ordered alert-feeding stream even when lease is held.
    assert!(!binding_is_eligible(trap, false, true));
    // Cutover open without lease still blocks binding/pulling.
    assert!(!binding_is_eligible(trap, true, false));
    // Cutover open AND lease held enables the block binding.
    assert!(binding_is_eligible(trap, true, true));

    // Unordered non-alert-feeding stream ignores leases and cutover.
    assert!(binding_is_eligible(k8s, false, false));
}

#[test]
fn four_bindings_sharing_budget_of_ten_never_exceed_ten_permits() {
    let worker_max_msgs = 10usize;
    let worker_max_bytes = 10_000usize;
    let per_binding_max_msgs = 10usize;
    let per_binding_max_bytes = 10_000usize;
    let now = Instant::now();

    let mut caps = [
        PullCapacity::new(per_binding_max_msgs, per_binding_max_bytes),
        PullCapacity::new(per_binding_max_msgs, per_binding_max_bytes),
        PullCapacity::new(per_binding_max_msgs, per_binding_max_bytes),
        PullCapacity::new(per_binding_max_msgs, per_binding_max_bytes),
    ];

    let sum_usage = |caps: &[PullCapacity; 4]| {
        let mut usage = PullBudgetUsage::default();
        for cap in caps {
            usage.in_flight_messages += cap.in_flight_messages();
            usage.in_flight_bytes += cap.in_flight_bytes();
            if let Some(p) = cap.active_pull() {
                usage.pending_pull_messages += p.remaining_messages;
                usage.pending_pull_bytes += p.remaining_bytes;
            }
        }
        usage
    };

    // Simulate binding 0 requesting 4 messages, binding 1 requesting 4,
    // binding 2 asking for remaining (must get 2), binding 3 asking (must get 0).
    let requests = [4usize, 4, 10, 10];
    let expected_grants = [4usize, 4, 2, 0];
    for (i, (&want, &expect)) in requests.iter().zip(expected_grants.iter()).enumerate() {
        let usage = sum_usage(&caps);
        let (grant_msgs, grant_bytes) = pull_grant_for_binding(
            worker_max_msgs,
            worker_max_bytes,
            usage,
            per_binding_max_msgs,
            per_binding_max_bytes,
            caps[i].in_flight_messages(),
            caps[i].in_flight_bytes(),
        );
        let take = grant_msgs.min(want);
        assert_eq!(take, expect, "binding {i} grant mismatch");
        if take > 0 {
            caps[i]
                .begin_pull(
                    take,
                    grant_bytes.min(take * 500),
                    Duration::from_secs(5),
                    Duration::from_secs(1),
                    now,
                )
                .unwrap();
        }
    }

    let total = sum_usage(&caps);
    assert_eq!(total.total_messages(), 10);

    // Deliver 2 messages on binding 0 (now in_flight=2, pending=2) and settle 1 (in_flight=1, pending=2).
    assert!(caps[0].record_message(100, now).is_none());
    assert!(caps[0].record_message(100, now).is_none());
    caps[0].release_in_flight(100);

    // Only 1 slot should now be available to binding 3.
    let (grant_msgs, _) = pull_grant_for_binding(
        worker_max_msgs,
        worker_max_bytes,
        sum_usage(&caps),
        per_binding_max_msgs,
        per_binding_max_bytes,
        caps[3].in_flight_messages(),
        caps[3].in_flight_bytes(),
    );
    assert_eq!(grant_msgs, 1);
}

#[test]
fn settling_one_reservation_frees_only_its_unused_worker_capacity() {
    let mut usage = PullBudgetUsage {
        in_flight_messages: 2,
        in_flight_bytes: 600,
        ..Default::default()
    };
    let pending = PullBudgetUsage {
        pending_pull_messages: 4,
        pending_pull_bytes: 1_400,
        ..Default::default()
    };
    usage.replace(Default::default(), pending);
    assert_eq!(
        pull_grant_for_binding(6, 2_000, usage, 6, 2_000, 0, 0),
        (0, 0)
    );

    let delivered = PullBudgetUsage {
        in_flight_messages: 1,
        in_flight_bytes: 400,
        ..Default::default()
    };
    usage.replace(pending, delivered);
    assert_eq!(
        pull_grant_for_binding(6, 2_000, usage, 6, 2_000, 0, 0),
        (3, 1_000)
    );
}

#[test]
fn four_idle_reservations_leave_room_for_a_fifth_binding() {
    let mut usage = PullBudgetUsage {
        reservation_shares: 5,
        ..Default::default()
    };
    let mut idle = std::array::from_fn::<_, 4, _>(|_| PullCapacity::new(1024, 8 << 20));
    for cap in &mut idle {
        let (messages, bytes) = pull_grant_for_binding(1024, 32 << 20, usage, 1024, 8 << 20, 0, 0);
        assert!(messages > 0 && bytes > 0);
        cap.begin_pull(
            messages,
            bytes,
            Duration::from_secs(5),
            Duration::from_secs(1),
            Instant::now(),
        )
        .unwrap();
        let active = cap.active_pull().unwrap();
        usage.pending_pull_messages += active.remaining_messages;
        usage.pending_pull_bytes += active.remaining_bytes;
    }
    usage.reservation_shares = 1;
    let (messages, bytes) = pull_grant_for_binding(1024, 32 << 20, usage, 1024, 8 << 20, 0, 0);
    assert!(messages > 0 && bytes >= 1 << 20);
    assert!(usage.total_bytes() + bytes <= 32 << 20);
}

#[test]
fn hundreds_of_idle_bindings_leave_full_batch_capacity_for_busy_bindings() {
    let worker_msgs = 4096usize;
    let worker_bytes = 32 << 20;
    let max_msgs = 256usize;
    let max_bytes = 8 << 20;
    let total_bindings = 330usize;
    let mut usage = PullBudgetUsage {
        reservation_shares: total_bindings,
        ..Default::default()
    };
    let mut idle: Vec<_> = (0..total_bindings - 1)
        .map(|_| PullCapacity::new(max_msgs, max_bytes))
        .collect();
    for cap in &mut idle {
        let (cap_m, cap_b) =
            idle_pull_caps(worker_bytes, usage.reservation_shares, max_msgs, max_bytes);
        let (messages, bytes) =
            pull_grant_for_binding(worker_msgs, worker_bytes, usage, cap_m, cap_b, 0, 0);
        assert_eq!(messages, 1);
        assert!(bytes > 0 && bytes <= 64 * 1024);
        cap.begin_pull(
            messages,
            bytes,
            Duration::from_secs(5),
            Duration::from_secs(1),
            Instant::now(),
        )
        .unwrap();
        let active = cap.active_pull().unwrap();
        usage.pending_pull_messages += active.remaining_messages;
        usage.pending_pull_bytes += active.remaining_bytes;
    }
    usage.reservation_shares = 1;
    let (busy_msgs, busy_bytes) =
        pull_grant_for_binding(worker_msgs, worker_bytes, usage, max_msgs, max_bytes, 0, 0);
    assert_eq!(busy_msgs, max_msgs);
    assert_eq!(busy_bytes, max_bytes);
}

#[test]
fn concurrent_busy_bindings_share_worker_budget_without_starvation() {
    let worker_msgs = 256usize;
    let worker_bytes = 32 << 20;
    let max_msgs = 256usize;
    let max_bytes = 8 << 20;

    // 4 busy bindings (e.g. arancini-causal + metrics + events + logs) + 10 idle bindings.
    let mut others = PullBudgetUsage {
        reservation_shares: 13,
        busy_shares: 3,
        pending_pull_messages: 10,
        pending_pull_bytes: 10 * 64 * 1024,
        ..Default::default()
    };

    // First busy binding gets 1/4 of the worker budget (64 msgs), not all 246 free slots.
    let mut usage_a = others;
    let (cap_m, cap_b) =
        busy_pull_caps(worker_msgs, worker_bytes, &mut usage_a, max_msgs, max_bytes);
    let (grant_a, bytes_a) =
        pull_grant_for_binding(worker_msgs, worker_bytes, usage_a, cap_m, cap_b, 0, 0);
    assert_eq!(grant_a, 64);
    assert_eq!(bytes_a, 8 << 20);

    // While those 64 messages remain held in-flight awaiting flush, the same binding cannot
    // take another pull and starve the remaining 3 busy bindings.
    let mut usage_a_again = others;
    usage_a_again.in_flight_messages += grant_a;
    usage_a_again.in_flight_bytes += 64 * 1024;
    let (cap_m, cap_b) = busy_pull_caps(
        worker_msgs,
        worker_bytes,
        &mut usage_a_again,
        max_msgs,
        max_bytes,
    );
    let (grant_a_again, _) = pull_grant_for_binding(
        worker_msgs,
        worker_bytes,
        usage_a_again,
        cap_m,
        cap_b,
        grant_a,
        64 * 1024,
    );
    assert_eq!(grant_a_again, 0);

    // Each of the other 3 busy bindings still receives a fair concurrent grant.
    others.in_flight_messages += grant_a;
    others.in_flight_bytes += 64 * 1024;
    for expected in [64usize, 64, 54] {
        let mut u = others;
        let (cap_m, cap_b) = busy_pull_caps(worker_msgs, worker_bytes, &mut u, max_msgs, max_bytes);
        let (grant, _) = pull_grant_for_binding(worker_msgs, worker_bytes, u, cap_m, cap_b, 0, 0);
        assert_eq!(grant, expected);
        others.pending_pull_messages += grant;
    }

    // When only a single binding is busy, it reclaims the full per-binding cap.
    let mut solo = PullBudgetUsage {
        reservation_shares: 13,
        busy_shares: 0,
        ..Default::default()
    };
    let (cap_m, cap_b) = busy_pull_caps(worker_msgs, worker_bytes, &mut solo, max_msgs, max_bytes);
    assert_eq!(
        pull_grant_for_binding(worker_msgs, worker_bytes, solo, cap_m, cap_b, 0, 0),
        (max_msgs, max_bytes)
    );
}

#[test]
fn zero_pending_deliveries_stay_busy_until_idle_and_terminated_pulls_back_off() {
    use jetstream_pull::PullSettlementReason::{
        BatchComplete, ByteBudgetExhausted, ServerNoMessages, ServerTerminated,
    };

    let binding = *crate::worker::routing::BINDINGS
        .iter()
        .find(|b| b.dataset == DatasetId::EdgeRecord)
        .unwrap();
    let mut state = super::budget::BindingState::new(
        binding,
        "serviceradar-event-writer-edge-record".into(),
        Some(0),
    );
    let t0 = Instant::now();
    assert!(!state.is_busy());
    assert_eq!(state.next_pull_at, None);

    // Redelivery with pending=0 marks the binding active so the next pull upgrades
    // out of single-message idle probe caps.
    state.observe_delivery(0, t0);
    assert!(state.is_busy());
    assert_eq!(state.next_pull_at, None);

    // A true idle settlement drops it back to idle probe caps.
    state.apply_settlement(&ServerNoMessages, 0, t0 + Duration::from_secs(1));
    assert!(!state.is_busy());
    assert_eq!(state.next_pull_at, None);

    // Immediate 409 ServerTerminated applies capped exponential backoff instead of spinning.
    state.apply_settlement(
        &ServerTerminated("Consumer is Waiting".into()),
        0,
        t0 + Duration::from_secs(2),
    );
    let first_wake = state.next_pull_at.expect("backoff scheduled");
    assert_eq!(
        first_wake - (t0 + Duration::from_secs(2)),
        Duration::from_millis(250)
    );

    state.apply_settlement(
        &ServerTerminated("Consumer is Waiting".into()),
        0,
        first_wake,
    );
    let second_wake = state.next_pull_at.expect("second backoff scheduled");
    assert_eq!(second_wake - first_wake, Duration::from_millis(500));

    // Normal batch/byte settlements keep busy bindings busy, clear backoff, and reset ladder.
    state.observe_delivery(0, second_wake);
    assert!(state.is_busy());
    assert_eq!(state.next_pull_at, None);
    for reason in [BatchComplete, ByteBudgetExhausted] {
        // Prime a busy binding with an elevated backoff from a prior error settlement.
        state.observe_delivery(0, second_wake);
        state.apply_settlement(&ServerTerminated("transient".into()), 1, second_wake);
        assert_eq!(
            state.next_pull_at.unwrap() - second_wake,
            Duration::from_millis(250)
        );
        state.apply_settlement(&ServerTerminated("transient".into()), 1, second_wake);
        assert_eq!(
            state.next_pull_at.unwrap() - second_wake,
            Duration::from_millis(500)
        );
        assert!(state.is_busy());
        // Must clear backoff, reset the ladder to 250ms, and stay busy even with received_messages=0.
        state.apply_settlement(&reason, 0, second_wake);
        assert!(state.is_busy());
        assert_eq!(state.next_pull_at, None);
        state.apply_settlement(&ServerTerminated("transient".into()), 0, second_wake);
        assert_eq!(
            state.next_pull_at.unwrap() - second_wake,
            Duration::from_millis(250)
        );
    }
}

#[tokio::test]
async fn ready_subscription_behind_idle_bindings_has_one_wait_budget() {
    use crate::worker::{WorkerPool, WriterConfig};
    let mut config = WriterConfig::default_with_nats("nats://127.0.0.1:4222");
    config.worker_count = 2;
    let pool = WorkerPool::new(config);
    let health = pool.health_state();
    health.workers[0].set_readiness(true, true, true, true);
    let mut channels: Vec<_> = (0..1601).map(|_| tokio::sync::mpsc::channel(1)).collect();
    channels[0].0.try_send(17).unwrap();
    assert!(
        super::poll_ready(&health, &mut channels, 0, |(_, rx)| {
            std::task::Poll::Ready(rx.try_recv())
        })
        .is_pending()
    );
    assert_eq!(channels[0].1.try_recv().unwrap(), 17);
    health.workers[1].set_readiness(true, true, true, true);
    let tx = channels[1600].0.clone();
    tokio::spawn(async move {
        tokio::task::yield_now().await;
        tx.send(42).await.unwrap();
    });
    let ready = std::future::poll_fn(|cx| {
        super::poll_ready(&health, &mut channels, 0, |(_, rx)| rx.poll_recv(cx))
    });
    assert_eq!(
        tokio::time::timeout(Duration::from_millis(20), ready)
            .await
            .unwrap(),
        (1600, Some(42))
    );
}

#[test]
fn custom_consumer_base_applies_only_to_shared_and_edge_durables() {
    use DatasetId::{EdgeRecord, Logs, OtelTraces, SnmpTraps};
    let mut names: Vec<_> = build_bindings(
        "example-writer",
        &[EdgeRecord, Logs, OtelTraces, SnmpTraps],
        &[0],
    )
    .into_iter()
    .map(|binding| binding.durable)
    .collect();
    names.sort();
    assert_eq!(
        names,
        [
            "example-writer-edge-record",
            "example-writer-otel-traces",
            "serviceradar-event-writer-logs-b000",
            "serviceradar-event-writer-snmp-traps",
        ]
    );
}

#[test]
fn staggered_idle_expirations_fund_a_large_delivery() {
    let mut caps: Vec<_> = (0..256).map(|_| PullCapacity::new(1024, 8 << 20)).collect();
    for cap in &mut caps[1..] {
        cap.begin_pull(
            4,
            128 << 10,
            Duration::from_secs(5),
            Duration::from_secs(1),
            Instant::now(),
        )
        .unwrap();
    }
    caps[0].record_oversize(128 << 10);
    let grant = |caps: &[PullCapacity], current| {
        let mut usage = PullBudgetUsage {
            reservation_shares: caps.len(),
            ..Default::default()
        };
        for (i, cap) in caps.iter().enumerate() {
            usage.reserve_for_large_pull(cap, i == current);
            if let Some(active) = cap.active_pull() {
                usage.pending_pull_messages += active.remaining_messages;
                usage.pending_pull_bytes += active.remaining_bytes;
            }
        }
        pull_grant_for_binding(1024, 32 << 20, usage, 1024, 8 << 20, 0, 0)
    };
    for i in 1..=2 {
        caps[i].settle_active_pull(jetstream_pull::PullSettlementReason::Expired);
        assert_eq!(grant(&caps, i), (0, 0));
    }
    let (messages, bytes) = grant(&caps, 0);
    assert!(messages > 0 && bytes > 256 << 10);
    assert_eq!(bytes, 384 << 10);
    use jetstream_pull::PullSettlementReason::*;
    for reason in [Cancelled, MissedHeartbeat, MessageSizeExceedsMaxBytes] {
        caps[0]
            .begin_pull(
                messages,
                bytes,
                Duration::from_secs(1),
                Duration::ZERO,
                Instant::now(),
            )
            .unwrap();
        caps[0].settle_active_pull(reason).unwrap();
        assert_eq!(grant(&caps, 1), (0, 0));
    }
    for reason in [Expired, ServerTimeout, ServerNoMessages] {
        caps[0].record_oversize(128 << 10);
        let now = Instant::now();
        caps[0]
            .begin_pull(messages, bytes, Duration::from_secs(1), Duration::ZERO, now)
            .unwrap();
        if matches!(reason, Expired) {
            let deadline = caps[0].next_timeout().unwrap().0;
            caps[0].check_timeout(deadline).unwrap();
        } else {
            caps[0].settle_active_pull(reason).unwrap();
        }
        assert_eq!(caps[0].oversize_floor(), None);
        assert!(grant(&caps, 1).1 > 0);
    }
}

#[tokio::test]
async fn ordered_handoff_redelivers_despite_consumer_info_slower_than_a_poll_turn() {
    use crate::worker::{WorkerPool, WriterConfig};
    use async_nats::jetstream;
    use futures::StreamExt;

    let nats = crate::test_nats::start_nats().await;
    let mut cfg = WriterConfig::default_with_nats(&nats.url);
    cfg.worker_count = 1;
    cfg.ordered_block_ids = vec![0];
    let pool = WorkerPool::new(cfg.clone());
    let mut worker = super::CoreWorker::new(
        0,
        cfg,
        pool.snapshots(),
        pool.epochs(),
        pool.cutover_gate(),
        pool.health_state(),
        pool.shutdown_signal(),
    );
    let stream = nats
        .js
        .create_stream(jetstream::stream::Config {
            name: "RECOVERY".into(),
            subjects: vec!["example.logs".into()],
            ..Default::default()
        })
        .await
        .unwrap();
    stream
        .create_consumer(jetstream::consumer::pull::Config {
            durable_name: Some("ordered".into()),
            ack_wait: Duration::from_secs(15),
            max_deliver: -1,
            backoff: [15, 15, 30, 60, 300].map(Duration::from_secs).to_vec(),
            ..Default::default()
        })
        .await
        .unwrap();
    nats.js
        .publish("example.logs", "held".into())
        .await
        .unwrap()
        .await
        .unwrap();
    let bind = |js| {
        jetstream_pull::BindOnlyConsumer::new(js, "RECOVERY", "ordered", Default::default())
            .unwrap()
            .into_session_with_retry(true)
    };
    let mut first = bind(nats.js.clone()).await.unwrap();
    first.pull(1, 1 << 20).await.unwrap().unwrap();
    let delivery = first.next_message().await.unwrap().unwrap();
    drop(first);
    nats.js
        .publish("example.logs", "later".into())
        .await
        .unwrap()
        .await
        .unwrap();

    let client = nats.client.clone();
    let mut requests = client.subscribe("SLOW.>").await.unwrap();
    client.flush().await.unwrap();
    let proxy = tokio::spawn(async move {
        while let Some(req) = requests.next().await {
            let tail = req.subject.as_str().strip_prefix("SLOW.").unwrap();
            if tail.starts_with("CONSUMER.INFO.") {
                tokio::time::sleep(Duration::from_millis(60)).await;
            }
            client
                .publish_with_reply(format!("$JS.API.{tail}"), req.reply.unwrap(), req.payload)
                .await
                .unwrap();
        }
    });
    let slow = jetstream::with_prefix(nats.client.clone(), "SLOW");
    let session = tokio::time::timeout(Duration::from_secs(3), bind(slow))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(session.consumer_info().num_ack_pending, 1);
    assert_eq!(
        session.consumer_info().config.backoff.last(),
        Some(&Duration::from_secs(300))
    );
    worker.bindings[0].session = Some(session);
    assert!(
        worker
            .issue_pull(0, 1, 1 << 20)
            .await
            .unwrap()
            .unwrap()
            .is_none()
    );
    tokio::time::sleep(Duration::from_millis(15_250)).await;
    let start = Instant::now();
    worker
        .issue_pull(0, 1, 1 << 20)
        .await
        .expect("recovery cancelled")
        .unwrap()
        .unwrap();
    assert!(start.elapsed() >= Duration::from_millis(50));
    let msg = worker.bindings[0]
        .session
        .as_mut()
        .unwrap()
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(msg.handle.stream_sequence, delivery.handle.stream_sequence);
    assert_eq!(msg.handle.delivered, 2);
    proxy.abort();
}

#[tokio::test]
async fn same_fence_rebind_reuses_recovery_state_while_new_fence_waits() {
    use async_nats::jetstream;
    use jetstream_pull::BlockLease;

    let nats = crate::test_nats::start_nats().await;
    let stream = nats
        .js
        .create_stream(jetstream::stream::Config {
            name: "REBIND_RECOVERY".into(),
            subjects: vec!["example.rebind".into()],
            ..Default::default()
        })
        .await
        .unwrap();
    stream
        .create_consumer(jetstream::consumer::pull::Config {
            durable_name: Some("ordered".into()),
            ack_wait: Duration::from_secs(300),
            max_deliver: -1,
            backoff: [300].map(Duration::from_secs).to_vec(),
            ..Default::default()
        })
        .await
        .unwrap();
    let bind = || {
        jetstream_pull::BindOnlyConsumer::new(
            nats.js.clone(),
            "REBIND_RECOVERY",
            "ordered",
            Default::default(),
        )
        .unwrap()
        .into_session_with_retry(true)
    };
    let binding = *crate::worker::routing::BINDINGS
        .iter()
        .find(|b| b.dataset == DatasetId::Logs)
        .unwrap();
    let mut state = super::budget::BindingState::new(binding, "ordered".into(), Some(0));
    let lease = |fencing_token| BlockLease {
        block_id: 0,
        owner_id: "writer-0:core-0".into(),
        fencing_token,
        revision: fencing_token,
        returned: Default::default(),
        expires_at_unix_ms: u64::MAX,
    };

    // 1. Fence 1 finishes initial recovery (no ack_pending).
    let mut s1 = bind().await.unwrap();
    state.apply_lease_recovery(&mut s1, &lease(1));
    assert!(!s1.is_recovering());
    assert_eq!(state.recovered_fence, Some(1));
    assert_eq!(state.recovery_deadline, None);

    // Leave a message ack_pending so any fresh PullSession sets a 300s wait.
    nats.js
        .publish("example.rebind", "held".into())
        .await
        .unwrap()
        .await
        .unwrap();
    s1.pull(1, 1 << 20).await.unwrap().unwrap();
    let held = s1
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .unwrap();
    let mut batcher = s1.create_ack_batcher();
    batcher.queue_backoff_nak(held.handle, Duration::from_secs(300));
    batcher.flush().await.unwrap();
    drop(s1);
    nats.js
        .publish("example.rebind", "fresh".into())
        .await
        .unwrap()
        .await
        .unwrap();

    // Same-fence rebind after completed recovery clears the 300s wait and pulls immediately.
    let mut s1_rebind = bind().await.unwrap();
    assert!(s1_rebind.is_recovering());
    state.apply_lease_recovery(&mut s1_rebind, &lease(1));
    assert!(!s1_rebind.is_recovering());
    let start = Instant::now();
    assert!(s1_rebind.pull(1, 1 << 20).await.unwrap().is_some());
    let fresh = s1_rebind
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(fresh.message.payload.as_ref(), b"fresh");
    assert!(start.elapsed() < Duration::from_secs(2));
    drop(s1_rebind);

    // 2. New fence takeover still enforces the full predecessor recovery wait.
    let mut s2 = bind().await.unwrap();
    state.apply_lease_recovery(&mut s2, &lease(2));
    assert!(s2.is_recovering());
    assert_eq!(state.bound_fence, Some(2));
    assert_eq!(state.recovered_fence, None);
    let initial_deadline = state.recovery_deadline.expect("recovery deadline recorded");
    assert!(initial_deadline > Instant::now() + Duration::from_secs(250));
    assert!(s2.pull(1, 1 << 20).await.unwrap().is_none());
    drop(s2);

    // 3. Same-fence rebind during in-progress recovery preserves the original deadline.
    tokio::time::sleep(Duration::from_millis(50)).await;
    let mut s2_rebind = bind().await.unwrap();
    let fresh_deadline = s2_rebind.recovery_deadline().unwrap();
    assert!(fresh_deadline > initial_deadline);
    state.apply_lease_recovery(&mut s2_rebind, &lease(2));
    assert_eq!(s2_rebind.recovery_deadline(), Some(initial_deadline));
    assert_eq!(state.recovery_deadline, Some(initial_deadline));
    assert_eq!(state.recovered_fence, None);
}
