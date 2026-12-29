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
    let mut tickets: [Option<PublishTicket>; 32] = [None; 32];
    let pipe_before = allocations::count();
    for slot in &mut tickets {
        let id = id_gen.next_into(&mut id_buf);
        *slot = Some(publisher.enqueue(
            b"metrics.v1.pipe",
            b"metrics",
            None,
            id.as_bytes(),
            small_payload.clone(),
        )?);
    }
    for ticket in tickets.into_iter().flatten() {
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

async fn spawn_mock_ack_server(
    broker_max_payload: usize,
    expected_hpubs: usize,
    fixed_ack: Option<&'static str>,
) -> Result<(std::net::SocketAddr, tokio::task::JoinHandle<Result<()>>)> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let handle = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await?;
        let info = format!("INFO {{\"headers\":true,\"max_payload\":{broker_max_payload}}}\r\n");
        sock.write_all(info.as_bytes()).await?;
        let (mut buf, mut acc) = ([0u8; 4096], Vec::new());
        loop {
            let n = sock.read(&mut buf).await?;
            if n == 0 {
                return Ok(());
            }
            acc.extend_from_slice(&buf[..n]);
            if acc.windows(6).any(|w| w == b"PING\r\n") {
                sock.write_all(b"PONG\r\n").await?;
                acc.clear();
                break;
            }
        }
        let mut seq = 0u64;
        while (seq as usize) < expected_hpubs {
            let n = sock.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            acc.extend_from_slice(&buf[..n]);
            let mut cursor = 0;
            while let Some(pos) = acc[cursor..].windows(2).position(|w| w == b"\r\n") {
                let line = &acc[cursor..cursor + pos];
                if line.starts_with(b"HPUB ") {
                    let parts: Vec<&[u8]> = line.split(|&b| b == b' ').collect();
                    let total: usize = std::str::from_utf8(parts[4])?.parse()?;
                    assert!(total <= broker_max_payload);
                    seq += 1;
                    let body = fixed_ack.map_or_else(
                        || format!("{{\"stream\":\"metrics\",\"seq\":{seq}}}"),
                        str::to_owned,
                    );
                    let msg = format!(
                        "MSG {} 1 {}\r\n{body}\r\n",
                        std::str::from_utf8(parts[2])?,
                        body.len()
                    );
                    sock.write_all(msg.as_bytes()).await?;
                }
                cursor += pos + 2;
            }
            acc.drain(..cursor);
        }
        Ok(())
    });
    Ok((addr, handle))
}

#[tokio::test]
async fn hpub_total_size_enforces_broker_max_payload_distinct_from_config_limit() -> Result<()> {
    // Independent NATS wire header length for msg_id="m1", stream="metrics":
    // "NATS/1.0\r\nNats-Msg-Id: m1\r\nNats-Expected-Stream: metrics\r\n\r\n" = 60 bytes.
    let hdr_bytes = b"NATS/1.0\r\nNats-Msg-Id: m1\r\nNats-Expected-Stream: metrics\r\n\r\n".len();
    assert_eq!(hdr_bytes, 60);

    let (addr, srv) = spawn_mock_ack_server(256, 2, None).await?;
    let mut cfg = PublisherConfig::plain(addr);
    cfg.max_payload_bytes = 256;
    let publisher = Publisher::connect(cfg).await?;
    assert_eq!(publisher.broker_max_payload(), Some(256));
    assert_eq!(
        publisher.max_payload_for(b"metrics".len(), b"m1".len()),
        256 - hdr_bytes
    );

    let over = vec![0x41u8; publisher.max_payload_for(b"metrics".len(), b"m1".len()) + 1];
    assert!(matches!(
        publisher.enqueue_slice(b"metrics.v1.a", b"metrics", None, b"m1", &over),
        Err(PublishError::PayloadTooLarge)
    ));
    assert!(matches!(
        publisher.enqueue(b"metrics.v1.a", b"metrics", None, b"m1", Bytes::from(over)),
        Err(PublishError::PayloadTooLarge)
    ));
    assert_eq!(publisher.in_flight(), 0);

    let exact = vec![0x42u8; 256 - hdr_bytes];
    let ack1 = publisher
        .publish_slice(b"metrics.v1.a", b"metrics", None, b"m1", &exact)
        .await?;
    assert_eq!(ack1.sequence, 1);
    let ack2 = publisher
        .publish(b"metrics.v1.a", b"metrics", None, b"m1", Bytes::from(exact))
        .await?;
    assert_eq!(ack2.sequence, 2);
    srv.await??;

    // Configured payload limit smaller than broker max_payload applies to payload bytes alone.
    let (addr2, srv2) = spawn_mock_ack_server(1024, 1, None).await?;
    let mut cfg2 = PublisherConfig::plain(addr2);
    cfg2.max_payload_bytes = 64;
    let pub2 = Publisher::connect(cfg2).await?;
    assert_eq!(pub2.broker_max_payload(), Some(1024));
    assert_eq!(pub2.max_payload_for(b"metrics".len(), b"m1".len()), 64);
    assert!(matches!(
        pub2.enqueue_slice(b"metrics.v1.a", b"metrics", None, b"m1", &[0u8; 65]),
        Err(PublishError::PayloadTooLarge)
    ));
    let ack = pub2
        .publish_slice(b"metrics.v1.a", b"metrics", None, b"m1", &[0x5au8; 64])
        .await?;
    assert_eq!(ack.sequence, 1);
    srv2.await??;
    Ok(())
}

#[tokio::test]
async fn zero_heap_allocations_on_escaped_pub_ack() -> Result<()> {
    let ack_json = r#"{"\u0073tream":"met\u0072ics","\u0073eq":7,"\u0064omain":"ed\u0067e"}"#;
    let (tx, rx) = tokio::sync::oneshot::channel();
    // Run the mock broker on its own thread so thread-local allocation counts measure only Publisher.
    let srv_thread = std::thread::spawn(move || -> Result<()> {
        tokio::runtime::Builder::new_current_thread()
            .enable_io()
            .build()?
            .block_on(async move {
                let (addr, srv) = spawn_mock_ack_server(1024 * 1024, 2, Some(ack_json)).await?;
                let _ = tx.send(addr);
                srv.await?
            })
    });
    let addr = rx.await?;
    let publisher = Publisher::connect(PublisherConfig::plain(addr)).await?;
    let payload = Bytes::from_static(b"esc-check");
    assert_eq!(
        publisher
            .publish(
                b"metrics.v1.esc",
                b"metrics",
                Some(b"edge"),
                b"e1",
                payload.clone()
            )
            .await?
            .sequence,
        7
    );
    let before = allocations::count();
    let ack = publisher
        .publish(b"metrics.v1.esc", b"metrics", Some(b"edge"), b"e2", payload)
        .await?;
    let after = allocations::count();
    assert_eq!(after, before, "escaped PubAck allocated");
    assert_eq!(ack.sequence, 7);
    srv_thread.join().expect("mock server thread panicked")?;
    Ok(())
}

#[tokio::test]
async fn drive_idle_answers_broker_pings_with_zero_allocations_and_detects_disconnect() -> Result<()>
{
    use std::io::{Read, Write};
    use std::net::TcpListener;

    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    let addr = listener.local_addr()?;

    let server = std::thread::spawn(move || -> Result<()> {
        let (mut sock, _) = listener.accept()?;
        sock.set_read_timeout(Some(Duration::from_secs(2)))?;
        sock.write_all(b"INFO {\"headers\":true,\"max_payload\":1048576}\r\n")?;
        let mut buf = [0u8; 1024];
        let mut acc = Vec::new();
        loop {
            let n = sock.read(&mut buf)?;
            if n == 0 {
                anyhow::bail!("unexpected EOF during handshake");
            }
            acc.extend_from_slice(&buf[..n]);
            if acc.windows(6).any(|w| w == b"PING\r\n") {
                sock.write_all(b"PONG\r\n")?;
                acc.clear();
                break;
            }
        }

        for _ in 0..5 {
            sock.write_all(b"PING\r\n")?;
            loop {
                let n = sock.read(&mut buf)?;
                if n == 0 {
                    anyhow::bail!("client closed before answering PING");
                }
                acc.extend_from_slice(&buf[..n]);
                if let Some(pos) = acc.windows(6).position(|w| w == b"PONG\r\n") {
                    acc.drain(..pos + 6);
                    break;
                }
            }
        }
        drop(sock);
        Ok(())
    });

    let publisher = Publisher::connect(PublisherConfig::plain(addr)).await?;
    assert_eq!(publisher.in_flight(), 0);

    let before = allocations::count();
    let res = tokio::time::timeout(Duration::from_secs(2), publisher.drive_idle()).await?;
    let after = allocations::count();
    assert_eq!(after, before, "drive_idle allocated during idle PING/PONG");
    assert!(matches!(res, Err(PublishError::Disconnected)));
    server.join().expect("mock server thread panicked")?;
    Ok(())
}

#[tokio::test]
async fn publish_with_headers_round_trips_multi_headers_with_zero_allocs() -> Result<()> {
    use futures::StreamExt;

    let (broker, _js, st) = Broker::start_plain().await?;
    let sub_client = async_nats::connect(broker.addr.to_string()).await?;
    let mut sub = sub_client.subscribe("metrics.v1.hdr").await?;
    sub_client.flush().await?;

    let publisher = Publisher::connect(PublisherConfig::plain(broker.addr)).await?;
    let mut id_gen =
        IngressIdGenerator::from_seed([0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38]);
    let mut id_buf = [0u8; 32];
    let headers: [(&[u8], &[u8]); 5] = [
        (b"Content-Type", b"application/x-protobuf"),
        (b"Sr-Otlp-Signal", b"logs"),
        (b"Sr-Ingest-Identity", b"tenant-synthetic"),
        (b"Sr-Device-Id", b"sr:synthetic-01"),
        (b"Sr-Device-Id", b"sr:synthetic-02"),
    ];
    let small_slice = [0x6au8; 512];
    let large_payload = Bytes::from_static(&[0x7bu8; 16 * 1024]);

    // Invalid header injection fails before taking a slot.
    assert!(matches!(
        publisher
            .publish_slice_with_headers(
                b"metrics.v1.hdr",
                b"metrics",
                None,
                b"hdr-bad",
                &[(b"X-Bad", b"v\r\nEvil: 1")],
                &small_slice,
            )
            .await,
        Err(PublishError::InvalidInput("extra_headers"))
    ));
    assert_eq!(publisher.in_flight(), 0);
    assert!(
        publisher.max_payload_for_with_headers(b"metrics".len(), b"m".len(), &headers)
            < publisher.max_payload_for(b"metrics".len(), b"m".len())
    );

    // 1. Verify stored + wire multi-value header roundtrip, then drop `sub_client`
    //    so its background async-nats reader task does not share the current_thread
    //    allocator counter during the zero-alloc phase.
    let id = id_gen.next_into(&mut id_buf);
    let ack = publisher
        .publish_slice_with_headers(
            b"metrics.v1.hdr",
            b"metrics",
            None,
            id.as_bytes(),
            &headers,
            &small_slice,
        )
        .await?;
    let stored_small = st.get_raw_message(ack.sequence).await?;
    assert_eq!(
        stored_small.headers.get("Content-Type").unwrap().as_str(),
        "application/x-protobuf"
    );
    assert_eq!(
        stored_small.headers.get("Sr-Otlp-Signal").unwrap().as_str(),
        "logs"
    );
    assert_eq!(
        stored_small
            .headers
            .get("Sr-Ingest-Identity")
            .unwrap()
            .as_str(),
        "tenant-synthetic"
    );
    let wire_msg = sub.next().await.unwrap();
    let wire_headers = wire_msg.headers.unwrap();
    let device_ids: Vec<&str> = wire_headers
        .get_all("Sr-Device-Id")
        .map(|v| v.as_str())
        .collect();
    assert_eq!(device_ids, vec!["sr:synthetic-01", "sr:synthetic-02"]);
    sub.unsubscribe().await?;
    drop(sub);
    drop(sub_client);

    // 2. Warm up and assert steady-state zero allocations for inline + vectored headers.
    for _ in 0..8 {
        let id = id_gen.next_into(&mut id_buf);
        publisher
            .publish_slice_with_headers(
                b"metrics.v1.hdr",
                b"metrics",
                None,
                id.as_bytes(),
                &headers,
                &small_slice,
            )
            .await?;
    }

    let before_slice = allocations::count();
    for _ in 0..32 {
        let id = id_gen.next_into(&mut id_buf);
        let ack = publisher
            .publish_slice_with_headers(
                b"metrics.v1.hdr",
                b"metrics",
                None,
                id.as_bytes(),
                &headers,
                &small_slice,
            )
            .await?;
        assert!(ack.sequence > 0);
    }
    assert_eq!(
        allocations::count(),
        before_slice,
        "publish_slice_with_headers allocated"
    );

    let before_big = allocations::count();
    for _ in 0..8 {
        let id = id_gen.next_into(&mut id_buf);
        let ack = publisher
            .publish_with_headers(
                b"metrics.v1.hdr",
                b"metrics",
                None,
                id.as_bytes(),
                &headers,
                large_payload.clone(),
            )
            .await?;
        assert!(ack.sequence > 0);
    }
    assert_eq!(
        allocations::count(),
        before_big,
        "publish_with_headers vectored allocated"
    );
    Ok(())
}

#[tokio::test]
async fn zero_seq_ack_fails_publish_with_unexpected_ack() -> Result<()> {
    let (addr, srv) =
        spawn_mock_ack_server(1 << 20, 1, Some(r#"{"stream":"metrics","seq":0}"#)).await?;
    let p = Publisher::connect(PublisherConfig::plain(addr)).await?;
    let res = p
        .publish(b"m.v1", b"metrics", None, b"z1", Bytes::from_static(b"x"))
        .await;
    assert!(matches!(res, Err(PublishError::UnexpectedAck)));
    assert_eq!(p.in_flight(), 0);
    srv.await??;
    Ok(())
}

#[tokio::test]
async fn cancel_churn_enqueue_slice_backpressure_allocates_zero() -> Result<()> {
    let (addr, _srv) = spawn_mock_ack_server(1 << 20, 1, None).await?;
    let mut cfg = PublisherConfig::plain(addr);
    cfg.max_in_flight = 2;
    let p = Publisher::connect(cfg).await?;
    let big = Bytes::from_static(&[0xa5u8; jetstream_push::INLINE_PAYLOAD_LIMIT + 1]);
    let before = allocations::count();
    loop {
        match p.enqueue(b"m.v1", b"metrics", None, b"q1", big.clone()) {
            Ok(t) => p.cancel(t),
            Err(PublishError::QueueFull) => break,
            Err(e) => return Err(e.into()),
        }
        if let Ok(t) = p.enqueue_slice(b"m.v1", b"metrics", None, b"q2", b"x") {
            p.cancel(t);
        }
    }
    let slice_err = p.enqueue_slice(b"m.v1", b"metrics", None, b"q3", b"x");
    assert!(matches!(slice_err, Err(PublishError::QueueFull)));
    assert_eq!((allocations::count(), p.in_flight()), (before, 0));
    Ok(())
}
