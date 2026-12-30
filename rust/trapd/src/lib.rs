/*
 * Copyright 2025 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

//! Reusable SNMP trap receiver library driving UDP ingestion, disk spooling,
//! JetStream publishing, optional MIB catalog hot-reload, and optional mTLS
//! gRPC health/status endpoints.
//!
//! This library logs strictly through the `log` facade so callers (such as the
//! `serviceradar-trapd-addon` go-plugin sidecar) control log sinks and never
//! pollute stdout.

use anyhow::{Context, Result};
use log::{info, warn};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Once};
use std::time::Duration;
use std::{net::SocketAddr, path::Path, path::PathBuf};
use tokio::sync::watch;

mod catalog_store;
pub mod config;
mod engine;
mod grpc;
mod metrics;
mod msg_id;
mod publisher;
mod spool;
mod udp;
#[cfg(test)]
mod wire;

pub use config::{Config, SecurityConfig, SecurityMode};
use jetstream_push::{PeerAuthorizer, PushClient, PushClientOptions, worker::parse_endpoint_specs};
use serviceradar_cert_policy::nats::PeerGuard;

pub mod serviceradar {
    pub mod edge {
        pub mod v1 {
            tonic::include_proto!("serviceradar.edge.v1");
        }
    }
}

pub mod netperf {
    pub mod v1 {
        tonic::include_proto!("netperf.v1");
    }
}

pub mod monitoring {
    tonic::include_proto!("monitoring");
}

struct CertPolicyPeer(PeerGuard);

impl PeerAuthorizer for CertPolicyPeer {
    fn ensure_authorized(&self) -> std::result::Result<(), String> {
        self.0.ensure_authorized().map_err(|e| e.to_string())
    }

    fn on_disconnect(&self) {
        self.0.clear_peer();
    }

    fn refresh_policy(&self) {
        self.0.refresh_policy();
    }
}

fn resolved_nats_tls_paths(
    security: Option<&SecurityConfig>,
) -> (Option<PathBuf>, Option<PathBuf>, Option<PathBuf>) {
    let Some(sec) = security.filter(|sec| matches!(sec.mode, SecurityMode::Mtls)) else {
        return (None, None, None);
    };
    (
        sec.ca_file.as_ref().map(|path| sec.resolve_path(path)),
        sec.cert_file.as_ref().map(|path| sec.resolve_path(path)),
        sec.key_file.as_ref().map(|path| sec.resolve_path(path)),
    )
}

/// Ensures the default `rustls` crypto provider is installed once per process.
pub fn ensure_rustls_provider_installed() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

pub(crate) async fn wait_for_shutdown(shutdown_rx: &mut watch::Receiver<bool>) {
    if *shutdown_rx.borrow() {
        return;
    }
    loop {
        if shutdown_rx.changed().await.is_err() || *shutdown_rx.borrow() {
            return;
        }
    }
}

async fn stop_grpc_task(
    grpc_tx: watch::Sender<bool>,
    grpc_handle: Option<tokio::task::JoinHandle<()>>,
) {
    let _ = grpc_tx.send(true);
    if let Some(handle) = grpc_handle {
        let _ = handle.await;
    }
}

/// Validates and runs the SNMP trap receiver until `shutdown_rx` signals `true`
/// (or its sender is dropped), cleanly stopping the UDP worker, JetStream
/// publisher, metrics reporter, optional MIB watcher, and optional gRPC server.
pub async fn run_with_shutdown(cfg: Config, mut shutdown_rx: watch::Receiver<bool>) -> Result<()> {
    ensure_rustls_provider_installed();
    cfg.validate()?;
    if *shutdown_rx.borrow() {
        return Ok(());
    }

    let listen_addr: SocketAddr = cfg
        .listen_addr
        .parse()
        .with_context(|| format!("invalid listen_addr {}", cfg.listen_addr))?;

    info!(
        "Starting trap receiver on {} (partition={}, workers={}, state_dir={})",
        cfg.listen_addr, cfg.partition, cfg.workers, cfg.state_dir
    );

    let (task_shutdown_tx, task_shutdown_rx) = watch::channel(false);
    let grpc_handle = if cfg.grpc_listen_addr.is_some() {
        let grpc_cfg = cfg.clone();
        let grpc_rx = task_shutdown_rx.clone();
        Some(tokio::spawn(async move {
            if let Err(e) = grpc::start_grpc_server_with_shutdown(grpc_cfg, grpc_rx).await {
                warn!("gRPC server error: {e:#}");
            }
        }))
    } else {
        None
    };

    let result = run_inner(cfg, listen_addr, &mut shutdown_rx, &task_shutdown_rx).await;
    stop_grpc_task(task_shutdown_tx, grpc_handle).await;
    result
}

async fn run_inner(
    cfg: Config,
    listen_addr: SocketAddr,
    shutdown_rx: &mut watch::Receiver<bool>,
    task_shutdown_rx: &watch::Receiver<bool>,
) -> Result<()> {
    let metrics = Arc::new(metrics::Metrics::default());
    let state_dir = PathBuf::from(&cfg.state_dir);
    let catalog_manager = Arc::new(catalog_store::CatalogManager::load(
        &state_dir,
        cfg.shipped_catalog_path.as_deref().map(Path::new),
        Arc::clone(&metrics),
    )?);
    let spool = spool::DiskSpool::open(&state_dir, cfg.spool_max_bytes)?;
    let receiver = udp::UdpBatchReceiver::bind(listen_addr, cfg.rcvbuf_bytes, &metrics)?;

    let creds_path = cfg.nats_creds_path();
    let mut options = serviceradar_cert_policy::nats::prefer_hybrid_key_exchange(
        async_nats::ConnectOptions::new(),
    );
    if let Some(creds_path) = &creds_path {
        options = options.credentials_file(creds_path).await?;
    }
    let security = cfg.nats_security.as_ref();
    let (ca, cert, key) = resolved_nats_tls_paths(security);
    if let Some(ca) = &ca {
        options = options.add_root_certificates(ca.clone());
    }
    if let (Some(cert), Some(key)) = (&cert, &key) {
        options = options.add_client_certificate(cert.clone(), key.clone());
    }
    anyhow::ensure!(
        security.is_none_or(|sec| (sec.cert_policy_file.is_none()
            && sec.cert_policy_local_leaf_file.is_none())
            || matches!(sec.mode, SecurityMode::Mtls)),
        "managed certificate policy requires mTLS mode"
    );
    let policy_file = security
        .and_then(|sec| sec.cert_policy_file.as_deref())
        .map(std::path::Path::new);
    let local_leaf_file = security
        .and_then(|sec| sec.cert_policy_local_leaf_file.as_deref())
        .map(std::path::Path::new);

    let (nats_client, cert_policy) = tokio::select! {
        res = serviceradar_cert_policy::nats::connect(
            options,
            &cfg.nats_url,
            policy_file,
            local_leaf_file,
            ca.as_deref(),
            cert.as_deref(),
            key.as_deref(),
        ) => res.map_err(anyhow::Error::from_boxed)?,
        _ = wait_for_shutdown(shutdown_rx) => {
            info!("shutdown requested before NATS connection completed");
            return Ok(());
        }
    };

    let js = if let Some(domain) = &cfg.nats_domain {
        async_nats::jetstream::with_domain(nats_client.clone(), domain)
    } else {
        async_nats::jetstream::new(nats_client.clone())
    };

    let publish_timeout = Duration::from_millis(cfg.publish_timeout_ms.max(100));
    let cert_policy = cert_policy.map(Arc::new);
    let (managed_tls, authorizer): (_, Option<Arc<dyn PeerAuthorizer>>) =
        if let Some(guard) = cert_policy.as_deref() {
            let ca_path = ca
                .as_deref()
                .ok_or_else(|| anyhow::anyhow!("managed NATS TLS requires a CA file"))?;
            let cert_path = cert
                .as_deref()
                .ok_or_else(|| anyhow::anyhow!("managed NATS TLS requires a client certificate"))?;
            let key_path = key
                .as_deref()
                .ok_or_else(|| anyhow::anyhow!("managed NATS TLS requires a private key"))?;
            let (tls, peer_guard) = guard
                .peer_tls(&cfg.nats_url, ca_path, cert_path, key_path)
                .map_err(anyhow::Error::from_boxed)?;
            (Some(tls), Some(Arc::new(CertPolicyPeer(peer_guard))))
        } else {
            (None, None)
        };
    let endpoints = parse_endpoint_specs(
        &cfg.nats_url,
        creds_path.as_deref(),
        false,
        false,
        ca.as_deref(),
        cert.as_deref(),
        key.as_deref(),
        managed_tls,
    )?;
    let push_opts = PushClientOptions::new("trapd-js-push", endpoints, publish_timeout)
        .with_authorizer(authorizer);

    let push_client = tokio::select! {
        res = PushClient::connect(push_opts) => res?,
        _ = wait_for_shutdown(shutdown_rx) => {
            info!("shutdown requested before JetStream push connection completed");
            return Ok(());
        }
    };

    let (task_stop_tx, _) = watch::channel(false);

    let watch_handle = if let (Some(kv_bucket), Some(kv_key), Some(obj_bucket)) = (
        cfg.operator_kv_bucket.clone(),
        cfg.operator_kv_key.clone(),
        cfg.operator_object_bucket.clone(),
    ) {
        let mgr = Arc::clone(&catalog_manager);
        let watch_js = js.clone();
        let mut watch_stop_rx = task_stop_tx.subscribe();
        let mut outer_rx = task_shutdown_rx.clone();
        Some(tokio::spawn(async move {
            tokio::select! {
                _ = catalog_store::watch_operator_layer(mgr, watch_js, kv_bucket, kv_key, obj_bucket) => {}
                _ = wait_for_shutdown(&mut watch_stop_rx) => {}
                _ = wait_for_shutdown(&mut outer_rx) => {}
            }
        }))
    } else {
        None
    };

    let reported = Arc::clone(&metrics);
    let metrics_instance = cfg.instance_name();
    let metrics_subject = cfg.metrics_subject();
    let metrics_interval = Duration::from_secs(cfg.metrics_interval_secs.max(1));
    let mut metrics_stop_rx = task_stop_tx.subscribe();
    let mut outer_metrics_rx = task_shutdown_rx.clone();
    let metrics_handle = tokio::spawn(async move {
        tokio::select! {
            _ = reported.report_loop(
                metrics_instance,
                metrics_interval,
                nats_client,
                metrics_subject,
            ) => {}
            _ = wait_for_shutdown(&mut metrics_stop_rx) => {}
            _ = wait_for_shutdown(&mut outer_metrics_rx) => {}
        }
    });

    let (pub_tx, pub_rx) = tokio::sync::mpsc::channel(1024);
    let transport: Arc<dyn publisher::BatchTransport> =
        Arc::new(publisher::JetStreamTransport::new(
            push_client,
            cfg.nats_stream.clone(),
            cfg.nats_domain.clone(),
            publish_timeout,
            cert_policy,
        ));
    let (outcome_tx, outcome_rx) = tokio::sync::mpsc::unbounded_channel();

    let shutdown = Arc::new(AtomicBool::new(false));
    let shutdown_sig = Arc::clone(&shutdown);
    let mut worker_shutdown_rx = shutdown_rx.clone();
    let shutdown_bridge = tokio::spawn(async move {
        wait_for_shutdown(&mut worker_shutdown_rx).await;
        shutdown_sig.store(true, Ordering::Relaxed);
    });

    let pub_metrics = Arc::clone(&metrics);
    let publisher_handle = tokio::spawn(publisher::run_publisher(
        transport,
        spool,
        pub_metrics,
        pub_rx,
        outcome_tx,
        cfg.spool_persistent,
    ));

    let catalog = catalog_manager.subscribe();
    let worker = std::thread::Builder::new()
        .name("trapd-worker".to_owned())
        .spawn(move || {
            engine::run_worker(
                receiver, cfg, metrics, catalog, pub_tx, outcome_rx, shutdown,
            );
        })
        .context("failed to spawn trapd worker thread")?;

    let worker_res = tokio::task::spawn_blocking(|| worker.join()).await?;
    let pub_res = publisher_handle.await;

    let _ = task_stop_tx.send(true);
    shutdown_bridge.abort();
    let _ = shutdown_bridge.await;
    let _ = metrics_handle.await;
    if let Some(handle) = watch_handle {
        let _ = handle.await;
    }

    worker_res.map_err(|_| anyhow::anyhow!("trapd worker panicked"))?;
    pub_res?;
    Ok(())
}

#[cfg(test)]
mod tls_tests {
    use super::{SecurityConfig, SecurityMode, resolved_nats_tls_paths};

    #[test]
    fn security_mode_none_ignores_retained_tls_paths() {
        let sec = SecurityConfig {
            mode: SecurityMode::None,
            cert_dir: Some("/etc/serviceradar/certs".into()),
            ca_file: Some("root.pem".into()),
            cert_file: Some("trapd.pem".into()),
            key_file: Some("trapd-key.pem".into()),
            ..Default::default()
        };
        assert_eq!(resolved_nats_tls_paths(Some(&sec)), (None, None, None));
    }
}
