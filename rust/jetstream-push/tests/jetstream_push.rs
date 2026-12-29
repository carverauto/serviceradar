// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! End-to-end integration and zero-allocation proof against live nats-server.

#[path = "support/allocations.rs"]
mod allocations;
#[path = "support/broker.rs"]
mod broker;

use std::time::{Duration, Instant};

use anyhow::Result;
use broker::Broker;
use bytes::Bytes;
use jetstream_push::{IngressIdGenerator, PublishError, PublishTicket, Publisher, PublisherConfig};

#[tokio::test]
async fn publish_readback_dedup_and_error_contracts() -> Result<()> {
    let (_broker, _js, mut st) = Broker::start_plain().await?;
    let publisher = Publisher::connect(PublisherConfig::plain(_broker.addr)).await?;

    let payload = Bytes::from_static(b"synthetic-metric-batch-v1");
    let ack1 = publisher
        .publish(b"metrics.v1.a", b"metrics", None, b"msg-1", payload.clone())
        .await?;
    assert_eq!(ack1.sequence, 1);
    assert!(!ack1.duplicate);

    let stored = st.get_raw_message(1).await?;
    assert_eq!(stored.subject.as_str(), "metrics.v1.a");
    assert_eq!(stored.payload.as_ref(), b"synthetic-metric-batch-v1");
    assert_eq!(stored.headers.get("Nats-Msg-Id").unwrap().as_str(), "msg-1");

    // Duplicate Nats-Msg-Id returns duplicate=true with original sequence.
    let dup = publisher
        .publish(b"metrics.v1.a", b"metrics", None, b"msg-1", payload.clone())
        .await?;
    assert_eq!(dup.sequence, 1);
    assert!(dup.duplicate);

    // Expected-stream mismatch fails with broker error and leaves stream count unchanged.
    let mismatch = publisher
        .publish(
            b"metrics.v1.a",
            b"wrong-stream",
            None,
            b"msg-2",
            payload.clone(),
        )
        .await;
    assert!(matches!(
        mismatch,
        Err(PublishError::BrokerError {
            code: 400,
            err_code: 10060,
            ..
        })
    ));
    assert_eq!(st.info().await?.state.messages, 1);

    // Subject outside any stream/responder returns 503 NoResponders rapidly.
    let start = Instant::now();
    let no_resp = publisher
        .publish(b"no.responder.subject", b"metrics", None, b"msg-3", payload)
        .await;
    assert!(matches!(no_resp, Err(PublishError::NoResponders)));
    assert!(start.elapsed() < Duration::from_secs(2));
    assert_eq!(publisher.in_flight(), 0);
    Ok(())
}

#[tokio::test]
async fn zero_heap_allocations_on_steady_state_sequential_and_pipelined_publishes() -> Result<()> {
    let (broker, _js, mut st) = Broker::start_plain().await?;
    let publisher = Publisher::connect(PublisherConfig::plain(broker.addr)).await?;
    let mut id_gen =
        IngressIdGenerator::from_seed([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80]);
    let mut id_buf = [0u8; 32];
    let small_payload = Bytes::from_static(&[0x5au8; 3584]);
    let large_payload = Bytes::from_static(&[0xa5u8; 16 * 1024]);

    // Sanity check that the counting allocator observes heap allocations.
    let sanity_before = allocations::count();
    let _probe = std::hint::black_box(vec![1u8; 64]);
    assert!(allocations::count() > sanity_before);

    // Warm up socket, buffers, and nats-server consumer state.
    for _ in 0..8 {
        let id = id_gen.next_into(&mut id_buf);
        publisher
            .publish(
                b"metrics.v1.warm",
                b"metrics",
                None,
                id.as_bytes(),
                small_payload.clone(),
            )
            .await?;
    }

    // 64 sequential publishes with zero allocations.
    let seq_before = allocations::count();
    for _ in 0..64 {
        let id = id_gen.next_into(&mut id_buf);
        let ack = publisher
            .publish(
                b"metrics.v1.seq",
                b"metrics",
                None,
                id.as_bytes(),
                small_payload.clone(),
            )
            .await?;
        assert!(ack.sequence > 0);
    }
    let seq_after = allocations::count();
    assert_eq!(seq_after, seq_before, "sequential publish allocated");

    // 32 pipelined in-flight publishes coalesced through write_buf with zero allocations.
    let mut tickets = [PublishTicket {
        token: 0,
        generation: 0,
    }; 32];
    let pipe_before = allocations::count();
    for slot in &mut tickets {
        let id = id_gen.next_into(&mut id_buf);
        *slot = publisher.enqueue(
            b"metrics.v1.pipe",
            b"metrics",
            None,
            id.as_bytes(),
            small_payload.clone(),
        )?;
    }
    for &ticket in &tickets {
        let ack = publisher.wait_ack(ticket).await?;
        assert!(ack.sequence > 0);
    }
    let pipe_after = allocations::count();
    assert_eq!(pipe_after, pipe_before, "pipelined publish allocated");

    // Vectored large-payload path (> INLINE_PAYLOAD_LIMIT) also allocates zero bytes.
    let vec_before = allocations::count();
    for _ in 0..8 {
        let id = id_gen.next_into(&mut id_buf);
        let ack = publisher
            .publish(
                b"metrics.v1.big",
                b"metrics",
                None,
                id.as_bytes(),
                large_payload.clone(),
            )
            .await?;
        assert!(ack.sequence > 0);
    }
    let vec_after = allocations::count();
    assert_eq!(vec_after, vec_before, "vectored large publish allocated");

    assert_eq!(st.info().await?.state.messages, 8 + 64 + 32 + 8);
    assert_eq!(publisher.in_flight(), 0);
    Ok(())
}

#[tokio::test]
async fn cancelled_waiter_reclaims_slot_and_reconnect_advances_generation() -> Result<()> {
    let (broker, _js, mut st) = Broker::start_plain().await?;
    let mut cfg = PublisherConfig::plain(broker.addr);
    cfg.max_in_flight = 2;
    cfg.ack_timeout = Duration::from_millis(80);
    let publisher = Publisher::connect(cfg).await?;
    assert_eq!(publisher.capacity(), 2);
    let gen1 = publisher.generation();
    let payload = Bytes::from_static(b"slot-check");

    // Enqueue 2 tickets without polling, verify QueueFull on 3rd, then cancel both.
    let t1 = publisher.enqueue(b"metrics.v1.c", b"metrics", None, b"c-1", payload.clone())?;
    let t2 = publisher.enqueue(b"metrics.v1.c", b"metrics", None, b"c-2", payload.clone())?;
    assert!(matches!(
        publisher.enqueue(b"metrics.v1.c", b"metrics", None, b"c-3", payload.clone()),
        Err(PublishError::QueueFull)
    ));
    publisher.cancel(t1);
    publisher.cancel(t2);
    assert_eq!(publisher.in_flight(), 0);

    // Reconnect fails pending slots, increments generation, and rejects stale tickets.
    let stale = publisher.enqueue(b"metrics.v1.c", b"metrics", None, b"c-4", payload.clone())?;
    let gen2 = publisher.reconnect().await?;
    assert!(gen2 > gen1);
    assert!(matches!(
        publisher.wait_ack(stale).await,
        Err(PublishError::Disconnected)
    ));
    assert_eq!(publisher.in_flight(), 0);

    let ack = publisher
        .publish(b"metrics.v1.c", b"metrics", None, b"c-5", payload)
        .await?;
    assert!(ack.sequence >= 1);
    assert!(st.info().await?.state.messages >= 1);
    Ok(())
}

#[tokio::test]
async fn verified_mtls_rejects_wrong_name_or_ca_and_round_trips_hpub_when_valid() -> Result<()> {
    let (broker, tls, other_ca) = Broker::start_mtls().await?;

    let mut wrong_name = PublisherConfig::plain(broker.addr);
    wrong_name.server_name = Some("wrong.invalid".into());
    wrong_name.tls = Some(tls.clone());
    assert!(Publisher::connect(wrong_name).await.is_err());

    let mut wrong_ca = PublisherConfig::plain(broker.addr);
    wrong_ca.server_name = Some("localhost".into());
    let mut bad_tls = tls.clone();
    bad_tls.ca_pem = other_ca;
    wrong_ca.tls = Some(bad_tls);
    assert!(Publisher::connect(wrong_ca).await.is_err());

    let mut ok_cfg = PublisherConfig::plain(broker.addr);
    ok_cfg.server_name = Some("localhost".into());
    ok_cfg.tls = Some(tls);
    let publisher = Publisher::connect(ok_cfg).await?;

    let res = publisher
        .publish(
            b"metrics.v1.tls",
            b"metrics",
            None,
            b"tls-1",
            Bytes::from_static(b"mtls-payload"),
        )
        .await;
    // Stream doesn't exist on the bare mTLS broker, so 503 NoResponders proves
    // full verified mTLS + CONNECT + SUB + HPUB + HMSG round-trip succeeded.
    assert!(matches!(res, Err(PublishError::NoResponders)));
    Ok(())
}
