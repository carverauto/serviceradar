// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Steady-state zero-allocation proof for `bmp-collector`'s production
//! pre-encoded submission path (`PublishDispatcher`) against a real `nats-server`.

#[path = "support/allocations.rs"]
mod allocations;

#[allow(dead_code)]
#[path = "../src/publisher/dispatch.rs"]
mod dispatch;

use std::{
    net::{SocketAddr, TcpListener},
    process::{Child, Command, Stdio},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, stream};
use bytes::Bytes;
use dispatch::PublishDispatcher;
use jetstream_push::{PublisherConfig, PushClient, PushClientOptions};
use tokio::time::{sleep, timeout};

struct TempDir(std::path::PathBuf);

impl TempDir {
    fn new() -> Result<Self> {
        let base = std::env::var_os("TEST_TMPDIR")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let dir = base.join(format!("bmp-zero-alloc-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir)?;
        Ok(Self(dir))
    }

    fn path(&self) -> &std::path::Path {
        &self.0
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
            .arg(dir.path())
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
                name: "ARANCINI_CAUSAL".into(),
                subjects: vec![
                    "arancini.updates.>".into(),
                    "arancini.peers.>".into(),
                    "arancini.routers.>".into(),
                ],
                duplicate_window: Duration::from_secs(60),
                ..Default::default()
            })
            .await?;
        Ok((broker, st))
    }
}

#[tokio::test]
async fn steady_state_bmp_push_worker_performs_zero_heap_allocations() -> Result<()> {
    let (_broker, mut st) = Broker::start().await?;
    let opts = PushClientOptions::from_publisher_configs(
        "bmp-zero-alloc",
        vec![PublisherConfig::plain(_broker.addr)],
    )?;
    let push = PushClient::connect(opts).await?;
    let dispatcher = PublishDispatcher::new(
        None,
        push,
        "ARANCINI_CAUSAL",
        None,
        Duration::from_secs(5),
        100_000,
        64 * 1024 * 1024,
    );
    let subject = "arancini.updates.v4_192_0_2_1.64512.1_1";

    let sanity = allocations::count();
    let _probe = std::hint::black_box(vec![1u8; 64]);
    assert!(allocations::count() > sanity);

    // Representative owned pre-encoded payloads prepared before measuring.
    let mut payloads: Vec<Bytes> = (0..72u8)
        .map(|i| Bytes::from(vec![0x5au8 ^ i; 512]))
        .collect();

    let mut msg_id = [0u8; 32];
    for payload in payloads.drain(..8) {
        dispatcher.next_msg_id(&mut msg_id);
        dispatcher
            .publish_bytes_once(subject, &msg_id, payload, || {}, || {})
            .await?;
    }

    let before = allocations::count();
    for payload in payloads.drain(..) {
        dispatcher.next_msg_id(&mut msg_id);
        dispatcher
            .publish_bytes_once(subject, &msg_id, payload, || {}, || {})
            .await?;
    }
    let after = allocations::count();
    assert_eq!(
        after, before,
        "steady-state bmp-collector PublishDispatcher allocated ({} -> {})",
        before, after
    );

    assert_eq!(st.info().await?.state.messages, 72);
    let stored = st.get_raw_message(72).await?;
    assert!(stored.headers.get("Nats-Msg-Id").is_some());
    Ok(())
}
