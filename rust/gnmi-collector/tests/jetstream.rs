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
use jetstream_push::{Publisher, PublisherConfig};
use prost::Message;
use serviceradar_gnmi_collector::{
    Event, Profile, SessionConfig, Subscription,
    batch::{BatchConfig, Route},
};
use serviceradar_metric_proto::MetricBatch;
use tokio::time::{sleep, timeout};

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
    async fn start() -> Result<(Self, Publisher, stream::Stream)> {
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
        let publisher = Publisher::connect(PublisherConfig::plain(addr))
            .await
            .map_err(anyhow::Error::msg)?;
        Ok((broker, publisher, stream))
    }
}

async fn open_with(peer: &peer::Peer, name: &str, cfg: SessionConfig) -> Result<Subscription> {
    let mut roots = rustls::RootCertStore::empty();
    roots.add(peer.ca.clone().into())?;
    Subscription::open_with_config(
        peer.addr,
        name,
        roots,
        Duration::from_secs(1),
        Route::new("rack.a", "reader+1", "device/7").map_err(anyhow::Error::msg)?,
        cfg,
    )
    .await
}

fn single_point_config() -> SessionConfig {
    SessionConfig {
        profile: Profile {
            batch: BatchConfig {
                max_points: 1,
                max_bytes: 4096,
                max_age: Duration::from_millis(100),
            },
            ..Profile::in_octets_only()
        },
        ..SessionConfig::default()
    }
}

async fn assert_stored(stream: &stream::Stream, sequence: u64, sample_index: u64) -> Result<()> {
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
        let (_broker, publisher, mut stream) = Broker::start().await?;
        assert!(
            open_with(&target, "wrong.invalid", single_point_config())
                .await
                .is_err()
        );
        let mut sub = open_with(&target, "localhost", single_point_config()).await?;
        let gen0 = sub.generation();
        for idx in 0..2 {
            if idx == 1 {
                assert_eq!(sub.step(&publisher, "metrics").await?, Event::Synchronized);
            }
            let Event::Stored { sequence, points } = sub.step(&publisher, "metrics").await? else {
                anyhow::bail!("missing confirmed point")
            };
            assert_eq!(sequence, idx + 1);
            assert_eq!(points, 1);
            assert_stored(&stream, sequence, idx).await?;
        }
        // A broker rejection must fail closed, bump generation, and not store the point.
        assert!(sub.step(&publisher, "wrong-stream").await.is_err());
        assert_ne!(sub.generation(), gen0);
        // The fourth sample is queued; the failed session cannot consume it.
        assert!(sub.step(&publisher, "metrics").await.is_err());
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
        let (_broker, publisher, mut stream) = Broker::start().await?;
        let mut sub = open_with(&target, "localhost", single_point_config()).await?;
        let gen0 = sub.generation();

        assert_eq!(
            sub.step(&publisher, "metrics").await?,
            Event::Stored {
                sequence: 1,
                points: 1
            }
        );
        assert_eq!(sub.step(&publisher, "metrics").await?, Event::Synchronized);
        assert_eq!(
            sub.step(&publisher, "metrics").await?,
            Event::Stored {
                sequence: 2,
                points: 1
            }
        );

        // Cancel an in-flight step waiting on the quiet peer.
        assert!(
            timeout(Duration::from_millis(50), sub.step(&publisher, "metrics"))
                .await
                .is_err()
        );
        assert_ne!(sub.generation(), gen0);
        // The cancelled session must remain closed rather than resume.
        assert!(sub.step(&publisher, "metrics").await.is_err());

        // Reconnecting opens a fresh session with a new snapshot and sync.
        let mut reconnected = open_with(&target, "localhost", single_point_config()).await?;
        assert_eq!(
            reconnected.step(&publisher, "metrics").await?,
            Event::Stored {
                sequence: 3,
                points: 1
            }
        );
        assert_stored(&stream, 3, 0).await?;
        assert_eq!(
            reconnected.step(&publisher, "metrics").await?,
            Event::Synchronized
        );
        assert_eq!(
            reconnected.step(&publisher, "metrics").await?,
            Event::Stored {
                sequence: 4,
                points: 1
            }
        );
        assert_stored(&stream, 4, 1).await?;
        assert_eq!(stream.info().await?.state.messages, 4);
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn flush_timer_keeps_http2_stream_open_and_orders_sync_last() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let target = peer::start_scenario(peer::Scenario::Delayed {
            delay: Duration::from_millis(120),
        })
        .await?;
        let (_broker, publisher, mut stream) = Broker::start().await?;
        let cfg = SessionConfig {
            profile: Profile {
                batch: BatchConfig {
                    max_points: 16,
                    max_bytes: 16 * 1024,
                    max_age: Duration::from_millis(40),
                },
                ..Profile::in_octets_only()
            },
            ..SessionConfig::default()
        };
        let mut sub = open_with(&target, "localhost", cfg).await?;

        // First point arrives immediately and flushes on max_age without closing HTTP/2.
        assert_eq!(
            sub.step(&publisher, "metrics").await?,
            Event::Stored {
                sequence: 1,
                points: 1
            }
        );
        assert_stored(&stream, 1, 0).await?;

        // Second point arrives 120ms later on the SAME stream, followed by Sync.
        // Snapshot-before-sync flushes point 2 BEFORE returning Synchronized.
        assert_eq!(
            sub.step(&publisher, "metrics").await?,
            Event::Stored {
                sequence: 2,
                points: 1
            }
        );
        assert_stored(&stream, 2, 1).await?;
        assert_eq!(sub.step(&publisher, "metrics").await?, Event::Synchronized);
        assert_eq!(stream.info().await?.state.messages, 2);
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn multi_update_atomic_batch_and_oversized_gap() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let target = peer::start_scenario(peer::Scenario::MultiUpdateAtomic {
            first_batch: 3,
            oversized_batch: 6,
        })
        .await?;
        let (_broker, publisher, mut stream) = Broker::start().await?;
        let cfg = SessionConfig {
            profile: Profile {
                leaves: serviceradar_gnmi_collector::LeafSelection::StandardInterface,
                batch: BatchConfig {
                    max_points: 4,
                    max_bytes: 16 * 1024,
                    max_age: Duration::from_millis(100),
                },
                max_in_flight: 2,
                ..Profile::standard_interface()
            },
            ..SessionConfig::default()
        };
        let mut sub = open_with(&target, "localhost", cfg).await?;

        // First atomic 3-leaf batch flushes before the oversized 6-point group is dropped.
        assert_eq!(
            sub.step(&publisher, "metrics").await?,
            Event::Stored {
                sequence: 1,
                points: 3
            }
        );
        let msg = stream.get_raw_message(1).await?;
        let decoded = MetricBatch::decode(msg.payload)?;
        assert_eq!(decoded.metrics.len(), 3);

        // Oversized 6-point atomic notification reports Gap without closing the session.
        let Event::Gap { dropped_points, .. } = sub.step(&publisher, "metrics").await? else {
            anyhow::bail!("expected gap event for oversized atomic notification")
        };
        assert_eq!(dropped_points, 6);

        // Stream stays healthy and delivers Synchronized.
        assert_eq!(sub.step(&publisher, "metrics").await?, Event::Synchronized);
        assert_eq!(stream.info().await?.state.messages, 1);
        Ok(())
    })
    .await?
}
