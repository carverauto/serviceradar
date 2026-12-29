// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Steady-state zero-allocation proof and JetStream contract test for
//! `correlation_engine::emitter::Emitter` against a real `nats-server`.

#[path = "support/allocations.rs"]
mod allocations;

use correlation_engine::{config, error, reasoner};

#[allow(dead_code)]
#[path = "../src/nats.rs"]
mod nats;

#[allow(dead_code)]
#[path = "../src/emitter.rs"]
mod emitter;

use std::{
    net::{SocketAddr, TcpListener},
    process::{Child, Command, Stdio},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, stream};
use bytes::Bytes;
use config::Config;
use emitter::{Emitter, build_envelope};
use reasoner::{Classification, Verdict};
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
                name: "analytics_predictions".into(),
                subjects: vec!["signals.analytics.predictions.>".into()],
                duplicate_window: Duration::from_secs(60),
                ..Default::default()
            })
            .await?;
        Ok((broker, st))
    }
}

fn test_config(addr: SocketAddr) -> Config {
    serde_json::from_value(serde_json::json!({
        "nats_url": format!("nats://{addr}"),
    }))
    .expect("default correlation-engine config")
}

#[tokio::test]
async fn emitter_dedups_verdicts_and_performs_zero_steady_state_allocations() -> Result<()> {
    let (_broker, mut st) = Broker::start().await?;
    let cfg = test_config(_broker.addr);
    assert_eq!(cfg.nats_stream, "analytics_predictions");
    let emitter = Emitter::connect(&cfg).await?;

    // 1. Repeated identical verdict deduplicates on Nats-Msg-Id.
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
    let stored_json: serde_json::Value = serde_json::from_slice(&stored.payload)?;
    assert_eq!(
        stored_json["event_identity"],
        "pred:sr:synthetic-01:root_cause"
    );
    let first_msg_id = stored
        .headers
        .get("Nats-Msg-Id")
        .context("expected Nats-Msg-Id header")?
        .as_str()
        .to_owned();
    assert!(first_msg_id.starts_with("pred-"));

    // 2. Two distinct same-class verdicts for the same entity (e.g., two saturated
    //    outgoing links) must both be stored with distinct wire message IDs.
    let sat_a = Verdict::new(
        "sr:synthetic-router-01",
        Classification::Affected,
        "link sr:synthetic-router-01 -> sr:peer-a projected saturation: 88%",
    )
    .raise_severity_to(88);
    let sat_b = Verdict::new(
        "sr:synthetic-router-01",
        Classification::Affected,
        "link sr:synthetic-router-01 -> sr:peer-b projected saturation: 94%",
    )
    .raise_severity_to(94);
    emitter.emit(&[sat_a, sat_b]).await?;
    assert_eq!(st.info().await?.state.messages, 3);
    let msg2 = st.get_raw_message(2).await?;
    let msg3 = st.get_raw_message(3).await?;
    assert_ne!(
        msg2.headers.get("Nats-Msg-Id").unwrap().as_str(),
        msg3.headers.get("Nats-Msg-Id").unwrap().as_str()
    );

    // 3. Entity IDs differing only in space vs underscore must not collide and
    //    must preserve their exact envelope event_identity.
    let spaced = Verdict::new(
        "sr:synthetic spaced 01",
        Classification::Affected,
        "synthetic spaced id",
    );
    let underscored = Verdict::new(
        "sr:synthetic_spaced_01",
        Classification::Affected,
        "synthetic spaced id",
    );
    emitter.emit(&[spaced, underscored]).await?;
    assert_eq!(st.info().await?.state.messages, 5);
    let msg4: serde_json::Value = serde_json::from_slice(&st.get_raw_message(4).await?.payload)?;
    let msg5: serde_json::Value = serde_json::from_slice(&st.get_raw_message(5).await?.payload)?;
    assert_eq!(
        msg4["event_identity"],
        "pred:sr:synthetic spaced 01:affected"
    );
    assert_eq!(
        msg5["event_identity"],
        "pred:sr:synthetic_spaced_01:affected"
    );

    // 4. Steady-state zero-alloc check over the real pre-encoded submission path
    //    with representative owned Bytes payloads and live SHA-256 wire IDs.
    let sanity = allocations::count();
    let _probe = std::hint::black_box(vec![1u8; 64]);
    assert!(allocations::count() > sanity);

    let prepared: Vec<(Verdict, String, Bytes)> = (0..72u32)
        .map(|i| {
            let v = Verdict::new(
                format!("sr:synthetic-node-{i:03}"),
                Classification::Healthy,
                format!("synthetic steady reason {i}"),
            );
            let env = build_envelope(&v);
            let payload = Bytes::from(serde_json::to_vec(&env).expect("encode envelope"));
            let subject = format!("signals.analytics.predictions.sr:synthetic-node-{i:03}");
            (v, subject, payload)
        })
        .collect();

    for (v, subject, payload) in &prepared[..8] {
        emitter
            .emit_encoded(v, subject.as_bytes(), payload.clone())
            .await?;
    }

    let before = allocations::count();
    for (v, subject, payload) in &prepared[8..] {
        emitter
            .emit_encoded(v, subject.as_bytes(), payload.clone())
            .await?;
    }
    let after = allocations::count();
    assert_eq!(
        after, before,
        "steady-state correlation-engine Emitter allocated ({} -> {})",
        before, after
    );

    assert_eq!(st.info().await?.state.messages, 5 + 72);
    Ok(())
}
