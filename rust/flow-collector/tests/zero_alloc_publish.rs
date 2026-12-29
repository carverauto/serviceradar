// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Steady-state zero-allocation proof and `FlowBatch` Content-Type header
//! contract test for `flow-collector`'s `LocalSet` `jetstream-push` worker.

#[path = "support/allocations.rs"]
mod allocations;

#[allow(dead_code)]
#[path = "../src/publisher_push.rs"]
mod push;

use std::{
    net::{SocketAddr, TcpListener},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::atomic::{AtomicU64, Ordering},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, stream};
use bytes::Bytes;
use jetstream_push::{IngressIdGenerator, PublisherConfig};
use push::PushClient;
use tokio::time::{sleep, timeout};

const FLOW_BATCH_CONTENT_TYPE: &[u8] = b"application/x-serviceradar-flow-batch-v1";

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

#[tokio::test]
async fn flow_batch_content_type_and_steady_state_zero_allocs() -> Result<()> {
    let (_broker, mut st) = Broker::start().await?;
    let push = PushClient::connect(vec![PublisherConfig::plain(_broker.addr)], None).await?;
    let mut id_gen =
        IngressIdGenerator::from_seed([0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48]);
    let mut id_buf = [0u8; 32];
    let subject = b"flows.raw.netflow";
    let payload = Bytes::from_static(&[0x0au8, 0x04, 0x01, 0x02, 0x03, 0x04]);
    let headers: [(&[u8], &[u8]); 1] = [(b"Content-Type", FLOW_BATCH_CONTENT_TYPE)];

    let sanity = allocations::count();
    let _probe = std::hint::black_box(vec![1u8; 64]);
    assert!(allocations::count() > sanity);

    for _ in 0..8 {
        let id = id_gen.next_into(&mut id_buf);
        push.publish(
            subject,
            b"flows",
            None,
            id.as_bytes(),
            &headers,
            payload.clone(),
            Duration::from_secs(5),
        )
        .await?;
    }

    let before = allocations::count();
    let mut last_seq = 0;
    for _ in 0..64 {
        let id = id_gen.next_into(&mut id_buf);
        let ack = push
            .publish(
                subject,
                b"flows",
                None,
                id.as_bytes(),
                &headers,
                payload.clone(),
                Duration::from_secs(5),
            )
            .await?;
        assert!(ack.sequence > 0);
        last_seq = ack.sequence;
    }
    let after = allocations::count();
    assert_eq!(
        after, before,
        "steady-state flow-collector PushClient + LocalSet worker allocated ({} -> {})",
        before, after
    );

    let stored = st.get_raw_message(last_seq).await?;
    assert_eq!(
        stored.headers.get("Content-Type").unwrap().as_str(),
        "application/x-serviceradar-flow-batch-v1"
    );
    assert_eq!(st.info().await?.state.messages, 8 + 64);
    Ok(())
}
