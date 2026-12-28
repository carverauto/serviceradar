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

use anyhow::{Context, Result};
use clap::Parser;
use config_bootstrap::{Bootstrap, BootstrapOptions, ConfigFormat};
use env_logger::Env;
use log::{info, warn};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Once};
use std::time::Duration;
use std::{net::SocketAddr, path::Path, path::PathBuf};

mod catalog_store;
mod config;
mod engine;
mod grpc;
mod metrics;
mod msg_id;
mod publisher;
mod spool;
mod udp;
#[cfg(test)]
mod wire;
use config::{Config, SecurityMode};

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
#[derive(Parser, Debug)]
#[command(name = "serviceradar-trapd")]
#[command(about = "ServiceRadar SNMP Trap Receiver", long_about = None)]
struct Cli {
    /// Path to configuration file
    #[arg(short, long, env = "TRAPD_CONFIG")]
    config: Option<String>,
}

#[tokio::main]
async fn main() -> Result<()> {
    ensure_rustls_provider_installed();
    env_logger::Builder::from_env(Env::default().default_filter_or("info")).init();

    let cli = Cli::parse();
    let config_path = resolve_config_path(
        cli.config.as_deref(),
        std::env::var("CONFIG_PATH").ok().as_deref(),
    );
    config_bootstrap::wait_for_nats_if_configured().await?;
    let pinned_path = config_bootstrap::pinned_path_from_env();
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "trapd".to_string(),
        config_path: config_path.clone(),
        format: ConfigFormat::Json,
        pinned_path: pinned_path.clone(),
    })
    .await?;
    let mut cfg: Config = bootstrap.load().await?;
    cfg.apply_env_overrides()?;
    cfg.validate()?;

    info!(
        "Starting trap receiver on {} (partition={}, workers={}, state_dir={})",
        cfg.listen_addr, cfg.partition, cfg.workers, cfg.state_dir
    );
    if cfg.workers > 1 {
        warn!(
            "workers={} requested; SO_REUSEPORT hashes 4-tuple without a source-address BPF filter and may reorder traps from multi-port senders",
            cfg.workers
        );
    }

    if cfg.grpc_listen_addr.is_some() {
        let grpc_cfg = cfg.clone();
        tokio::spawn(async move {
            if let Err(e) = grpc::start_grpc_server(grpc_cfg).await {
                warn!("gRPC server error: {e:#}");
            }
        });
    }

    let metrics = Arc::new(metrics::Metrics::default());
    let state_dir = PathBuf::from(&cfg.state_dir);
    let catalog_manager = Arc::new(catalog_store::CatalogManager::load(
        &state_dir,
        cfg.shipped_catalog_path.as_deref().map(Path::new),
        Arc::clone(&metrics),
    )?);
    let spool = spool::DiskSpool::open(&state_dir, cfg.spool_max_bytes)?;

    let listen_addr: SocketAddr = cfg
        .listen_addr
        .parse()
        .with_context(|| format!("invalid listen_addr {}", cfg.listen_addr))?;
    let reuse_port = cfg.workers > 1;
    let mut receivers = Vec::with_capacity(cfg.workers);
    for _ in 0..cfg.workers {
        receivers.push(udp::UdpBatchReceiver::bind(
            listen_addr,
            cfg.rcvbuf_bytes,
            reuse_port,
            &metrics,
        )?);
    }

    let creds_path = cfg.nats_creds_path();
    let mut options = serviceradar_cert_policy::nats::prefer_hybrid_key_exchange(
        async_nats::ConnectOptions::new(),
    );
    if let Some(creds_path) = &creds_path {
        options = options.credentials_file(creds_path).await?;
    }
    let security = cfg.nats_security.as_ref();
    let ca = security.and_then(|sec| sec.ca_file.as_ref().map(|path| sec.resolve_path(path)));
    let cert = security.and_then(|sec| sec.cert_file.as_ref().map(|path| sec.resolve_path(path)));
    let key = security.and_then(|sec| sec.key_file.as_ref().map(|path| sec.resolve_path(path)));
    if security.is_some_and(|sec| matches!(sec.mode, SecurityMode::Mtls)) {
        if let Some(ca) = &ca {
            options = options.add_root_certificates(ca.clone());
        }
        if let (Some(cert), Some(key)) = (&cert, &key) {
            options = options.add_client_certificate(cert.clone(), key.clone());
        }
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
    let (nats_client, cert_policy) = serviceradar_cert_policy::nats::connect(
        options,
        &cfg.nats_url,
        policy_file,
        security
            .and_then(|sec| sec.cert_policy_local_leaf_file.as_deref())
            .map(std::path::Path::new),
        ca.as_deref(),
        cert.as_deref(),
        key.as_deref(),
    )
    .await
    .map_err(anyhow::Error::from_boxed)?;
    let js = if let Some(domain) = &cfg.nats_domain {
        async_nats::jetstream::with_domain(nats_client.clone(), domain)
    } else {
        async_nats::jetstream::new(nats_client.clone())
    };

    if let (Some(kv_bucket), Some(kv_key), Some(obj_bucket)) = (
        cfg.operator_kv_bucket.clone(),
        cfg.operator_kv_key.clone(),
        cfg.operator_object_bucket.clone(),
    ) {
        let mgr = Arc::clone(&catalog_manager);
        let watch_js = js.clone();
        tokio::spawn(async move {
            catalog_store::watch_operator_layer(mgr, watch_js, kv_bucket, kv_key, obj_bucket).await;
        });
    }

    let reported = Arc::clone(&metrics);
    let metrics_instance = cfg.instance_name();
    let metrics_subject = cfg.metrics_subject();
    let metrics_interval = Duration::from_secs(cfg.metrics_interval_secs.max(1));
    tokio::spawn(async move {
        reported
            .report_loop(
                metrics_instance,
                metrics_interval,
                nats_client,
                metrics_subject,
            )
            .await;
    });

    let (pub_tx, pub_rx) = tokio::sync::mpsc::channel(1024);
    let transport: Arc<dyn publisher::BatchTransport> = Arc::new(
        publisher::JetStreamTransport::new(js, cert_policy.map(Arc::new)),
    );
    let mut outcome_rxs = Vec::with_capacity(receivers.len());
    let (outcome_tx, outcome_rx) = tokio::sync::mpsc::unbounded_channel();
    outcome_rxs.push(outcome_rx);
    let extra_workers = receivers.len().saturating_sub(1);

    let shutdown = Arc::new(AtomicBool::new(false));
    let shutdown_sig = Arc::clone(&shutdown);
    tokio::spawn(async move {
        wait_for_shutdown_signal().await;
        info!("shutdown signal received; sealing open batches and flushing spool");
        shutdown_sig.store(true, Ordering::Relaxed);
    });

    let pub_metrics = Arc::clone(&metrics);
    let publisher_handle = tokio::spawn(publisher::run_publisher(
        transport,
        spool,
        pub_metrics,
        pub_rx,
        outcome_tx,
    ));

    let mut worker_handles = Vec::with_capacity(receivers.len());
    let mut first_outcome = outcome_rxs.pop();
    for (idx, rx_sock) in receivers.into_iter().enumerate() {
        let w_cfg = cfg.clone();
        let w_metrics = Arc::clone(&metrics);
        let w_catalog = catalog_manager.subscribe();
        let w_pub_tx = pub_tx.clone();
        let w_shutdown = Arc::clone(&shutdown);
        let w_outcome_rx = if idx == 0 {
            first_outcome.take().unwrap()
        } else {
            let (_unused_tx, unused_rx) = tokio::sync::mpsc::unbounded_channel();
            unused_rx
        };
        let handle = std::thread::Builder::new()
            .name(format!("trapd-worker-{idx}"))
            .spawn(move || {
                engine::run_worker(
                    rx_sock,
                    w_cfg,
                    w_metrics,
                    w_catalog,
                    w_pub_tx,
                    w_outcome_rx,
                    w_shutdown,
                );
            })
            .context("failed to spawn trapd worker thread")?;
        worker_handles.push(handle);
    }
    if extra_workers > 0 {
        warn!("inform outcome forwarding currently binds to worker 0 when workers > 1");
    }
    drop(pub_tx);

    for handle in worker_handles {
        let _ = handle.join();
    }
    let _ = publisher_handle.await;
    Ok(())
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut term = signal(SignalKind::terminate()).ok();
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = async {
                if let Some(ref mut sigterm) = term {
                    let _ = sigterm.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

fn ensure_rustls_provider_installed() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

fn resolve_config_path(cli_config: Option<&str>, env_config: Option<&str>) -> String {
    cli_config
        .filter(|value| !value.trim().is_empty())
        .or_else(|| env_config.filter(|value| !value.trim().is_empty()))
        .unwrap_or("/etc/serviceradar/trapd.json")
        .to_string()
}

#[cfg(test)]
mod config_path_tests {
    use super::resolve_config_path;

    #[test]
    fn resolves_config_path() {
        assert_eq!(
            resolve_config_path(Some("/cli/trapd.json"), Some("/env/trapd.json")),
            "/cli/trapd.json"
        );
        assert_eq!(
            resolve_config_path(None, Some("/env/trapd.json")),
            "/env/trapd.json"
        );
        assert_eq!(
            resolve_config_path(None, None),
            "/etc/serviceradar/trapd.json"
        );
    }
}
