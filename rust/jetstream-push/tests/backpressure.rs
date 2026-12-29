// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Backpressure, coalescing, `io_owner` handoff, and capacity guard tests.

#[path = "support/allocations.rs"]
mod allocations;
#[path = "support/broker.rs"]
mod broker;

use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    task::{Context, Poll, Wake, Waker},
    time::Duration,
};

use anyhow::Result;
use broker::Broker;
use jetstream_push::{
    INLINE_PAYLOAD_LIMIT, IngressIdGenerator, PublishError, PublishTicket, Publisher,
    PublisherConfig,
};
use tokio::time::timeout;

struct CountWaker(AtomicUsize);

impl Wake for CountWaker {
    fn wake(self: Arc<Self>) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }

    fn wake_by_ref(self: &Arc<Self>) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
}

fn spawn_slice_batch(
    publisher: &Publisher,
    count: usize,
    seed_base: u8,
    subject: &'static [u8],
    payload: [u8; 256],
) -> Vec<tokio::task::JoinHandle<Result<jetstream_push::ConfirmedAck, PublishError>>> {
    (0..count)
        .map(|i| {
            let p = publisher.clone();
            let mut local_gen = IngressIdGenerator::from_seed([seed_base | i as u8; 8]);
            tokio::task::spawn_local(async move {
                let mut buf = [0u8; 32];
                let id = local_gen.next_into(&mut buf);
                p.publish_slice(subject, b"metrics", None, id.as_bytes(), &payload)
                    .await
            })
        })
        .collect()
}

async fn claim_owner_once(publisher: &Publisher, ticket: PublishTicket) {
    std::future::poll_fn(|cx| {
        let _ = publisher.poll_ack(ticket, cx);
        Poll::Ready(())
    })
    .await;
}

#[tokio::test]
async fn local_set_coalescing_publish_slice_and_owner_handoff() -> Result<()> {
    let (broker, _js, mut st) = Broker::start_plain().await?;
    let publisher = Publisher::connect(PublisherConfig::plain(broker.addr)).await?;
    let mut id_gen =
        IngressIdGenerator::from_seed([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]);
    let mut id_buf = [0u8; 32];
    let payload = [0x42u8; 256];
    let oversize = [0u8; INLINE_PAYLOAD_LIMIT + 1];
    assert!(matches!(
        publisher.enqueue_slice(b"metrics.v1.s", b"metrics", None, b"big", &oversize),
        Err(PublishError::PayloadTooLarge)
    ));
    for _ in 0..8 {
        let id = id_gen.next_into(&mut id_buf);
        publisher
            .publish_slice(b"metrics.v1.s", b"metrics", None, id.as_bytes(), &payload)
            .await?;
    }
    let before = allocations::count();
    for _ in 0..32 {
        let id = id_gen.next_into(&mut id_buf);
        let ack = publisher
            .publish_slice(b"metrics.v1.s", b"metrics", None, id.as_bytes(), &payload)
            .await?;
        assert!(ack.sequence > 0);
    }
    assert_eq!(allocations::count(), before, "publish_slice allocated");

    let local = tokio::task::LocalSet::new();
    let total = 32usize;
    let base_seq = st.info().await?.state.messages;
    local
        .run_until(async {
            let handles = spawn_slice_batch(&publisher, total, 0x00, b"metrics.v1.c", payload);
            for h in handles {
                assert!(timeout(Duration::from_secs(5), h).await???.sequence > 0);
            }
            let t_cancel =
                publisher.enqueue_slice(b"metrics.v1.h", b"metrics", None, b"own-c", &payload)?;
            claim_owner_once(&publisher, t_cancel).await;
            let siblings = spawn_slice_batch(&publisher, total - 1, 0x80, b"metrics.v1.h", payload);
            tokio::task::yield_now().await;
            publisher.cancel(t_cancel);
            for h in siblings {
                assert!(timeout(Duration::from_secs(5), h).await???.sequence > 0);
            }
            let t_rel =
                publisher.enqueue_slice(b"metrics.v1.r", b"metrics", None, b"own-r", &payload)?;
            claim_owner_once(&publisher, t_rel).await;
            let rel_siblings =
                spawn_slice_batch(&publisher, total - 1, 0xc0, b"metrics.v1.r", payload);
            tokio::task::yield_now().await;
            publisher.release_owner(t_rel);
            for h in rel_siblings {
                assert!(timeout(Duration::from_secs(5), h).await???.sequence > 0);
            }
            publisher.cancel(t_rel);

            let mut small_cfg = PublisherConfig::plain(broker.addr);
            small_cfg.write_buf_capacity = 4096;
            let bp = Publisher::connect(small_cfg).await?;
            let big = [0x33u8; 3072];
            let needed = big.len() + bp.header_overhead_bound(b"metrics.v1.bp".len(), 7, 32);
            let mut bp_tasks = Vec::with_capacity(16);
            for i in 0..16u8 {
                let p = bp.clone();
                bp_tasks.push(tokio::task::spawn_local(async move {
                    let mut id = *b"bp-00000000000000000000000000000";
                    id[3] = b'a' + i;
                    let ticket = loop {
                        match p.enqueue_slice(b"metrics.v1.bp", b"metrics", None, &id, &big) {
                            Ok(t) => break t,
                            Err(PublishError::QueueFull) => p.wait_capacity(needed).await?,
                            Err(e) => return Err(e),
                        }
                    };
                    p.wait_ack(ticket).await
                }));
            }
            for h in bp_tasks {
                assert!(timeout(Duration::from_secs(5), h).await???.sequence > 0);
            }
            Ok::<_, anyhow::Error>(())
        })
        .await?;
    assert_eq!(publisher.in_flight(), 0);
    assert!(
        st.info().await?.state.messages >= base_seq + total as u64 + 2 * (total as u64 - 1) + 16
    );
    Ok(())
}

#[tokio::test]
async fn wait_capacity_guards_oversize_and_cancel_wakes_parked_io_owner() -> Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;
    use tokio::sync::oneshot;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let (release_tx, release_rx) = oneshot::channel::<()>();

    let server = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await?;
        sock.write_all(b"INFO {\"headers\":true,\"max_payload\":1048576}\r\n")
            .await?;
        let mut buf = [0u8; 4096];
        let mut acc = Vec::new();
        // Wait for CONNECT/SUB/PING.
        loop {
            let n = sock.read(&mut buf).await?;
            if n == 0 {
                return Ok::<_, anyhow::Error>(());
            }
            acc.extend_from_slice(&buf[..n]);
            if acc.windows(6).any(|w| w == b"PING\r\n") {
                sock.write_all(b"PONG\r\n").await?;
                break;
            }
        }
        // Read both HPUB frames and extract their reply subjects, holding ACKs until signaled.
        let mut replies = Vec::new();
        let mut hpub_acc = Vec::new();
        while replies.len() < 2 {
            let n = sock.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            hpub_acc.extend_from_slice(&buf[..n]);
            let mut cursor = 0;
            while let Some(pos) = hpub_acc[cursor..].windows(2).position(|w| w == b"\r\n") {
                let line = &hpub_acc[cursor..cursor + pos];
                if line.starts_with(b"HPUB ") {
                    let parts: Vec<&[u8]> = line.split(|&b| b == b' ').collect();
                    replies.push(parts[2].to_vec());
                }
                cursor += pos + 2;
            }
            hpub_acc.drain(..cursor);
        }
        let _ = release_rx.await;
        for (idx, reply) in replies.into_iter().enumerate() {
            let body = format!("{{\"stream\":\"metrics\",\"seq\":{}}}", idx + 1);
            let msg = format!(
                "MSG {} 1 {}\r\n{}\r\n",
                std::str::from_utf8(&reply)?,
                body.len(),
                body
            );
            sock.write_all(msg.as_bytes()).await?;
        }
        Ok(())
    });

    let mut cfg = PublisherConfig::plain(addr);
    cfg.write_buf_capacity = 1024;
    cfg.max_in_flight = 2;
    cfg.ack_timeout = Duration::from_secs(2);
    let publisher = Publisher::connect(cfg).await?;

    // Oversize wait_capacity and enqueue_slice return PayloadTooLarge instead of QueueFull.
    assert!(matches!(
        publisher.wait_capacity(1025).await,
        Err(PublishError::PayloadTooLarge)
    ));
    let exact_too_big = [0x11u8; 960];
    assert!(matches!(
        publisher.enqueue_slice(b"metrics.v1.big", b"metrics", None, b"m-1", &exact_too_big),
        Err(PublishError::PayloadTooLarge)
    ));
    assert_eq!(publisher.in_flight(), 0);

    // Fill all slots so wait_capacity parks while t1 is the parked io_owner.
    let small = [0x22u8; 16];
    let t1 = publisher.enqueue_slice(b"metrics.v1.w", b"metrics", None, b"w-1", &small)?;
    let t2 = publisher.enqueue_slice(b"metrics.v1.w", b"metrics", None, b"w-2", &small)?;
    let owner_hits = Arc::new(CountWaker(AtomicUsize::new(0)));
    let owner_waker = Waker::from(owner_hits.clone());
    let mut owner_cx = Context::from_waker(&owner_waker);
    assert!(publisher.poll_ack(t1, &mut owner_cx).is_pending());
    // Drive once more to exit coalesce yield, flush both HPUBs, and park owner_waker.
    assert!(publisher.poll_ack(t1, &mut owner_cx).is_pending());

    let sibling_hits = Arc::new(CountWaker(AtomicUsize::new(0)));
    let sibling_waker = Waker::from(sibling_hits.clone());
    let mut sibling_cx = Context::from_waker(&sibling_waker);
    assert!(publisher.poll_ack(t2, &mut sibling_cx).is_pending());

    let needed = small.len() + publisher.header_overhead_bound(b"metrics.v1.w".len(), 7, 3);
    let before_owner = owner_hits.0.load(Ordering::Relaxed);
    let before_sibling = sibling_hits.0.load(Ordering::Relaxed);
    {
        let cap_fut = publisher.wait_capacity(needed);
        tokio::pin!(cap_fut);
        let cap_waker_ctr = Arc::new(CountWaker(AtomicUsize::new(0)));
        let cap_waker = Waker::from(cap_waker_ctr);
        let mut cap_cx = Context::from_waker(&cap_waker);
        assert!(cap_fut.as_mut().poll(&mut cap_cx).is_pending());
        // Dropping cap_fut triggers CapacityWakeGuard -> wake_owner_or_pending.
    }
    assert_eq!(
        owner_hits.0.load(Ordering::Relaxed),
        before_owner + 1,
        "CapacityWakeGuard must specifically wake the parked io_owner"
    );
    assert_eq!(
        sibling_hits.0.load(Ordering::Relaxed),
        before_sibling,
        "CapacityWakeGuard must not wake a non-owner sibling when io_owner has a waker"
    );

    let _ = release_tx.send(());
    assert!(
        timeout(Duration::from_secs(2), publisher.wait_ack(t1))
            .await??
            .sequence
            > 0
    );
    assert!(
        timeout(Duration::from_secs(2), publisher.wait_ack(t2))
            .await??
            .sequence
            > 0
    );
    server.await??;
    assert_eq!(publisher.in_flight(), 0);
    Ok(())
}

#[tokio::test]
async fn handshake_rejects_starttls_injection_and_oversized_frames() -> Result<()> {
    use tokio::io::AsyncWriteExt;
    use tokio::net::TcpListener;

    // 1. Plaintext bytes coalesced after INFO before STARTTLS upgrade must be rejected.
    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let srv = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await?;
        let _ = sock
            .write_all(b"INFO {\"headers\":true,\"tls_required\":true}\r\n-ERR injected\r\n")
            .await;
        Ok::<_, anyhow::Error>(())
    });
    let mut cfg = PublisherConfig::plain(addr);
    cfg.tls = Some(jetstream_push::TlsConfig {
        ca_pem: Vec::new(),
        client_cert_pem: None,
        client_key_pem: None,
        tls_first: false,
        hybrid_key_exchange: false,
    });
    let err = match Publisher::connect(cfg).await {
        Ok(_) => anyhow::bail!("expected STARTTLS plaintext injection error"),
        Err(err) => err,
    };
    assert!(matches!(
        err,
        PublishError::Protocol("unexpected plaintext bytes before TLS upgrade")
    ));
    srv.await??;

    // 2. Oversized incomplete INFO frame must be bounded and rejected.
    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let srv = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await?;
        let junk = vec![b'A'; 16 * 1024];
        let _ = sock.write_all(b"INFO ").await;
        let _ = sock.write_all(&junk).await;
        Ok::<_, anyhow::Error>(())
    });
    let mut cfg = PublisherConfig::plain(addr);
    cfg.read_buf_capacity = 8192;
    let err = match Publisher::connect(cfg).await {
        Ok(_) => anyhow::bail!("expected oversized handshake response error"),
        Err(err) => err,
    };
    assert!(matches!(
        err,
        PublishError::Protocol("handshake response too large")
    ));
    srv.await??;
    Ok(())
}
