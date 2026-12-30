//! Live JetStream `nats-server` end-to-end tests for `jetstream-pull`.
//!
//! Covers:
//! 1. Bind-only refuses to create missing streams/durables and binds once created.
//! 2. Partial pull (#7812): pull 64 when 3 exist, publish 5 more immediately,
//!    verify next 5 arrive without waiting for expiry/stale-pull timeout.
//! 3. Graceful shutdown hand-back (D11): immediate `-NAK` lets a second
//!    consumer receive held messages right away without waiting out `ack_wait`.
//! 4. Outage backoff `-NAK` (#7833): repeated transient failures never
//!    terminate a delivery.
//! 5. DLQ-proof-gated `+TERM`: stops redelivery only after a confirmed DLQ ack.
//! 6. KV fenced block leases (`telemetry_block_leases`): acquire, contention,
//!    renew, planned handoff, monotonic fencing token, stale-holder fencing.
//!
//! Gracefully skips when `NATS_SERVER_BIN` is unset (plain local `cargo test`).
//! Always runs in Bazel where `NATS_SERVER_BIN` points to the hermetic binary.

mod drain_race;
mod harness;
mod persistent_inbox;
mod size_limits;

use std::time::{Duration, Instant};

use async_nats::jetstream::consumer::{self, AckPolicy};
use async_nats::jetstream::kv;
use async_nats::jetstream::stream;
use harness::{create_stream_and_durable, start_nats};
use jetstream_pull::{
    BindOnlyConsumer, BlockLeaseClient, ConsumerState, DlqPubAckProof, KvBlockLeaseClient,
    LeaseConfig, PullConfig, PullError, PullSettlementReason,
};

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn bind_only_refuses_missing_and_binds_once_created() {
    let Some(nats) = start_nats().await else {
        return;
    };

    let cfg = PullConfig::default();
    let mut consumer =
        BindOnlyConsumer::new(nats.js.clone(), "EVENTS", "writer-events", cfg).unwrap();
    assert_eq!(consumer.state(), ConsumerState::Unbound);

    // Missing stream: returns Ok(false) and must NOT create it.
    assert!(!consumer.try_bind_once().await.unwrap());
    assert_eq!(consumer.state(), ConsumerState::Unbound);
    assert!(nats.js.get_stream("EVENTS").await.is_err());

    // Create stream without durable: returns Ok(false) and must NOT create durable.
    let s = nats
        .js
        .create_stream(stream::Config {
            name: "EVENTS".to_string(),
            subjects: vec!["events.>".to_string()],
            ..Default::default()
        })
        .await
        .unwrap();
    assert!(!consumer.try_bind_once().await.unwrap());
    assert_eq!(consumer.state(), ConsumerState::Unbound);
    assert!(s.consumer_info("writer-events").await.is_err());

    // Once durable exists, bind succeeds.
    s.create_consumer(consumer::pull::Config {
        durable_name: Some("writer-events".to_string()),
        ack_policy: AckPolicy::Explicit,
        max_deliver: -1,
        ..Default::default()
    })
    .await
    .unwrap();
    assert!(consumer.try_bind_once().await.unwrap());
    assert_eq!(consumer.state(), ConsumerState::Bound);
    assert!(consumer.consumer_info().is_some());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn partial_pull_delivers_subsequent_messages_without_stale_timeout() {
    let Some(nats) = start_nats().await else {
        return;
    };

    create_stream_and_durable(
        &nats.js,
        "PARTIAL",
        "partial.>",
        "writer-partial",
        Duration::from_secs(30),
    )
    .await;

    for i in 0..3u32 {
        nats.js
            .publish("partial.a", format!("m{i}").into())
            .await
            .unwrap()
            .await
            .unwrap();
    }

    let cfg = PullConfig {
        max_messages: 64,
        max_bytes: 1024 * 1024,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let binder = BindOnlyConsumer::new(nats.js.clone(), "PARTIAL", "writer-partial", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    // Pull 64 when only 3 exist.
    let eff = session.pull(64, 1024 * 1024).await.unwrap().unwrap();
    assert_eq!(eff.batch, 64);

    let mut received = Vec::new();
    let mut handles = Vec::new();
    for _ in 0..3 {
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("expected initial message");
        received.push(String::from_utf8(msg.message.payload.to_vec()).unwrap());
        handles.push(msg.handle);
    }
    assert_eq!(received, vec!["m0", "m1", "m2"]);

    // Publish 5 more immediately; they MUST arrive right away without waiting
    // for the 5 s pull expiry (#7812).
    let start = Instant::now();
    for i in 3..8u32 {
        nats.js
            .publish("partial.a", format!("m{i}").into())
            .await
            .unwrap()
            .await
            .unwrap();
    }
    for _ in 0..5 {
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("expected follow-up message without expiry wait");
        received.push(String::from_utf8(msg.message.payload.to_vec()).unwrap());
        handles.push(msg.handle);
    }
    let elapsed = start.elapsed();
    assert!(
        elapsed < Duration::from_millis(1500),
        "follow-up messages waited too long: {elapsed:?}"
    );
    assert_eq!(
        received,
        vec!["m0", "m1", "m2", "m3", "m4", "m5", "m6", "m7"]
    );

    // Explicitly settle the still-open partial pull and verify unconsumed
    // capacity is released immediately.
    let settlement = session
        .settle_active_pull(PullSettlementReason::Cancelled)
        .expect("partial pull should settle");
    assert_eq!(settlement.received_messages, 8);
    assert_eq!(settlement.released_messages, 56);
    assert_eq!(session.capacity().free_messages(), 56);

    let mut batcher = session.create_ack_batcher();
    for h in handles {
        session.mark_settled(&h);
        batcher.queue_ack(h);
    }
    batcher.flush().await.unwrap();
    assert_eq!(session.capacity().free_messages(), 64);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn graceful_shutdown_handoff_naks_held_messages_immediately() {
    let Some(nats) = start_nats().await else {
        return;
    };

    create_stream_and_durable(
        &nats.js,
        "HANDOFF",
        "handoff.>",
        "writer-handoff",
        Duration::from_secs(30),
    )
    .await;

    for i in 0..3u32 {
        nats.js
            .publish("handoff.a", format!("h{i}").into())
            .await
            .unwrap()
            .await
            .unwrap();
    }

    let cfg = PullConfig {
        max_messages: 16,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };

    let b1 =
        BindOnlyConsumer::new(nats.js.clone(), "HANDOFF", "writer-handoff", cfg.clone()).unwrap();
    let mut s1 = b1.into_session_with_retry(true).await.unwrap();
    s1.pull(16, 1024 * 1024).await.unwrap();

    let mut held = Vec::new();
    for _ in 0..3 {
        let msg = s1
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("expected message for consumer 1");
        held.push(msg.handle);
    }

    // Consumer 1 stops gracefully and hands back held messages immediately.
    let stop_start = Instant::now();
    let (report, returned) = s1.shutdown_handoff(held).await.unwrap();
    assert_eq!(report.naks_sent, 3);

    // Second consumer must receive all 3 messages well before ack_wait (30 s).
    let b2 = BindOnlyConsumer::new(nats.js.clone(), "HANDOFF", "writer-handoff", cfg).unwrap();
    let mut s2 = b2.into_session_with_retry(true).await.unwrap();
    s2.resume_handoff(&returned);
    s2.pull(16, 1024 * 1024).await.unwrap();

    let mut redelivered = Vec::new();
    for _ in 0..3 {
        let msg = s2
            .next_message_timeout(Duration::from_secs(3))
            .await
            .unwrap()
            .expect("consumer 2 should receive handed-back message right away");
        assert_eq!(msg.handle.delivered, 2);
        redelivered.push(String::from_utf8(msg.message.payload.to_vec()).unwrap());
        let mut acker = s2.create_ack_batcher();
        s2.mark_settled(&msg.handle);
        acker.queue_ack(msg.handle);
        acker.flush().await.unwrap();
    }
    redelivered.sort();
    assert_eq!(redelivered, vec!["h0", "h1", "h2"]);
    assert!(
        stop_start.elapsed() < Duration::from_secs(5),
        "handoff took too long: {:?}",
        stop_start.elapsed()
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn outage_backoff_nak_never_terminates_delivery() {
    let Some(nats) = start_nats().await else {
        return;
    };

    create_stream_and_durable(
        &nats.js,
        "OUTAGE",
        "outage.>",
        "writer-outage",
        Duration::from_secs(10),
    )
    .await;

    nats.js
        .publish("outage.a", "keep-me".into())
        .await
        .unwrap()
        .await
        .unwrap();

    let cfg = PullConfig {
        max_messages: 8,
        expires: Duration::from_secs(3),
        idle_heartbeat: Duration::from_secs(1),
        retry_backoff_schedule: vec![Duration::from_millis(40), Duration::from_millis(60)],
        ..Default::default()
    };

    let binder =
        BindOnlyConsumer::new(nats.js.clone(), "OUTAGE", "writer-outage", cfg.clone()).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    // Simulate 4 consecutive transient failures (past the 2-entry backoff ladder).
    for expected_delivery in 1..=4i64 {
        session.pull(8, 1024 * 1024).await.unwrap();
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("message must keep redelivering during outage");
        assert_eq!(msg.handle.delivered, expected_delivery);
        let mut batcher = session.create_ack_batcher();
        session.mark_settled(&msg.handle);
        let delay = batcher.queue_backoff_nak_for_attempt(msg.handle, &cfg);
        assert!(delay >= Duration::from_millis(40) && delay <= Duration::from_millis(60));
        batcher.flush().await.unwrap();
        session.settle_active_pull(PullSettlementReason::Cancelled);
    }

    // Store recovers: delivery 5 succeeds and is acked.
    session.pull(8, 1024 * 1024).await.unwrap();
    let msg = session
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("message must still be available after outage");
    assert_eq!(msg.handle.delivered, 5);
    assert_eq!(msg.message.payload.as_ref(), b"keep-me");
    let mut batcher = session.create_ack_batcher();
    session.mark_settled(&msg.handle);
    batcher.queue_ack(msg.handle);
    batcher.flush().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn dlq_proof_gated_term_stops_redelivery() {
    let Some(nats) = start_nats().await else {
        return;
    };

    let src = create_stream_and_durable(
        &nats.js,
        "SRC_DLQ",
        "src_dlq.>",
        "writer-src-dlq",
        Duration::from_secs(1),
    )
    .await;
    nats.js
        .create_stream(stream::Config {
            name: "TELEMETRY_DLQ_V1".to_string(),
            subjects: vec!["dlq.telemetry.>".to_string()],
            ..Default::default()
        })
        .await
        .unwrap();

    nats.js
        .publish("src_dlq.bad", "poison".into())
        .await
        .unwrap()
        .await
        .unwrap();

    let cfg = PullConfig {
        max_messages: 4,
        expires: Duration::from_secs(2),
        idle_heartbeat: Duration::from_millis(500),
        ..Default::default()
    };
    let binder = BindOnlyConsumer::new(nats.js.clone(), "SRC_DLQ", "writer-src-dlq", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();
    session.pull(4, 1024 * 1024).await.unwrap();
    let msg = session
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("expected poison message");

    // Copy to DLQ and obtain a real JetStream PublishAck proof.
    let pub_ack = nats
        .js
        .publish("dlq.telemetry.bad", msg.message.payload.clone())
        .await
        .unwrap()
        .await
        .unwrap();
    let proof = DlqPubAckProof::from_jetstream_ack(&pub_ack).unwrap();

    let mut batcher = session.create_ack_batcher();
    session.mark_settled(&msg.handle);
    batcher.term_after_dlq(msg.handle, proof).await.unwrap();
    nats.client.flush().await.unwrap();

    let mut cinfo = src
        .get_consumer::<consumer::pull::Config>("writer-src-dlq")
        .await
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let info = cinfo.info().await.unwrap();
        if info.num_ack_pending == 0 && info.num_pending == 0 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "terminated message still pending: ack_pending={} pending={}",
            info.num_ack_pending,
            info.num_pending
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn kv_block_lease_acquire_renew_handoff_and_fencing() {
    let Some(nats) = start_nats().await else {
        return;
    };

    nats.js
        .create_key_value(kv::Config {
            bucket: "telemetry_block_leases".to_string(),
            history: 1,
            ..Default::default()
        })
        .await
        .unwrap();

    let owner_a = KvBlockLeaseClient::bind(&nats.js, LeaseConfig::new("writer-a"))
        .await
        .unwrap();
    let owner_b = KvBlockLeaseClient::bind(&nats.js, LeaseConfig::new("writer-b"))
        .await
        .unwrap();

    let lease_a = owner_a.acquire(7).await.unwrap();
    assert_eq!(lease_a.block_id, 7);
    assert_eq!(lease_a.owner_id, "writer-a");

    // Contention while owner_a holds the lease.
    let err = owner_b.acquire(7).await.unwrap_err();
    assert!(
        matches!(err, PullError::LeaseContended { block_id: 7, holder: Some(ref h) } if h == "writer-a"),
        "unexpected error: {err:?}"
    );

    // Renewal advances revision while preserving fencing token.
    let renewed_a = owner_a.renew(&lease_a).await.unwrap();
    assert_eq!(renewed_a.fencing_token, lease_a.fencing_token);
    assert!(renewed_a.revision > lease_a.revision);

    // Planned handoff frees the block immediately for owner_b.
    owner_a.release_handoff(&renewed_a, Default::default()).await.unwrap();
    let lease_b = owner_b.acquire(7).await.unwrap();
    assert_eq!(lease_b.owner_id, "writer-b");
    assert!(
        lease_b.fencing_token > renewed_a.fencing_token,
        "fencing token must strictly increase on handoff"
    );

    // Stale owner_a renewal and release must be fenced out.
    let renew_err = owner_a.renew(&renewed_a).await.unwrap_err();
    assert!(matches!(
        renew_err,
        PullError::LeaseFenced { block_id: 7, .. }
    ));
    let release_err = owner_a.release_handoff(&renewed_a, Default::default()).await.unwrap_err();
    assert!(matches!(
        release_err,
        PullError::LeaseFenced { block_id: 7, .. }
    ));

    // Current record still belongs to owner_b.
    let current = owner_b.current(7).await.unwrap().expect("record present");
    assert_eq!(current.owner_id, "writer-b");
    assert_eq!(current.fencing_token, lease_b.fencing_token);
    assert!(!current.handoff_requested);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn expired_membership_is_removed_and_fences_survive_expiration() {
    let Some(nats) = start_nats().await else { return };
    let store = nats.js.create_key_value(kv::Config {
        bucket: "telemetry_block_leases".into(),
        max_age: Duration::from_secs(1),
        history: 1,
        ..Default::default()
    }).await.unwrap();
    let client = KvBlockLeaseClient::bind(&nats.js, LeaseConfig::new("writer")).await.unwrap();
    let first = client.acquire(1).await.unwrap();
    client.active_replicas("old", 1).await.unwrap();
    assert!(store.get("presence.old").await.unwrap().is_some());
    let deadline = Instant::now() + Duration::from_secs(8);
    while store.get("presence.old").await.unwrap().is_some() {
        assert!(Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(client.active_replicas("new", 2).await.unwrap(), vec![("new".to_owned(), 2)]);
    assert!(client.acquire(1).await.unwrap().fencing_token > first.fencing_token);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fresh_delivery_after_recovery_wait_clears_recovery_with_ack_pending() {
    let Some(nats) = start_nats().await else {
        return;
    };

    let stream = nats
        .js
        .create_stream(stream::Config {
            name: "FRESH_RECOVERY".to_string(),
            subjects: vec!["fresh_recovery.>".to_string()],
            ..Default::default()
        })
        .await
        .unwrap();
    stream
        .create_consumer(consumer::pull::Config {
            durable_name: Some("ordered-fresh".to_string()),
            ack_policy: AckPolicy::Explicit,
            ack_wait: Duration::from_secs(30),
            max_deliver: -1,
            backoff: vec![Duration::from_millis(100), Duration::from_secs(30)],
            ..Default::default()
        })
        .await
        .unwrap();

    for payload in ["backoff-item", "fresh-1", "fresh-2"] {
        nats.js
            .publish("fresh_recovery.a", payload.into())
            .await
            .unwrap()
            .await
            .unwrap();
    }

    let cfg = PullConfig {
        max_messages: 8,
        expires: Duration::from_secs(3),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let bind = || {
        BindOnlyConsumer::new(nats.js.clone(), "FRESH_RECOVERY", "ordered-fresh", cfg.clone())
            .unwrap()
            .into_session_with_retry(true)
    };

    // Put one message into a long NAK backoff while num_redelivered is still 0,
    // so a new ordered session waits only backoff.first() (100ms) even though
    // num_ack_pending remains 1.
    let mut s1 = bind().await.unwrap();
    s1.pull(1, 1024 * 1024).await.unwrap().unwrap();
    let held = s1
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(held.message.payload.as_ref(), b"backoff-item");
    let mut batcher = s1.create_ack_batcher();
    batcher.queue_backoff_nak(held.handle, Duration::from_secs(30));
    batcher.flush().await.unwrap();
    drop(s1);

    let mut s2 = bind().await.unwrap();
    assert!(s2.is_recovering());
    tokio::time::sleep(Duration::from_millis(150)).await;

    // First pull after recover_after elapses sees num_ack_pending == 1 and
    // receives fresh-1 (delivered == 1), clearing recovery mode.
    s2.pull(4, 1024 * 1024).await.unwrap().unwrap();
    let fresh_1 = s2
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("fresh-1 must arrive after recovery wait");
    assert_eq!(fresh_1.handle.delivered, 1);
    assert_eq!(fresh_1.message.payload.as_ref(), b"fresh-1");
    assert!(
        !s2.is_recovering(),
        "fresh delivery after recover_after must clear recovery mode even when another message stays ack_pending"
    );

    // Without acking fresh-1, pipelining must now proceed immediately.
    let next_pull = s2
        .pull(4, 1024 * 1024)
        .await
        .unwrap()
        .expect("recovery must no longer block pipelined pull while fresh-1 is in flight");
    assert_eq!(next_pull.batch, 4);
    let fresh_2 = s2
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("fresh-2 must arrive via pipelined pull");
    assert_eq!(fresh_2.message.payload.as_ref(), b"fresh-2");
}
