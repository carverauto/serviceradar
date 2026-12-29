// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Steady-state zero-allocation proof and JetStream contract test for
//! `correlation_engine::emitter::Emitter` against a real `nats-server`.

#[path = "support/allocations.rs"]
mod allocations;

use std::{
    net::{SocketAddr, TcpListener},
    process::{Child, Command, Stdio},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, stream};
use bytes::Bytes;
use correlation_engine::{Classification, Verdict, emitter::Emitter};
use jetstream_push::{IngressIdGenerator, PublisherConfig};
use tokio::time::{sleep, timeout};

struct Broker {
    child: Child,
    addr: SocketAddr,
    _dir: tempfile::TempDir,
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Broker {
    async fn start() -> Result<(Self, stream::Stream)> {
        let dir = tempfile::tempdir()?;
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
                name: "ANALYTICS_PREDICTIONS".into(),
                subjects: vec!["signals.analytics.predictions.>".into()],
                duplicate_window: Duration::from_secs(60),
                ..Default::default()
            })
            .await?;
        Ok((broker, st))
    }
}

#[tokio::test]
async fn emitter_dedups_verdicts_and_performs_zero_steady_state_allocations() -> Result<()> {
    let (_broker, mut st) = Broker::start().await?;
    let emitter = Emitter::connect_configs(
        vec![PublisherConfig::plain(_broker.addr)],
        "ANALYTICS_PREDICTIONS",
        None,
        Duration::from_secs(5),
    )
    .await?;

    // Deterministic verdict emission deduplicates on Nats-Msg-Id.
    let verdict = Verdict::new(
        "sr:synthetic-01",
        Classification::RootCause,
        "synthetic upstream link down",
    );
    emitter.emit(std::slice::from_ref(&verdict)).await?;
    emitter.emit(std::slice::from_ref(&verdict)).await?;
    assert_eq!(st.info().await?.state.messages, 1);

    let stored = st.get_raw_message(1).await?;
    assert_eq!(
        stored.subject.as_str(),
        "signals.analytics.predictions.sr:synthetic-01"
    );
    assert_eq!(
        stored.headers.get("Nats-Msg-Id").unwrap().as_str(),
        "pred:sr:synthetic-01:root_cause"
    );

    // Entity IDs with spaces must be sanitized so Nats-Msg-Id stays valid.
    let spaced_verdict = Verdict::new(
        "sr:synthetic spaced 01",
        Classification::Affected,
        "synthetic spaced id",
    );
    emitter.emit(std::slice::from_ref(&spaced_verdict)).await?;
    assert_eq!(st.info().await?.state.messages, 2);

    // Steady-state zero-alloc check on the LocalSet submission + I/O loop.
    let sanity = allocations::count();
    let _probe = std::hint::black_box(vec![1u8; 64]);
    assert!(allocations::count() > sanity);

    let mut id_gen =
        IngressIdGenerator::from_seed([0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28]);
    let mut id_buf = [0u8; 32];
    let subject = b"signals.analytics.predictions.sr:synthetic-02";
    let payload = Bytes::from_static(br#"{"signal_type":"prediction","event_type":"healthy"}"#);

    for _ in 0..8 {
        let id = id_gen.next_into(&mut id_buf);
        emitter
            .emit_raw(subject, id.as_bytes(), payload.clone())
            .await?;
    }

    let before = allocations::count();
    for _ in 0..64 {
        let id = id_gen.next_into(&mut id_buf);
        emitter
            .emit_raw(subject, id.as_bytes(), payload.clone())
            .await?;
    }
    let after = allocations::count();
    assert_eq!(
        after, before,
        "steady-state correlation-engine Emitter allocated ({} -> {})",
        before, after
    );

    assert_eq!(st.info().await?.state.messages, 2 + 8 + 64);
    Ok(())
}
