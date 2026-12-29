// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Steady-state zero-allocation proof and JetStream contract test for
//! `trapd`'s `LocalSet` `jetstream-push` transport against a real `nats-server`.

#[path = "support/allocations.rs"]
mod allocations;

#[allow(dead_code)]
#[path = "../src/publisher/push.rs"]
mod push;

use std::{
    net::{SocketAddr, TcpListener},
    process::{Child, Command, Stdio},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, stream};
use bytes::Bytes;
use futures::StreamExt;
use jetstream_push::PublisherConfig;
use push::PushClient;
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
    async fn start() -> Result<(
        Self,
        async_nats::Client,
        stream::Stream,
        async_nats::Subscriber,
    )> {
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
        let sub = client.subscribe("traps.snmp.v1.>").await?;
        client.flush().await?;
        let js = jetstream::new(client.clone());
        let st = js
            .create_stream(stream::Config {
                name: "SNMP_TRAPS".into(),
                subjects: vec!["traps.snmp.v1.>".into()],
                duplicate_window: Duration::from_secs(60),
                ..Default::default()
            })
            .await?;
        Ok((broker, client, st, sub))
    }
}

#[tokio::test]
async fn trapd_push_client_preserves_headers_dedup_and_zero_allocs_steady_state() -> Result<()> {
    let (_broker, client, mut st, mut sub) = Broker::start().await?;
    let push = PushClient::connect(vec![PublisherConfig::plain(_broker.addr)], None).await?;

    let extra_headers: [(&[u8], &[u8]); 1] = [(b"Sr-Log-Schema", b"otlp-normalized-v1")];
    let payload = Bytes::from_static(b"synthetic-zstd-otlp-trap-batch");
    let publish_timeout = Duration::from_secs(5);

    // 1. Verify Sr-Log-Schema, Nats-Msg-Id, and Nats-Msg-Id deduplication.
    let first_ack = push
        .publish(
            b"traps.snmp.v1.default.b000",
            b"SNMP_TRAPS",
            None,
            b"trapd-synthetic-0001",
            &extra_headers,
            payload.clone(),
            publish_timeout,
        )
        .await?;
    assert!(!first_ack.duplicate);

    let msg = timeout(Duration::from_secs(5), sub.next())
        .await?
        .context("expected trap message")?;
    let headers = msg.headers.as_ref().context("expected trap headers")?;
    assert_eq!(
        headers.get("Sr-Log-Schema").map(|v| v.as_str()),
        Some("otlp-normalized-v1")
    );
    assert_eq!(
        headers.get("Nats-Msg-Id").map(|v| v.as_str()),
        Some("trapd-synthetic-0001")
    );

    let dup_ack = push
        .publish(
            b"traps.snmp.v1.default.b000",
            b"SNMP_TRAPS",
            None,
            b"trapd-synthetic-0001",
            &extra_headers,
            payload.clone(),
            publish_timeout,
        )
        .await?;
    assert!(dup_ack.duplicate);

    // 2. Concurrent multi-block publishes succeed simultaneously.
    let (r0, r1, r2, r3) = tokio::join!(
        push.publish(
            b"traps.snmp.v1.default.b000",
            b"SNMP_TRAPS",
            None,
            b"trapd-concurrent-0",
            &extra_headers,
            payload.clone(),
            publish_timeout,
        ),
        push.publish(
            b"traps.snmp.v1.default.b001",
            b"SNMP_TRAPS",
            None,
            b"trapd-concurrent-1",
            &extra_headers,
            payload.clone(),
            publish_timeout,
        ),
        push.publish(
            b"traps.snmp.v1.default.b002",
            b"SNMP_TRAPS",
            None,
            b"trapd-concurrent-2",
            &extra_headers,
            payload.clone(),
            publish_timeout,
        ),
        push.publish(
            b"traps.snmp.v1.default.b003",
            b"SNMP_TRAPS",
            None,
            b"trapd-concurrent-3",
            &extra_headers,
            payload.clone(),
            publish_timeout,
        ),
    );
    r0?;
    r1?;
    r2?;
    r3?;
    assert_eq!(st.info().await?.state.messages, 5);

    // Drop the async_nats subscriber and client so background reader tasks do
    // not allocate while sampling the steady-state hot path.
    drop(sub);
    drop(st);
    drop(client);
    tokio::task::yield_now().await;

    // 3. Steady-state zero-alloc proof.
    for i in 0..32u32 {
        let mut id_buf = [0u8; 32];
        let msg_id = format_msg_id(&mut id_buf, i);
        push.publish(
            b"traps.snmp.v1.default.b007",
            b"SNMP_TRAPS",
            None,
            msg_id,
            &extra_headers,
            payload.clone(),
            publish_timeout,
        )
        .await?;
    }

    let before = allocations::count();
    for i in 32..96u32 {
        let mut id_buf = [0u8; 32];
        let msg_id = format_msg_id(&mut id_buf, i);
        push.publish(
            b"traps.snmp.v1.default.b007",
            b"SNMP_TRAPS",
            None,
            msg_id,
            &extra_headers,
            payload.clone(),
            publish_timeout,
        )
        .await?;
    }
    let after = allocations::count();

    assert_eq!(
        after - before,
        0,
        "steady-state trapd publish performed {} heap allocations across 64 iterations",
        after - before
    );

    Ok(())
}

fn format_msg_id(buf: &mut [u8; 32], seq: u32) -> &[u8] {
    use std::io::Write;
    let mut cur = std::io::Cursor::new(&mut buf[..]);
    let _ = write!(cur, "trapd-steady-{seq:04}");
    let len = cur.position() as usize;
    &buf[..len]
}
