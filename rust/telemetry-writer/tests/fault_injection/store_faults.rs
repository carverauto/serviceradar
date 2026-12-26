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

//! Store outage, AIMD overload backoff, and DLQ bisection fault tests driving
//! production [`StarRocksStore`], [`AdaptiveAdmission`], [`TableCoalescer`],
//! [`BisectionPlan`], and [`MessageBatchTracker`].

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use async_nats::HeaderMap;
use async_nats::jetstream::stream;
use bytes::Bytes;
use jetstream_pull::{BindOnlyConsumer, DlqPubAckProof, PullConfig, PullSettlementReason};
use serviceradar_starrocks_load::{
    AdaptiveAdmission, AdmissionConfig, LoadErrorClass, StreamLoadConfig, classify_load_status,
};
use serviceradar_telemetry_writer::arena::SinkFormat;
use serviceradar_telemetry_writer::coalescer::{
    BisectionPlan, MessageBatchTracker, TableCoalescer,
};
use serviceradar_telemetry_writer::tables::TableId;
use serviceradar_telemetry_writer::worker::store::{StarRocksStore, StoreFailure, TableStore};

use crate::harness::{
    FakeResponse, create_stream_and_durable, start_fake_starrocks, start_nats, wait_until_drained,
};

fn starrocks_store(url: &str) -> StarRocksStore {
    let cfg = StreamLoadConfig {
        max_attempts: 1,
        ..StreamLoadConfig::new(url, "serviceradar", "root", "")
    };
    StarRocksStore::new(cfg, SinkFormat::StarRocksNdJson).unwrap()
}

// ---------------------------------------------------------------------------
// 1. Outage longer than full retry backoff schedule (#7833)
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn outage_longer_than_backoff_never_terms_and_stores_after_recovery() {
    let nats = start_nats().await;

    let healthy = Arc::new(AtomicBool::new(false));
    let healthy_c = Arc::clone(&healthy);
    let sr = start_fake_starrocks(move |_req, _label, _body| {
        if healthy_c.load(Ordering::Acquire) {
            FakeResponse::Success { loaded_rows: 1 }
        } else {
            FakeResponse::Fail {
                status: 503,
                status_text: "Fail",
                message: "service is shutting down".to_owned(),
            }
        }
    })
    .await;

    let src = create_stream_and_durable(
        &nats.js,
        "W3_OUTAGE",
        "w3_outage.>",
        "writer-w3-outage",
        Duration::from_secs(10),
    )
    .await;

    nats.js
        .publish(
            "w3_outage.log",
            r#"{"id":"00000000-0000-4000-8000-000000000001","body":"synthetic"}"#.into(),
        )
        .await
        .unwrap()
        .await
        .unwrap();

    let cfg = PullConfig {
        max_messages: 8,
        expires: Duration::from_secs(3),
        idle_heartbeat: Duration::from_secs(1),
        retry_backoff_schedule: vec![Duration::from_millis(30), Duration::from_millis(50)],
        ..Default::default()
    };
    let mut store = starrocks_store(&sr.url);
    let binder = BindOnlyConsumer::new(
        nats.js.clone(),
        "W3_OUTAGE",
        "writer-w3-outage",
        cfg.clone(),
    )
    .unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    // Fail 5 consecutive deliveries (exceeding the 2-entry backoff ladder).
    for expected_attempt in 1..=5i64 {
        session.pull(8, 1024 * 1024).await.unwrap();
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("message must NEVER be terminated during store outage");
        assert_eq!(msg.handle.delivered, expected_attempt);

        let err = store
            .store(TableId::Logs, msg.message.payload.clone(), 1)
            .await
            .unwrap_err();
        assert!(
            matches!(err, StoreFailure::Transient(_) | StoreFailure::Overload(_)),
            "expected retryable outage failure from StarRocksStore, got {err:?}"
        );
        assert!(err.class().is_retryable());

        let mut batcher = session.create_ack_batcher();
        // Send +WPI progress heartbeat, then delayed -NAK (never +TERM).
        batcher.queue_progress(
            msg.handle.reply.clone(),
            msg.handle.stream_sequence,
            msg.handle.consumer_sequence,
        );
        session.mark_settled(&msg.handle);
        let delay = batcher.queue_backoff_nak_for_attempt(msg.handle, &cfg);
        assert!(delay >= Duration::from_millis(30) && delay <= Duration::from_millis(50));
        let report = batcher.flush().await.unwrap();
        assert_eq!(report.terms_sent, 0, "zero +TERM allowed during outage");
        assert_eq!(report.progress_sent, 1);
        assert_eq!(report.naks_sent, 1);
        session.settle_active_pull(PullSettlementReason::Cancelled);
    }

    // Store recovers -> delivery 6 commits and is acknowledged.
    healthy.store(true, Ordering::Release);
    session.pull(8, 1024 * 1024).await.unwrap();
    let msg = session
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("message must still be deliverable after recovery");
    assert_eq!(msg.handle.delivered, 6);
    let loaded = store
        .store(TableId::Logs, msg.message.payload.clone(), 1)
        .await
        .unwrap();
    assert_eq!(loaded, 1);

    let mut batcher = session.create_ack_batcher();
    session.mark_settled(&msg.handle);
    batcher.queue_ack(msg.handle);
    let report = batcher.flush().await.unwrap();
    assert_eq!(report.acks_sent, 1);
    assert_eq!(sr.stored_bodies.lock().unwrap().len(), 1);
    wait_until_drained(
        &nats.client,
        &src,
        "writer-w3-outage",
        Duration::from_secs(2),
    )
    .await;
}

// ---------------------------------------------------------------------------
// 2. Overload responses halve AIMD concurrency and recover (#7833)
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn overload_responses_halve_aimd_and_recover_after_streak() {
    let sr = start_fake_starrocks(|req_idx, _label, _body| match req_idx {
        0 => FakeResponse::Fail {
            status: 200,
            status_text: "Fail",
            message: "too many versions for tablet 1001".to_owned(),
        },
        1 => FakeResponse::Fail {
            status: 200,
            status_text: "Fail",
            message: "exceed http cuncurrent limit".to_owned(),
        },
        _ => FakeResponse::Success { loaded_rows: 1 },
    })
    .await;

    assert_eq!(
        classify_load_status("Fail", "too many versions"),
        LoadErrorClass::Overload
    );
    assert_eq!(
        classify_load_status("Fail", "exceed http cuncurrent limit"),
        LoadErrorClass::Overload
    );

    let mut store = starrocks_store(&sr.url);
    let mut aimd = AdaptiveAdmission::new(AdmissionConfig {
        min_concurrency: 1,
        max_concurrency: 8,
        initial_concurrency: 8,
        success_streak_to_increase: 2,
    });
    let body = Bytes::from_static(br#"{"ok":true}"#);

    // Overload #1: 8 -> 4
    assert!(aimd.try_acquire());
    let err1 = store
        .store(TableId::Logs, body.clone(), 1)
        .await
        .unwrap_err();
    assert!(matches!(err1, StoreFailure::Overload(_)));
    aimd.release_error(err1.class());
    assert_eq!(aimd.current_limit(), 4);

    // Overload #2 ("exceed http cuncurrent limit"): 4 -> 2
    assert!(aimd.try_acquire());
    let err2 = store
        .store(TableId::Logs, body.clone(), 1)
        .await
        .unwrap_err();
    assert!(matches!(err2, StoreFailure::Overload(_)));
    aimd.release_error(err2.class());
    assert_eq!(aimd.current_limit(), 2);

    // 4 consecutive successes under queue pressure recover 2 -> 3 -> 4.
    for _ in 0..4 {
        assert!(aimd.try_acquire());
        let loaded = store.store(TableId::Logs, body.clone(), 1).await.unwrap();
        assert_eq!(loaded, 1);
        aimd.release_success(true);
    }
    assert_eq!(aimd.current_limit(), 4);
}

// ---------------------------------------------------------------------------
// 3. Single poison message in 64-message batch isolated via BisectionPlan + DLQ
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn poison_message_in_64_batch_isolated_dlq_proof_gated() {
    let nats = start_nats().await;

    let poison_marker = "POISON_ROW_37";
    let sr = start_fake_starrocks(move |_req_idx, _label, body| {
        let rows = body.lines().filter(|l| !l.trim().is_empty()).count() as u64;
        if body.contains(poison_marker) {
            FakeResponse::Filtered {
                total_rows: rows,
                filtered_rows: 1,
            }
        } else {
            FakeResponse::Success { loaded_rows: rows }
        }
    })
    .await;

    let src = create_stream_and_durable(
        &nats.js,
        "W3_BISECT",
        "w3_bisect.>",
        "writer-w3-bisect",
        Duration::from_secs(30),
    )
    .await;
    let mut dlq = nats
        .js
        .create_stream(stream::Config {
            name: "TELEMETRY_DLQ_V1".to_string(),
            subjects: vec!["dlq.telemetry.>".to_string()],
            ..Default::default()
        })
        .await
        .unwrap();

    for i in 0..64usize {
        let row = if i == 37 {
            format!(r#"{{"seq":{i},"marker":"{poison_marker}","ip":"192.0.2.10"}}"#)
        } else {
            format!(r#"{{"seq":{i},"marker":"HEALTHY","ip":"192.0.2.10"}}"#)
        };
        nats.js
            .publish("w3_bisect.logs", row.into())
            .await
            .unwrap()
            .await
            .unwrap();
    }

    let cfg = PullConfig {
        max_messages: 64,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let binder =
        BindOnlyConsumer::new(nats.js.clone(), "W3_BISECT", "writer-w3-bisect", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();
    session.pull(64, 1024 * 1024).await.unwrap();

    let mut tracker = MessageBatchTracker::new();
    let mut coalescer = TableCoalescer::with_format(TableId::Logs, SinkFormat::StarRocksNdJson);
    let mut payloads = Vec::with_capacity(64);
    let mut msg_ids = Vec::with_capacity(64);
    let now = Instant::now();
    for _ in 0..64 {
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("expected message");
        let mut line = msg.message.payload.to_vec();
        line.push(b'\n');
        let idx = tracker.register(msg.handle);
        tracker.add_table_loads(idx, 1);
        tracker.seal(idx);
        coalescer.push(idx, 1, Bytes::from(line.clone()), now);
        payloads.push(msg.message.payload.clone());
        msg_ids.push(idx);
    }

    let batch = coalescer.take_batch().expect("coalesced batch");
    let mut store = starrocks_store(&sr.url);
    let mut plan = BisectionPlan::new(batch.contributions.len());
    while let Some(range) = plan.next_range() {
        let body = Bytes::from(batch.materialize_range(range));
        match store.store(batch.table, body, range.len()).await {
            Ok(_) => plan.record_ok(range),
            Err(StoreFailure::Data(_)) => plan.record_data_rejected(range),
            Err(other) => {
                plan.record_retryable(range);
                panic!("unexpected transient/overload error during bisection: {other:?}");
            }
        }
    }

    assert!(plan.is_complete());
    assert_eq!(plan.poison_indices, vec![37]);
    assert_eq!(plan.healthy_indices.len(), 63);

    // Dead-letter the single poison message with original bytes + headers + reason.
    let mut batcher = session.create_ack_batcher();
    assert!(tracker.mark_dead_lettered(msg_ids[37]).is_some());
    let mut dlq_headers = HeaderMap::new();
    dlq_headers.insert("X-DLQ-Reason", "data_rejected_filtered_rows");
    dlq_headers.insert("X-Original-Stream", "W3_BISECT");
    let pub_ack = nats
        .js
        .publish_with_headers("dlq.telemetry.w3_bisect", dlq_headers, payloads[37].clone())
        .await
        .unwrap()
        .await
        .unwrap();
    let proof = DlqPubAckProof::from_jetstream_ack(&pub_ack).unwrap();
    let poison_handle = tracker
        .take_after_dlq(msg_ids[37], &proof)
        .expect("poison handle released after confirmed DLQ publish");
    session.mark_settled(&poison_handle);
    batcher.term_after_dlq(poison_handle, proof).await.unwrap();

    // Mark and acknowledge all 63 healthy messages.
    for &h_idx in &plan.healthy_indices {
        tracker.complete_table_load(msg_ids[h_idx]);
    }
    let mut acked = 0usize;
    while let Some(h) = tracker.pop_ack_ready() {
        session.mark_settled(&h);
        batcher.queue_ack(h);
        acked += 1;
    }
    assert_eq!(acked, 63);
    batcher.flush().await.unwrap();

    wait_until_drained(
        &nats.client,
        &src,
        "writer-w3-bisect",
        Duration::from_secs(2),
    )
    .await;

    let dlq_info = dlq.info().await.unwrap();
    assert_eq!(
        dlq_info.state.messages, 1,
        "exactly 1 poison message in DLQ"
    );

    let stored_rows: usize = sr
        .stored_bodies
        .lock()
        .unwrap()
        .iter()
        .flat_map(|b| b.lines())
        .filter(|l| !l.trim().is_empty())
        .count();
    assert_eq!(stored_rows, 63, "all 63 healthy rows stored exactly once");
}
