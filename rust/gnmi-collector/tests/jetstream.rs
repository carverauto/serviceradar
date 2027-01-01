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
                subjects: vec!["metrics.>".into()],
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

#[tokio::test]
async fn non_atomic_notification_splits_across_bounded_batches() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let target =
            peer::start_scenario(peer::Scenario::MultiUpdateNonAtomic { count: 7 }).await?;
        let (_broker, publisher, mut stream) = Broker::start().await?;
        let cfg = SessionConfig {
            profile: Profile {
                leaves: serviceradar_gnmi_collector::LeafSelection::StandardInterface,
                batch: BatchConfig {
                    max_points: 3,
                    max_bytes: 16 * 1024,
                    max_age: Duration::from_millis(100),
                },
                max_in_flight: 1,
                ..Profile::standard_interface()
            },
            ..SessionConfig::default()
        };
        let mut sub = open_with(&target, "localhost", cfg).await?;

        let mut total_points = 0usize;
        let mut batch_counts = Vec::new();
        loop {
            match sub.step(&publisher, "metrics").await? {
                Event::Stored { points, .. } => {
                    total_points += points;
                    batch_counts.push(points);
                }
                Event::Synchronized => break,
                Event::Gap { .. } => anyhow::bail!("non-atomic notification must not drop points"),
                Event::NotificationEvent { .. } => {}
            }
        }
        assert_eq!(total_points, 7);
        assert_eq!(batch_counts, vec![3, 3, 1]);
        assert_eq!(sub.stats().dropped_points, 0);
        assert_eq!(stream.info().await?.state.messages, 3);
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn uncertain_publish_retries_original_msg_id_and_accounts_on_exhaustion() -> Result<()> {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener as TokioTcpListener;

    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let target = peer::start(2).await?;
        let listener = TokioTcpListener::bind(("127.0.0.1", 0)).await?;
        let broker_addr = listener.local_addr()?;

        // Fake NATS server that records every HPUB's (subject, Nats-Msg-Id, payload),
        // drops the first PubAck to force a timeout retry, and acks the second attempt.
        let seen = std::sync::Arc::new(std::sync::Mutex::new(
            Vec::<(String, String, Vec<u8>)>::new(),
        ));
        let seen_srv = std::sync::Arc::clone(&seen);
        let srv = tokio::spawn(async move {
            let (sock, _) = listener.accept().await.unwrap();
            let (rd, mut wr) = sock.into_split();
            let mut reader = BufReader::new(rd);
            wr.write_all(
                b"INFO {\"server_id\":\"S1\",\"max_payload\":1048576,\"headers\":true}\r\n",
            )
            .await
            .unwrap();
            let mut line = String::new();
            let mut hpub_count = 0usize;
            loop {
                line.clear();
                let n = reader.read_line(&mut line).await.unwrap();
                if n == 0 {
                    break;
                }
                if line.starts_with("PING") {
                    wr.write_all(b"PONG\r\n").await.unwrap();
                } else if let Some(rest) = line.strip_prefix("HPUB ") {
                    let parts: Vec<&str> = rest.split_whitespace().collect();
                    let subject = parts[0].to_owned();
                    let reply = parts[1].to_owned();
                    let hdr_len: usize = parts[2].parse().unwrap();
                    let total_len: usize = parts[3].parse().unwrap();
                    let mut buf = vec![0u8; total_len + 2];
                    reader.read_exact(&mut buf).await.unwrap();
                    let hdr_str = std::str::from_utf8(&buf[..hdr_len]).unwrap();
                    let msg_id = hdr_str
                        .lines()
                        .find_map(|l| l.strip_prefix("Nats-Msg-Id:"))
                        .unwrap()
                        .trim()
                        .to_owned();
                    let payload = buf[hdr_len..total_len].to_vec();
                    seen_srv.lock().unwrap().push((subject, msg_id, payload));
                    hpub_count += 1;
                    // Drop the 1st PubAck (retry succeeds on 2nd), then drop all PubAcks for batch 2.
                    if hpub_count == 2 {
                        let ack = b"{\"stream\":\"metrics\",\"seq\":1}";
                        let msg = format!("MSG {reply} 1 {}\r\n", ack.len());
                        wr.write_all(msg.as_bytes()).await.unwrap();
                        wr.write_all(ack).await.unwrap();
                        wr.write_all(b"\r\n").await.unwrap();
                    }
                }
            }
        });

        let mut pub_cfg = PublisherConfig::plain(broker_addr);
        pub_cfg.ack_timeout = Duration::from_millis(80);
        let publisher = Publisher::connect(pub_cfg)
            .await
            .map_err(anyhow::Error::msg)?;

        let mut sub = open_with(&target, "localhost", single_point_config()).await?;
        let ev = sub.step(&publisher, "metrics").await?;
        assert_eq!(
            ev,
            Event::Stored {
                sequence: 1,
                points: 1
            }
        );
        assert_eq!(sub.step(&publisher, "metrics").await?, Event::Synchronized);

        // Second batch exhausts all 3 attempts -> fails closed and accounts for 1 unconfirmed point.
        assert!(sub.step(&publisher, "metrics").await.is_err());
        assert_eq!(sub.stats().dropped_points, 1);

        let recorded = seen.lock().unwrap().clone();
        assert_eq!(
            recorded.len(),
            5,
            "2 attempts for batch 1 + 3 attempts for batch 2"
        );
        assert_eq!(
            recorded[0], recorded[1],
            "retry 1 must reuse exact subject, msg_id, and frozen bytes"
        );
        assert_eq!(
            recorded[2], recorded[3],
            "retry 2 must reuse exact subject, msg_id, and frozen bytes"
        );
        assert_eq!(
            recorded[3], recorded[4],
            "retry 3 must reuse exact subject, msg_id, and frozen bytes"
        );
        assert_ne!(
            recorded[0].1, recorded[2].1,
            "distinct batches must have distinct msg_ids"
        );
        srv.abort();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn lease_sleep_sub_ms_expiry_does_not_busy_spin() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(5), async {
        let (_tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let target = peer::start_scenario(peer::Scenario::PushOnly(std::sync::Arc::new(
            std::sync::Mutex::new(Some(rx)),
        )))
        .await?;
        let (_broker, publisher, _stream) = Broker::start().await?;
        let mut sub = open_with(&target, "localhost", single_point_config()).await?;
        let mask =
            std::sync::Arc::new(serviceradar_gnmi_collector::leases::LeaseOwnershipMask::new());
        let block = serviceradar_gnmi_collector::leases::block_for_device("device/7");
        mask.set_for(block, Duration::from_millis(40));
        assert!(
            mask.holds(block),
            "lease must be initially held before step starts"
        );
        assert!(
            mask.deadline(block).is_some(),
            "lease deadline must be representable in the future"
        );
        sub.set_lease_guard(mask, block);

        let local = tokio::task::LocalSet::new();
        let (err, sibling_ticks, elapsed) = local
            .run_until(async {
                let ticks = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
                let ticks_task = std::sync::Arc::clone(&ticks);
                let sibling = tokio::task::spawn_local(async move {
                    loop {
                        sleep(Duration::from_millis(5)).await;
                        ticks_task.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    }
                });
                let started = std::time::Instant::now();
                let err = sub
                    .step(&publisher, "metrics")
                    .await
                    .expect_err("lease must expire cleanly");
                let elapsed = started.elapsed();
                sibling.abort();
                (
                    err,
                    ticks.load(std::sync::atomic::Ordering::SeqCst),
                    elapsed,
                )
            })
            .await;
        assert!(
            err.to_string().contains("lease expired"),
            "unexpected err: {err}"
        );
        assert!(
            sibling_ticks >= 2,
            "sibling task made insufficient progress ({sibling_ticks} ticks) while waiting on lease_sleep"
        );
        assert!(
            elapsed < Duration::from_millis(250),
            "lease expiry took too long: {elapsed:?}"
        );
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn stale_generation_disconnect_does_not_reconnect_storm_fresh_generation() -> Result<()> {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener as TokioTcpListener;

    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let target = peer::start(2).await?;
        let listener = TokioTcpListener::bind(("127.0.0.1", 0)).await?;
        let broker_addr = listener.local_addr()?;

        let accepts = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let conn1_vals = std::sync::Arc::new(tokio::sync::Mutex::new(Vec::<String>::new()));
        let accepts_srv = std::sync::Arc::clone(&accepts);
        let c1_srv = std::sync::Arc::clone(&conn1_vals);
        let srv = tokio::spawn(async move {
            loop {
                let Ok((sock, _)) = listener.accept().await else {
                    break;
                };
                let conn_idx = accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let c1 = std::sync::Arc::clone(&c1_srv);
                tokio::spawn(async move {
                    let (rd, mut wr) = sock.into_split();
                    let mut reader = BufReader::new(rd);
                    let _ = wr
                        .write_all(
                            b"INFO {\"server_id\":\"S1\",\"max_payload\":1048576,\"headers\":true}\r\n",
                        )
                        .await;
                    let mut line = String::new();
                    let mut seq = 0u64;
                    loop {
                        line.clear();
                        let Ok(n) = reader.read_line(&mut line).await else {
                            break;
                        };
                        if n == 0 {
                            break;
                        }
                        if line.starts_with("PING") {
                            let _ = wr.write_all(b"PONG\r\n").await;
                        } else if let Some(rest) = line.strip_prefix("HPUB ") {
                            let parts: Vec<&str> = rest.split_whitespace().collect();
                            let reply = parts[1].to_owned();
                            let hdr_len: usize = parts[2].parse().unwrap();
                            let total_len: usize = parts[3].parse().unwrap();
                            let mut buf = vec![0u8; total_len + 2];
                            if reader.read_exact(&mut buf).await.is_err() {
                                break;
                            }
                            if conn_idx == 0 {
                                break;
                            }
                            let payload = &buf[hdr_len..total_len];
                            let batch = MetricBatch::decode(payload).expect("valid MetricBatch");
                            c1.lock()
                                .await
                                .push(batch.metrics[0].points[0].raw_value.clone());
                            seq += 1;
                            let ack = format!("{{\"stream\":\"metrics\",\"seq\":{seq}}}");
                            let msg = format!("MSG {reply} 1 {}\r\n", ack.len());
                            let _ = wr.write_all(msg.as_bytes()).await;
                            let _ = wr.write_all(ack.as_bytes()).await;
                            let _ = wr.write_all(b"\r\n").await;
                        }
                    }
                });
            }
        });

        let mut cfg = PublisherConfig::plain(broker_addr);
        cfg.ack_timeout = Duration::from_secs(2);
        let publisher = Publisher::connect(cfg)
            .await
            .map_err(anyhow::Error::msg)?;
        assert_eq!(accepts.load(std::sync::atomic::Ordering::SeqCst), 1);

        let mut sub_a = open_with(&target, "localhost", single_point_config()).await?;
        let mut sub_b = open_with(&target, "localhost", single_point_config()).await?;
        let local = tokio::task::LocalSet::new();
        let (ev_a, ev_b) = local
            .run_until(async {
                let pa = publisher.clone();
                let pb = publisher.clone();
                let ha = tokio::task::spawn_local(async move { sub_a.step(&pa, "metrics").await });
                let hb = tokio::task::spawn_local(async move { sub_b.step(&pb, "metrics").await });
                let (ra, rb) = tokio::join!(ha, hb);
                Ok::<_, anyhow::Error>((ra??, rb??))
            })
            .await?;
        let seq_a = match ev_a {
            Event::Stored {
                sequence,
                points: 1,
            } => sequence,
            other => anyhow::bail!("expected Stored(points=1) for sub_a, got {other:?}"),
        };
        let seq_b = match ev_b {
            Event::Stored {
                sequence,
                points: 1,
            } => sequence,
            other => anyhow::bail!("expected Stored(points=1) for sub_b, got {other:?}"),
        };
        let mut seqs = [seq_a, seq_b];
        seqs.sort_unstable();
        assert_eq!(seqs, [1, 2]);
        let acked = conn1_vals.lock().await.clone();
        assert_eq!(acked.len(), 2);
        assert!(
            acked.iter().all(|v| v == "9007199254740993"),
            "unexpected acked values: {acked:?}"
        );
        assert_eq!(
            accepts.load(std::sync::atomic::Ordering::SeqCst),
            2,
            "expected exactly 1 reconnect (conn 0 -> conn 1) without stale-gen storm"
        );
        srv.abort();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn pipelined_reconnect_preserves_fifo_order_without_slot_deadlock() -> Result<()> {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener as TokioTcpListener;

    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let target = peer::start_scenario(peer::Scenario::MultiUpdateNonAtomic { count: 5 }).await?;
        let listener = TokioTcpListener::bind(("127.0.0.1", 0)).await?;
        let broker_addr = listener.local_addr()?;

        let accepts = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let conn0_ids = std::sync::Arc::new(tokio::sync::Mutex::new(Vec::<String>::new()));
        let conn1_ids = std::sync::Arc::new(tokio::sync::Mutex::new(Vec::<String>::new()));
        let accepts_srv = std::sync::Arc::clone(&accepts);
        let c0_srv = std::sync::Arc::clone(&conn0_ids);
        let c1_srv = std::sync::Arc::clone(&conn1_ids);

        let srv = tokio::spawn(async move {
            loop {
                let Ok((sock, _)) = listener.accept().await else {
                    break;
                };
                let conn_idx = accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let c0 = std::sync::Arc::clone(&c0_srv);
                let c1 = std::sync::Arc::clone(&c1_srv);
                tokio::spawn(async move {
                    let (rd, mut wr) = sock.into_split();
                    let mut reader = BufReader::new(rd);
                    let _ = wr
                        .write_all(
                            b"INFO {\"server_id\":\"S1\",\"max_payload\":1048576,\"headers\":true}\r\n",
                        )
                        .await;
                    let mut line = String::new();
                    let mut received = 0usize;
                    loop {
                        line.clear();
                        let Ok(n) = reader.read_line(&mut line).await else {
                            break;
                        };
                        if n == 0 {
                            break;
                        }
                        if line.starts_with("PING") {
                            let _ = wr.write_all(b"PONG\r\n").await;
                        } else if let Some(rest) = line.strip_prefix("HPUB ") {
                            let parts: Vec<&str> = rest.split_whitespace().collect();
                            let reply = parts[1].to_owned();
                            let hdr_len: usize = parts[2].parse().unwrap();
                            let total_len: usize = parts[3].parse().unwrap();
                            let mut buf = vec![0u8; total_len + 2];
                            if reader.read_exact(&mut buf).await.is_err() {
                                break;
                            }
                            let payload = &buf[hdr_len..total_len];
                            let batch = MetricBatch::decode(payload).expect("valid MetricBatch");
                            let raw_val = batch.metrics[0].points[0].raw_value.clone();
                            received += 1;
                            if conn_idx == 0 {
                                c0.lock().await.push(raw_val);
                                // Fill all 4 slots with zero PubAcks, then drop TCP socket.
                                if received == 4 {
                                    break;
                                }
                            } else {
                                c1.lock().await.push(raw_val);
                                let ack = format!("{{\"stream\":\"metrics\",\"seq\":{received}}}");
                                let msg = format!("MSG {reply} 1 {}\r\n", ack.len());
                                let _ = wr.write_all(msg.as_bytes()).await;
                                let _ = wr.write_all(ack.as_bytes()).await;
                                let _ = wr.write_all(b"\r\n").await;
                            }
                        }
                    }
                });
            }
        });

        let mut pcfg = PublisherConfig::plain(broker_addr);
        pcfg.max_in_flight = 4;
        pcfg.ack_timeout = Duration::from_secs(2);
        let publisher = Publisher::connect(pcfg)
            .await
            .map_err(anyhow::Error::msg)?;

        let cfg = SessionConfig {
            profile: Profile {
                batch: BatchConfig {
                    max_points: 1,
                    max_bytes: 4096,
                    max_age: Duration::from_millis(100),
                },
                max_in_flight: 4,
                ..Profile::standard_interface()
            },
            ..SessionConfig::default()
        };
        let mut sub = open_with(&target, "localhost", cfg).await?;
        let mut stored = 0usize;
        while stored < 5 {
            if let Event::Stored { .. } = sub.step(&publisher, "metrics").await? {
                stored += 1;
            }
        }
        let expected: Vec<String> = ["1000", "2001", "1500", "1003", "2004"]
            .into_iter()
            .map(str::to_owned)
            .collect();
        assert_eq!(*conn0_ids.lock().await, expected[..4]);
        assert_eq!(
            *conn1_ids.lock().await,
            expected,
            "re-enqueued batches after reconnect must arrive in strict FIFO order ahead of B5"
        );
        assert_eq!(accepts.load(std::sync::atomic::Ordering::SeqCst), 2);
        srv.abort();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn shared_publisher_sibling_reconnect_preserves_fifo_with_deferred_frame() -> Result<()> {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener as TokioTcpListener;

    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let target_b =
            peer::start_scenario(peer::Scenario::MultiUpdateNonAtomic { count: 6 }).await?;
        let listener = TokioTcpListener::bind(("127.0.0.1", 0)).await?;
        let broker_addr = listener.local_addr()?;

        let accepts = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let full_notify = std::sync::Arc::new(tokio::sync::Notify::new());
        let conn1_vals = std::sync::Arc::new(tokio::sync::Mutex::new(Vec::<String>::new()));
        let accepts_srv = std::sync::Arc::clone(&accepts);
        let full_srv = std::sync::Arc::clone(&full_notify);
        let c1_srv = std::sync::Arc::clone(&conn1_vals);

        let srv = tokio::spawn(async move {
            loop {
                let Ok((sock, _)) = listener.accept().await else {
                    break;
                };
                let conn_idx = accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let full_tx = std::sync::Arc::clone(&full_srv);
                let c1 = std::sync::Arc::clone(&c1_srv);
                tokio::spawn(async move {
                    let (rd, mut wr) = sock.into_split();
                    let mut reader = BufReader::new(rd);
                    let _ = wr
                        .write_all(
                            b"INFO {\"server_id\":\"S1\",\"max_payload\":1048576,\"headers\":true}\r\n",
                        )
                        .await;
                    let mut line = String::new();
                    let mut received = 0usize;
                    loop {
                        line.clear();
                        let Ok(n) = reader.read_line(&mut line).await else {
                            break;
                        };
                        if n == 0 {
                            break;
                        }
                        if line.starts_with("PING") {
                            let _ = wr.write_all(b"PONG\r\n").await;
                        } else if let Some(rest) = line.strip_prefix("HPUB ") {
                            let parts: Vec<&str> = rest.split_whitespace().collect();
                            let reply = parts[1].to_owned();
                            let hdr_len: usize = parts[2].parse().unwrap();
                            let total_len: usize = parts[3].parse().unwrap();
                            let mut buf = vec![0u8; total_len + 2];
                            if reader.read_exact(&mut buf).await.is_err() {
                                break;
                            }
                            received += 1;
                            if conn_idx == 0 {
                                // Keep conn 0 open with all 4 slots unacked so Target B parks in wait_capacity.
                                if received == 4 {
                                    full_tx.notify_one();
                                }
                            } else {
                                let payload = &buf[hdr_len..total_len];
                                let batch = MetricBatch::decode(payload).expect("valid MetricBatch");
                                c1.lock()
                                    .await
                                    .push(batch.metrics[0].points[0].raw_value.clone());
                                let ack = format!("{{\"stream\":\"metrics\",\"seq\":{received}}}");
                                let msg = format!("MSG {reply} 1 {}\r\n", ack.len());
                                let _ = wr.write_all(msg.as_bytes()).await;
                                let _ = wr.write_all(ack.as_bytes()).await;
                                let _ = wr.write_all(b"\r\n").await;
                            }
                        }
                    }
                });
            }
        });

        let mut pcfg = PublisherConfig::plain(broker_addr);
        pcfg.max_in_flight = 4;
        pcfg.ack_timeout = Duration::from_secs(2);
        let publisher = Publisher::connect(pcfg)
            .await
            .map_err(anyhow::Error::msg)?;

        // Sibling occupies 1 of the 4 slots on gen 1 so Target B fills slots 2..4 and parks on B4.
        let sibling = publisher
            .enqueue_slice(b"metrics.v1.a", b"metrics", None, b"a1", b"x")
            .map_err(anyhow::Error::msg)?;

        let cfg = SessionConfig {
            profile: Profile {
                batch: BatchConfig {
                    max_points: 1,
                    max_bytes: 4096,
                    max_age: Duration::from_millis(100),
                },
                max_in_flight: 4,
                ..Profile::standard_interface()
            },
            ..SessionConfig::default()
        };
        let mut sub_b = open_with(&target_b, "localhost", cfg).await?;

        let local = tokio::task::LocalSet::new();
        local
            .run_until(async {
                let pb = publisher.clone();
                let mut hb = std::pin::pin!(async move {
                    let mut stored = 0usize;
                    while stored < 6 {
                        if let Event::Stored { .. } = sub_b.step(&pb, "metrics").await? {
                            stored += 1;
                        }
                    }
                    Ok::<_, anyhow::Error>(sub_b.stats().dropped_points)
                });

                // Drive Target B until all 4 slots are full (sibling + B1..B3) and Target B parks
                // inside wait_capacity for B4 with deferred_frame pointing at B5..B6.
                let mut hb_done = None;
                tokio::select! {
                    res = &mut hb => hb_done = Some(res),
                    () = full_notify.notified() => {}
                }
                assert!(
                    hb_done.is_none(),
                    "Target B must stay parked while SlotTable is full"
                );
                assert_eq!(publisher.in_flight(), 4);
                let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
                assert!(hb.as_mut().poll(&mut cx).is_pending());

                // Sibling cancels its stale gen-1 ticket and reconnects gen 1 -> 2 while Target B
                // is parked with deferred_frame + stale pending [B1..B3].
                publisher.cancel(sibling);
                let new_gen = publisher.reconnect().await.map_err(anyhow::Error::msg)?;
                assert_eq!(new_gen, 2);

                let dropped = hb.await?;
                assert_eq!(dropped, 0);
                Ok::<_, anyhow::Error>(())
            })
            .await?;

        let expected: Vec<String> = ["1000", "2001", "1500", "1003", "2004", "1500"]
            .into_iter()
            .map(str::to_owned)
            .collect();
        assert_eq!(
            *conn1_vals.lock().await,
            expected,
            "Target B must re-enqueue stale pending [B1..B3] in strict FIFO order ahead of B4..B6"
        );
        assert_eq!(accepts.load(std::sync::atomic::Ordering::SeqCst), 2);
        srv.abort();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn shared_slot_table_capacity_wait_drains_oldest_ack_in_fifo_order() -> Result<()> {
    use serviceradar_gnmi_collector::gnmi::{
        Notification, Path, PathElem, TypedValue, Update, subscribe_response::Response as Body,
        typed_value::Value,
    };
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener as TokioTcpListener;

    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let (tx_a, rx_a) = tokio::sync::mpsc::unbounded_channel();
        let (tx_b, rx_b) = tokio::sync::mpsc::unbounded_channel();
        let target_a = peer::start_scenario(peer::Scenario::PushOnly(std::sync::Arc::new(
            std::sync::Mutex::new(Some(rx_a)),
        )))
        .await?;
        let target_b = peer::start_scenario(peer::Scenario::PushOnly(std::sync::Arc::new(
            std::sync::Mutex::new(Some(rx_b)),
        )))
        .await?;
        let listener = TokioTcpListener::bind(("127.0.0.1", 0)).await?;
        let broker_addr = listener.local_addr()?;

        let accepts = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let received_by_dev = std::sync::Arc::new(tokio::sync::Mutex::new(
            std::collections::HashMap::<String, Vec<String>>::new(),
        ));
        let (four_in_flight_tx, mut four_in_flight_rx) = tokio::sync::watch::channel(false);
        let (release_acks_tx, release_acks_rx) = tokio::sync::watch::channel(false);
        let accepts_srv = std::sync::Arc::clone(&accepts);
        let recv_srv = std::sync::Arc::clone(&received_by_dev);

        let srv = tokio::spawn(async move {
            loop {
                let Ok((sock, _)) = listener.accept().await else {
                    break;
                };
                accepts_srv.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let recv = std::sync::Arc::clone(&recv_srv);
                let four = four_in_flight_tx.clone();
                let mut rel = release_acks_rx.clone();
                tokio::spawn(async move {
                    let (rd, mut wr) = sock.into_split();
                    let mut reader = BufReader::new(rd);
                    let _ = wr
                        .write_all(
                            b"INFO {\"server_id\":\"S1\",\"max_payload\":1048576,\"headers\":true}\r\n",
                        )
                        .await;
                    let mut line = String::new();
                    let mut buffered_replies = Vec::<String>::new();
                    let mut seq = 0u64;
                    let mut released_initial = false;
                    loop {
                        line.clear();
                        let Ok(n) = reader.read_line(&mut line).await else {
                            break;
                        };
                        if n == 0 {
                            break;
                        }
                        if line.starts_with("PING") {
                            let _ = wr.write_all(b"PONG\r\n").await;
                        } else if let Some(rest) = line.strip_prefix("HPUB ") {
                            let parts: Vec<&str> = rest.split_whitespace().collect();
                            let reply = parts[1].to_owned();
                            let hdr_len: usize = parts[2].parse().unwrap();
                            let total_len: usize = parts[3].parse().unwrap();
                            let mut buf = vec![0u8; total_len + 2];
                            if reader.read_exact(&mut buf).await.is_err() {
                                break;
                            }
                            let payload = &buf[hdr_len..total_len];
                            let batch = MetricBatch::decode(payload).expect("valid MetricBatch");
                            let dev = batch.resource.unwrap().device_id;
                            let val = batch.metrics[0].points[0].raw_value.clone();
                            recv.lock().await.entry(dev).or_default().push(val);
                            if !released_initial {
                                buffered_replies.push(reply);
                                if buffered_replies.len() == 4 {
                                    let _ = four.send(true);
                                    let _ = rel.wait_for(|&v| v).await;
                                    released_initial = true;
                                    for r in buffered_replies.drain(..) {
                                        seq += 1;
                                        let ack =
                                            format!("{{\"stream\":\"metrics\",\"seq\":{seq}}}");
                                        let msg = format!("MSG {r} 1 {}\r\n", ack.len());
                                        let _ = wr.write_all(msg.as_bytes()).await;
                                        let _ = wr.write_all(ack.as_bytes()).await;
                                        let _ = wr.write_all(b"\r\n").await;
                                    }
                                }
                            } else {
                                seq += 1;
                                let ack = format!("{{\"stream\":\"metrics\",\"seq\":{seq}}}");
                                let msg = format!("MSG {reply} 1 {}\r\n", ack.len());
                                let _ = wr.write_all(msg.as_bytes()).await;
                                let _ = wr.write_all(ack.as_bytes()).await;
                                let _ = wr.write_all(b"\r\n").await;
                            }
                        }
                    }
                });
            }
        });

        let mut pcfg = PublisherConfig::plain(broker_addr);
        pcfg.max_in_flight = 4;
        pcfg.ack_timeout = Duration::from_secs(2);
        let publisher = Publisher::connect(pcfg)
            .await
            .map_err(anyhow::Error::msg)?;

        let make_cfg = || SessionConfig {
            profile: Profile {
                batch: BatchConfig {
                    max_points: 1,
                    max_bytes: 4096,
                    max_age: Duration::from_millis(100),
                },
                max_in_flight: 4,
                ..Profile::in_octets_only()
            },
            ..SessionConfig::default()
        };
        let open_dev = |p: &peer::Peer, dev: &str| {
            let mut roots = rustls::RootCertStore::empty();
            roots.add(p.ca.clone().into()).unwrap();
            let addr = p.addr;
            let route = Route::new("rack.a", "reader+1", dev).unwrap();
            Subscription::open_with_config(
                addr,
                "localhost",
                roots,
                Duration::from_secs(1),
                route,
                make_cfg(),
            )
        };
        let mut sub_a = open_dev(&target_a, "device/a").await?;
        let mut sub_b = open_dev(&target_b, "device/b").await?;

        let make_update = |val: u64| {
            Body::Update(Notification {
                timestamp: (1_800_000_000_000_000_000u64 + val * 1_000_000) as i64,
                update: vec![Update {
                    path: Some(Path {
                        origin: "openconfig".into(),
                        elem: vec![
                            PathElem {
                                name: "interfaces".into(),
                                ..Default::default()
                            },
                            PathElem {
                                name: "interface".into(),
                                key: [("name".into(), "eth0".into())].into_iter().collect(),
                            },
                            PathElem {
                                name: "state".into(),
                                ..Default::default()
                            },
                            PathElem {
                                name: "counters".into(),
                                ..Default::default()
                            },
                            PathElem {
                                name: "in-octets".into(),
                                ..Default::default()
                            },
                        ],
                        ..Default::default()
                    }),
                    val: Some(TypedValue {
                        value: Some(Value::UintVal(val)),
                    }),
                    ..Default::default()
                }],
                ..Default::default()
            })
        };

        tx_a.send(make_update(10)).unwrap();
        tx_a.send(make_update(20)).unwrap();
        tx_b.send(make_update(100)).unwrap();
        tx_b.send(make_update(200)).unwrap();

        let local = tokio::task::LocalSet::new();
        local
            .run_until(async {
                let pa = publisher.clone();
                let pb = publisher.clone();
                let ha = tokio::task::spawn_local(async move {
                    let mut stored = 0usize;
                    while stored < 4 {
                        if let Event::Stored { .. } = sub_a.step(&pa, "metrics").await? {
                            stored += 1;
                        }
                    }
                    Ok::<_, anyhow::Error>(sub_a.stats().dropped_points)
                });
                let hb = tokio::task::spawn_local(async move {
                    let mut stored = 0usize;
                    while stored < 4 {
                        if let Event::Stored { .. } = sub_b.step(&pb, "metrics").await? {
                            stored += 1;
                        }
                    }
                    Ok::<_, anyhow::Error>(sub_b.stats().dropped_points)
                });

                let _ = four_in_flight_rx.wait_for(|&v| v).await;
                assert_eq!(publisher.in_flight(), 4);
                tx_a.send(make_update(30)).unwrap();
                tx_a.send(make_update(40)).unwrap();
                tx_b.send(make_update(300)).unwrap();
                tx_b.send(make_update(400)).unwrap();
                sleep(Duration::from_millis(30)).await;
                let _ = release_acks_tx.send(true);

                let (ra, rb) = tokio::join!(ha, hb);
                assert_eq!(ra??, 0);
                assert_eq!(rb??, 0);
                Ok::<_, anyhow::Error>(())
            })
            .await?;

        let map = received_by_dev.lock().await;
        assert_eq!(
            map.get("device/a"),
            Some(&vec!["10".into(), "20".into(), "30".into(), "40".into()])
        );
        assert_eq!(
            map.get("device/b"),
            Some(&vec!["100".into(), "200".into(), "300".into(), "400".into()])
        );
        assert_eq!(accepts.load(std::sync::atomic::Ordering::SeqCst), 1);
        srv.abort();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn notification_with_over_256_on_change_events_delivers_all_without_drop() -> Result<()> {
    use serviceradar_gnmi_collector::{
        config::{CompiledProfile, ProfilePreset},
        gnmi::{
            Notification, Path, PathElem, TypedValue, Update, subscribe_response::Response as Body,
            typed_value::Value,
        },
    };

    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let target = peer::start_scenario(peer::Scenario::PushOnly(std::sync::Arc::new(
            std::sync::Mutex::new(Some(rx)),
        )))
        .await?;
        let (_broker, publisher, _stream) = Broker::start().await?;

        let mut roots = rustls::RootCertStore::empty();
        roots.add(target.ca.clone().into())?;
        let profile = CompiledProfile::compile(
            Some(ProfilePreset::AiFabricFull),
            &[],
            &[],
            &[],
            Duration::from_secs(1),
            BatchConfig::default(),
            1,
            256 * 1024,
            1024 * 1024,
        )?;
        let route =
            Route::new("rack.a", "reader+1", "device/events").map_err(anyhow::Error::msg)?;
        let mut sub = Subscription::open_with_profile(
            target.addr,
            "localhost",
            roots,
            None,
            None,
            route,
            profile,
            Duration::from_secs(5),
            Duration::from_secs(5),
        )
        .await?;

        let total = 260usize;
        let updates: Vec<Update> = (0..total)
            .map(|i| Update {
                path: Some(Path {
                    origin: "openconfig".into(),
                    elem: vec![
                        PathElem {
                            name: "interfaces".into(),
                            ..Default::default()
                        },
                        PathElem {
                            name: "interface".into(),
                            key: [("name".into(), format!("eth{i}"))].into_iter().collect(),
                        },
                        PathElem {
                            name: "state".into(),
                            ..Default::default()
                        },
                        PathElem {
                            name: "oper-status".into(),
                            ..Default::default()
                        },
                    ],
                    ..Default::default()
                }),
                val: Some(TypedValue {
                    value: Some(Value::StringVal(format!("UP-{i}"))),
                }),
                ..Default::default()
            })
            .collect();
        tx.send(Body::Update(Notification {
            timestamp: 1_800_000_000_000_000_000,
            update: updates,
            ..Default::default()
        }))
        .unwrap();
        tx.send(Body::SyncResponse(true)).unwrap();

        let mut seen = Vec::with_capacity(total);
        loop {
            match sub.step(&publisher, "metrics").await? {
                Event::NotificationEvent { value, .. } => seen.push(value.as_str().to_owned()),
                Event::Synchronized => break,
                Event::Stored { .. } | Event::Gap { .. } => {}
            }
        }
        assert_eq!(seen.len(), total);
        assert_eq!(seen[0], "UP-0");
        assert_eq!(seen[256], "UP-256");
        assert_eq!(seen[total - 1], format!("UP-{}", total - 1));
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn live_dom() -> Result<()> {
    use serviceradar_gnmi_collector::{
        config::{CompiledProfile, ProfilePreset},
        gnmi::{
            Notification, TypedValue, Update, subscribe_response::Response as Body,
            typed_value::Value,
        },
    };

    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let target = peer::start_scenario(peer::Scenario::PushOnly(std::sync::Arc::new(
            std::sync::Mutex::new(Some(rx)),
        )))
        .await?;
        let (_broker, publisher, stream) = Broker::start().await?;

        let mut roots = rustls::RootCertStore::empty();
        roots.add(target.ca.clone().into())?;
        let profile = CompiledProfile::from_preset(ProfilePreset::OpticsDom, Duration::from_secs(1))?;
        let route =
            Route::new("rack.a", "reader+1", "device/events").map_err(anyhow::Error::msg)?;
        let mut sub = Subscription::open_with_profile(
            target.addr,
            "localhost",
            roots,
            None,
            None,
            route,
            profile,
            Duration::from_secs(5),
            Duration::from_secs(5),
        )
        .await?;

        let update = [
            ("input-power", -8.5),
            ("output-power", -2.0),
            ("laser-bias-current", 4.25),
        ]
        .into_iter()
        .map(|(leaf, value)| Update {
            path: Some(peer::path_with(
                "openconfig",
                &[
                    ("components", &[]),
                    ("component", &[("name", "Ethernet1/1")]),
                    ("transceiver", &[]),
                    ("physical-channels", &[]),
                    ("channel", &[("index", "1")]),
                    ("state", &[]),
                    (leaf, &[]),
                    ("instant", &[]),
                ],
            )),
            val: Some(TypedValue {
                value: Some(Value::DoubleVal(value)),
            }),
            ..Default::default()
        })
        .collect();
        tx.send(Body::Update(Notification {
            timestamp: 1_800_000_000_000_000_000,
            update,
            atomic: true,
            ..Default::default()
        }))?;
        tx.send(Body::SyncResponse(true))?;
        let Event::Stored {
            sequence,
            points: 3,
        } = sub.step(&publisher, "metrics").await?
        else {
            anyhow::bail!("expected a stored optical batch")
        };
        let native = stream.get_raw_message(sequence).await?;
        assert!(native.subject.starts_with("metrics.v1."));
        let dom = stream
            .get_last_raw_message_by_subject("metrics.optical.dom")
            .await?;
        let dom = MetricBatch::decode(dom.payload)?;
        assert_eq!(dom.metrics, MetricBatch::decode(native.payload)?.metrics);
        assert_eq!(dom.metrics.len(), 3);
        for (name, value) in [
            ("gnmi.transceiver.rx_power", -8.5),
            ("gnmi.transceiver.tx_power", -2.0),
            ("gnmi.transceiver.bias_current", 4.25),
        ] {
            let metric = dom.metrics.iter().find(|m| m.name == name).context(name)?;
            assert_eq!(metric.points[0].raw_value.parse::<f64>()?, value);
        }
        Ok(())
    })
    .await?
}
