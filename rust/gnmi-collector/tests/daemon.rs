// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

#[path = "support/peer.rs"]
mod peer;

use std::{
    net::SocketAddr,
    process::{Child, Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::{self, kv, stream};
use bytes::Bytes;
use futures::StreamExt;
use jetstream_push::{Publisher, PublisherConfig};
use rcgen::{BasicConstraints, CertificateParams, IsCa, Issuer, KeyPair};
use serviceradar_gnmi_collector::{
    CapabilitiesReport, CompiledProfile, Event, ProfilePreset, Subscription,
    client::probe_capabilities,
    credentials::{CREDENTIAL_REDEEM_SCHEMA_V1, CREDENTIAL_REDEEM_SUBJECT, RedeemedCredential},
    desired::{
        CredentialGrantRef, DESIRED_SCHEMA_V1, DesiredProfile, DesiredTarget, TargetConnectMode,
        TlsSpec,
    },
    dialout::{
        DialOutArrival, DialOutTargetIndex, DialOutTlsConfig, attach_dialout_channel,
        run_dialout_listener,
    },
    grpctunnel::{
        Data, RegisterOp, Target, register_op::Registration, target::TargetOp,
        tunnel_client::TunnelClient,
    },
    leases::{
        LeaseError, LeaseOwnershipMask, PoolKvLeaseClient, PoolLeaseConfig, PoolLeaseManager,
        block_for_device, block_lease_key,
    },
    ocsf::OCSF_EVENT_SUBJECT,
    runtime::{
        CollectorDaemon, DaemonConfig, PROBE_REQUEST_SCHEMA_V1, ProbeRequest, probe_queue_group,
        probe_subject, run_probe_and_emit, serve_probe_requests,
    },
};
use serviceradar_telemetry_writer::{
    DatasetId, MessageView, ScratchArena, SinkFormat, TableId, TableRowSink, TransformOutcome,
    TransformOutputs,
    transforms::{events::transform_events, metrics::transform as transform_metrics},
};
use snapshot_client::SnapshotRegistry;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::{mpsc, watch},
    time::{sleep, timeout},
};
use tokio_stream::wrappers::ReceiverStream;
use tonic::transport::{Certificate, Channel, ClientTlsConfig, Endpoint, Identity, Server};

fn install_aws_lc() {
    static INIT: std::sync::Once = std::sync::Once::new();
    INIT.call_once(|| {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    });
}

struct BrokerChild {
    child: Child,
    _dir: tempfile::TempDir,
}

impl Drop for BrokerChild {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

struct Broker {
    addr: SocketAddr,
    client: async_nats::Client,
    js: jetstream::Context,
    _proc: BrokerChild,
}

impl Broker {
    async fn start() -> Result<Self> {
        let dir = tempfile::tempdir()?;
        let addr = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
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
        let mut proc_guard = BrokerChild { child, _dir: dir };
        let client = timeout(Duration::from_secs(5), async {
            loop {
                ensure!(
                    proc_guard.child.try_wait()?.is_none(),
                    "nats-server exited during startup"
                );
                if let Ok(client) = async_nats::connect(addr.to_string()).await {
                    return Ok::<_, anyhow::Error>(client);
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await??;
        let js = jetstream::new(client.clone());
        Ok(Self {
            addr,
            client,
            js,
            _proc: proc_guard,
        })
    }
}

fn writer_sinks() -> Vec<TableRowSink> {
    TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksNdJson, 4096, 16))
        .collect()
}

#[tokio::test]
async fn lease_manager_cas_fencing_rebalance_and_handoff() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let broker = Broker::start().await?;
        broker
            .js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                ..Default::default()
            })
            .await?;

        let cfg_a = PoolLeaseConfig {
            bucket: "gnmi_block_leases".into(),
            pool_id: "pool-a".into(),
            owner_id: "rep-a:core-0".into(),
            ttl: Duration::from_secs(10),
            renew_interval: Duration::from_secs(2),
        };
        let cfg_b = PoolLeaseConfig {
            owner_id: "rep-b:core-0".into(),
            ..cfg_a.clone()
        };
        let client_a = PoolKvLeaseClient::bind(&broker.js, cfg_a).await?;
        let client_b = PoolKvLeaseClient::bind(&broker.js, cfg_b).await?;

        let block_id = block_for_device("device/7");
        assert_eq!(
            block_lease_key("pool-a", block_id),
            format!("pool.pool-a.block.{block_id:03}")
        );

        let lease1 = client_a.acquire(block_id).await?;
        let t1 = lease1.fencing_token;
        assert!(matches!(
            client_b.acquire(block_id).await,
            Err(LeaseError::Contended { .. })
        ));

        let lease2 = client_a.renew(&lease1).await?;
        assert!(lease2.revision > lease1.revision);
        assert_eq!(lease2.fencing_token, t1);
        assert!(matches!(
            client_a.renew(&lease1).await,
            Err(LeaseError::Fenced { .. } | LeaseError::Contended { .. })
        ));

        client_a.release_handoff(&lease2).await?;
        let lease_b = client_b.acquire(block_id).await?;
        assert!(lease_b.fencing_token > t1);
        client_b.release_handoff(&lease_b).await?;

        // PoolLeaseManager fencing + mask + handoff.
        let mask = LeaseOwnershipMask::new();
        let mut mgr = PoolLeaseManager::new(
            0,
            1,
            "pool-a",
            "rep-c",
            "gnmi_block_leases",
            Duration::from_secs(10),
            Duration::from_secs(2),
        );
        mgr.record_fencing_floor(0, u64::MAX)?;
        let (acq, _) = mgr.reconcile(&broker.js, &mask).await;
        assert!(!acq.contains(&0));
        assert!(!mgr.holds_block(0));
        assert!(!mask.holds(0));
        assert!(mgr.holds_block(block_id));
        assert!(mask.holds(block_id));
        mgr.release_all_with_deadline(Instant::now() + Duration::from_secs(5), &mask)
            .await;
        assert!(!mask.holds(block_id));
        Ok(())
    })
    .await?
}

#[path = "daemon/targets.rs"]
mod targets;

#[path = "daemon/probes.rs"]
mod probes;

#[path = "daemon/tunnels.rs"]
mod tunnels;

#[path = "daemon/rotation.rs"]
mod rotation;

fn assert_event_headers(headers: &async_nats::HeaderMap, id: &str) {
    assert_eq!(headers.get("Nats-Msg-Id").unwrap().as_str(), id);
    assert_eq!(
        headers.get("Nats-Expected-Stream").unwrap().as_str(),
        "events"
    );
    assert!(
        !headers.iter().any(|(k, _)| {
            let name = AsRef::<str>::as_ref(k);
            name.eq_ignore_ascii_case("Sr-Otlp-Signal") || name.eq_ignore_ascii_case("Content-Type")
        }),
        "gNMI OCSF events must omit OTLP export headers: {headers:?}"
    );
}

fn decode_event(raw: &jetstream::message::StreamMessage) -> Result<serde_json::Value> {
    assert_eq!(raw.subject.as_str(), OCSF_EVENT_SUBJECT);
    assert!(serde_json::from_slice::<serde_json::Value>(&raw.payload).is_err());
    let value = addon_sdk::ocsf::decode(&raw.payload)?;
    let id = value["id"].as_str().context("missing event ID")?;
    assert_eq!(uuid::Uuid::parse_str(id)?.get_version_num(), 7);
    assert_event_headers(&raw.headers, id);
    assert_eq!(value["metadata"]["version"], "1.7.0");
    Ok(value)
}

#[path = "daemon/delivery.rs"]
mod delivery;

#[tokio::test]
async fn lease_manager_renew_refreshes_self_owned_stale_revision_and_preserves_pending()
-> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let broker = Broker::start().await?;
        broker
            .js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                ..Default::default()
            })
            .await?;

        let mask = LeaseOwnershipMask::new();
        let mut mgr = PoolLeaseManager::new(
            0,
            1,
            "pool-r",
            "rep-r",
            "gnmi_block_leases",
            Duration::from_secs(10),
            Duration::from_millis(50),
        );
        let (acq, lost) = mgr.reconcile(&broker.js, &mask).await;
        assert!(lost.is_empty());
        assert!(!acq.is_empty());
        let block_id = block_for_device("device/refresh");
        let original = mgr.held.get(&block_id).cloned().expect("block held");

        // Simulate a prior renew committing on NATS KV before a client timeout dropped the future.
        let external = PoolKvLeaseClient::bind(
            &broker.js,
            PoolLeaseConfig {
                bucket: "gnmi_block_leases".into(),
                pool_id: "pool-r".into(),
                owner_id: "rep-r:core-0".into(),
                ttl: Duration::from_secs(10),
                renew_interval: Duration::from_secs(2),
            },
        )
        .await?;
        let committed = external.renew(&original).await?;
        assert!(committed.revision > original.revision);

        // Held revision is stale, but entry is still owned by us with the same fencing token.
        tokio::time::sleep(Duration::from_millis(80)).await;
        let renew_lost = mgr.renew_due(&mask).await;
        assert!(
            renew_lost.is_empty(),
            "self-owned stale revision must refresh instead of self-revoking"
        );
        assert!(mgr.holds_block(block_id));
        assert!(mask.holds(block_id));
        let updated = mgr.held.get(&block_id).expect("still held");
        assert!(
            updated.revision > committed.revision,
            "expected revision {} > committed {}",
            updated.revision,
            committed.revision
        );
        let mut extra_acq = Vec::new();
        let mut extra_lost = Vec::new();
        mgr.take_pending(&mut extra_acq, &mut extra_lost);
        assert!(extra_acq.is_empty() && extra_lost.is_empty());

        mgr.release_all_with_deadline(Instant::now() + Duration::from_secs(5), &mask)
            .await;
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn credential_renewal_stall_does_not_starve_sibling_target_pubacks() -> Result<()> {
    use prost::Message;
    use serviceradar_gnmi_collector::batch::Route;
    use serviceradar_metric_proto::MetricBatch;
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{TcpListener, TcpStream};

    install_aws_lc();
    timeout(Duration::from_secs(30), async {
        let broker = Broker::start().await?;
        let metrics_stream = broker
            .js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into()],
                ..Default::default()
            })
            .await?;
        let desired_kv = broker
            .js
            .create_key_value(kv::Config {
                bucket: "serviceradar-gnmi-desired".into(),
                ..Default::default()
            })
            .await?;
        broker
            .js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                ..Default::default()
            })
            .await?;

        let subject_a = Route::new("default", "rep-s", "sr:stall-a")
            .map_err(anyhow::Error::msg)?
            .subject()
            .to_owned();
        let subject_b = Route::new("default", "rep-s", "sr:stall-b")
            .map_err(anyhow::Error::msg)?
            .subject()
            .to_owned();

        let proxy_listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let proxy_addr = proxy_listener.local_addr()?;
        let broker_addr = broker.addr;
        let a_in_flight = Arc::new(tokio::sync::Notify::new());
        let a_in_flight_flag = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let release_a_ack = Arc::new(tokio::sync::Notify::new());
        let a_ack_released = Arc::new(std::sync::atomic::AtomicBool::new(false));

        let proxy_task = {
            let subject_a = subject_a.clone();
            let a_in_flight = Arc::clone(&a_in_flight);
            let a_in_flight_flag = Arc::clone(&a_in_flight_flag);
            let release_a_ack = Arc::clone(&release_a_ack);
            let a_ack_released = Arc::clone(&a_ack_released);
            tokio::spawn(async move {
                loop {
                    let Ok((cli, _)) = proxy_listener.accept().await else {
                        break;
                    };
                    let Ok(srv) = TcpStream::connect(broker_addr).await else {
                        break;
                    };
                    let (cli_rd, cli_wr) = cli.into_split();
                    let (srv_rd, srv_wr) = srv.into_split();
                    let subject_a = subject_a.clone();
                    let a_in_flight = Arc::clone(&a_in_flight);
                    let a_in_flight_flag = Arc::clone(&a_in_flight_flag);
                    let release_a_ack = Arc::clone(&release_a_ack);
                    let a_ack_released = Arc::clone(&a_ack_released);
                    let held_reply = Arc::new(tokio::sync::Mutex::new(None::<String>));
                    let held_reply_c2s = Arc::clone(&held_reply);
                    let held_reply_s2c = Arc::clone(&held_reply);

                    tokio::spawn(async move {
                        let mut reader = BufReader::new(cli_rd);
                        let mut wr = srv_wr;
                        let mut line = String::new();
                        loop {
                            line.clear();
                            match reader.read_line(&mut line).await {
                                Ok(0) | Err(_) => break,
                                Ok(_) => {}
                            }
                            if let Some(rest) = line.strip_prefix("HPUB ") {
                                let parts: Vec<&str> = rest.split_whitespace().collect();
                                let subj = parts[0];
                                let reply = parts[1];
                                let total_len: usize = parts[3].parse().unwrap_or(0);
                                let mut payload = vec![0u8; total_len + 2];
                                if reader.read_exact(&mut payload).await.is_err() {
                                    break;
                                }
                                if subj == subject_a
                                    && !a_in_flight_flag.swap(true, Ordering::SeqCst)
                                {
                                    *held_reply_c2s.lock().await = Some(reply.to_owned());
                                    a_in_flight.notify_waiters();
                                }
                                if wr.write_all(line.as_bytes()).await.is_err()
                                    || wr.write_all(&payload).await.is_err()
                                {
                                    break;
                                }
                            } else if let Some(rest) = line.strip_prefix("PUB ") {
                                let parts: Vec<&str> = rest.split_whitespace().collect();
                                let len: usize =
                                    parts.last().and_then(|s| s.parse().ok()).unwrap_or(0);
                                let mut payload = vec![0u8; len + 2];
                                if reader.read_exact(&mut payload).await.is_err() {
                                    break;
                                }
                                if wr.write_all(line.as_bytes()).await.is_err()
                                    || wr.write_all(&payload).await.is_err()
                                {
                                    break;
                                }
                            } else if wr.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                        }
                    });

                    tokio::spawn(async move {
                        let mut reader = BufReader::new(srv_rd);
                        let mut wr = cli_wr;
                        let mut held_frame: Option<Vec<u8>> = None;
                        let mut line = String::new();
                        loop {
                            line.clear();
                            let release_fut = release_a_ack.notified();
                            tokio::pin!(release_fut);
                            let n = if held_frame.is_some() {
                                tokio::select! {
                                    biased;
                                    () = &mut release_fut => {
                                        if let Some(frame) = held_frame.take() {
                                            a_ack_released.store(true, Ordering::SeqCst);
                                            if wr.write_all(&frame).await.is_err() {
                                                break;
                                            }
                                        }
                                        continue;
                                    }
                                    r = reader.read_line(&mut line) => match r {
                                        Ok(n) => n,
                                        Err(_) => break,
                                    }
                                }
                            } else {
                                match reader.read_line(&mut line).await {
                                    Ok(n) => n,
                                    Err(_) => break,
                                }
                            };
                            if n == 0 {
                                break;
                            }
                            if let Some(rest) = line.strip_prefix("MSG ") {
                                let parts: Vec<&str> = rest.split_whitespace().collect();
                                let subj = parts[0];
                                let len: usize =
                                    parts.last().and_then(|s| s.parse().ok()).unwrap_or(0);
                                let mut payload = vec![0u8; len + 2];
                                if reader.read_exact(&mut payload).await.is_err() {
                                    break;
                                }
                                let is_held_a = held_reply_s2c
                                    .lock()
                                    .await
                                    .as_deref()
                                    .is_some_and(|r| r == subj);
                                if is_held_a && !a_ack_released.load(Ordering::SeqCst) {
                                    let mut frame = Vec::with_capacity(line.len() + payload.len());
                                    frame.extend_from_slice(line.as_bytes());
                                    frame.extend_from_slice(&payload);
                                    held_frame = Some(frame);
                                    continue;
                                }
                                if wr.write_all(line.as_bytes()).await.is_err()
                                    || wr.write_all(&payload).await.is_err()
                                {
                                    break;
                                }
                            } else if let Some(rest) = line.strip_prefix("HMSG ") {
                                let parts: Vec<&str> = rest.split_whitespace().collect();
                                let len: usize =
                                    parts.last().and_then(|s| s.parse().ok()).unwrap_or(0);
                                let mut payload = vec![0u8; len + 2];
                                if reader.read_exact(&mut payload).await.is_err() {
                                    break;
                                }
                                if wr.write_all(line.as_bytes()).await.is_err()
                                    || wr.write_all(&payload).await.is_err()
                                {
                                    break;
                                }
                            } else if wr.write_all(line.as_bytes()).await.is_err() {
                                break;
                            }
                        }
                    });
                }
            })
        };

        let (tx_a, rx_a) = mpsc::unbounded_channel();
        let (tx_b, rx_b) = mpsc::unbounded_channel();
        let peer_a = peer::start_scenario(peer::Scenario::AiFabricPush(Arc::new(
            std::sync::Mutex::new(Some(rx_a)),
        )))
        .await?;
        let peer_b = peer::start_scenario(peer::Scenario::AiFabricPush(Arc::new(
            std::sync::Mutex::new(Some(rx_b)),
        )))
        .await?;

        let stall_started = Arc::new(tokio::sync::Notify::new());
        let release_redeem = Arc::new(tokio::sync::Notify::new());
        let stall_done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stall_started_srv = Arc::clone(&stall_started);
        let release_redeem_srv = Arc::clone(&release_redeem);
        let stall_done_srv = Arc::clone(&stall_done);
        let grant_a_hits = Arc::new(AtomicUsize::new(0));
        let hits_srv = Arc::clone(&grant_a_hits);
        let responder_client = broker.client.clone();
        let mut redeem_sub = responder_client
            .subscribe(CREDENTIAL_REDEEM_SUBJECT)
            .await?;
        let redeem_task = tokio::spawn(async move {
            while let Some(msg) = redeem_sub.next().await {
                let req: serde_json::Value =
                    serde_json::from_slice(&msg.payload).unwrap_or_default();
                let grant_id = req["grant_id"].as_str().unwrap_or_default().to_owned();
                let ttl_ms = if grant_id == "grant-stall-a" {
                    let hit = hits_srv.fetch_add(1, Ordering::SeqCst);
                    if hit == 1 {
                        stall_started_srv.notify_waiters();
                        release_redeem_srv.notified().await;
                        stall_done_srv.store(true, Ordering::SeqCst);
                    }
                    2_000u64
                } else {
                    30_000u64
                };
                let now_ms = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_millis() as u64;
                let resp = RedeemedCredential {
                    ok: Some(true),
                    schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    grant_id: Some(grant_id),
                    device_uid: req["device_uid"].as_str().map(str::to_owned),
                    endpoint: req["endpoint"].as_str().map(str::to_owned),
                    expires_at: None,
                    username: Some("synth".into()),
                    password: Some("synth".into()),
                    token: None,
                    client_cert_ref: None,
                    tls_server_name: Some("localhost".into()),
                    verify_tls: Some(true),
                    client_cert_pem: None,
                    client_key_pem: None,
                    ca_pem: None,
                    expires_at_unix_ms: now_ms + ttl_ms,
                    ttl_ms: Some(ttl_ms),
                    revoked: false,
                    error: None,
                };
                if let Some(reply) = msg.reply {
                    let _ = responder_client
                        .publish(reply, serde_json::to_vec(&resp).unwrap().into())
                        .await;
                }
            }
        });

        let make_target = |dev: &str, ep: &str, ca: &str, grant: &str| DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-s".into(),
            partition_id: "default".into(),
            device_uid: dev.into(),
            connection_mode: TargetConnectMode::DialIn,
            endpoint: ep.into(),
            server_name: Some("localhost".into()),
            tunnel_target_id: None,
            tls: Some(TlsSpec {
                mode: "verify_ca".into(),
                ca_pem: Some(ca.into()),
                ca_pem_ref: None,
                require_alpn_h2: true,
            }),
            ca_pem: None,
            profile: DesiredProfile {
                max_points: Some(1),
                max_bytes: Some(4096),
                max_age_ms: Some(50),
                max_in_flight: Some(1),
                ..DesiredProfile::default()
            },
            block_id: None,
            enabled: true,
            credential_grant: Some(CredentialGrantRef {
                grant_id: grant.into(),
                secret_ref: Some("cred:s".into()),
                purpose: Some("gnmi_subscribe".into()),
                expires_at: None,
            }),
        };
        desired_kv
            .put(
                "pool.pool-s.target.a",
                serde_json::to_vec(&make_target(
                    "sr:stall-a",
                    &peer_a.addr.to_string(),
                    &peer_a.ca_pem,
                    "grant-stall-a",
                ))?
                .into(),
            )
            .await?;
        desired_kv
            .put(
                "pool.pool-s.target.b",
                serde_json::to_vec(&make_target(
                    "sr:stall-b",
                    &peer_b.addr.to_string(),
                    &peer_b.ca_pem,
                    "grant-stall-b",
                ))?
                .into(),
            )
            .await?;

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let shutdown_ctrl = shutdown_tx.clone();
        let cfg = DaemonConfig {
            pool_id: "pool-s".into(),
            replica_id: "rep-s".into(),
            nats_url: format!("nats://{proxy_addr}"),
            workers: 1,
            lease_ttl: Duration::from_secs(10),
            lease_renew_interval: Duration::from_secs(2),
            shutdown_drain_timeout: Duration::from_secs(3),
            self_telemetry_interval: Duration::from_secs(60),
            ..DaemonConfig::default()
        };
        let daemon_handle = std::thread::spawn(move || {
            CollectorDaemon::run_with_shutdown(cfg, shutdown_tx, shutdown_rx)
        });

        let make_update = |iface: &str, val: u64| {
            use serviceradar_gnmi_collector::gnmi::{
                Notification, Path, PathElem, TypedValue, Update,
                subscribe_response::Response as Body, typed_value::Value,
            };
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
                                key: [("name".into(), iface.into())].into_iter().collect(),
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

        timeout(Duration::from_secs(10), async {
            loop {
                if peer_a.subscribe_calls.load(Ordering::SeqCst) >= 1
                    && peer_b.subscribe_calls.load(Ordering::SeqCst) >= 1
                {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(25)).await;
            }
        })
        .await??;

        // Place target A in-flight with its PubAck held by the proxy so A holds
        // Publisher::io_owner when mid-stream credential renewal begins.
        let _ = tx_a.send(make_update("eth0", 1));
        timeout(Duration::from_secs(5), a_in_flight.notified())
            .await
            .context("target A never flushed HPUB before renewal")?;
        timeout(Duration::from_secs(5), stall_started.notified())
            .await
            .context("target A never entered credential renewal")?;
        assert!(a_in_flight_flag.load(Ordering::SeqCst));
        assert!(!a_ack_released.load(Ordering::SeqCst));
        assert!(!stall_done.load(Ordering::SeqCst));

        // Target B has max_in_flight=1 and max_points=1, so reaching batch #4 on
        // subject_b proves B consumed PubAcks 1..=3 while A's ticket and renewal remained stalled.
        for seq in 1..=4u64 {
            let _ = tx_b.send(make_update("eth1", seq));
        }
        timeout(Duration::from_millis(750), async {
            loop {
                if let Ok(raw) = metrics_stream
                    .get_last_raw_message_by_subject(&subject_b)
                    .await
                    && let Ok(batch) = MetricBatch::decode(raw.payload.as_ref())
                    && batch
                        .metrics
                        .first()
                        .and_then(|m| m.points.first())
                        .is_some_and(|p| p.raw_value == "4")
                {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(15)).await;
            }
        })
        .await
        .context("sibling target B stalled behind target A credential renewal")??;
        assert!(
            !stall_done.load(Ordering::SeqCst),
            "target B acknowledged publishes must complete before target A renewal is released"
        );
        assert!(
            !a_ack_released.load(Ordering::SeqCst),
            "target A ticket must still be unacknowledged while B completes acknowledged publishes"
        );

        release_redeem.notify_waiters();
        release_a_ack.notify_waiters();
        let _ = shutdown_ctrl.send(true);
        let _ = tokio::task::spawn_blocking(move || daemon_handle.join()).await?;
        redeem_task.abort();
        proxy_task.abort();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn desired_watcher_bind_delivers_existing_targets_and_live_updates() -> Result<()> {
    use serviceradar_gnmi_collector::desired::{DesiredEvent, DesiredWatcher};

    install_aws_lc();
    timeout(Duration::from_secs(10), async {
        let broker = Broker::start().await?;
        let desired_kv = broker
            .js
            .create_key_value(kv::Config {
                bucket: "serviceradar-gnmi-desired".into(),
                ..Default::default()
            })
            .await?;

        let mut target = DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-bind".into(),
            partition_id: "default".into(),
            device_uid: "sr:bind-dev-01".into(),
            connection_mode: TargetConnectMode::DialIn,
            endpoint: "127.0.0.1:57400".into(),
            server_name: Some("localhost".into()),
            tunnel_target_id: None,
            tls: None,
            ca_pem: None,
            profile: DesiredProfile::default(),
            block_id: None,
            enabled: true,
            credential_grant: None,
        };
        desired_kv
            .put(
                "pool.pool-bind.target.dev1",
                serde_json::to_vec(&target)?.into(),
            )
            .await?;

        let mut watcher =
            DesiredWatcher::bind(&broker.js, "serviceradar-gnmi-desired", "pool-bind").await?;

        match timeout(Duration::from_secs(2), watcher.next_event())
            .await
            .context("timed out waiting for pre-existing target from DesiredWatcher::bind")?
        {
            Some(DesiredEvent::Upsert {
                key, target: got, ..
            }) => {
                assert_eq!(key, "pool.pool-bind.target.dev1");
                assert_eq!(got.device_uid, "sr:bind-dev-01");
                assert_eq!(got.revision, 1);
            }
            other => anyhow::bail!("expected initial Upsert from bind, got {other:?}"),
        }

        target.revision = 2;
        desired_kv
            .put(
                "pool.pool-bind.target.dev1",
                serde_json::to_vec(&target)?.into(),
            )
            .await?;

        match timeout(Duration::from_secs(2), watcher.next_event())
            .await
            .context("timed out waiting for live update from DesiredWatcher::bind")?
        {
            Some(DesiredEvent::Upsert {
                key, target: got, ..
            }) => {
                assert_eq!(key, "pool.pool-bind.target.dev1");
                assert_eq!(got.revision, 2);
            }
            other => anyhow::bail!("expected live Upsert from bind, got {other:?}"),
        }

        Ok(())
    })
    .await?
}
