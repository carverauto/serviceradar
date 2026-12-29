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
    desired::{
        CredentialGrantRef, DESIRED_SCHEMA_V1, DesiredProfile, DesiredTarget, TargetConnectMode,
        TlsSpec,
    },
    dialout::{DialOutArrival, DialOutTargetIndex, DialOutTlsConfig, run_dialout_listener},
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
        CollectorDaemon, DaemonConfig, PROBE_REQUEST_SCHEMA_V1, ProbeRequest, handle_probe_message,
        probe_queue_group, probe_subject, run_probe_and_emit,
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

        let (push_tx, push_rx) = mpsc::unbounded_channel();
        let target = peer::start_scenario(peer::Scenario::AiFabricPush(Arc::new(
            std::sync::Mutex::new(Some(push_rx)),
        )))
        .await?;

        // Mock credential redemption responder validating Core C1 request shape,
        // allowing uninterrupted renewals for the first 3 calls, and revoking on the 4th.
        let redeem_calls = Arc::new(AtomicUsize::new(0));
        let redeem_calls_srv = Arc::clone(&redeem_calls);
        let saw_grant_2 = Arc::new(AtomicUsize::new(0));
        let saw_grant_2_srv = Arc::clone(&saw_grant_2);
        let mut redeem_sub = broker.client.subscribe(CREDENTIAL_REDEEM_SUBJECT).await?;
        let nats_srv = broker.client.clone();
        let redeem_task = tokio::spawn(async move {
            while let Some(msg) = redeem_sub.next().await {
                let req_json: serde_json::Value =
                    serde_json::from_slice(&msg.payload).expect("valid redeem request JSON");
                assert_eq!(req_json["component_id"], "collector-1");
                assert_eq!(req_json["pool_id"], "pool-a");
                assert_eq!(req_json["device_uid"], "device/ai-1");
                if req_json["grant_id"] == "grant-ai-2" {
                    saw_grant_2_srv.fetch_add(1, Ordering::SeqCst);
                }
                let count = redeem_calls_srv.fetch_add(1, Ordering::SeqCst) + 1;
                let resp = RedeemedCredential {
                    ok: Some(count < 4),
                    schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    grant_id: req_json["grant_id"].as_str().map(str::to_owned),
                    device_uid: Some("device/ai-1".into()),
                    endpoint: Some(req_json["endpoint"].as_str().unwrap_or_default().into()),
                    expires_at: None,
                    username: Some("netops".into()),
                    password: Some("synthetic-secret-pw".into()),
                    token: None,
                    client_cert_ref: None,
                    tls_server_name: Some("localhost".into()),
                    verify_tls: Some(true),
                    client_cert_pem: None,
                    client_key_pem: None,
                    ca_pem: None,
                    expires_at_unix_ms: 0,
                    ttl_ms: Some(1_200),
                    revoked: count >= 4,
                    error: None,
                };
                if let Some(reply) = msg.reply {
                    let _ = nats_srv
                        .publish(reply, serde_json::to_vec(&resp).unwrap().into())
                        .await;
                }
            }
        });

        let ca_pem = target.ca_pem.clone();
        let mut desired = DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-a".into(),
            partition_id: "rack.a".into(),
            device_uid: "device/ai-1".into(),
            connection_mode: TargetConnectMode::DialIn,
            endpoint: target.addr.to_string(),
            server_name: Some("localhost".into()),
            tunnel_target_id: None,
            tls: Some(TlsSpec {
                mode: "verified_tls".into(),
                ca_pem_ref: Some("platform-trust-roots".into()),
                ca_pem: Some(ca_pem),
                require_alpn_h2: true,
            }),
            ca_pem: None,
            profile: DesiredProfile {
                profile_id: Some("prof-1".into()),
                name: Some("ai-fabric-full".into()),
                preset: Some(ProfilePreset::AiFabricFull),
                sample_interval_ms: Some(500),
                max_points: Some(16),
                max_bytes: Some(64 * 1024),
                max_age_ms: Some(50),
                ..Default::default()
            },
            block_id: Some(block_for_device("device/ai-1")),
            enabled: true,
            credential_grant: Some(CredentialGrantRef {
                grant_id: "grant-ai-1".into(),
                secret_ref: Some("cred:synthetic-1".into()),
                purpose: Some("gnmi_subscribe".into()),
                expires_at: Some("2026-12-29T04:30:00Z".into()),
            }),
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

        // Wait for initial redemption + batch publication.
        timeout(Duration::from_secs(10), async {
            loop {
                if metrics_stream.info().await?.state.messages >= 1
                    && redeem_calls.load(Ordering::SeqCst) >= 1
                {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(50)).await;
            }
        })
        .await??;

        let before_renewal_msgs = metrics_stream.info().await?.state.messages;
        desired.revision = 2;
        desired.credential_grant = Some(CredentialGrantRef {
            grant_id: "grant-ai-2".into(),
            secret_ref: Some("cred:synthetic-1".into()),
            purpose: Some("gnmi_subscribe".into()),
            expires_at: Some("2026-12-29T04:45:00Z".into()),
        });
        desired_kv
            .put(
                "pool.pool-a.target.device-ai-1",
                serde_json::to_vec(&desired)?.into(),
            )
            .await?;

        // Wait for KV grant renewal (call 2), then push a post-renewal update on the SAME stream
        // and verify only ONE Subscribe RPC occurred across renewal!
        timeout(Duration::from_secs(10), async {
            loop {
                if saw_grant_2.load(Ordering::SeqCst) >= 1 {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(30)).await;
            }
        })
        .await??;
        let _ = push_tx.send(peer::ai_fabric_sample_notification_with_ts(
            1_800_000_000_000_009_999,
            777,
        ));
        timeout(Duration::from_secs(10), async {
            loop {
                if metrics_stream.info().await?.state.messages > before_renewal_msgs {
                    break Ok::<_, anyhow::Error>(());
                }
                sleep(Duration::from_millis(30)).await;
            }
        })
        .await??;
        assert_eq!(
            target.subscribe_calls.load(Ordering::SeqCst),
            1,
            "in-place credential renewal with unchanged material must keep a single Subscribe stream open"
        );

        // Wait for proactive timer renewal (call 3) and revocation (call 4).
        timeout(Duration::from_secs(15), async {
            loop {
                let e_count = events_stream.info().await?.state.messages;
                let redeems = redeem_calls.load(Ordering::SeqCst);
                if e_count >= 2 && redeems >= 4 {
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
                let parsed_id = uuid::Uuid::parse_str(val["id"].as_str().unwrap())?;
                assert_eq!(parsed_id.get_version_num(), 7, "OCSF id must be UUIDv7");
                assert_eq!(val["log_provider"], "gnmi-collector");
                assert!(val["severity"].as_str().is_some_and(|s| !s.is_empty()));
                assert!(
                    val["observables"].as_array().is_some_and(|a| !a.is_empty()),
                    "OCSF event must include observables"
                );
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
        let mut events_stream = broker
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
        assert!(report.supported);
        assert!(report.has_proto);
        assert!(report.openconfig_interfaces_supported);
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
        assert!(!bad_report.supported);
        assert!(!bad_report.has_proto);
        assert_eq!(
            bad_report.error_code.as_deref(),
            Some("incompatible_capabilities")
        );

        // Two queue-subscribed replicas on serviceradar.control.gnmi.probe.<pool_id>
        // ensure each request runs once and emits exactly one OCSF 6007 event.
        let cfg1 = DaemonConfig {
            pool_id: "pool-p".into(),
            replica_id: "probe-rep-1".into(),
            ..DaemonConfig::default()
        };
        let cfg2 = DaemonConfig {
            pool_id: "pool-p".into(),
            replica_id: "probe-rep-2".into(),
            ..DaemonConfig::default()
        };
        let qgroup = probe_queue_group("pool-p");
        let mut sub1 = broker
            .client
            .queue_subscribe(probe_subject("pool-p"), qgroup.clone())
            .await?;
        let mut sub2 = broker
            .client
            .queue_subscribe(probe_subject("pool-p"), qgroup)
            .await?;
        broker.client.flush().await?;
        let srv_client1 = broker.client.clone();
        let srv_client2 = broker.client.clone();
        let srv1 = tokio::spawn(async move {
            while let Some(msg) = sub1.next().await {
                handle_probe_message(&cfg1, &srv_client1, &msg.payload, msg.reply).await;
            }
        });
        let srv2 = tokio::spawn(async move {
            while let Some(msg) = sub2.next().await {
                handle_probe_message(&cfg2, &srv_client2, &msg.payload, msg.reply).await;
            }
        });

        let req = ProbeRequest {
            schema: Some(PROBE_REQUEST_SCHEMA_V1.into()),
            pool_id: Some("pool-p".into()),
            endpoint: good.addr.to_string(),
            device_uid: Some("switch/probe-1".into()),
            tls_mode: Some("verified_tls".into()),
            server_name: Some("localhost".into()),
            credential_grant_id: None,
            ca_pem: Some(good.ca_pem.clone()),
            timeout_ms: Some(5000),
        };
        let reply = broker
            .client
            .request(probe_subject("pool-p"), serde_json::to_vec(&req)?.into())
            .await?;
        let decoded: CapabilitiesReport = serde_json::from_slice(&reply.payload)?;
        assert!(decoded.supported);
        assert!(decoded.wjh_supported);

        let bad_req = ProbeRequest {
            schema: Some(PROBE_REQUEST_SCHEMA_V1.into()),
            pool_id: Some("pool-p".into()),
            endpoint: bad.addr.to_string(),
            device_uid: Some("switch/probe-bad".into()),
            tls_mode: Some("verified_tls".into()),
            server_name: Some("localhost".into()),
            credential_grant_id: None,
            ca_pem: Some(bad.ca_pem.clone()),
            timeout_ms: Some(5000),
        };
        let bad_reply = broker
            .client
            .request(
                probe_subject("pool-p"),
                serde_json::to_vec(&bad_req)?.into(),
            )
            .await?;
        let bad_decoded: CapabilitiesReport = serde_json::from_slice(&bad_reply.payload)?;
        assert!(!bad_decoded.supported);
        sleep(Duration::from_millis(50)).await;
        srv1.abort();
        srv2.abort();

        // Standalone CLI probe path also emits OCSF 6007 via run_probe_and_emit.
        let cli_cfg = DaemonConfig {
            pool_id: "pool-p".into(),
            replica_id: "cli-probe-rep".into(),
            ..DaemonConfig::default()
        };
        let cli_report = run_probe_and_emit(&cli_cfg, &broker.client, &req).await;
        assert!(cli_report.supported);
        broker.client.flush().await?;
        assert_eq!(events_stream.info().await?.state.messages, 3);

        // Verify OCSF 600702 (Completed) & 600706 (Error) events with UUIDv7, observables, and gnmi-capabilities log_provider.
        let raw = events_stream.get_raw_message(1).await?;
        assert_eq!(raw.subject.as_str(), OCSF_EVENT_SUBJECT);
        let ev: serde_json::Value = serde_json::from_slice(&raw.payload)?;
        assert_eq!(ev["class_uid"], 6007);
        assert_eq!(ev["category_uid"], 6);
        assert_eq!(ev["activity_id"], 2);
        assert_eq!(ev["type_uid"], 600702);
        assert_eq!(ev["log_provider"], "gnmi-capabilities");
        assert_eq!(ev["severity"], "Informational");
        assert_eq!(
            uuid::Uuid::parse_str(ev["id"].as_str().unwrap())?.get_version_num(),
            7
        );
        assert!(ev["observables"].as_array().is_some_and(|a| !a.is_empty()));

        let raw2 = events_stream.get_raw_message(2).await?;
        let ev2: serde_json::Value = serde_json::from_slice(&raw2.payload)?;
        assert_eq!(ev2["class_uid"], 6007);
        assert_eq!(ev2["category_uid"], 6);
        assert_eq!(ev2["activity_id"], 6);
        assert_eq!(ev2["type_uid"], 600706);
        assert_eq!(ev2["log_provider"], "gnmi-capabilities");
        assert_eq!(ev2["severity"], "Medium");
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
            data: Vec::new(),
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

        // Rotate credential material via KV -> dial-out worker reopens Subscribe on the live tunnel.
        desired.revision = 2;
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
                if sub_calls.load(Ordering::SeqCst) >= 2 {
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
async fn least_privilege_nats_acl_enforces_pool_isolation_and_custom_inbox_prefix() -> Result<()> {
    install_aws_lc();
    timeout(Duration::from_secs(20), async {
        let dir = tempfile::tempdir()?;

        let mut ca_params = CertificateParams::default();
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);

        let issue_cert = |cn: &str, sans: &[&str]| -> Result<(String, String)> {
            let mut params = CertificateParams::new(
                sans.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>(),
            )?;
            params
                .distinguished_name
                .push(rcgen::DnType::CommonName, cn);
            let key = KeyPair::generate()?;
            let cert = params.signed_by(&key, &issuer)?;
            Ok((cert.pem(), key.serialize_pem()))
        };

        let (srv_pem, srv_key) = issue_cert("serviceradar-nats", &["localhost", "127.0.0.1"])?;
        let (core_pem, core_key) = issue_cert("serviceradar-core", &["localhost"])?;
        let (gnmi_pem, gnmi_key) = issue_cert("serviceradar-gnmi-collector", &["localhost"])?;

        let ca_path = dir.path().join("root.pem");
        let srv_cert_path = dir.path().join("nats.pem");
        let srv_key_path = dir.path().join("nats-key.pem");
        let core_cert_path = dir.path().join("core.pem");
        let core_key_path = dir.path().join("core-key.pem");
        let gnmi_cert_path = dir.path().join("gnmi.pem");
        let gnmi_key_path = dir.path().join("gnmi-key.pem");
        std::fs::write(&ca_path, ca_cert.pem())?;
        std::fs::write(&srv_cert_path, srv_pem)?;
        std::fs::write(&srv_key_path, srv_key)?;
        std::fs::write(&core_cert_path, core_pem)?;
        std::fs::write(&core_key_path, core_key)?;
        std::fs::write(&gnmi_cert_path, gnmi_pem)?;
        std::fs::write(&gnmi_key_path, gnmi_key)?;

        let addr = std::net::TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let conf_path = dir.path().join("nats.conf");
        let store_dir = dir.path().join("store");
        let conf = format!(
            r#"
listen: 127.0.0.1:{port}
jetstream {{
  store_dir: "{store}"
}}
tls {{
  cert_file: "{srv_cert}"
  key_file: "{srv_key}"
  ca_file: "{ca}"
  verify: true
  verify_and_map: true
}}
accounts {{
  SERVICERADAR: {{
    jetstream: enabled
    users: [
      {{
        user: "CN=serviceradar-core"
        permissions: {{
          publish: {{ allow: [">"] }}
          subscribe: {{ allow: [">"] }}
        }}
      }},
      {{
        user: "CN=serviceradar-gnmi-collector"
        permissions: {{
          publish: {{
            allow: [
              "metrics.v1.*.gnmi.>",
              "events.ocsf.gnmi.v1",
              "serviceradar.control.gnmi.credentials.redeem",
              "serviceradar.control.gnmi.probe_replies.pool-a.*",
              "$KV.gnmi_block_leases.pool.pool-a.block.*",
              "$KV.gnmi_block_leases.pool.pool-a.presence.*",
              "$JS.API.STREAM.INFO.KV_gnmi_block_leases",
              "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.pool-a.block.*",
              "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.pool-a.presence.*",
              "$JS.API.STREAM.INFO.KV_serviceradar-gnmi-desired",
              "$JS.API.DIRECT.GET.KV_serviceradar-gnmi-desired.$KV.serviceradar-gnmi-desired.pool.pool-a.target.*",
              "$JS.API.CONSUMER.CREATE.KV_serviceradar-gnmi-desired",
              "$JS.API.CONSUMER.CREATE.KV_serviceradar-gnmi-desired.>",
              "$JS.API.CONSUMER.DELETE.KV_serviceradar-gnmi-desired.>",
              "$JS.FC.KV_serviceradar-gnmi-desired.>"
            ]
            deny: [
              "logs.normalized.>",
              "$KV.serviceradar-gnmi-desired.>",
              "$JS.API.STREAM.CREATE.>",
              "$JS.API.STREAM.UPDATE.>",
              "$JS.API.STREAM.DELETE.>",
              "$JS.API.STREAM.PURGE.>",
              "$SYS.>"
            ]
          }}
          subscribe: {{
            allow: [
              "serviceradar.control.gnmi.probe.pool-a",
              "_INBOX.gnmi-collector.pool-a.>"
            ]
            deny: ["$SYS.>"]
          }}
        }}
      }}
    ]
  }}
}}
"#,
            port = addr.port(),
            store = store_dir.display(),
            srv_cert = srv_cert_path.display(),
            srv_key = srv_key_path.display(),
            ca = ca_path.display(),
        );
        std::fs::write(&conf_path, conf)?;

        let bin = std::env::var_os("NATS_SERVER_BIN").unwrap_or_else(|| "nats-server".into());
        let child = Command::new(bin)
            .args(["-c"])
            .arg(&conf_path)
            .stderr(Stdio::null())
            .spawn()
            .context("start mTLS ACL nats-server")?;
        let mut proc_guard = BrokerChild { child, _dir: dir };

        let nats_url = format!("tls://127.0.0.1:{}", addr.port());
        let core_client = timeout(Duration::from_secs(5), async {
            loop {
                ensure!(
                    proc_guard.child.try_wait()?.is_none(),
                    "mTLS nats-server exited during startup"
                );
                let opts = async_nats::ConnectOptions::new()
                    .require_tls(true)
                    .add_root_certificates(ca_path.clone())
                    .add_client_certificate(core_cert_path.clone(), core_key_path.clone());
                if let Ok(c) = opts.connect(&nats_url).await {
                    return Ok::<_, anyhow::Error>(c);
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await??;
        let core_js = jetstream::new(core_client.clone());

        core_js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.v1.*.gnmi.>".into()],
                ..Default::default()
            })
            .await?;
        core_js
            .create_stream(stream::Config {
                name: "events".into(),
                subjects: vec!["events.ocsf.gnmi.v1".into()],
                ..Default::default()
            })
            .await?;
        let desired_kv = core_js
            .create_key_value(kv::Config {
                bucket: "serviceradar-gnmi-desired".into(),
                history: 1,
                ..Default::default()
            })
            .await?;
        let lease_kv = core_js
            .create_key_value(kv::Config {
                bucket: "gnmi_block_leases".into(),
                history: 1,
                ..Default::default()
            })
            .await?;
        lease_kv
            .put("pool.pool-b.block.000", br#"{"other":"pool"}"#.as_slice().into())
            .await?;

        let make_target = |pool_id: &str, uid: &str| DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: pool_id.into(),
            partition_id: "default".into(),
            device_uid: uid.into(),
            connection_mode: TargetConnectMode::DialIn,
            endpoint: "192.0.2.10:6030".into(),
            server_name: None,
            tunnel_target_id: None,
            tls: Some(TlsSpec {
                mode: "verified_tls".into(),
                ..Default::default()
            }),
            ca_pem: None,
            profile: DesiredProfile {
                preset: Some(ProfilePreset::StandardInterface),
                ..Default::default()
            },
            block_id: Some(block_for_device(uid)),
            enabled: true,
            credential_grant: None,
        };
        desired_kv
            .put(
                "pool.pool-a.target.dev-a",
                serde_json::to_vec(&make_target("pool-a", "sr:dev-a"))?.into(),
            )
            .await?;
        desired_kv
            .put(
                "pool.pool-b.target.dev-b",
                serde_json::to_vec(&make_target("pool-b", "sr:dev-b"))?.into(),
            )
            .await?;

        // Core credential redeem responder.
        let mut redeem_sub = core_client.subscribe(CREDENTIAL_REDEEM_SUBJECT).await?;
        let core_reply_client = core_client.clone();
        let redeem_task = tokio::spawn(async move {
            if let Some(msg) = redeem_sub.next().await
                && let Some(reply) = msg.reply
            {
                assert!(
                    reply.starts_with("_INBOX.gnmi-collector.pool-a."),
                    "expected pool-scoped collector inbox, got {reply}"
                );
                let resp = RedeemedCredential {
                    ok: Some(true),
                    schema: Some(CREDENTIAL_REDEEM_SCHEMA_V1.into()),
                    grant_id: Some("grant-acl-1".into()),
                    device_uid: Some("sr:dev-a".into()),
                    endpoint: Some("192.0.2.10:6030".into()),
                    expires_at: None,
                    username: Some("netops".into()),
                    password: Some("synthetic-secret".into()),
                    token: None,
                    client_cert_ref: None,
                    tls_server_name: None,
                    verify_tls: Some(true),
                    client_cert_pem: None,
                    client_key_pem: None,
                    ca_pem: None,
                    expires_at_unix_ms: 0,
                    ttl_ms: Some(30_000),
                    revoked: false,
                    error: None,
                };
                let _ = core_reply_client
                    .publish(reply, serde_json::to_vec(&resp).unwrap().into())
                    .await;
                let _ = core_reply_client.flush().await;
            }
        });

        let gnmi_cfg = DaemonConfig {
            pool_id: "pool-a".into(),
            replica_id: "rep-acl-1".into(),
            nats_url: nats_url.clone(),
            nats_ca_file: Some(ca_path.to_string_lossy().into_owned()),
            nats_cert_file: Some(gnmi_cert_path.to_string_lossy().into_owned()),
            nats_key_file: Some(gnmi_key_path.to_string_lossy().into_owned()),
            nats_inbox_prefix: Some("_INBOX.gnmi-collector.pool-a".into()),
            ..DaemonConfig::default()
        };

        let gnmi_client =
            serviceradar_gnmi_collector::runtime::connect_nats(&gnmi_cfg, "acl-test").await?;
        let gnmi_js = jetstream::new(gnmi_client.clone());

        // 1. DesiredWatcher binds and reads ONLY pool-a targets via pool-scoped DIRECT.GET.
        let (_watcher, snapshot) =
            serviceradar_gnmi_collector::desired::DesiredWatcher::bind_with_snapshot(
                &gnmi_js,
                "serviceradar-gnmi-desired",
                "pool-a",
            )
            .await?;
        assert_eq!(snapshot.len(), 1);
        assert_eq!(snapshot[0].2.device_uid, "sr:dev-a");

        // 2. PoolKvLeaseClient acquires/renews block lease and presence under pool-a.
        let lease_client = PoolKvLeaseClient::bind(
            &gnmi_js,
            PoolLeaseConfig {
                bucket: "gnmi_block_leases".into(),
                pool_id: "pool-a".into(),
                owner_id: "rep-acl-1".into(),
                ttl: Duration::from_secs(10),
                renew_interval: Duration::from_secs(3),
            },
        )
        .await?;
        let replicas = lease_client.active_replicas("deadbeef", 1).await?;
        assert_eq!(replicas, vec![("deadbeef".to_owned(), 1)]);
        let lease = lease_client.acquire(0).await?;
        let renewed = lease_client.renew(&lease).await?;
        assert_eq!(renewed.fencing_token, lease.fencing_token);

        // 3. Cross-pool lease write/read for pool-b is denied by broker ACL.
        let other_pool_client = PoolKvLeaseClient::bind(
            &gnmi_js,
            PoolLeaseConfig {
                bucket: "gnmi_block_leases".into(),
                pool_id: "pool-b".into(),
                owner_id: "rep-acl-1".into(),
                ttl: Duration::from_secs(10),
                renew_interval: Duration::from_secs(3),
            },
        )
        .await?;
        assert!(other_pool_client.acquire(0).await.is_err());

        // 4. Credential redemption works over custom inbox prefix.
        let (cred, _ttl) = serviceradar_gnmi_collector::credentials::redeem_credential(
            &gnmi_client,
            &serviceradar_gnmi_collector::credentials::RedeemCredentialRequest {
                component_id: "rep-acl-1",
                grant_id: "grant-acl-1",
                device_uid: "sr:dev-a",
                endpoint: "192.0.2.10:6030",
                pool_id: "pool-a",
            },
            Duration::from_secs(3),
        )
        .await
        .map_err(|e| anyhow::anyhow!("{e}"))?;
        assert_eq!(cred.username.as_deref(), Some("netops"));

        // 5. jetstream-push Publisher works over mTLS with custom inbox prefix.
        let mut push_cfg = PublisherConfig::plain(addr);
        push_cfg.server_name = Some("localhost".into());
        push_cfg.inbox_prefix = Some("_INBOX.gnmi-collector.pool-a".into());
        push_cfg.tls = Some(jetstream_push::TlsConfig {
            ca_pem: std::fs::read(&ca_path)?,
            client_cert_pem: Some(std::fs::read(&gnmi_cert_path)?),
            client_key_pem: Some(std::fs::read(&gnmi_key_path)?),
            tls_first: false,
            client_config: None,
        });
        let publisher = Publisher::connect(push_cfg)
            .await
            .map_err(|e| anyhow::anyhow!("push connect: {e}"))?;
        let ack = publisher
            .publish_slice(
                b"metrics.v1.b000.gnmi.default.rep-acl-1.dev-a",
                b"metrics",
                None,
                b"acl-msg-1",
                b"payload",
            )
            .await
            .map_err(|e| anyhow::anyhow!("push publish: {e}"))?;
        assert_eq!(ack.sequence, 1);

        // 6. Probe request using dedicated reply subject works without _INBOX.> publish.
        let reply_subject = "serviceradar.control.gnmi.probe_replies.pool-a.tok1";
        let mut reply_sub = core_client.subscribe(reply_subject).await?;
        core_client.flush().await?;
        handle_probe_message(
            &gnmi_cfg,
            &gnmi_client,
            b"{invalid json",
            Some(reply_subject.into()),
        )
        .await;
        gnmi_client.flush().await?;
        let reply_msg = timeout(Duration::from_secs(3), reply_sub.next())
            .await?
            .context("expected probe reply on dedicated subject")?;
        let reply_json: serde_json::Value = serde_json::from_slice(&reply_msg.payload)?;
        assert_eq!(reply_json["error_code"], "invalid_probe_request");

        // 7. Arbitrary _INBOX.> publish and cross-pool probe reply are refused by broker.
        let mut other_inbox_sub = core_client.subscribe("_INBOX.other.1").await?;
        let mut other_pool_reply_sub = core_client
            .subscribe("serviceradar.control.gnmi.probe_replies.pool-b.tok1")
            .await?;
        core_client.flush().await?;
        let _ = gnmi_client
            .publish("_INBOX.other.1", b"forged".as_slice().into())
            .await;
        let _ = gnmi_client
            .publish(
                "serviceradar.control.gnmi.probe_replies.pool-b.tok1",
                b"forged".as_slice().into(),
            )
            .await;
        let _ = gnmi_client.flush().await;
        assert!(
            timeout(Duration::from_millis(200), other_inbox_sub.next())
                .await
                .is_err(),
            "broker must deny collector publish to arbitrary _INBOX.>"
        );
        assert!(
            timeout(Duration::from_millis(200), other_pool_reply_sub.next())
                .await
                .is_err(),
            "broker must deny collector publish to another pool's probe reply"
        );

        redeem_task.abort();
        Ok(())
    })
    .await?
}
