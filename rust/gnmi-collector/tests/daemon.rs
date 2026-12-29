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
use futures::StreamExt;
use jetstream_push::{Publisher, PublisherConfig};
use rcgen::{BasicConstraints, CertificateParams, IsCa, Issuer, KeyPair};
use serviceradar_gnmi_collector::{
    CapabilitiesReport, CompiledProfile, Event, ProfilePreset, Subscription,
    client::probe_capabilities,
    credentials::{CREDENTIAL_REDEEM_SCHEMA_V1, CREDENTIAL_REDEEM_SUBJECT, RedeemedCredential},
    desired::{DESIRED_SCHEMA_V1, DesiredProfile, DesiredTarget, TargetConnectMode},
    dialout::{DialOutArrival, DialOutTlsConfig, run_dialout_listener},
    grpctunnel::{
        Data, RegisterOp, Target, register_op::Registration, target::TargetOp,
        tunnel_client::TunnelClient,
    },
    leases::{
        LeaseError, LeaseOwnershipMask, PoolKvLeaseClient, PoolLeaseConfig, PoolLeaseManager,
        block_for_device, block_lease_key,
    },
    ocsf::OCSF_EVENT_SUBJECT,
    runtime::{CollectorDaemon, DaemonConfig, ProbeRequest, handle_probe_message, probe_subject},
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

#[tokio::test]
async fn desired_watcher_credential_renewal_revocation_and_ai_fabric_pipeline() -> Result<()> {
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
        let mut events_stream = broker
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
        let lease_kv = broker
            .js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                ..Default::default()
            })
            .await?;

        let target = peer::start_scenario(peer::Scenario::AiFabricFull).await?;

        // Mock credential redemption responder with 400ms TTL (renews <= 200ms), revoking on 3rd call.
        let redeem_calls = Arc::new(AtomicUsize::new(0));
        let redeem_calls_srv = Arc::clone(&redeem_calls);
        let mut redeem_sub = broker.client.subscribe(CREDENTIAL_REDEEM_SUBJECT).await?;
        let nats_srv = broker.client.clone();
        let redeem_task = tokio::spawn(async move {
            while let Some(msg) = redeem_sub.next().await {
                let count = redeem_calls_srv.fetch_add(1, Ordering::SeqCst) + 1;
                let resp = RedeemedCredential {
                    schema_version: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    username: Some("netops".into()),
                    password: Some("synthetic-secret-pw".into()),
                    token: None,
                    client_cert_pem: None,
                    client_key_pem: None,
                    ca_pem: None,
                    expires_at_unix_ms: 0,
                    ttl_ms: Some(400),
                    revoked: count >= 3,
                };
                if let Some(reply) = msg.reply {
                    let _ = nats_srv
                        .publish(reply, serde_json::to_vec(&resp).unwrap().into())
                        .await;
                }
            }
        });

        let ca_pem = target.ca_pem.clone();
        let desired = DesiredTarget {
            schema_version: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-a".into(),
            partition: "rack.a".into(),
            device_uid: "device/ai-1".into(),
            endpoint: target.addr.to_string(),
            tls_server_name: Some("localhost".into()),
            ca_pem: Some(ca_pem),
            mode: TargetConnectMode::DialIn,
            enabled: true,
            credential_grant: Some("grant-ai-1".into()),
            profile: DesiredProfile {
                preset: Some(ProfilePreset::AiFabricFull),
                sample_interval_ms: Some(500),
                max_points: Some(16),
                max_bytes: Some(64 * 1024),
                max_age_ms: Some(50),
                ..Default::default()
            },
        };
        desired_kv
            .put(
                "pool.pool-a.target.device-ai-1",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let shutdown_tx_ctrl = shutdown_tx.clone();
        let cfg = DaemonConfig {
            pool_id: "pool-a".into(),
            replica_id: "collector-1".into(),
            nats_url: format!("nats://{}", broker.addr),
            desired_bucket: "serviceradar-gnmi-desired".into(),
            lease_bucket: "gnmi_block_leases".into(),
            metrics_stream: "metrics".into(),
            partition: "rack.a".into(),
            workers: 1,
            lease_ttl: Duration::from_secs(10),
            lease_renew_interval: Duration::from_secs(2),
            shutdown_drain_timeout: Duration::from_secs(3),
            self_telemetry_interval: Duration::from_millis(250),
            ..DaemonConfig::default()
        };
        let daemon_handle = std::thread::spawn(move || {
            CollectorDaemon::run_with_shutdown(cfg, shutdown_tx, shutdown_rx)
        });

        // Wait until metrics + proactive credential renewal + revocation event all complete.
        timeout(Duration::from_secs(15), async {
            loop {
                let m_count = metrics_stream.info().await?.state.messages;
                let e_count = events_stream.info().await?.state.messages;
                let redeems = redeem_calls.load(Ordering::SeqCst);
                if m_count >= 1 && e_count >= 2 && redeems >= 3 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        // Validate every published MetricBatch through telemetry-writer §5!
        let reg = SnapshotRegistry::new();
        let ctx = serviceradar_telemetry_writer::transforms::TransformContext {
            snapshots: &reg,
            starrocks_enabled: true,
            msg_idx: 0,
        };
        let mut arena = ScratchArena::with_defaults();
        let m_info = metrics_stream.info().await?;
        let mut saw_ai_fabric = false;
        for seq in 1..=m_info.state.last_sequence {
            if let Ok(raw) = metrics_stream.get_raw_message(seq).await {
                let mut sinks = writer_sinks();
                let mut outputs = TransformOutputs::default();
                let view = MessageView {
                    subject: raw.subject.as_str(),
                    payload: &raw.payload,
                    nats_msg_id: raw.headers.get("Nats-Msg-Id").map(|v| v.as_str()),
                    stream: "metrics",
                    stream_seq: seq,
                    ingest_identity: "",
                    ingest_agent_id: "",
                    ingest_partition: "",
                    log_schema: None,
                    content_type: None,
                    otlp_signal: None,
                    leaf_source: None,
                    late_admission_grant: None,
                    edge_transport_provenance: None,
                    reply_to: None,
                    ruleset_id: None,
                    received_at_us: 1_800_000_000_000_000,
                };
                let outcome = transform_metrics(&view, &ctx, &mut arena, &mut sinks, &mut outputs)?;
                assert_eq!(outcome, TransformOutcome::Stored);
                if raw.subject.as_str().contains("ZGV2aWNlL2FpLTE") {
                    saw_ai_fabric = true;
                }
            }
        }
        assert!(
            saw_ai_fabric,
            "expected AiFabricFull batch in metrics stream"
        );

        // Validate published OCSF v1.7.0 events through telemetry-writer transform_events!
        let e_info = events_stream.info().await?;
        let mut saw_4001 = false;
        let mut saw_1008 = false;
        for seq in 1..=e_info.state.last_sequence {
            if let Ok(raw) = events_stream.get_raw_message(seq).await {
                assert_eq!(raw.subject.as_str(), OCSF_EVENT_SUBJECT);
                let val: serde_json::Value = serde_json::from_slice(&raw.payload)?;
                if val["class_uid"] == 4001 {
                    saw_4001 = true;
                }
                if val["class_uid"] == 1008 {
                    saw_1008 = true;
                }
                let mut sinks = writer_sinks();
                let mut outputs = TransformOutputs::default();
                let view = MessageView {
                    subject: raw.subject.as_str(),
                    payload: &raw.payload,
                    nats_msg_id: None,
                    stream: "events",
                    stream_seq: seq,
                    ingest_identity: "",
                    ingest_agent_id: "",
                    ingest_partition: "",
                    log_schema: None,
                    content_type: None,
                    otlp_signal: None,
                    leaf_source: None,
                    late_admission_grant: None,
                    edge_transport_provenance: None,
                    reply_to: None,
                    ruleset_id: None,
                    received_at_us: 1_800_000_000_000_000,
                };
                let outcome = transform_events(
                    DatasetId::Events,
                    &view,
                    &ctx,
                    &mut arena,
                    &mut sinks,
                    &mut outputs,
                )?;
                assert_eq!(outcome, TransformOutcome::Stored);
            }
        }
        assert!(
            saw_4001 && saw_1008,
            "expected both 4001 and 1008 OCSF events"
        );

        // Graceful shutdown closes sessions and writes handoff_requested: true in gnmi_block_leases.
        let _ = shutdown_tx_ctrl.send(true);
        let _ = tokio::task::spawn_blocking(move || daemon_handle.join()).await?;
        let block = desired.block_id();
        let lease_entry = lease_kv
            .entry(block_lease_key("pool-a", block))
            .await?
            .expect("lease entry present");
        let record: serviceradar_gnmi_collector::leases::BlockLeaseRecord =
            serde_json::from_slice(&lease_entry.value)?;
        assert!(
            record.handoff_requested,
            "shutdown must release lease handoff"
        );
        redeem_task.abort();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn unary_capabilities_probe_and_nats_responder_emits_ocsf_6007() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let broker = Broker::start().await?;
        let events_stream = broker
            .js
            .create_stream(stream::Config {
                name: "events".into(),
                subjects: vec!["events.ocsf.>".into()],
                ..Default::default()
            })
            .await?;

        let good = peer::start_scenario(peer::Scenario::AiFabricFull).await?;
        let bad = peer::start_scenario(peer::Scenario::Incompatible {
            proto: false,
            openconfig_interfaces: true,
        })
        .await?;

        let mut good_roots = rustls::RootCertStore::empty();
        good_roots.add(good.ca.clone().into())?;
        let report = probe_capabilities(
            good.addr,
            "localhost",
            good_roots,
            None,
            None,
            Duration::from_secs(5),
        )
        .await?;
        assert!(report.compatible);
        assert!(report.proto_supported);
        assert!(report.openconfig_interfaces);
        assert!(report.openconfig_qos);
        assert!(report.openconfig_platform_transceiver);
        assert!(report.wjh_supported);

        let mut bad_roots = rustls::RootCertStore::empty();
        bad_roots.add(bad.ca.clone().into())?;
        let bad_report = probe_capabilities(
            bad.addr,
            "localhost",
            bad_roots,
            None,
            None,
            Duration::from_secs(5),
        )
        .await?;
        assert!(!bad_report.compatible);
        assert!(!bad_report.proto_supported);

        // NATS responder on serviceradar.control.gnmi.probe.<pool_id>.
        let cfg = DaemonConfig {
            pool_id: "pool-p".into(),
            replica_id: "probe-rep".into(),
            ..DaemonConfig::default()
        };
        let mut sub = broker.client.subscribe(probe_subject("pool-p")).await?;
        let srv_client = broker.client.clone();
        let srv = tokio::spawn(async move {
            if let Some(msg) = sub.next().await {
                handle_probe_message(&cfg, &srv_client, &msg.payload, msg.reply).await;
            }
        });

        let ca_pem = good.ca_pem.clone();
        let req = ProbeRequest {
            target_addr: good.addr.to_string(),
            server_name: Some("localhost".into()),
            ca_pem: Some(ca_pem),
            client_cert_pem: None,
            client_key_pem: None,
            device_uid: Some("switch/probe-1".into()),
            timeout_ms: Some(5000),
        };
        let reply = broker
            .client
            .request(probe_subject("pool-p"), serde_json::to_vec(&req)?.into())
            .await?;
        let decoded: CapabilitiesReport = serde_json::from_slice(&reply.payload)?;
        assert!(decoded.compatible);
        assert!(decoded.wjh_supported);
        srv.await?;

        // Verify OCSF 6007 event was published to events.ocsf.gnmi.v1 and accepted by telemetry-writer.
        let raw = events_stream.get_raw_message(1).await?;
        assert_eq!(raw.subject.as_str(), OCSF_EVENT_SUBJECT);
        let ev: serde_json::Value = serde_json::from_slice(&raw.payload)?;
        assert_eq!(ev["class_uid"], 6007);
        assert_eq!(ev["category_uid"], 6);
        let reg = SnapshotRegistry::new();
        let ctx = serviceradar_telemetry_writer::transforms::TransformContext {
            snapshots: &reg,
            starrocks_enabled: true,
            msg_idx: 0,
        };
        let mut arena = ScratchArena::with_defaults();
        let mut sinks = writer_sinks();
        let mut outputs = TransformOutputs::default();
        let view = MessageView {
            subject: raw.subject.as_str(),
            payload: &raw.payload,
            nats_msg_id: None,
            stream: "events",
            stream_seq: 1,
            ingest_identity: "",
            ingest_agent_id: "",
            ingest_partition: "",
            log_schema: None,
            content_type: None,
            otlp_signal: None,
            leaf_source: None,
            late_admission_grant: None,
            edge_transport_provenance: None,
            reply_to: None,
            ruleset_id: None,
            received_at_us: 1_800_000_000_000_000,
        };
        let outcome = transform_events(
            DatasetId::Events,
            &view,
            &ctx,
            &mut arena,
            &mut sinks,
            &mut outputs,
        )?;
        assert_eq!(outcome, TransformOutcome::Stored);
        Ok(())
    })
    .await?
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
        let srv_cert = CertificateParams::new(vec!["localhost".into()])?.signed_by(&srv_key, &issuer)?;
        let cli_key = KeyPair::generate()?;
        let cli_cert = CertificateParams::new(vec!["switch-dialout.local".into()])?.signed_by(&cli_key, &issuer)?;

        let dialout_tls = DialOutTlsConfig {
            client_ca_pem: ca_cert.pem().into_bytes(),
            server_cert_pem: srv_cert.pem().into_bytes(),
            server_key_pem: srv_key.serialize_pem().into_bytes(),
        };

        let listener_addr = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let lease_mask = Arc::new(LeaseOwnershipMask::new());
        let (worker_tx, mut worker_rx) = mpsc::channel::<DialOutArrival>(16);
        let (stop_tx, stop_rx) = watch::channel(false);

        let server_task = tokio::spawn(run_dialout_listener(
            listener_addr,
            dialout_tls,
            Arc::clone(&lease_mask),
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

        let dev_uid = "device/dialout-1";
        let block = block_for_device(dev_uid);

        // 1. Without local lease ownership -> Target Add MUST be rejected (accept=false) & NO arrival!
        reg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: dev_uid.into(),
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

        // 2. Grant local lease ownership -> Target Add accepted + Session tag issued + reverse Subscribe!
        lease_mask.set(block);
        reg_tx
            .send(RegisterOp {
                registration: Some(Registration::Target(Target {
                    op: TargetOp::Add as i32,
                    accept: false,
                    target: dev_uid.into(),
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
                data: Vec::new(),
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
                            let _ = data_tx.send(Data { tag, data: Vec::new(), close: true }).await;
                            break;
                        }
                        Ok(n) => {
                            if data_tx.send(Data { tag, data: buf[..n].to_vec(), close: false }).await.is_err() {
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
        let mut sub = Subscription::open_on_channel(
            arrival.channel,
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
