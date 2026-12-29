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
use config::{Config, SecurityConfig, SecurityMode};
use jetstream_push::{PeerAuthorizer, PushClient, PushClientOptions, worker::parse_endpoint_specs};
use serviceradar_cert_policy::nats::PeerGuard;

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
    let push_client = PushClient::connect(push_opts).await?;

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

    tokio::task::spawn_blocking(|| worker.join())
        .await?
        .map_err(|_| anyhow::anyhow!("trapd worker panicked"))?;
    publisher_handle.await?;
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
    use super::{SecurityConfig, SecurityMode, resolve_config_path, resolved_nats_tls_paths};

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
