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

use async_nats::jetstream::consumer;
use async_nats::jetstream::stream::{self, DiscardPolicy};
use jetstream_pull::PullConfig;
use prost::Message as _;
use serviceradar_telemetry_proto::{StateInput, state_input};
use serviceradar_telemetry_writer::tables::DatasetId;
use crate::harness::{FakeResponse, run_worker, start_fake_starrocks};

use crate::harness::{
    bind_and_pull, create_stream_and_durable, publish_and_ack, session_ack, start_nats,
    wait_until_drained,
};

// ---------------------------------------------------------------------------
// 4. Partial pull delivers new messages without waiting for expiry (#7812)
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn partial_pull_64_with_3_initial_then_5_more_immediate() {
    let nats = start_nats().await;
    let stream = create_stream_and_durable(
        &nats.js,
        "W3_PARTIAL",
        "w3_partial.>",
        "writer-w3-partial",
        Duration::from_secs(30),
    )
    .await;

    for i in 0..3 {
        publish_and_ack(&nats.js, "w3_partial.a", format!("m{i}")).await;
    }

    let cfg = PullConfig {
        max_messages: 64,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let mut session = bind_and_pull(&nats.js, "W3_PARTIAL", "writer-w3-partial", cfg, 64).await;

    let mut received = Vec::new();
    for _ in 0..3 {
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .unwrap();
        received.push(String::from_utf8(msg.message.payload.to_vec()).unwrap());
        session_ack(&mut session, msg.handle).await;
    }

    let start = Instant::now();
    for i in 3..8 {
        publish_and_ack(&nats.js, "w3_partial.a", format!("m{i}")).await;
    }
    for _ in 0..5 {
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("follow-up message must arrive immediately without waiting for expiry");
        received.push(String::from_utf8(msg.message.payload.to_vec()).unwrap());
        session_ack(&mut session, msg.handle).await;
    }
    assert!(
        start.elapsed() < Duration::from_millis(1500),
        "partial pull stalled: {:?}",
        start.elapsed()
    );
    assert_eq!(
        received,
        vec!["m0", "m1", "m2", "m3", "m4", "m5", "m6", "m7"]
    );
    wait_until_drained(
        &nats.client,
        &stream,
        "writer-w3-partial",
        Duration::from_secs(2),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn refused_state_publish_preserves_recovery_order_and_pending_sources() {
    let nats = start_nats().await;
    let sr = start_fake_starrocks(|_, _, _| FakeResponse::Success).await;
    let state = nats.js.create_stream(stream::Config {
        name: "STATE_V1".into(),
        subjects: vec!["state.v1.>".into()],
        max_messages: 2,
        discard: DiscardPolicy::New,
        ..Default::default()
    }).await.unwrap();
    for _ in 0..2 {
        publish_and_ack(&nats.js, "state.v1.analytics_prediction.b000", "existing").await;
    }
    let worker = run_worker(&nats, &sr.url, DatasetId::ExposureSnapshots).await;
    let subject = "exposure.delivery.recovery.3";
    let copies = [r#"[{"sequence":41}]"#, r#"[{"sequence":42}]"#];
    for body in copies {
        publish_and_ack(&nats.js, subject, body).await;
    }
    let mut consumer = worker.stream.get_consumer::<consumer::pull::Config>(&worker.durable).await.unwrap();
    tokio::time::timeout(Duration::from_secs(15), async {
        while consumer.info().await.unwrap().num_ack_pending != 2 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }).await.unwrap();
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(consumer.info().await.unwrap().num_ack_pending, 2);
    state.purge().await.unwrap();
    wait_until_drained(&nats.client, &worker.stream, &worker.durable, Duration::from_secs(15)).await;
    for (idx, body) in copies.iter().enumerate() {
        let stored = state.get_raw_message(3 + idx as u64).await.unwrap();
        let input = StateInput::decode(stored.payload).unwrap();
        assert_eq!(input.source_sequence, idx as u64 + 1);
        assert_eq!(input.source_subject, subject);
        let Some(state_input::Payload::ExposureDeliveryInput(delivery)) = input.payload else {
            panic!("expected exposure recovery copy");
        };
        assert_eq!(delivery.payload_json, body.as_bytes());
    }
    assert!(sr.stored_bodies.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn graceful_sigterm_handoff_immediate_nak_for_second_consumer() {
    let nats = start_nats().await;
    let stream = create_stream_and_durable(
        &nats.js,
        "W3_SIGTERM",
        "w3_sigterm.>",
        "writer-w3-sigterm",
        Duration::from_secs(30),
    )
    .await;

    for i in 0..4 {
        publish_and_ack(&nats.js, "w3_sigterm.a", format!("s{i}")).await;
    }

    let cfg = PullConfig {
        max_messages: 16,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let bind = |cfg| jetstream_pull::BindOnlyConsumer::new(
        nats.js.clone(), "W3_SIGTERM", "writer-w3-sigterm", cfg,
    ).unwrap().into_session_with_retry(true);
    let mut s1 = bind(cfg.clone()).await.unwrap();
    s1.pull(16, 1024 * 1024).await.unwrap();

    let mut held = Vec::new();
    for _ in 0..4 {
        held.push(
            s1.next_message_timeout(Duration::from_secs(2))
                .await
                .unwrap()
                .unwrap()
                .handle,
        );
    }

    let t0 = Instant::now();
    let (report, returned) = s1.shutdown_handoff(held).await.unwrap();
    assert_eq!(report.naks_sent, 4);

    let mut s2 = bind(cfg).await.unwrap();
    s2.resume_handoff(&returned);
    s2.pull(16, 1024 * 1024).await.unwrap();
    let mut got = Vec::new();
    for _ in 0..4 {
        let msg = s2
            .next_message_timeout(Duration::from_secs(3))
            .await
            .unwrap()
            .expect("second consumer must receive handed-back message immediately");
        assert_eq!(msg.handle.delivered, 2);
        got.push(String::from_utf8(msg.message.payload.to_vec()).unwrap());
        session_ack(&mut s2, msg.handle).await;
    }
    got.sort();
    assert_eq!(got, vec!["s0", "s1", "s2", "s3"]);
    assert!(t0.elapsed() < Duration::from_secs(5));
    wait_until_drained(
        &nats.client,
        &stream,
        "writer-w3-sigterm",
        Duration::from_secs(2),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn edge_dead_letter_replaces_source_fence_and_preserves_replay_identity() {
    let nats = start_nats().await;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let pg = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = pg.local_addr().unwrap().to_string();
    let connection = tokio::spawn(async move {
        let (mut socket, _) = pg.accept().await.unwrap();
        let len = socket.read_u32().await.unwrap();
        let mut startup = vec![0; len as usize - 4];
        socket.read_exact(&mut startup).await.unwrap();
        assert_eq!(&startup[..4], &[0, 3, 0, 0]);
        socket.write_all(b"R\0\0\0\x08\0\0\0\0Z\0\0\0\x05I").await.unwrap();
        socket
    });
    let dlq = nats.js.create_stream(stream::Config {
        name: "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK".into(),
        subjects: vec!["telemetry.edge-record-dlq.v1.bulk.>".into()],
        ..Default::default()
    }).await.unwrap();
    let worker = run_worker(&nats, &addr, DatasetId::EdgeRecord).await;
    let _socket = tokio::time::timeout(Duration::from_secs(10), connection)
        .await.unwrap().unwrap();
    use futures::StreamExt;
    let mut terminated = nats.client
        .subscribe("$JS.EVENT.ADVISORY.CONSUMER.MSG_TERMINATED.>")
        .await.unwrap();
    let subject = "telemetry.edge-record.v1.bulk.p03";
    let mut headers = async_nats::HeaderMap::new();
    headers.insert("Nats-Expected-Stream", "TELEMETRY_EDGE_RECORD_V1_BULK");
    headers.insert("Nats-Msg-Id", "edge-fixture");
    headers.insert("Sr-Edge-Delivery-Id", "example");
    nats.js.publish_with_headers(subject, headers, "bad-envelope".into()).await.unwrap().await.unwrap();
    wait_until_drained(&nats.client, &worker.stream, &worker.durable, Duration::from_secs(15)).await;
    let stored = dlq.get_raw_message(1).await.unwrap();
    assert_eq!(stored.subject.as_str(), "telemetry.edge-record-dlq.v1.bulk.p03.unknown.v0");
    assert_eq!(&stored.payload[..], b"bad-envelope");
    let header = |key: &str| stored.headers.get(key).unwrap().to_string();
    assert_eq!(header("Nats-Msg-Id"), "edge-dlq:TELEMETRY_EDGE_RECORD_V1_BULK:1");
    assert_eq!(header("Sr-Edge-Dlq-Source-Subject"), subject);
    assert_eq!(header("Sr-Edge-Dlq-Source-Msg-Id"), "edge-fixture");
    assert_eq!(header("Sr-Edge-Delivery-Id"), "example");
    assert!(tokio::time::timeout(Duration::from_millis(250), terminated.next()).await.is_err());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn refused_ordered_delivery_precedes_buffered_recovery() {
    let nats = start_nats().await;
    create_stream_and_durable(&nats.js, "ORDERED", "ordered.>", "ordered-test",
        Duration::from_secs(30)).await;
    for payload in ["open", "recovery"] {
        publish_and_ack(&nats.js, "ordered.events", payload.to_owned()).await;
    }
    let cfg = PullConfig {
        retry_backoff_schedule: vec![Duration::from_millis(100), Duration::from_millis(300)],
        ..Default::default()
    };
    let binder = jetstream_pull::BindOnlyConsumer::new(
        nats.js.clone(), "ORDERED", "ordered-test", cfg,
    ).unwrap();
    let mut session = binder.into_session_with_retry(true).await.unwrap();
    session.pull(2, 1024 * 1024).await.unwrap();
    let open = session.next_message().await.unwrap().unwrap();
    session.requeue_ordered(open);
    assert!(session.next_message().await.unwrap().is_none());
    tokio::time::sleep(Duration::from_millis(120)).await;
    let again = session.next_message().await.unwrap().unwrap();
    session.requeue_ordered(again);
    tokio::time::sleep(Duration::from_millis(120)).await;
    assert!(session.next_message().await.unwrap().is_none());
    tokio::time::sleep(Duration::from_millis(200)).await;
    for expected in ["open", "recovery"] {
        if expected == "recovery" {
            let fresh = session.next_message().await.unwrap().unwrap();
            session.requeue_ordered(fresh);
            tokio::time::sleep(Duration::from_millis(120)).await;
        }
        let next = session.next_message().await.unwrap().unwrap();
        assert_eq!(next.message.payload.as_ref(), expected.as_bytes());
        session_ack(&mut session, next.handle).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn revoked_retry_is_redelivered_before_the_next_record() {
    let nats = start_nats().await;
    let sr = start_fake_starrocks(|_, _, _| FakeResponse::Success).await;
    let worker = run_worker(&nats, &sr.url, DatasetId::EdgeRecordRecovery).await;
    let subject = "telemetry.edge-record-recovery.v1";
    publish_and_ack(&nats.js, subject, "open").await;
    let mut consumer = worker.stream.get_consumer::<consumer::pull::Config>(&worker.durable).await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        while consumer.info().await.unwrap().num_ack_pending != 1 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let kv = nats.js.get_key_value(jetstream_pull::DEFAULT_LEASE_BUCKET).await.unwrap();
        let key = jetstream_pull::block_lease_key(0);
        let data = kv.get(&key).await.unwrap().unwrap();
        let mut lease: serde_json::Value = serde_json::from_slice(&data).unwrap();
        lease["owner_id"] = "successor".into();
        lease["fencing_token"] = 100.into();
        lease["expires_at_unix_ms"] = u64::MAX.into();
        kv.put(&key, serde_json::to_vec(&lease).unwrap().into()).await.unwrap();
        while worker.pool.health_state().totals().messages_naked == 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(worker.pool.health_state().totals().active_leases, 0);
        publish_and_ack(&nats.js, subject, "recovery").await;
        let mut next = bind_and_pull(&nats.js, "TELEMETRY_EDGE_RECORD_RECOVERY_V1",
            &worker.durable, PullConfig::default(), 2).await;
        for payload in ["open", "recovery"] {
            let delivery = next.next_message().await.unwrap().unwrap();
            assert_eq!(delivery.message.payload.as_ref(), payload.as_bytes());
            session_ack(&mut next, delivery.handle).await;
        }
    }).await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ordered_workers_share_live_blocks_after_scale_out() {
    balance_workers(4, false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn disjoint_replicas_cover_all_blocks() {
    balance_workers(128, true).await;
}

async fn balance_workers(total: u16, disjoint: bool) {
    use crate::harness::{launch, seeded_pool};
    use serviceradar_telemetry_writer::worker::WriterConfig;
    let nats = start_nats().await;
    let sr = start_fake_starrocks(|_, _, _| FakeResponse::Success).await;
    nats.js.create_key_value(async_nats::jetstream::kv::Config {
        bucket: jetstream_pull::DEFAULT_LEASE_BUCKET.into(), ..Default::default()
    }).await.unwrap();
    let stream = nats.js.create_stream(stream::Config {
        name: "events".into(), subjects: vec!["logs.>".into()], ..Default::default()
    }).await.unwrap();
    for block in 0..total {
        stream.create_consumer(consumer::pull::Config {
            durable_name: Some(format!("serviceradar-event-writer-logs-b{block:03}")),
            filter_subjects: if block == 0 {
                vec!["logs.custom.region.example".into(), "logs.v1.b000.>".into()]
            } else { vec![format!("logs.v1.b{block:03}.>")] },
            ack_policy: consumer::AckPolicy::Explicit,
            ..Default::default()
        }).await.unwrap();
    }
    let spawn = |id: u16| {
        let mut cfg = WriterConfig::default_with_nats(&nats.url);
        cfg.replica_id = format!("writer-{id}");
        cfg.worker_count = 2;
        cfg.pin_cores = false;
        cfg.require_cutover_marker = false;
        cfg.enabled_datasets = vec![DatasetId::Logs];
        cfg.ordered_block_ids = if disjoint { (id * 64..id * 64 + 64).collect() } else { (0..total).collect() };
        cfg.initial_settings.default_flush_max_rows = 1;
        cfg.starrocks_fe_url = Some(sr.url.clone());
        launch(seeded_pool(cfg, DatasetId::Logs), stream.clone(), String::new())
    };
    let first = spawn(0);
    let deadline = Instant::now() + Duration::from_secs(20);
    while first.pool.health_state().totals().active_leases != (if disjoint { 64 } else { 4 }) {
        assert!(Instant::now() < deadline, "initial replica did not acquire all blocks");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let workers = [first, spawn(1)];
    let share = u64::from(total / 2);
    while !workers.iter().all(|worker| {
        let cores = worker.pool.health_state().worker_snapshots();
        cores.len() == 2 && cores.iter().all(|core| core.active_leases == share / 2)
    }) {
        assert!(Instant::now() < deadline, "leases did not rebalance");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    for block in 0..total {
        let subject = if block == 0 { "logs.custom.region.example".into() }
            else { format!("logs.v1.b{block:03}.example") };
        let export = bytes::Bytes::from_static(b"\x0a\x0b\x12\x09\x12\x07\x2a\x05\x0a\x03log");
        let mut headers = async_nats::HeaderMap::new();
        headers.insert("Content-Type", "application/x-protobuf");
        nats.js.publish_with_headers(subject, headers, export).await.unwrap().await.unwrap();
    }
    while workers.iter().map(|worker| worker.pool.health_state().totals().messages_acked).sum::<u64>()
        < u64::from(total) {
        assert!(Instant::now() < deadline, "each replica must consume its block");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    for worker in &workers {
        assert_eq!(worker.pool.health_state().totals().messages_acked, share);
        assert_eq!(worker.pool.health_state().totals().rows_stored, share);
    }
    if disjoint {
        let [remaining, lost] = workers;
        drop(lost);
        let report = remaining.pool.health_state().report();
        assert_eq!(report.consumer_lag.len(), 64);
        assert!(report.consumer_lag.contains_key("serviceradar-event-writer-logs-b063"));
        assert!(!report.consumer_lag.contains_key("serviceradar-event-writer-logs-b064"));
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn renews_during_initial_ordered_binding() {
    use crate::harness::{launch, seeded_pool};
    use futures::StreamExt;
    use serviceradar_telemetry_writer::worker::WriterConfig;

    let nats = start_nats().await;
    let sr = start_fake_starrocks(|_, _, _| FakeResponse::Success).await;
    let mut cfg = WriterConfig::default_with_nats(&nats.url);
    cfg.worker_count = 1;
    cfg.require_cutover_marker = false;
    cfg.enabled_datasets = vec![DatasetId::Logs];
    cfg.ordered_block_ids = (0..128).collect();
    cfg.lease_renew_interval = Duration::from_millis(50);
    cfg.starrocks_fe_url = Some(sr.url.clone());
    let key = format!("$KV.{}.block.000", cfg.lease_bucket);
    nats.js.create_key_value(async_nats::jetstream::kv::Config {
        bucket: cfg.lease_bucket.clone(), ..Default::default()
    }).await.unwrap();
    let stream = nats.js.create_stream(stream::Config {
        name: "events".into(), subjects: vec!["logs.>".into()], ..Default::default()
    }).await.unwrap();
    for block in 0..128 {
        stream.create_consumer(consumer::pull::Config {
            durable_name: Some(format!("serviceradar-event-writer-logs-b{block:03}")),
            filter_subjects: if block == 0 {
                vec!["logs.custom.region.example".into(), "logs.v1.b000.>".into()]
            } else { vec![format!("logs.v1.b{block:03}.>")] },
            ..Default::default()
        }).await.unwrap();
    }
    let mut requests = nats.client.subscribe(">").await.unwrap();
    nats.client.flush().await.unwrap();
    let worker = launch(seeded_pool(cfg, DatasetId::Logs), stream, String::new());
    tokio::time::timeout(Duration::from_secs(20), async {
        let mut writes = 0;
        let mut acquired_last = false;
        let mut first = false;
        let mut renewed = false;
        while let Some(request) = requests.next().await {
            let subject = request.subject.as_str();
            if subject == key {
                writes += 1;
            }
            if subject == key.replace("block.000", "block.127") {
                acquired_last = true;
                assert!(writes >= 2, "first block must renew during acquisition");
            }
            if subject == "$JS.API.CONSUMER.INFO.events.serviceradar-event-writer-logs-b000" {
                first = true;
            } else if first && subject == key {
                renewed = true;
            } else if subject == "$JS.API.CONSUMER.INFO.events.serviceradar-event-writer-logs-b127" {
                assert!(acquired_last && renewed);
                while !worker.pool.health_state().is_ready() {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                return;
            }
        }
        panic!("broker disconnected during binding");
    }).await.unwrap();
}

#[tokio::test]
async fn unobserved_delivery_keeps_ordered_handoff_closed() {
    let nats = start_nats().await;
    create_stream_and_durable(&nats.js, "GAP", "gap.>", "gap-reader", Duration::from_secs(30)).await;
    for i in 0..3 {
        publish_and_ack(&nats.js, "gap.example", format!("item-{i}")).await;
    }
    let bind = || jetstream_pull::BindOnlyConsumer::new(
        nats.js.clone(), "GAP", "gap-reader", PullConfig::default(),
    ).unwrap().into_session_with_retry(true);
    let mut old = bind().await.unwrap();
    old.pull(2, 1 << 20).await.unwrap();
    let first = old.next_message().await.unwrap().unwrap();
    let unseen = old.next_message().await.unwrap().unwrap();
    drop(unseen);
    let (_, returned) = old.shutdown_handoff(vec![first.handle]).await.unwrap();
    let mut replacement = bind().await.unwrap();
    replacement.resume_handoff(&returned);
    assert!(replacement.pull(2, 1 << 20).await.unwrap().is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn optical_metrics_delivery() {
    use serviceradar_telemetry_writer::worker::{WorkerPool, WriterConfig};
    let nats = start_nats().await;
    let sr = start_fake_starrocks(|_, _, _| FakeResponse::Success).await;
    let mut cfg = WriterConfig::default_with_nats(&nats.url);
    cfg.worker_count = 1;
    cfg.pin_cores = false;
    cfg.require_cutover_marker = false;
    cfg.ordered_block_ids = vec![0];
    cfg.enabled_datasets = vec![DatasetId::Metrics];
    cfg.starrocks_fe_url = Some(sr.url.clone());
    cfg.initial_settings.default_flush_max_rows = 1;
    let durable = "serviceradar-event-writer-metrics-b000";
    nats.js.create_key_value(async_nats::jetstream::kv::Config {
        bucket: jetstream_pull::DEFAULT_LEASE_BUCKET.into(),
        ..Default::default()
    }).await.unwrap();
    let stream = create_stream_and_durable(
        &nats.js, "metrics", "metrics.>", durable, Duration::from_secs(60),
    ).await;
    nats.js.create_stream(stream::Config {
        name: "STATE_V1".into(),
        subjects: vec!["state.v1.>".into()],
        ..Default::default()
    }).await.unwrap();
    // Exercise the writer's manifest watcher and lease acquisition on an empty broker.
    let bucket = cfg.snapshot_manifest_bucket.clone();
    let snapshots = nats.js.create_key_value(async_nats::jetstream::kv::Config {
        bucket: bucket.clone(),
        ..Default::default()
    }).await.unwrap();
    for name in snapshot_client::required_snapshots_for_dataset("metrics") {
        let key = format!("payload.{}", name.as_str());
        snapshots.put(&key, "{}".into()).await.unwrap();
        let manifest = snapshot_client::SnapshotManifest {
            name: name.as_str().into(),
            version: 1,
            sha256: snapshot_client::sha256_hex(b"{}"),
            published_at_ns: 1_800_000_000_000_000_000,
            storage: snapshot_client::SnapshotStorage::Kv { bucket: bucket.clone(), key },
        };
        let bytes = serde_json::to_vec(&manifest).unwrap();
        snapshots.put(name.manifest_key(), bytes.into()).await.unwrap();
    }
    let pool = std::sync::Arc::new(WorkerPool::new(cfg));
    let worker = crate::harness::launch(pool, stream, durable.into());
    let deadline = Instant::now() + Duration::from_secs(12);
    while !worker.pool.health_state().is_ready() {
        let health = worker.pool.health_state().worker_snapshots();
        assert!(Instant::now() < deadline, "writer unready: {health:?}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let samples = [
        ("metrics.optical.dom", "transceiver.rx_power_dbm", -8.25),
        ("metrics.hardware.sensors", "hardware.sensor.temperature", 31.5),
        ("metrics.hardware.resources", "hardware.resource.utilization_pct", 92.5),
    ];
    for (subject, name, value) in samples {
        publish_and_ack(&nats.js, subject, hardware_batch(subject, name, value)).await;
    }
    wait_until_drained(&nats.client, &worker.stream, durable, Duration::from_secs(10)).await;

    // The same stream carries writer self-metrics. Match the synthetic device's
    // Stream Load columns, including the interface used to retrieve RX history.
    let bodies = sr.stored_bodies.lock().unwrap();
    let rows: Vec<_> = bodies.iter()
        .flat_map(|body| body.split('\x1e'))
        .map(|row| row.split('\x1f').collect::<Vec<_>>())
        .filter(|cols| cols.get(6) == Some(&"sr:device-1"))
        .collect();
    assert_eq!(rows.len(), samples.len());
    for (_, name, value) in samples {
        let row = rows.iter().find(|cols| cols[4] == name).expect(name);
        assert_eq!(row[7].parse::<f64>().unwrap(), value);
        assert_eq!(row[9], "17");
    }
}

#[allow(dead_code)]
#[path = "../../fixtures/wire.rs"]
mod wire;

fn hardware_batch(subject: &str, name: &str, value: f64) -> Vec<u8> {
    use wire::*;
    let mut point = Vec::new();
    encode_f64_field(1, value, &mut point);
    encode_str_field(2, &value.to_string(), &mut point);
    encode_varint_field(4, 1_800_000_000_000_000_000, &mut point);
    encode_varint_field(7, 17, &mut point);
    let mut metric = Vec::new();
    encode_str_field(1, name, &mut metric);
    encode_str_field(2, "snmp", &mut metric);
    encode_bytes_field(31, &encode_string_map_entry("oid", &format!("{subject}:{name}")), &mut metric);
    encode_bytes_field(20, &point, &mut metric);
    let mut resource = Vec::new();
    encode_str_field(1, "agent-1", &mut resource);
    encode_str_field(3, "default", &mut resource);
    encode_str_field(9, "sr:device-1", &mut resource);
    let mut batch = Vec::new();
    encode_str_field(1, "serviceradar.metric.v1", &mut batch);
    encode_bytes_field(2, &resource, &mut batch);
    encode_bytes_field(20, &metric, &mut batch);
    batch
}
