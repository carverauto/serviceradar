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

//! Broker partial pull, exposure bucket lease contention, STATE_V1 refusal,
//! and SIGTERM handoff tests.

use std::collections::HashSet;
use std::time::{Duration, Instant};

use async_nats::jetstream::stream::{self, DiscardPolicy};
use async_nats::jetstream::{consumer, kv};
use jetstream_pull::{
    BlockLeaseClient, DEFAULT_LEASE_BUCKET, KvBlockLeaseClient, LeaseConfig, PullConfig, PullError,
    PullSettlementReason,
};
use prost::Message as _;
use serviceradar_telemetry_proto::{StateFamily, state_input_subject};
use serviceradar_telemetry_writer::arena::{ScratchArena, SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::coalescer::MessageBatchTracker;
use serviceradar_telemetry_writer::tables::{DatasetId, TableId};
use serviceradar_telemetry_writer::transforms::{
    MessageView, TransformContext, TransformOutcome, TransformOutputs, dispatch_dataset,
};
use snapshot_client::SnapshotRegistry;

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

// ---------------------------------------------------------------------------
// 5. 16 exposure buckets with real KvBlockLeaseClient contention (#7812/#7833)
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn exposure_16_buckets_independent_ack_and_kv_lease_contention() {
    let nats = start_nats().await;
    let stream = create_stream_and_durable(
        &nats.js,
        "W3_EXPOSURE",
        "w3_exposure.>",
        "writer-w3-exposure",
        Duration::from_secs(30),
    )
    .await;

    nats.js
        .create_key_value(kv::Config {
            bucket: DEFAULT_LEASE_BUCKET.to_owned(),
            ..Default::default()
        })
        .await
        .unwrap();

    let lease_a = KvBlockLeaseClient::bind(&nats.js, LeaseConfig::new("replica-a"))
        .await
        .unwrap();
    let lease_b = KvBlockLeaseClient::bind(&nats.js, LeaseConfig::new("replica-b"))
        .await
        .unwrap();

    // Replica B already holds bucket 7; replica A will contend on it.
    let stale_b_lease = lease_b.acquire(7).await.unwrap();

    for bucket in 0..16u16 {
        publish_and_ack(&nats.js, "w3_exposure.snap", format!("{bucket}")).await;
    }

    let cfg = PullConfig {
        max_messages: 16,
        expires: Duration::from_secs(3),
        idle_heartbeat: Duration::from_secs(1),
        immediate_retry: true, // exposure snapshots retry immediately (#7833)
        ..Default::default()
    };
    let mut session = bind_and_pull(
        &nats.js,
        "W3_EXPOSURE",
        "writer-w3-exposure",
        cfg.clone(),
        16,
    )
    .await;

    let mut committed_once = HashSet::new();
    let mut bucket7_contended = false;
    let mut batcher = session.create_ack_batcher();

    for _ in 0..16 {
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .unwrap();
        let bucket: u16 = String::from_utf8(msg.message.payload.to_vec())
            .unwrap()
            .parse()
            .unwrap();
        session.mark_settled(&msg.handle);

        match lease_a.acquire(bucket).await {
            Err(PullError::LeaseContended { block_id, holder }) => {
                assert_eq!(block_id, 7, "only bucket 7 should be contended");
                assert_eq!(holder.as_deref(), Some("replica-b"));
                bucket7_contended = true;
                let delay = batcher.queue_backoff_nak_for_attempt(msg.handle, &cfg);
                assert_eq!(
                    delay,
                    Duration::ZERO,
                    "exposure contention must retry immediately"
                );
            }
            Ok(lease) => {
                assert_ne!(
                    bucket, 7,
                    "bucket 7 must be contended while held by replica-b"
                );
                assert_eq!(lease.fencing_token, 1);
                assert!(
                    committed_once.insert(bucket),
                    "bucket {bucket} must NOT be loaded twice"
                );
                batcher.queue_ack(msg.handle);
            }
            Err(other) => panic!("unexpected lease error for bucket {bucket}: {other:?}"),
        }
    }
    assert!(
        bucket7_contended,
        "replica-a must hit real KV lease contention on bucket 7"
    );
    batcher.flush().await.unwrap();
    session.settle_active_pull(PullSettlementReason::Cancelled);

    // Replica B hands off bucket 7 -> replica A acquires with higher fencing token.
    lease_b.release_handoff(&stale_b_lease).await.unwrap();

    session.pull(16, 1024 * 1024).await.unwrap();
    let retry_msg = session
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("bucket 7 must be redelivered immediately");
    let retry_bucket: u16 = String::from_utf8(retry_msg.message.payload.to_vec())
        .unwrap()
        .parse()
        .unwrap();
    assert_eq!(retry_bucket, 7, "only bucket 7 should retry");

    let new_a_lease = lease_a.acquire(retry_bucket).await.unwrap();
    assert!(
        new_a_lease.fencing_token > stale_b_lease.fencing_token,
        "fencing token must strictly advance across handoff"
    );
    // Stale replica B renewal must be fenced.
    assert!(matches!(
        lease_b.renew(&stale_b_lease).await,
        Err(PullError::LeaseFenced { block_id: 7, .. })
    ));

    assert!(committed_once.insert(retry_bucket));
    assert_eq!(committed_once.len(), 16);
    session_ack(&mut session, retry_msg.handle).await;
    wait_until_drained(
        &nats.client,
        &stream,
        "writer-w3-exposure",
        Duration::from_secs(2),
    )
    .await;
}

// ---------------------------------------------------------------------------
// 6. Full STATE_V1 (DiscardNew, max_messages=1) blocks MessageBatchTracker ack
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn refused_state_v1_publish_leaves_source_unacked_until_space_frees() {
    let nats = start_nats().await;
    let src = create_stream_and_durable(
        &nats.js,
        "W3_SRC_STATE",
        "signals.analytics.predictions.>",
        "writer-w3-src-state",
        Duration::from_secs(10),
    )
    .await;
    let state_stream = nats
        .js
        .create_stream(stream::Config {
            name: "STATE_V1".to_string(),
            subjects: vec!["state.v1.>".to_string()],
            max_messages: 1,
            discard: DiscardPolicy::New,
            ..Default::default()
        })
        .await
        .unwrap();

    // Fill STATE_V1 to capacity (1/1).
    publish_and_ack(&nats.js, "state.v1.analytics_prediction.b000", "existing").await;
    publish_and_ack(
        &nats.js,
        "signals.analytics.predictions.cpu",
        br#"{"series_key":"v1:cpu:node-1","state":"anomaly_open","severity":"high"}"#.as_slice(),
    )
    .await;

    let cfg = PullConfig {
        max_messages: 4,
        expires: Duration::from_secs(3),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let mut session = bind_and_pull(&nats.js, "W3_SRC_STATE", "writer-w3-src-state", cfg, 4).await;
    let msg = session
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .unwrap();

    // Produce a real StateInput via telemetry-writer transform pipeline.
    let snapshots = SnapshotRegistry::new();
    let mut arena = ScratchArena::with_defaults();
    let mut sinks: Vec<TableRowSink> = TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksNdJson, 4096, 16))
        .collect();
    let mut outputs = TransformOutputs::default();
    let view = MessageView {
        subject: msg.message.subject.as_str(),
        payload: &msg.message.payload,
        nats_msg_id: None,
        stream: "W3_SRC_STATE",
        stream_seq: msg.handle.stream_sequence,
        ingest_identity: "core",
        ingest_agent_id: "",
        ingest_partition: "default",
        log_schema: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        received_at_us: 1_768_478_400_000_000,
    };
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: true,
        msg_idx: 1,
    };
    let outcome = dispatch_dataset(
        DatasetId::AnalyticsSignals,
        &view,
        &ctx,
        &mut arena,
        &mut sinks,
        &mut outputs,
    )
    .unwrap();
    assert_eq!(outcome, TransformOutcome::Stored);
    assert_eq!(outputs.state_inputs.len(), 1);
    let input = &outputs.state_inputs[0];
    let family = StateFamily::try_from(input.family).unwrap();
    let state_subject = state_input_subject(family, input.block as u8);
    let state_payload = input.encode_to_vec();

    // Gate acknowledgement with real MessageBatchTracker state-input tracking.
    let mut tracker = MessageBatchTracker::new();
    let msg_idx = tracker.register(msg.handle);
    tracker.add_state_acks(msg_idx, 1);
    tracker.seal(msg_idx);
    assert_eq!((tracker.pending_count(), tracker.ready_count()), (1, 0));

    // Attempt to publish derived StateInput; broker refuses due to DiscardNew.
    let err = nats
        .js
        .publish(state_subject.clone(), state_payload.clone().into())
        .await
        .unwrap()
        .await;
    assert!(err.is_err(), "STATE_V1 publish must be refused when full");

    // Source message must NOT become ack-ready and stays unacked (not -NAK'ed).
    assert!(tracker.pop_ack_ready().is_none());
    let mut cinfo = src
        .get_consumer::<consumer::pull::Config>("writer-w3-src-state")
        .await
        .unwrap();
    assert_eq!(cinfo.info().await.unwrap().num_ack_pending, 1);

    // Space frees -> retry publish succeeds -> mark state ack complete -> ack source.
    state_stream.purge().await.unwrap();
    publish_and_ack(&nats.js, &state_subject, state_payload).await;
    tracker.complete_state_ack(msg_idx);
    let ready_handle = tracker
        .pop_ack_ready()
        .expect("source message must become ack-ready only after STATE_V1 PubAck");

    session_ack(&mut session, ready_handle).await;
    wait_until_drained(
        &nats.client,
        &src,
        "writer-w3-src-state",
        Duration::from_secs(2),
    )
    .await;
}

// ---------------------------------------------------------------------------
// 7. Graceful SIGTERM handoff returns held messages via immediate -NAK
// ---------------------------------------------------------------------------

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
    let mut s1 = bind_and_pull(&nats.js, "W3_SIGTERM", "writer-w3-sigterm", cfg.clone(), 16).await;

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
    let report = s1.shutdown_handoff(held).await.unwrap();
    assert_eq!(report.naks_sent, 4);

    let mut s2 = bind_and_pull(&nats.js, "W3_SIGTERM", "writer-w3-sigterm", cfg, 16).await;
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
