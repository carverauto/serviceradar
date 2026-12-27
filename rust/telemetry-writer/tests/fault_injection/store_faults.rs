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

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use async_nats::jetstream::consumer;
use prost::Message as _;
use serviceradar_telemetry_proto::DeadLetterEnvelope;
use serviceradar_telemetry_writer::tables::DatasetId;
use crate::harness::{publish_and_ack, run_worker};
use async_nats::jetstream::stream;
use bytes::Bytes;
use serviceradar_starrocks_load::{
    AdaptiveAdmission, AdmissionConfig, LoadErrorClass, StreamLoadConfig, classify_load_status,
};
use serviceradar_telemetry_writer::arena::{SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::tables::TableId;
use serviceradar_telemetry_writer::worker::store::{StarRocksStore, StoreFailure, TableStore};

use crate::harness::{
    FakeResponse, start_fake_starrocks, start_nats, wait_until_drained,
};

fn starrocks_store(url: &str) -> StarRocksStore {
    let cfg = StreamLoadConfig {
        max_attempts: 1,
        ..StreamLoadConfig::new(url, "serviceradar", "root", "")
    };
    StarRocksStore::new(cfg).unwrap()
}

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
        _ => FakeResponse::Success,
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
    let mut sink = TableRowSink::new(TableId::Logs, SinkFormat::StarRocksCsv, 1024, 1);
    sink.begin_row(0);
    sink.push_str("019b0000-0000-7000-8000-000000000001");
    sink.push_timestamp_micros(1_768_478_400_000_000);
    sink.push_str("agent-example");
    for _ in 3..sink.expected_columns() {
        sink.push_null();
    }
    sink.end_row().unwrap();
    let body = Bytes::copy_from_slice(sink.bytes());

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
        assert_eq!(loaded.rows, 1);
        aimd.release_success(true);
    }
    assert_eq!(aimd.current_limit(), 4);
}


#[tokio::test]
async fn operational_responses_never_request_row_isolation() {
    let sr = start_fake_starrocks(|idx, _, _| match idx {
        0 => FakeResponse::InvalidJson,
        1..=3 => FakeResponse::Fail {
            status: [401, 403, 200][idx - 1],
            status_text: "Fail",
            message: "unknown coordinator failure".into(),
        },
        _ => FakeResponse::Success,
    }).await;
    let mut store = starrocks_store(&sr.url);
    let body = Bytes::from_static(b"example\x1e");
    for _ in 0..4 {
        let result = store.store(TableId::Logs, body.clone(), 1).await;
        assert!(matches!(result, Err(StoreFailure::Transient(_))));
    }
    assert_eq!(store.store(TableId::Logs, body, 1).await.unwrap().rows, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn outage_then_poison_row_preserves_good_rows_and_only_terms_after_dlq() {
    let nats = start_nats().await;
    let down = Arc::new(AtomicBool::new(true));
    let outage = Arc::clone(&down);
    let sr = start_fake_starrocks(move |attempt, _, body| {
        let rows = body.matches('\x1e').count() as u64;
        if outage.load(Ordering::SeqCst) {
            match attempt % 5 {
                0 => FakeResponse::InvalidJson,
                i => FakeResponse::Fail {
                    status: [200, 401, 403, 200, 503][i],
                    status_text: "Fail",
                    message: "coordinator unavailable".into(),
                },
            }
        } else if body.contains("fixture-37") {
            FakeResponse::Filtered { total_rows: rows, filtered_rows: 1 }
        } else {
            FakeResponse::Success
        }
    }).await;
    let worker = run_worker(&nats, &sr.url, DatasetId::AvailabilityTransitions).await;
    let subject = "availability.transitions.default";
    let row = |i| serde_json::json!({
        "device_uid": format!("fixture-{i:02}"),
        "changed_at": "2026-01-15T12:00:08Z",
        "from_state": "available", "to_state": "unavailable"
    }).to_string();
    for i in 0..64 {
        publish_and_ack(&nats.js, subject, row(i)).await;
    }
    let mut consumer = worker.stream.get_consumer::<consumer::pull::Config>(&worker.durable).await.unwrap();
    let deadline = Instant::now() + Duration::from_secs(45);
    while consumer.info().await.unwrap().num_ack_pending != 64 {
        assert!(Instant::now() < deadline, "writer never retried with 64 outstanding deliveries");
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let start = Instant::now();
    let deadline = start + Duration::from_secs(80);
    let attempts = sr.request_count.load(Ordering::SeqCst);
    while sr.request_count.load(Ordering::SeqCst) < attempts + 16 {
        assert!(Instant::now() < deadline, "writer stopped retrying during sustained outage");
        assert_eq!(consumer.info().await.unwrap().num_ack_pending, 64);
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(start.elapsed() >= Duration::from_secs(2));
    assert!(sr.stored_bodies.lock().unwrap().is_empty());
    down.store(false, Ordering::SeqCst);
    let deadline = Instant::now() + Duration::from_secs(45);
    while consumer.info().await.unwrap().num_ack_pending != 1 {
        assert!(
            Instant::now() < deadline,
            "good deliveries did not drain: {} pending, {} load attempts, {} stored rows",
            consumer.cached_info().num_ack_pending,
            sr.request_count.load(Ordering::SeqCst),
            sr.stored_bodies.lock().unwrap().concat().matches('\x1e').count()
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let dlq = nats.js.create_stream(stream::Config {
        name: "TELEMETRY_DLQ_V1".into(),
        subjects: vec!["telemetry.dlq.v1.>".into()],
        ..Default::default()
    }).await.unwrap();
    wait_until_drained(&nats.client, &worker.stream, &worker.durable, Duration::from_secs(15)).await;
    let stored = dlq.get_raw_message(1).await.unwrap();
    let envelope = DeadLetterEnvelope::decode(stored.payload).unwrap();
    assert_eq!(envelope.source_subject, subject);
    assert_eq!(envelope.source_sequence, 38);
    assert_eq!(envelope.payload, row(37).as_bytes());
    let rows = sr.stored_bodies.lock().unwrap().concat();
    assert_eq!(rows.matches('\x1e').count(), 63);
    for i in 0..64 {
        assert_eq!(rows.matches(&format!("fixture-{i:02}")).count(), usize::from(i != 37));
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn crash_mid_flush_redelivers_to_new_worker() {
    use crate::harness::{create_stream_and_durable, start_worker, worker_pool};
    use serviceradar_telemetry_writer::worker::routing::{DEFAULT_CONSUMER_BASE, active_bindings, durable_name};

    let dataset = DatasetId::AvailabilityTransitions;
    if let Ok(url) = std::env::var("TW_CRASH_CHILD_NATS") {
        worker_pool(&url, &std::env::var("TW_CRASH_CHILD_STORE").unwrap(), dataset).run().unwrap();
        return;
    }

    let nats = start_nats().await;
    let binding = active_bindings(&[dataset])[0];
    let durable = durable_name(DEFAULT_CONSUMER_BASE, binding.consumer);
    let stream = create_stream_and_durable(
        &nats.js, binding.stream, "availability.transitions.>", &durable, Duration::from_secs(10),
    ).await;
    let sr = start_fake_starrocks(|idx, _, _| {
        if idx == 0 {
            FakeResponse::Stall
        } else {
            FakeResponse::Success
        }
    }).await;
    publish_and_ack(&nats.js, "availability.transitions.default", serde_json::json!({
        "device_uid":"fixture-crash","changed_at":"2026-01-15T12:00:08Z",
        "from_state":"available","to_state":"unavailable"
    }).to_string()).await;
    let mut child = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "store_faults::crash_mid_flush_redelivers_to_new_worker"])
        .env("TW_CRASH_CHILD_NATS", &nats.url)
        .env("TW_CRASH_CHILD_STORE", &sr.url)
        .spawn().unwrap();
    let deadline = Instant::now() + Duration::from_secs(20);
    while sr.request_count.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        assert!(child.try_wait().unwrap().is_none(), "worker exited before flush");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    child.kill().unwrap();
    assert!(!child.wait().unwrap().success());
    assert_eq!(sr.request_count.load(Ordering::SeqCst), 1);
    let mut consumer = stream.get_consumer::<consumer::pull::Config>(&durable).await.unwrap();
    assert_eq!(consumer.info().await.unwrap().num_ack_pending, 1);
    let worker = start_worker(&nats.url, &sr.url, dataset, stream, durable);
    wait_until_drained(&nats.client, &worker.stream, &worker.durable, Duration::from_secs(20)).await;
    assert_eq!(sr.stored_bodies.lock().unwrap().concat().matches("fixture-crash").count(), 1);
    assert!(consumer.info().await.unwrap().delivered.consumer_sequence >= 2);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn successful_lease_renewal_keeps_the_original_load_alive() {
    let nats = start_nats().await;
    let sr = start_fake_starrocks(|_, _, _| {
        tokio::task::block_in_place(|| std::thread::sleep(Duration::from_secs(3)));
        FakeResponse::Success
    }).await;
    let worker = run_worker(&nats, &sr.url, DatasetId::Logs).await;
    publish_and_ack(&nats.js, "logs.example", serde_json::json!({
        "timestamp": 1_768_478_400_000_000_000_i64, "severity_text": "INFO",
        "severity_number": 9, "body": "lease renewal sample"
    }).to_string()).await;
    let deadline = Instant::now() + Duration::from_secs(15);
    while sr.request_count.load(Ordering::SeqCst) == 0 {
        assert!(Instant::now() < deadline, "store request never started");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let settings = br#"{"max_in_flight_messages":16}"#;
    let manifest = snapshot_client::SnapshotManifest {
        name: "settings".into(),
        version: 2,
        sha256: snapshot_client::sha256_hex(settings),
        published_at_ns: 1_768_478_400_000_000_000,
        storage: snapshot_client::SnapshotStorage::Kv {
            bucket: snapshot_client::DEFAULT_MANIFEST_BUCKET.into(), key: "settings".into(),
        },
    };
    let health = worker.pool.health_state();
    let before = health.worker_snapshots()[0].last_snapshot_epoch;
    worker.pool.snapshots().apply_snapshot_bytes(&manifest, settings).unwrap();
    while health.worker_snapshots()[0].last_snapshot_epoch == before {
        assert!(Instant::now() < deadline, "settings refresh never reached worker");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(health.workers[0].consumer_lag.lock().unwrap().contains_key(&worker.durable));
    wait_until_drained(&nats.client, &worker.stream, &worker.durable, Duration::from_secs(20)).await;
    assert_eq!(sr.request_count.load(Ordering::SeqCst), 1);
    assert!(sr.stored_bodies.lock().unwrap()[0].contains("lease renewal sample"));
}
