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
use broker::{Broker, mock_handshake, read_hpub_replies, send_ack};
use jetstream_push::{
    INLINE_PAYLOAD_LIMIT, IngressIdGenerator, PublishError, PublishTicket, Publisher,
    PublisherConfig,
};
use tokio::time::timeout;

struct CountWaker(AtomicUsize);

fn count_waker() -> (Arc<CountWaker>, Waker) {
    let ctr = Arc::new(CountWaker(AtomicUsize::new(0)));
    let waker = Waker::from(ctr.clone());
    (ctr, waker)
}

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
async fn clone_cancel_wakes_parked_wait_ack_for_non_owner_and_owner() -> Result<()> {
    use std::{cell::Cell, rc::Rc};
    use tokio::{net::TcpListener, sync::oneshot};

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let (flushed_tx, flushed_rx) = oneshot::channel::<()>();
    let (release_tx, release_rx) = oneshot::channel::<()>();
    let mut cfg = PublisherConfig::plain(listener.local_addr()?);
    cfg.ack_timeout = Duration::from_secs(10);
    let server = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await?;
        mock_handshake(&mut sock, 1_048_576).await?;
        let replies = read_hpub_replies(&mut sock, 3).await?;
        let _ = flushed_tx.send(());
        let _ = release_rx.await;
        send_ack(&mut sock, &replies[2], 3).await
    });

    let publisher = Publisher::connect(cfg).await?;
    let payload = [0x66u8; 16];
    let t1 = publisher.enqueue_slice(b"metrics.v1.x", b"metrics", None, b"x1", &payload)?;
    let t2 = publisher.enqueue_slice(b"metrics.v1.x", b"metrics", None, b"x2", &payload)?;
    let t3 = publisher.enqueue_slice(b"metrics.v1.x", b"metrics", None, b"x3", &payload)?;

    tokio::task::LocalSet::new()
        .run_until(async {
            let (p1, p2, p3) = (publisher.clone(), publisher.clone(), publisher.clone());
            let polled_t2 = Rc::new(Cell::new(false));
            let flag = polled_t2.clone();
            let h1 = tokio::task::spawn_local(async move { p1.wait_ack(t1).await });
            let h2 = tokio::task::spawn_local(async move {
                flag.set(true);
                p2.wait_ack(t2).await
            });
            let h3 = tokio::task::spawn_local(async move { p3.wait_ack(t3).await });

            timeout(Duration::from_secs(2), flushed_rx).await??;
            tokio::task::yield_now().await;
            assert!(polled_t2.get());

            publisher.clone().cancel(t2);
            assert!(matches!(
                timeout(Duration::from_millis(500), h2).await??,
                Err(PublishError::UnexpectedAck)
            ));
            publisher.clone().cancel(t1);
            assert!(matches!(
                timeout(Duration::from_millis(500), h1).await??,
                Err(PublishError::UnexpectedAck)
            ));

            let _ = release_tx.send(());
            assert_eq!(timeout(Duration::from_secs(2), h3).await???.sequence, 3);
            Ok::<_, anyhow::Error>(())
        })
        .await?;

    server.await??;
    assert_eq!(publisher.in_flight(), 0);
    Ok(())
}

#[tokio::test]
async fn wait_capacity_preserves_single_io_owner_and_wakes_concurrent_waiters() -> Result<()> {
    use tokio::net::TcpListener;
    use tokio::sync::oneshot;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let (release_tx, release_rx) = oneshot::channel::<()>();
    let (done_tx, done_rx) = oneshot::channel::<()>();

    let server = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await?;
        mock_handshake(&mut sock, 1_048_576).await?;
        let replies = read_hpub_replies(&mut sock, 2).await?;
        let _ = release_rx.await;
        for (idx, reply) in replies.into_iter().enumerate() {
            send_ack(&mut sock, &reply, (idx + 1) as u64).await?;
        }
        let _ = done_rx.await;
        Ok::<_, anyhow::Error>(())
    });

    let mut cfg = PublisherConfig::plain(addr);
    cfg.write_buf_capacity = 1024;
    cfg.max_in_flight = 2;
    cfg.ack_timeout = Duration::from_secs(2);
    let publisher = Publisher::connect(cfg).await?;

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

    let small = [0x22u8; 16];
    let t1 = publisher.enqueue_slice(b"metrics.v1.w", b"metrics", None, b"w-1", &small)?;
    let t2 = publisher.enqueue_slice(b"metrics.v1.w", b"metrics", None, b"w-2", &small)?;
    let (owner_hits, owner_waker) = count_waker();
    let mut owner_cx = Context::from_waker(&owner_waker);
    assert!(publisher.poll_ack(t1, &mut owner_cx).is_pending());
    assert!(publisher.poll_ack(t1, &mut owner_cx).is_pending());

    let (sibling_hits, sibling_waker) = count_waker();
    let mut sibling_cx = Context::from_waker(&sibling_waker);
    assert!(publisher.poll_ack(t2, &mut sibling_cx).is_pending());

    let needed = small.len() + publisher.header_overhead_bound(b"metrics.v1.w".len(), 7, 3);
    let cap_a = publisher.wait_capacity(needed);
    let cap_b = publisher.wait_capacity(needed);
    tokio::pin!(cap_a);
    tokio::pin!(cap_b);
    let (cap_a_hits, cap_a_waker) = count_waker();
    let (cap_b_hits, cap_b_waker) = count_waker();
    let mut cap_a_cx = Context::from_waker(&cap_a_waker);
    let mut cap_b_cx = Context::from_waker(&cap_b_waker);
    assert!(cap_a.as_mut().poll(&mut cap_a_cx).is_pending());
    assert!(cap_b.as_mut().poll(&mut cap_b_cx).is_pending());

    // Dropping a third waiter while t1 owns I/O must not disturb t1 or clobber A/B.
    let before_owner = owner_hits.0.load(Ordering::Relaxed);
    let before_sibling = sibling_hits.0.load(Ordering::Relaxed);
    {
        let cap_c = publisher.wait_capacity(needed);
        tokio::pin!(cap_c);
        let (_cap_c_hits, cap_c_waker) = count_waker();
        let mut cap_c_cx = Context::from_waker(&cap_c_waker);
        assert!(cap_c.as_mut().poll(&mut cap_c_cx).is_pending());
    }
    assert_eq!(owner_hits.0.load(Ordering::Relaxed), before_owner);
    assert_eq!(sibling_hits.0.load(Ordering::Relaxed), before_sibling);

    // Deliver ACKs while cap_a and cap_b remain parked; t1's socket waker must still fire.
    let _ = release_tx.send(());
    timeout(Duration::from_secs(2), async {
        while owner_hits.0.load(Ordering::Relaxed) == before_owner {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await?;
    let a1 = timeout(Duration::from_secs(2), publisher.wait_ack(t1)).await??;
    let a2 = timeout(Duration::from_secs(2), publisher.wait_ack(t2)).await??;
    assert!(a1.sequence > 0 && a2.sequence > 0);
    assert!(cap_a_hits.0.load(Ordering::Relaxed) >= 1 && cap_b_hits.0.load(Ordering::Relaxed) >= 1);
    assert!(matches!(
        (
            cap_a.as_mut().poll(&mut cap_a_cx),
            cap_b.as_mut().poll(&mut cap_b_cx)
        ),
        (Poll::Ready(Ok(())), Poll::Ready(Ok(())))
    ));
    let _ = done_tx.send(());
    server.await??;
    assert_eq!(publisher.in_flight(), 0);
    Ok(())
}

#[tokio::test]
async fn release_owner_clears_paused_waker_and_capacity_owner_hands_off_on_drop() -> Result<()> {
    use tokio::net::TcpListener;
    use tokio::sync::oneshot;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let (ack_b_tx, ack_b_rx) = oneshot::channel::<()>();
    let (ack_rest_tx, ack_rest_rx) = oneshot::channel::<()>();
    let (done_tx, done_rx) = oneshot::channel::<()>();

    let server = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await?;
        mock_handshake(&mut sock, 1_048_576).await?;
        let replies = read_hpub_replies(&mut sock, 3).await?;
        let _ = ack_b_rx.await;
        send_ack(&mut sock, &replies[1], 2).await?;
        let _ = ack_rest_rx.await;
        send_ack(&mut sock, &replies[2], 3).await?;
        send_ack(&mut sock, &replies[0], 1).await?;
        let _ = done_rx.await;
        Ok::<_, anyhow::Error>(())
    });

    let mut cfg = PublisherConfig::plain(addr);
    cfg.max_in_flight = 4;
    cfg.ack_timeout = Duration::from_secs(2);
    let publisher = Publisher::connect(cfg).await?;

    let payload = [0x55u8; 16];
    let ta = publisher.enqueue_slice(b"metrics.v1.r", b"metrics", None, b"ra", &payload)?;
    let tb = publisher.enqueue_slice(b"metrics.v1.r", b"metrics", None, b"rb", &payload)?;
    let tc = publisher.enqueue_slice(b"metrics.v1.r", b"metrics", None, b"rc", &payload)?;

    let (wa_hits, wa_waker) = count_waker();
    let (wb_hits, wb_waker) = count_waker();
    let (wc_hits, wc_waker) = count_waker();
    let mut cx_a = Context::from_waker(&wa_waker);
    let mut cx_b = Context::from_waker(&wb_waker);
    let mut cx_c = Context::from_waker(&wc_waker);

    assert!(publisher.poll_ack(ta, &mut cx_a).is_pending());
    assert!(publisher.poll_ack(ta, &mut cx_a).is_pending());
    assert!(publisher.poll_ack(tb, &mut cx_b).is_pending());
    assert!(publisher.poll_ack(tc, &mut cx_c).is_pending());

    // Pause A (the owner) and verify ownership hands off to B, clearing A's waker.
    let wa_before = wa_hits.0.load(Ordering::Relaxed);
    publisher.release_owner(ta);
    assert_eq!(wa_hits.0.load(Ordering::Relaxed), wa_before);
    assert_eq!(wb_hits.0.load(Ordering::Relaxed), 1);

    // B takes ownership, receives its ACK first, and must hand off to C (never paused A).
    assert!(publisher.poll_ack(tb, &mut cx_b).is_pending());
    let _ = ack_b_tx.send(());
    let ack_b = timeout(Duration::from_secs(2), publisher.wait_ack(tb)).await??;
    assert_eq!(ack_b.sequence, 2);
    assert_eq!(wa_hits.0.load(Ordering::Relaxed), wa_before);
    assert!(wc_hits.0.load(Ordering::Relaxed) >= 1);

    // Also verify non-owner release_owner clears waker before C takes ownership.
    let td = publisher.enqueue_slice(b"metrics.v1.r", b"metrics", None, b"rd", &payload)?;
    let (wd_hits, wd_waker) = count_waker();
    let mut cx_d = Context::from_waker(&wd_waker);
    assert!(publisher.poll_ack(tc, &mut cx_c).is_pending());
    assert!(publisher.poll_ack(td, &mut cx_d).is_pending());
    publisher.release_owner(td);
    let _ = ack_rest_tx.send(());
    let ack_c = timeout(Duration::from_secs(2), publisher.wait_ack(tc)).await??;
    assert_eq!(ack_c.sequence, 3);
    assert_eq!(wd_hits.0.load(Ordering::Relaxed), 0);

    // Paused A retained its pending slot and resolves immediately when resumed.
    let ack_a = timeout(Duration::from_secs(2), publisher.wait_ack(ta)).await??;
    assert_eq!(ack_a.sequence, 1);
    publisher.cancel(td);
    let _ = done_tx.send(());
    server.await??;

    // Verify capacity-owner drop hands off to another parked capacity waiter.
    let listener2 = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr2 = listener2.local_addr()?;
    let srv2 = tokio::spawn(async move {
        let (mut sock, _) = listener2.accept().await?;
        mock_handshake(&mut sock, 1_048_576).await?;
        let _ = read_hpub_replies(&mut sock, 2).await?;
        tokio::time::sleep(Duration::from_millis(500)).await;
        Ok::<_, anyhow::Error>(())
    });
    let mut cfg2 = PublisherConfig::plain(addr2);
    cfg2.max_in_flight = 2;
    let pub2 = Publisher::connect(cfg2).await?;
    let s1 = pub2.enqueue_slice(b"metrics.v1.c", b"metrics", None, b"c1", &payload)?;
    let s2 = pub2.enqueue_slice(b"metrics.v1.c", b"metrics", None, b"c2", &payload)?;
    let needed = payload.len() + pub2.header_overhead_bound(b"metrics.v1.c".len(), 7, 2);
    let (w2_hits, w2_waker) = count_waker();
    let mut w2_cx = Context::from_waker(&w2_waker);
    let cap2 = pub2.wait_capacity(needed);
    tokio::pin!(cap2);
    {
        let cap1 = pub2.wait_capacity(needed);
        tokio::pin!(cap1);
        let (_w1_hits, w1_waker) = count_waker();
        let mut w1_cx = Context::from_waker(&w1_waker);
        assert!(cap1.as_mut().poll(&mut w1_cx).is_pending());
        assert!(cap2.as_mut().poll(&mut w2_cx).is_pending());
    }
    assert_eq!(w2_hits.0.load(Ordering::Relaxed), 1);
    pub2.cancel(s1);
    pub2.cancel(s2);
    srv2.abort();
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
        client_config: None,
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

#[tokio::test]
async fn foreign_publisher_tickets_cannot_match_cancel_or_release_owner() -> Result<()> {
    use tokio::net::TcpListener;
    use tokio::sync::oneshot;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let (release_tx, release_rx) = oneshot::channel::<()>();

    let server = tokio::spawn(async move {
        let (mut sock_a, _) = listener.accept().await?;
        mock_handshake(&mut sock_a, 1_048_576).await?;
        let (mut sock_b, _) = listener.accept().await?;
        mock_handshake(&mut sock_b, 1_048_576).await?;

        let replies_b = read_hpub_replies(&mut sock_b, 2).await?;
        let _ = release_rx.await;
        send_ack(&mut sock_b, &replies_b[0], 99).await?;
        send_ack(&mut sock_b, &replies_b[1], 100).await?;
        Ok::<_, anyhow::Error>(())
    });

    let pub_a = Publisher::connect(PublisherConfig::plain(addr)).await?;
    let pub_b = Publisher::connect(PublisherConfig::plain(addr)).await?;

    let ticket_a = pub_a.enqueue_slice(b"metrics.v1.a", b"metrics", None, b"fa-1", b"a")?;
    let ticket_b = pub_b.enqueue_slice(b"metrics.v1.b", b"metrics", None, b"fb-1", b"b")?;
    assert_eq!(ticket_a.token, ticket_b.token);
    assert_eq!(ticket_a.generation, ticket_b.generation);
    assert_ne!(ticket_a, ticket_b);

    let (wb_hits, wb_waker) = count_waker();
    let mut cx_b = Context::from_waker(&wb_waker);
    assert!(pub_b.poll_ack(ticket_b, &mut cx_b).is_pending());
    assert!(pub_b.poll_ack(ticket_b, &mut cx_b).is_pending());

    let before_foreign = wb_hits.0.load(Ordering::Relaxed);
    let (_foreign_hits, foreign_waker) = count_waker();
    let mut cx_foreign = Context::from_waker(&foreign_waker);
    assert!(matches!(
        pub_b.poll_ack(ticket_a, &mut cx_foreign),
        Poll::Ready(Err(PublishError::UnexpectedAck))
    ));
    assert!(matches!(
        pub_b.wait_ack(ticket_a).await,
        Err(PublishError::UnexpectedAck)
    ));
    pub_b.release_owner(ticket_a);
    pub_b.cancel(ticket_a);
    assert_eq!(pub_b.in_flight(), 1);
    assert_eq!(wb_hits.0.load(Ordering::Relaxed), before_foreign);

    let ticket_b2 = pub_b.enqueue_slice(b"metrics.v1.b", b"metrics", None, b"fb-2", b"b2")?;
    assert_eq!(wb_hits.0.load(Ordering::Relaxed), before_foreign + 1);
    assert!(pub_b.poll_ack(ticket_b, &mut cx_b).is_pending());

    let _ = release_tx.send(());
    let ack_b = timeout(Duration::from_secs(2), pub_b.clone().wait_ack(ticket_b)).await??;
    assert_eq!(ack_b.sequence, 99);
    let ack_b2 = timeout(Duration::from_secs(2), pub_b.clone().wait_ack(ticket_b2)).await??;
    assert_eq!(ack_b2.sequence, 100);
    assert_eq!(pub_b.in_flight(), 0);
    pub_a.cancel(ticket_a);
    server.await??;
    Ok(())
}

#[tokio::test]
async fn concurrent_drive_idle_rejects_second_driver_without_clobbering_first() -> Result<()> {
    use tokio::net::TcpListener;
    use tokio::sync::oneshot;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let (close_tx, close_rx) = oneshot::channel::<()>();

    let server = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await?;
        mock_handshake(&mut sock, 1_048_576).await?;
        let _ = read_hpub_replies(&mut sock, 1).await?;
        let _ = close_rx.await;
        drop(sock);
        Ok::<_, anyhow::Error>(())
    });

    let publisher = Publisher::connect(PublisherConfig::plain(addr)).await?;
    let ticket = publisher.enqueue_slice(b"metrics.v1.i", b"metrics", None, b"i-1", b"idle")?;
    let (_wt_hits, wt_waker) = count_waker();
    let mut cx_t = Context::from_waker(&wt_waker);
    assert!(publisher.poll_ack(ticket, &mut cx_t).is_pending());
    assert!(publisher.poll_ack(ticket, &mut cx_t).is_pending());

    let p1 = publisher.clone();
    let p2 = publisher.clone();
    {
        let transient = p1.drive_idle();
        tokio::pin!(transient);
        let (_wt2_hits, wt2_waker) = count_waker();
        let mut cx_transient = Context::from_waker(&wt2_waker);
        assert!(transient.as_mut().poll(&mut cx_transient).is_pending());
    }

    let idle1 = p1.drive_idle();
    tokio::pin!(idle1);
    let (w1_hits, w1_waker) = count_waker();
    let mut cx1 = Context::from_waker(&w1_waker);
    assert!(idle1.as_mut().poll(&mut cx1).is_pending());

    {
        let idle2 = p2.drive_idle();
        tokio::pin!(idle2);
        let (_w2_hits, w2_waker) = count_waker();
        let mut cx2 = Context::from_waker(&w2_waker);
        assert!(matches!(
            idle2.as_mut().poll(&mut cx2),
            Poll::Ready(Err(PublishError::IdleDriverActive))
        ));
    }

    let before_w1 = w1_hits.0.load(Ordering::Relaxed);
    let _ = close_tx.send(());
    let res_ticket = timeout(Duration::from_secs(2), publisher.wait_ack(ticket)).await?;
    assert!(matches!(res_ticket, Err(PublishError::Disconnected)));
    assert!(w1_hits.0.load(Ordering::Relaxed) > before_w1);
    assert!(matches!(
        idle1.as_mut().poll(&mut cx1),
        Poll::Ready(Err(PublishError::Disconnected))
    ));
    server.await??;
    Ok(())
}

#[tokio::test]
async fn wait_capacity_returns_disconnected_when_generation_advances() -> Result<()> {
    use tokio::net::TcpListener;

    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    let addr = listener.local_addr()?;
    let srv = tokio::spawn(async move {
        let (mut sock0, _) = listener.accept().await?;
        mock_handshake(&mut sock0, 1_048_576).await?;
        let _ = read_hpub_replies(&mut sock0, 2).await?;
        let (mut sock1, _) = listener.accept().await?;
        mock_handshake(&mut sock1, 1_048_576).await?;
        tokio::time::sleep(Duration::from_millis(500)).await;
        Ok::<_, anyhow::Error>(())
    });

    let mut cfg = PublisherConfig::plain(addr);
    cfg.max_in_flight = 2;
    cfg.ack_timeout = Duration::from_secs(5);
    let publisher = Publisher::connect(cfg).await?;
    let payload = [0x44u8; 16];
    let _t1 = publisher.enqueue_slice(b"metrics.v1.g", b"metrics", None, b"g1", &payload)?;
    let _t2 = publisher.enqueue_slice(b"metrics.v1.g", b"metrics", None, b"g2", &payload)?;
    let needed = payload.len() + publisher.header_overhead_bound(b"metrics.v1.g".len(), 7, 2);

    let wait = publisher.wait_capacity(needed);
    tokio::pin!(wait);
    let (w_hits, w_waker) = count_waker();
    let mut w_cx = Context::from_waker(&w_waker);
    assert!(wait.as_mut().poll(&mut w_cx).is_pending());

    let new_gen = timeout(Duration::from_secs(2), publisher.reconnect()).await??;
    assert_eq!(new_gen, 2);
    assert!(publisher.is_connected());
    assert!(w_hits.0.load(Ordering::Relaxed) >= 1);
    assert!(matches!(
        wait.as_mut().poll(&mut w_cx),
        Poll::Ready(Err(PublishError::Disconnected))
    ));
    srv.abort();
    Ok(())
}
