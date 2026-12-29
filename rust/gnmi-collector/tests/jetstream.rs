// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

#[path = "support/allocations.rs"]
mod allocations;
#[path = "support/peer.rs"]
mod peer;

use std::{
    net::TcpListener,
    process::{Child, Command, Stdio},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, stream};
use prost::Message;
use serviceradar_gnmi_collector::{Event, Subscription, batch::Route};
use serviceradar_metric_proto::MetricBatch;
use tokio::time::{sleep, timeout};

// Both ends of the TLS stream use the AWS-LC provider, including builds
// that unify Tonic's tls-ring and tls-aws-lc features.
fn install_aws_lc() {
    static INIT: std::sync::Once = std::sync::Once::new();
    INIT.call_once(|| {
        rustls::crypto::aws_lc_rs::default_provider()
            .install_default()
            .expect("another TLS provider was installed before AWS-LC");
    });
}

struct Broker {
    child: Child,
    _dir: tempfile::TempDir,
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Broker {
    async fn start() -> Result<(Self, jetstream::Context, stream::Stream)> {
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
            .stderr(Stdio::null())
            .spawn()
            .context("start disposable nats-server")?;
        let mut broker = Self { child, _dir: dir };
        let client = timeout(Duration::from_secs(5), async {
            loop {
                ensure!(
                    broker.child.try_wait()?.is_none(),
                    "nats-server exited during startup"
                );
                if let Ok(client) = async_nats::connect(addr.to_string()).await {
                    return Ok::<_, anyhow::Error>(client);
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await??;
        let js = jetstream::new(client);
        let stream = js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into()],
                ..Default::default()
            })
            .await?;
        Ok((broker, js, stream))
    }
}

async fn open(peer: &peer::Peer, name: &str) -> Result<Subscription> {
    let mut roots = rustls::RootCertStore::empty();
    roots.add(peer.ca.clone().into())?;
    Subscription::open(
        peer.addr,
        name,
        roots,
        Duration::from_secs(1),
        Route::new("rack.a", "reader+1", "device/7").map_err(anyhow::Error::msg)?,
    )
    .await
}

async fn assert_stored(
    stream: &stream::Stream,
    sequence: u64,
    sample_index: u64,
) -> Result<()> {
    let message = stream.get_raw_message(sequence).await?;
    assert_eq!(
        message.subject.as_str(),
        "metrics.v1.b022.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc"
    );
    let batch = MetricBatch::decode(message.payload)?;
    assert_eq!(
        message.headers.get("Nats-Msg-Id").unwrap().as_str(),
        batch.ingress_id
    );
    let point = &batch.metrics[0].points[0];
    assert_eq!(
        point.raw_value,
        (9_007_199_254_740_993u64 + sample_index).to_string()
    );
    assert_eq!(point.attributes[0].value, "port/1");
    assert_eq!(
        point.observed_at_unix_nano,
        1_700_000_000_000_000_000 + sample_index * 1_000_000
    );
    Ok(())
}

#[tokio::test]
async fn tls_stream_to_confirmed_native_metric() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let target = peer::start(4).await?;
        let (_broker, js, mut stream) = Broker::start().await?;
        assert!(open(&target, "wrong.invalid").await.is_err());
        let mut sub = open(&target, "localhost").await?;
        for idx in 0..2 {
            if idx == 1 {
                assert!(matches!(
                    sub.step(&js, "metrics").await?,
                    Event::Synchronized
                ));
            }
            let Event::Stored { sequence, .. } = sub.step(&js, "metrics").await? else {
                anyhow::bail!("missing confirmed point")
            };
            assert_eq!(sequence, idx + 1);
            assert_stored(&stream, sequence, idx).await?;
        }
        // A broker rejection must neither report successful handoff nor store the point.
        assert!(sub.step(&js, "wrong-stream").await.is_err());
        // A fourth sample is already queued. The failed session cannot consume it.
        assert!(sub.step(&js, "metrics").await.is_err());
        assert_eq!(stream.info().await?.state.messages, 2);
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn cancelled_step_discards_session_and_allows_clean_reconnect() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let target = peer::start(2).await?;
        let (_broker, js, mut stream) = Broker::start().await?;
        let mut sub = open(&target, "localhost").await?;

        let Event::Stored { sequence, .. } = sub.step(&js, "metrics").await? else {
            anyhow::bail!("missing initial snapshot point")
        };
        assert_eq!(sequence, 1);
        assert!(matches!(
            sub.step(&js, "metrics").await?,
            Event::Synchronized
        ));
        let Event::Stored { sequence, .. } = sub.step(&js, "metrics").await? else {
            anyhow::bail!("missing post-sync point")
        };
        assert_eq!(sequence, 2);

        // Cancel an in-flight step waiting on the quiet peer.
        assert!(
            timeout(Duration::from_millis(50), sub.step(&js, "metrics"))
                .await
                .is_err()
        );
        // The cancelled session must remain closed rather than resume.
        assert!(sub.step(&js, "metrics").await.is_err());

        // Reconnecting opens a fresh session with a new snapshot and sync.
        let mut reconnected = open(&target, "localhost").await?;
        let Event::Stored { sequence, .. } = reconnected.step(&js, "metrics").await? else {
            anyhow::bail!("missing reconnected snapshot point")
        };
        assert_eq!(sequence, 3);
        assert_stored(&stream, sequence, 0).await?;
        assert!(matches!(
            reconnected.step(&js, "metrics").await?,
            Event::Synchronized
        ));
        let Event::Stored { sequence, .. } = reconnected.step(&js, "metrics").await? else {
            anyhow::bail!("missing reconnected post-sync point")
        };
        assert_eq!(sequence, 4);
        assert_stored(&stream, sequence, 1).await?;
        assert_eq!(stream.info().await?.state.messages, 4);
        Ok(())
    })
    .await?
}
