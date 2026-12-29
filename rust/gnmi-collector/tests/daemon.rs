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

#[path = "daemon/acl.rs"]
mod acl;
#[path = "daemon/delivery.rs"]
mod delivery;
