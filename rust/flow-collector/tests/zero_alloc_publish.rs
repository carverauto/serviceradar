// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Steady-state zero-allocation proof and `FlowBatch` Content-Type header
//! contract test exercising `flow-collector`'s concurrent `submit_and_drain_group`
//! submission path and reusable `PublishScratch` against a real `nats-server`.

#[path = "support/allocations.rs"]
mod allocations;

#[allow(dead_code)]
#[path = "../src/publisher_batch.rs"]
mod publisher_batch;

use std::{
    net::{SocketAddr, TcpListener},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::Arc,
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, stream};
use jetstream_push::{PublisherConfig, PushClient, PushClientOptions};
use publisher_batch::{
    FLOW_BATCH_CONTENT_TYPE, GroupEvent, PUBLISH_CONCURRENCY, PendingPublish, PublishScratch,
    submit_and_drain_group,
};
use tokio::time::{sleep, timeout};

static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Result<Self> {
        let base = std::env::var_os("TEST_TMPDIR")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let dir = base.join(format!(
            "flow-zero-alloc-{}-{}",
            std::process::id(),
            TEMP_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir)?;
        Ok(Self(dir))
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct Broker {
    child: Child,
    addr: SocketAddr,
    _dir: TempDir,
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Broker {
    async fn start() -> Result<(Self, stream::Stream)> {
        let dir = TempDir::new()?;
        let addr = TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let bin = std::env::var_os("NATS_SERVER_BIN").unwrap_or_else(|| "nats-server".into());
        let child = Command::new(bin)
            .args([
                "-js",
                "-a",
                "127.0.0.1",
                "-p",
                &addr.port().to_string(),
                "-sd",
            ])
            .arg(&dir.0)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .context("start disposable nats-server")?;
        let mut broker = Self {
            child,
            addr,
            _dir: dir,
        };
        let client = timeout(Duration::from_secs(5), async {
            loop {
                ensure!(
                    broker.child.try_wait()?.is_none(),
                    "nats-server exited during startup"
                );
                if let Ok(c) = async_nats::connect(addr.to_string()).await {
                    return Ok::<_, anyhow::Error>(c);
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await??;
        let js = jetstream::new(client);
        let st = js
            .create_stream(stream::Config {
                name: "flows".into(),
                subjects: vec!["flows.raw.>".into()],
                duplicate_window: Duration::from_secs(60),
                ..Default::default()
            })
            .await?;
        Ok((broker, st))
    }
}

fn make_pending_batch(subject: Arc<str>, seq: u64) -> PendingPublish {
    let mut buf = bytes::BytesMut::with_capacity(64);
    buf.extend_from_slice(&[0x0au8, 0x04, 0x01, 0x02, (seq >> 8) as u8, seq as u8]);
    PendingPublish {
        subject,
        payload: buf.freeze(),
        msg_id: format!("fcb-synthetic-{seq:016x}"),
        flow_count: 1,
        content_type: Some(FLOW_BATCH_CONTENT_TYPE),
        ingress_at: Instant::now(),
        first_attempt_at: None,
        ever_ambiguous: false,
    }
}

#[tokio::test]
async fn flow_batch_content_type_and_steady_state_zero_allocs() -> Result<()> {
    let (_broker, mut st) = Broker::start().await?;
    let opts = PushClientOptions::from_publisher_configs(
        "flow-zero-alloc",
        vec![PublisherConfig::plain(_broker.addr)],
    )?;
    let push = PushClient::connect(opts).await?;

    let sanity = allocations::count();
    let _probe = std::hint::black_box(vec![1u8; 64]);
    assert!(allocations::count() > sanity);

    let subject: Arc<str> = Arc::from("flows.raw.netflow");
    let mut warmup: Vec<PendingPublish> = (0..PUBLISH_CONCURRENCY as u64)
        .map(|i| make_pending_batch(Arc::clone(&subject), i))
        .collect();
    let mut measured: Vec<PendingPublish> = (PUBLISH_CONCURRENCY as u64
        ..(PUBLISH_CONCURRENCY as u64 * 3))
        .map(|i| make_pending_batch(Arc::clone(&subject), i))
        .collect();
    let mut scratch = PublishScratch::new();
    let ack_timeout = Duration::from_secs(5);
    let max_retry_age = Duration::from_secs(60);

    // Warm up socket, slot ring, reusable in-flight scratch, and broker stream.
    let mut warm_acked = 0usize;
    let mut warm_iter = warmup.drain(..).peekable();
    while warm_iter.peek().is_some() {
        submit_and_drain_group(
            &push,
            b"flows",
            None,
            ack_timeout,
            max_retry_age,
            &mut scratch,
            || true,
            || warm_iter.next(),
            |event| match event {
                GroupEvent::Ack(_, _) => warm_acked += 1,
                GroupEvent::Expired(_) => panic!("unexpected expired warmup item"),
                GroupEvent::NotReady(_) => panic!("unexpected not-ready warmup item"),
                GroupEvent::SubmitErr(_, err) => panic!("unexpected warmup submit error: {err}"),
                GroupEvent::AckErr(_, err, _) => panic!("unexpected warmup ack error: {err}"),
            },
        )
        .await;
    }
    assert_eq!(warm_acked, PUBLISH_CONCURRENCY);

    // Measure 2 full concurrent PUBLISH_CONCURRENCY groups (64 batches) through
    // the production submission path and reused in-flight storage.
    let mut measured_acked = 0usize;
    let mut measured_iter = measured.drain(..).peekable();
    let before = allocations::count();
    while measured_iter.peek().is_some() {
        submit_and_drain_group(
            &push,
            b"flows",
            None,
            ack_timeout,
            max_retry_age,
            &mut scratch,
            || true,
            || measured_iter.next(),
            |event| match event {
                GroupEvent::Ack(_, _) => measured_acked += 1,
                GroupEvent::Expired(_) => panic!("unexpected expired item"),
                GroupEvent::NotReady(_) => panic!("unexpected not-ready item"),
                GroupEvent::SubmitErr(_, err) => panic!("unexpected submit error: {err}"),
                GroupEvent::AckErr(_, err, _) => panic!("unexpected ack error: {err}"),
            },
        )
        .await;
    }
    let after = allocations::count();
    assert_eq!(measured_acked, PUBLISH_CONCURRENCY * 2);
    assert_eq!(
        after, before,
        "steady-state flow-collector submit_and_drain_group allocated ({} -> {})",
        before, after
    );

    let total = (PUBLISH_CONCURRENCY * 3) as u64;
    assert_eq!(st.info().await?.state.messages, total);
    let stored = st.get_raw_message(total).await?;
    assert_eq!(
        stored.headers.get("Content-Type").unwrap().as_str(),
        FLOW_BATCH_CONTENT_TYPE
    );
    assert!(stored.headers.get("Nats-Msg-Id").is_some());
    Ok(())
}
