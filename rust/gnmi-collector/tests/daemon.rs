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
            name.eq_ignore_ascii_case("Sr-Otlp-Signal")
                || name.eq_ignore_ascii_case("Content-Type")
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

#[tokio::test]
async fn gnmidialout_grpctunnel_mtls_gates_on_lease_and_streams_reverse_subscribe() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let broker = Broker::start().await?;
        let mut metrics_stream = broker
            .js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into()],
                ..Default::default()
            })
            .await?;
        let publisher = Publisher::connect(PublisherConfig::plain(broker.addr))
            .await
            .map_err(anyhow::Error::msg)?;

        // Generate synthetic mTLS CA + server cert + client cert.
        let mut ca_params = CertificateParams::new(Vec::<String>::new())?;
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);

        let srv_key = KeyPair::generate()?;
        let srv_cert =
            CertificateParams::new(vec!["localhost".into()])?.signed_by(&srv_key, &issuer)?;
        let cli_key = KeyPair::generate()?;
        let cli_cert = CertificateParams::new(vec!["leaf01.tunnel.example.com".into()])?
            .signed_by(&cli_key, &issuer)?;
        let other_key = KeyPair::generate()?;
        let other_cert = CertificateParams::new(vec!["other-leaf.tunnel.example.com".into()])?
            .signed_by(&other_key, &issuer)?;

        let dialout_tls = DialOutTlsConfig {
            client_ca_pem: ca_cert.pem().into_bytes(),
            server_cert_pem: srv_cert.pem().into_bytes(),
            server_key_pem: srv_key.serialize_pem().into_bytes(),
        };

        let listener_addr = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let lease_mask = Arc::new(LeaseOwnershipMask::new());
        let target_index = Arc::new(DialOutTargetIndex::new());
        let (worker_tx, mut worker_rx) = mpsc::channel::<DialOutArrival>(16);
        let (stop_tx, stop_rx) = watch::channel(false);

        let dev_uid = "sr:synthetic-dialout-01";
        let tunnel_target_id = "leaf01.tunnel.example.com";
        let block = block_for_device(dev_uid);

        let dialout_desired = DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-a".into(),
            partition_id: "rack.a".into(),
            device_uid: dev_uid.into(),
            connection_mode: TargetConnectMode::DialOutGrpctunnel,
            endpoint: String::new(),
            server_name: None,
            tunnel_target_id: Some(tunnel_target_id.into()),
            tls: None,
            ca_pem: None,
            profile: DesiredProfile {
                preset: Some(ProfilePreset::AiFabricFull),
                ..Default::default()
            },
            block_id: Some(block),
            enabled: true,
            credential_grant: None,
        };
        target_index.upsert("pool.pool-a.target.dialout-01", &dialout_desired);

        let server_task = tokio::spawn(run_dialout_listener(
            listener_addr,
            dialout_tls,
            Arc::clone(&lease_mask),
            Arc::clone(&target_index),
            vec![worker_tx],
            stop_rx,
        ));
        sleep(Duration::from_millis(50)).await;

        let client_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()))
            .identity(Identity::from_pem(cli_cert.pem(), cli_key.serialize_pem()));
        let tunnel_ch: Channel = Endpoint::from_shared(format!("https://{listener_addr}"))?
            .tls_config(client_tls)?
            .connect()
            .await?;

        let mut tunnel_client = TunnelClient::new(tunnel_client_channel(tunnel_ch.clone()));
        let (reg_tx, reg_rx) = mpsc::channel::<RegisterOp>(16);
        let mut reg_stream = tunnel_client
            .register(ReceiverStream::new(reg_rx))
            .await?
            .into_inner();

        // 0. Unknown tunnel_target_id MUST be rejected even if local lease exists.
        reg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: "unknown-tunnel-id".into(),
                    target_type: "GNMI_GNOI".into(),
                    error: String::new(),
                })),
            })
            .await?;
        let resp0 = reg_stream.message().await?.expect("unknown response");
        match resp0.registration {
            Some(Registration::Target(t)) => assert!(!t.accept, "unknown tunnel_target_id must be rejected"),
            other => panic!("unexpected registration {other:?}"),
        }

        // 1. Without local lease ownership -> Target Add MUST be rejected (accept=false) & NO arrival!
        reg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: tunnel_target_id.into(),
                    target_type: "GNMI_GNOI".into(),
                    error: String::new(),
                })),
            })
            .await?;
        let resp1 = reg_stream.message().await?.expect("target response");
        match resp1.registration {
            Some(Registration::Target(t)) => assert!(!t.accept, "unleased target must be rejected"),
            other => panic!("unexpected registration {other:?}"),
        }
        assert!(worker_rx.try_recv().is_err());

        // 2. Unauthorized client cert signed by same CA is rejected on Register even when leased.
        lease_mask.set_for(block, Duration::from_secs(30));
        let other_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()))
            .identity(Identity::from_pem(
                other_cert.pem(),
                other_key.serialize_pem(),
            ));
        let other_ch: Channel = Endpoint::from_shared(format!("https://{listener_addr}"))?
            .tls_config(other_tls)?
            .connect()
            .await?;
        let mut other_client = TunnelClient::new(other_ch);
        let (oreg_tx, oreg_rx) = mpsc::channel::<RegisterOp>(8);
        let mut oreg_stream = other_client
            .register(ReceiverStream::new(oreg_rx))
            .await?
            .into_inner();
        oreg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: tunnel_target_id.into(),
                    target_type: "GNMI_GNOI".into(),
                    error: String::new(),
                })),
            })
            .await?;
        let oresp = oreg_stream.message().await?.expect("unauth target resp");
        match oresp.registration {
            Some(Registration::Target(t)) => {
                assert!(!t.accept, "wrong SAN peer must be rejected")
            }
            other => panic!("unexpected registration {other:?}"),
        }

        // 2b. Expired lease rejects registration even without explicit clear().
        lease_mask.set_for(block, Duration::from_millis(10));
        sleep(Duration::from_millis(25)).await;
        reg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: tunnel_target_id.into(),
                    target_type: "GNMI_GNOI".into(),
                    error: String::new(),
                })),
            })
            .await?;
        let exp_resp = reg_stream.message().await?.expect("expired lease resp");
        match exp_resp.registration {
            Some(Registration::Target(t)) => {
                assert!(!t.accept, "expired block lease must reject dial-out")
            }
            other => panic!("unexpected registration {other:?}"),
        }

        // 2c. Deleting desired target between Register and Tunnel fails closed on Tunnel.
        lease_mask.set_for(block, Duration::from_secs(30));
        reg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: tunnel_target_id.into(),
                    target_type: "GNMI_GNOI".into(),
                    error: String::new(),
                })),
            })
            .await?;
        let _ = reg_stream.message().await?.expect("target accept");
        let stale_sess = reg_stream.message().await?.expect("session request");
        let stale_tag = match stale_sess.registration {
            Some(Registration::Session(s)) => s.tag,
            other => panic!("expected Session request, got {other:?}"),
        };
        target_index.remove_by_key("pool.pool-a.target.dialout-01");
        let (stx, srx) = mpsc::channel::<Data>(4);
        stx.send(Data {
            tag: stale_tag,
            data: Bytes::new(),
            close: false,
        })
        .await?;
        assert!(
            tunnel_client.tunnel(ReceiverStream::new(srx)).await.is_err(),
            "deleted target between Register and Tunnel must fail closed"
        );
        target_index.upsert("pool.pool-a.target.dialout-01", &dialout_desired);

        // 3. Re-add on lease owner -> Session tag issued -> open Tunnel -> resolved device_uid + reverse Subscribe!
        reg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: tunnel_target_id.into(),
                    target_type: "GNMI_GNOI".into(),
                    error: String::new(),
                })),
            })
            .await?;
        let resp2 = reg_stream.message().await?.expect("target accept");
        match resp2.registration {
            Some(Registration::Target(t)) => assert!(t.accept, "leased target must be accepted"),
            other => panic!("unexpected registration {other:?}"),
        }
        let session_op = reg_stream.message().await?.expect("session request");
        let tag = match session_op.registration {
            Some(Registration::Session(s)) => s.tag,
            other => panic!("expected Session request, got {other:?}"),
        };

        // Switch opens Tunnel stream and attaches synthetic gNMI server over duplex stream.
        let (data_tx, data_rx) = mpsc::channel::<Data>(64);
        data_tx
            .send(Data {
                tag,
                data: Bytes::new(),
                close: false,
            })
            .await?;
        let mut tunnel_data_stream = tunnel_client
            .tunnel(ReceiverStream::new(data_rx))
            .await?
            .into_inner();

        let (switch_io, bridge_io) = tokio::io::duplex(256 * 1024);
        let bridge_handle = tokio::spawn(async move {
            let (mut reader, mut writer) = tokio::io::split(bridge_io);
            let mut buf = vec![0u8; 16 * 1024];
            loop {
                tokio::select! {
                    msg = tunnel_data_stream.message() => match msg {
                        Ok(Some(d)) => {
                            if !d.data.is_empty() && writer.write_all(&d.data).await.is_err() {
                                break;
                            }
                            if d.close {
                                let _ = writer.shutdown().await;
                                break;
                            }
                        }
                        _ => break,
                    },
                    n = reader.read(&mut buf) => match n {
                        Ok(0) | Err(_) => {
                            let _ = data_tx.send(Data { tag, data: Bytes::new(), close: true }).await;
                            break;
                        }
                        Ok(n) => {
                            if data_tx.send(Data { tag, data: Bytes::copy_from_slice(&buf[..n]), close: false }).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            }
        });

        let gnmi_srv_task = tokio::spawn(async move {
            struct DuplexConn(tokio::io::DuplexStream);
            impl tonic::transport::server::Connected for DuplexConn {
                type ConnectInfo = ();
                fn connect_info(&self) -> Self::ConnectInfo {}
            }
            impl tokio::io::AsyncRead for DuplexConn {
                fn poll_read(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                    buf: &mut tokio::io::ReadBuf<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_read(cx, buf)
                }
            }
            impl tokio::io::AsyncWrite for DuplexConn {
                fn poll_write(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                    buf: &[u8],
                ) -> std::task::Poll<std::io::Result<usize>> {
                    std::pin::Pin::new(&mut self.0).poll_write(cx, buf)
                }
                fn poll_flush(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_flush(cx)
                }
                fn poll_shutdown(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_shutdown(cx)
                }
            }
            let incoming = tokio_stream::once(Ok::<_, std::io::Error>(DuplexConn(switch_io)));
            let _ = Server::builder()
                .add_service(peer::make_gnmi_service(peer::Scenario::AiFabricFull))
                .serve_with_incoming(incoming)
                .await;
        });

        let arrival = worker_rx.recv().await.expect("dialout arrival");
        assert_eq!(arrival.device_uid, dev_uid);

        let compiled =
            CompiledProfile::from_preset(ProfilePreset::AiFabricFull, Duration::from_secs(1))?;
        let route =
            serviceradar_gnmi_collector::batch::Route::new("rack.a", "collector-1", dev_uid)
                .map_err(anyhow::Error::msg)?;
        let channel = attach_dialout_channel(
            arrival.tunnel_io,
            compiled.stream_window_bytes,
            compiled.connection_window_bytes,
        )
        .await?;
        let mut sub = Subscription::open_on_channel(
            channel,
            None,
            route,
            compiled,
            Duration::from_secs(5),
        )
        .await?;

        let mut stored_batches = 0usize;
        for _ in 0..8 {
            match sub.step(&publisher, "metrics").await? {
                Event::Stored { .. } => stored_batches += 1,
                Event::Synchronized => break,
                Event::NotificationEvent { .. } | Event::Gap { .. } => {}
            }
        }
        assert!(stored_batches >= 1);
        assert!(metrics_stream.info().await?.state.messages >= 1);

        let _ = stop_tx.send(true);
        sub.close(&publisher);
        gnmi_srv_task.abort();
        bridge_handle.abort();
        server_task.abort();
        Ok(())
    })
    .await?
}

fn tunnel_client_channel(ch: Channel) -> Channel {
    ch
}

#[tokio::test]
async fn gnmidialout_worker_lifecycle_redeems_credentials_and_recovers_on_rotation() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(25), async {
        let broker = Broker::start().await?;
        let mut metrics_stream = broker
            .js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into()],
                ..Default::default()
            })
            .await?;
        let _events_stream = broker
            .js
            .create_stream(stream::Config {
                name: "events".into(),
                subjects: vec!["events.ocsf.>".into()],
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
        let _lease_kv = broker
            .js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                ..Default::default()
            })
            .await?;

        let cert_dir = tempfile::tempdir()?;
        let mut ca_params = CertificateParams::new(Vec::<String>::new())?;
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);

        let srv_key = KeyPair::generate()?;
        let srv_cert =
            CertificateParams::new(vec!["localhost".into()])?.signed_by(&srv_key, &issuer)?;
        let cli_key = KeyPair::generate()?;
        let cli_cert = CertificateParams::new(vec!["leaf-worker.tunnel.example.com".into()])?
            .signed_by(&cli_key, &issuer)?;

        let ca_path = cert_dir.path().join("ca.pem");
        let srv_cert_path = cert_dir.path().join("srv.pem");
        let srv_key_path = cert_dir.path().join("srv.key");
        std::fs::write(&ca_path, ca_cert.pem())?;
        std::fs::write(&srv_cert_path, srv_cert.pem())?;
        std::fs::write(&srv_key_path, srv_key.serialize_pem())?;

        let listener_addr = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let dev_uid = "sr:synthetic-dialout-worker-01";
        let tunnel_target_id = "leaf-worker.tunnel.example.com";

        let mut desired = DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-d".into(),
            partition_id: "rack.d".into(),
            device_uid: dev_uid.into(),
            connection_mode: TargetConnectMode::DialOutGrpctunnel,
            endpoint: String::new(),
            server_name: None,
            tunnel_target_id: Some(tunnel_target_id.into()),
            tls: None,
            ca_pem: None,
            profile: DesiredProfile {
                preset: Some(ProfilePreset::AiFabricFull),
                max_points: Some(16),
                max_age_ms: Some(50),
                ..Default::default()
            },
            block_id: Some(block_for_device(dev_uid)),
            enabled: true,
            credential_grant: Some(CredentialGrantRef {
                grant_id: "grant-do-1".into(),
                secret_ref: Some("cred:do-1".into()),
                purpose: Some("gnmi_subscribe".into()),
                expires_at: None,
            }),
        };
        desired_kv
            .put(
                "pool.pool-d.target.dialout-worker-01",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        // Mock credential responder that rotates password on grant-do-2 to trigger Subscribe reopen on live tunnel.
        let mut redeem_sub = broker.client.subscribe(CREDENTIAL_REDEEM_SUBJECT).await?;
        let nats_srv = broker.client.clone();
        let redeem_task = tokio::spawn(async move {
            while let Some(msg) = redeem_sub.next().await {
                let req_json: serde_json::Value =
                    serde_json::from_slice(&msg.payload).expect("redeem JSON");
                let grant_id = req_json["grant_id"].as_str().unwrap_or_default().to_owned();
                let pass = if grant_id == "grant-do-2" {
                    "rotated-secret-pw"
                } else {
                    "initial-secret-pw"
                };
                let resp = RedeemedCredential {
                    ok: Some(true),
                    schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    grant_id: Some(grant_id),
                    device_uid: Some(dev_uid.into()),
                    endpoint: Some(String::new()),
                    expires_at: None,
                    username: Some("netops".into()),
                    password: Some(pass.into()),
                    token: None,
                    client_cert_ref: None,
                    tls_server_name: None,
                    verify_tls: Some(true),
                    client_cert_pem: None,
                    client_key_pem: None,
                    ca_pem: None,
                    expires_at_unix_ms: 0,
                    ttl_ms: Some(10_000),
                    revoked: false,
                    error: None,
                };
                if let Some(reply) = msg.reply {
                    let _ = nats_srv
                        .publish(reply, serde_json::to_vec(&resp).unwrap().into())
                        .await;
                }
            }
        });

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let shutdown_ctrl = shutdown_tx.clone();
        let cfg = DaemonConfig {
            pool_id: "pool-d".into(),
            replica_id: "collector-d1".into(),
            nats_url: format!("nats://{}", broker.addr),
            desired_bucket: "serviceradar-gnmi-desired".into(),
            lease_bucket: "gnmi_block_leases".into(),
            metrics_stream: "metrics".into(),
            partition: "rack.d".into(),
            workers: 1,
            dialout_listen_addr: Some(listener_addr),
            dialout_ca_file: Some(ca_path.to_string_lossy().into_owned()),
            dialout_cert_file: Some(srv_cert_path.to_string_lossy().into_owned()),
            dialout_key_file: Some(srv_key_path.to_string_lossy().into_owned()),
            lease_ttl: Duration::from_secs(10),
            lease_renew_interval: Duration::from_secs(2),
            shutdown_drain_timeout: Duration::from_secs(3),
            self_telemetry_interval: Duration::from_secs(30),
            ..DaemonConfig::default()
        };
        let daemon_handle = std::thread::spawn(move || {
            CollectorDaemon::run_with_shutdown(cfg, shutdown_tx, shutdown_rx)
        });

        // Connect switch mTLS client once listener is up and lease is acquired.
        let client_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()))
            .identity(Identity::from_pem(cli_cert.pem(), cli_key.serialize_pem()));
        let tunnel_ch: Channel = timeout(Duration::from_secs(10), async {
            loop {
                if let Ok(ch) = Endpoint::from_shared(format!("https://{listener_addr}"))?
                    .tls_config(client_tls.clone())?
                    .connect()
                    .await
                {
                    break Ok::<_, anyhow::Error>(ch);
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        let mut tunnel_client = TunnelClient::new(tunnel_ch);
        let (reg_tx, reg_rx) = mpsc::channel::<RegisterOp>(16);
        let mut reg_stream = tunnel_client
            .register(ReceiverStream::new(reg_rx))
            .await?
            .into_inner();

        let tag = timeout(Duration::from_secs(10), async {
            loop {
                reg_tx
                    .send(RegisterOp {
                        registration: Some(Registration::Target(Target {
                            op: TargetOp::Add as i32,
                            accept: false,
                            target: tunnel_target_id.into(),
                            target_type: "GNMI_GNOI".into(),
                            error: String::new(),
                        })),
                    })
                    .await?;
                let resp = reg_stream.message().await?.expect("register resp");
                if let Some(Registration::Target(t)) = resp.registration
                    && t.accept
                {
                    let sess = reg_stream.message().await?.expect("session resp");
                    if let Some(Registration::Session(s)) = sess.registration {
                        break Ok::<_, anyhow::Error>(s.tag);
                    }
                }
                sleep(Duration::from_millis(100)).await;
            }
        })
        .await??;

        let (data_tx, data_rx) = mpsc::channel::<Data>(64);
        data_tx
            .send(Data {
                tag,
                data: Bytes::new(),
                close: false,
            })
            .await?;
        let mut tunnel_data_stream = tunnel_client
            .tunnel(ReceiverStream::new(data_rx))
            .await?
            .into_inner();

        let (switch_io, bridge_io) = tokio::io::duplex(256 * 1024);
        let bridge_handle = tokio::spawn(async move {
            let (mut reader, mut writer) = tokio::io::split(bridge_io);
            let mut buf = vec![0u8; 16 * 1024];
            loop {
                tokio::select! {
                    msg = tunnel_data_stream.message() => match msg {
                        Ok(Some(d)) => {
                            if !d.data.is_empty() && writer.write_all(&d.data).await.is_err() {
                                break;
                            }
                            if d.close {
                                let _ = writer.shutdown().await;
                                break;
                            }
                        }
                        _ => break,
                    },
                    n = reader.read(&mut buf) => match n {
                        Ok(0) | Err(_) => {
                            let _ = data_tx.send(Data { tag, data: Bytes::new(), close: true }).await;
                            break;
                        }
                        Ok(n) => {
                            if data_tx.send(Data { tag, data: Bytes::copy_from_slice(&buf[..n]), close: false }).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            }
        });

        let sub_calls = Arc::new(AtomicUsize::new(0));
        let sub_calls_srv = Arc::clone(&sub_calls);
        let gnmi_srv_task = tokio::spawn(async move {
            struct DuplexConn(tokio::io::DuplexStream);
            impl tonic::transport::server::Connected for DuplexConn {
                type ConnectInfo = ();
                fn connect_info(&self) -> Self::ConnectInfo {}
            }
            impl tokio::io::AsyncRead for DuplexConn {
                fn poll_read(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                    buf: &mut tokio::io::ReadBuf<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_read(cx, buf)
                }
            }
            impl tokio::io::AsyncWrite for DuplexConn {
                fn poll_write(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                    buf: &[u8],
                ) -> std::task::Poll<std::io::Result<usize>> {
                    std::pin::Pin::new(&mut self.0).poll_write(cx, buf)
                }
                fn poll_flush(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_flush(cx)
                }
                fn poll_shutdown(
                    mut self: std::pin::Pin<&mut Self>,
                    cx: &mut std::task::Context<'_>,
                ) -> std::task::Poll<std::io::Result<()>> {
                    std::pin::Pin::new(&mut self.0).poll_shutdown(cx)
                }
            }
            let incoming = tokio_stream::once(Ok::<_, std::io::Error>(DuplexConn(switch_io)));
            let _ = Server::builder()
                .add_service(peer::make_gnmi_service_counted(
                    peer::Scenario::AiFabricFull,
                    sub_calls_srv,
                ))
                .serve_with_incoming(incoming)
                .await;
        });

        // Wait for initial dial-out Subscribe + metrics storage.
        timeout(Duration::from_secs(10), async {
            loop {
                if sub_calls.load(Ordering::SeqCst) >= 1
                    && metrics_stream.info().await?.state.messages >= 1
                {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        // Profile update (sample interval) on the live dial-out target restarts Subscribe
        // while keeping the underlying mTLS HTTP/2 tunnel open (TunnelCloseGuard disarmed).
        desired.revision = 2;
        desired.profile.sample_interval_ms = Some(200);
        desired_kv
            .put(
                "pool.pool-d.target.dialout-worker-01",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        timeout(Duration::from_secs(10), async {
            loop {
                if sub_calls.load(Ordering::SeqCst) >= 2 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;
        assert!(
            !bridge_handle.is_finished(),
            "live dial-out tunnel must stay open across profile update"
        );

        // Rotate credential material via KV -> dial-out worker reopens Subscribe on the live tunnel.
        desired.revision = 3;
        desired.credential_grant = Some(CredentialGrantRef {
            grant_id: "grant-do-2".into(),
            secret_ref: Some("cred:do-2".into()),
            purpose: Some("gnmi_subscribe".into()),
            expires_at: None,
        });
        desired_kv
            .put(
                "pool.pool-d.target.dialout-worker-01",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        timeout(Duration::from_secs(10), async {
            loop {
                if sub_calls.load(Ordering::SeqCst) >= 3 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        let _ = shutdown_ctrl.send(true);
        let _ = tokio::task::spawn_blocking(move || daemon_handle.join()).await?;
        gnmi_srv_task.abort();
        bridge_handle.abort();
        redeem_task.abort();
        Ok(())
    })
    .await?
}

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
    install_aws_lc();
    timeout(Duration::from_secs(30), async {
        let broker = Broker::start().await?;
        let mut metrics_stream = broker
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
        let stall_done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stall_started_srv = Arc::clone(&stall_started);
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
                        sleep(Duration::from_millis(600)).await;
                        stall_done_srv.store(true, Ordering::SeqCst);
                    }
                    800u64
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
            nats_url: format!("nats://{}", broker.addr),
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

        // Wait until both targets have subscribed.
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

        // Wait until target A enters its 600ms mid-stream renewal stall.
        let _ = tx_a.send(make_update("eth0", 1));
        stall_started.notified().await;
        let baseline_msgs = metrics_stream.info().await?.state.messages;
        assert!(!stall_done.load(Ordering::SeqCst));

        // While target A's renewal is stalled, sibling target B must publish and receive PubAcks promptly.
        for seq in 1..=3u64 {
            let _ = tx_b.send(make_update("eth1", seq));
        }
        timeout(Duration::from_millis(400), async {
            loop {
                let msgs = metrics_stream.info().await?.state.messages;
                if msgs >= baseline_msgs + 3 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(15)).await;
            }
        })
        .await
        .context("sibling target B stalled behind target A credential renewal")??;
        assert!(
            !stall_done.load(Ordering::SeqCst),
            "target B PubAcks must complete BEFORE target A's 600ms renewal stall ends"
        );

        let _ = shutdown_ctrl.send(true);
        let _ = tokio::task::spawn_blocking(move || daemon_handle.join()).await?;
        redeem_task.abort();
        Ok(())
    })
    .await?
}
