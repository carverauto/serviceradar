// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! ServiceRadar flow collector library entrypoint.
//!
//! Shared by the standalone `serviceradar-flow-collector` binary and the
//! `serviceradar-flow-collector-addon` native agent add-on.

pub mod config;
pub mod error;
pub mod flowpb;
pub mod host_slice;
pub mod ipfix_tls;
pub mod listener;
pub mod metrics;
pub mod netflow;
pub mod publisher;
pub mod sflow;
#[cfg(test)]
mod test_packets;

use std::sync::{Arc, Once};
use std::time::{Duration, Instant};

use anyhow::Result;
use tokio::net::UdpSocket;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;

pub use config::{
    Config, HostNetworkVisibilityStatus, HostSliceConfig, IpfixTlsConfig, ListenerConfig,
    PendingFlowsCacheConfig, SecurityConfig, SecurityMode, TlsConfig,
};
use host_slice::HostSliceRouter;
use ipfix_tls::IpfixTlsListener;
use listener::{FlowOutput, Listener, build_handler};
use metrics::{
    HostSliceMetricsRegistry, ListenerMetrics, MetricsReporter, SubjectDropRegistry,
    run_prometheus_server,
};
pub use publisher::{OutboundFlow, Publisher, ready_marker_path};

/// Default graceful drain budget for embedded runtimes that do not configure
/// `TERMINATION_GRACE_PERIOD_SECONDS`.
pub const DEFAULT_SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(10);

/// Installs the ring rustls crypto provider once per process.
pub fn ensure_rustls_provider_installed() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

/// Computes the drain budget from `TERMINATION_GRACE_PERIOD_SECONDS` (default
/// 45s minus a 2s teardown margin, matching historical CLI behavior).
pub fn drain_budget_from_env() -> Duration {
    let grace_secs: u64 = std::env::var("TERMINATION_GRACE_PERIOD_SECONDS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(45)
        .max(1);
    Duration::from_secs(grace_secs.saturating_sub(2).max(1))
}

/// Runs the flow collector until the publisher exits or `shutdown_rx` signals
/// shutdown, draining forwarders and the publisher within
/// [`drain_budget_from_env`].
pub async fn run_with_shutdown(config: Config, shutdown_rx: watch::Receiver<bool>) -> Result<()> {
    run_with_shutdown_and_drain(config, shutdown_rx, drain_budget_from_env()).await
}

/// Runs the flow collector until the publisher exits or `shutdown_rx` signals
/// shutdown, draining forwarders and the publisher within `drain_timeout`.
pub async fn run_with_shutdown_and_drain(
    config: Config,
    mut shutdown_rx: watch::Receiver<bool>,
    drain_timeout: Duration,
) -> Result<()> {
    ensure_rustls_provider_installed();
    config.validate()?;

    let config = Arc::new(config);
    let host_slice_router = Arc::new(HostSliceRouter::from_config(&config));
    let host_slice_metrics = Arc::new(HostSliceMetricsRegistry::new(
        HostSliceRouter::metric_slices(&config),
    ));
    let subject_drops = Arc::new(SubjectDropRegistry::new());

    // Publisher fan-in: each listener owns a bounded per-listener mpsc and the
    // publisher consumes from a single merged channel. This isolates noisy
    // listeners from quiet ones — a saturated sflow stream no longer steals
    // capacity from a sparse netflow stream.
    let (publisher_tx, publisher_rx) = mpsc::channel::<OutboundFlow>(config.channel_size);

    let publisher = Publisher::new(
        Arc::clone(&config),
        publisher_rx,
        Arc::clone(&host_slice_metrics),
    )
    .with_shutdown(shutdown_rx.clone());
    let mut publisher_handle = tokio::spawn(async move { publisher.run().await });

    let mut listener_handles: Vec<JoinHandle<()>> = Vec::new();
    let mut all_metrics: Vec<Arc<ListenerMetrics>> = Vec::new();
    let mut forwarder_handles: Vec<JoinHandle<()>> = Vec::new();

    for listener_cfg in &config.listeners {
        let metrics = Arc::new(ListenerMetrics::new(
            listener_cfg.protocol_name(),
            listener_cfg.listen_addr().to_string(),
        ));
        all_metrics.push(Arc::clone(&metrics));

        let cap = listener_cfg.channel_size(config.channel_size);
        let (listener_tx, mut listener_rx) = mpsc::channel::<OutboundFlow>(cap);

        let publisher_tx_for_listener = publisher_tx.clone();
        let protocol_for_forwarder = listener_cfg.protocol_name().to_string();
        let addr_for_forwarder = listener_cfg.listen_addr().to_string();
        forwarder_handles.push(tokio::spawn(async move {
            while let Some(msg) = listener_rx.recv().await {
                if publisher_tx_for_listener.send(msg).await.is_err() {
                    log::warn!(
                        "[{}@{}] Publisher channel closed; forwarder stopping",
                        protocol_for_forwarder,
                        addr_for_forwarder
                    );
                    break;
                }
            }
        }));

        let protocol = listener_cfg.protocol_name().to_string();
        let addr = listener_cfg.listen_addr().to_string();
        let bind_result: Result<()> = match listener_cfg {
            ListenerConfig::IpfixTls { tls, .. } => {
                let output = FlowOutput::new(
                    listener_cfg.subject().to_string(),
                    Arc::clone(&host_slice_router),
                    listener_tx,
                    metrics,
                    Arc::clone(&subject_drops),
                );
                IpfixTlsListener::bind(listener_cfg.listen_addr(), tls.clone(), output)
                    .await
                    .map(|listener| {
                        listener_handles.push(tokio::spawn(async move {
                            if let Err(e) = listener.run().await {
                                log::error!("[{}@{}] Listener error: {}", protocol, addr, e);
                            }
                        }));
                    })
            }
            _ => {
                let handler = build_handler(listener_cfg, Arc::clone(&metrics));
                UdpSocket::bind(listener_cfg.listen_addr())
                    .await
                    .map_err(anyhow::Error::from)
                    .map(|socket| {
                        let listener = Listener::new(
                            handler,
                            socket,
                            listener_cfg.buffer_size(),
                            listener_cfg.subject().to_string(),
                            Arc::clone(&host_slice_router),
                            listener_tx,
                            metrics,
                            Arc::clone(&subject_drops),
                        );
                        listener_handles.push(tokio::spawn(async move {
                            if let Err(e) = listener.run().await {
                                log::error!("[{}@{}] Listener error: {}", protocol, addr, e);
                            }
                        }));
                    })
            }
        };

        if let Err(err) = bind_result {
            for handle in listener_handles {
                handle.abort();
            }
            for handle in forwarder_handles {
                handle.abort();
            }
            publisher_handle.abort();
            return Err(err);
        }
    }

    // Drop the original publisher sender so the publisher shuts down when all
    // forwarders complete after listeners stop.
    drop(publisher_tx);

    let subject_drops_for_reporter = Arc::clone(&subject_drops);
    let reporter_metrics = all_metrics.clone();
    let mut metrics_handle = tokio::spawn(async move {
        MetricsReporter::run(
            reporter_metrics,
            host_slice_metrics,
            subject_drops_for_reporter,
        )
        .await;
    });

    let prom_handle = config.metrics_addr.clone().map(|addr| {
        let prom_metrics = all_metrics.clone();
        let ready_path = ready_marker_path(Some(&config));
        tokio::spawn(async move {
            if let Err(e) = run_prometheus_server(addr, prom_metrics, ready_path).await {
                log::error!("Prometheus metrics server error: {}", e);
            }
        })
    });

    log::info!("Flow collector started successfully");

    let mut draining = false;
    let mut exit_result = Ok(());

    if *shutdown_rx.borrow() {
        log::info!("Shutdown already signaled; draining listeners and publisher");
        draining = true;
    } else {
        tokio::select! {
            result = &mut publisher_handle => {
                match result {
                    Ok(Ok(())) => log::info!("Publisher task completed"),
                    Ok(Err(e)) => {
                        log::error!("Publisher task failed: {}", e);
                        exit_result = Err(e);
                    }
                    Err(e) => {
                        log::error!("Publisher task panicked: {}", e);
                        exit_result = Err(anyhow::anyhow!("publisher task panicked: {e}"));
                    }
                }
            }
            _ = &mut metrics_handle => {
                log::info!("Metrics reporter task completed");
            }
            _ = shutdown_rx.changed() => {
                log::info!(
                    "Shutdown signal received; stopping listeners (not forwarders) so queued flows drain"
                );
                draining = true;
            }
        }
    }

    if draining {
        // Abort only listeners. Each aborted listener drops its mpsc Sender;
        // forwarders keep draining their Receivers, then drop publisher Senders.
        for handle in listener_handles {
            handle.abort();
        }

        let deadline = Instant::now() + drain_timeout;
        log::info!("Drain deadline {:?} from now", drain_timeout);

        for mut handle in forwarder_handles {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                log::warn!("Drain deadline hit while awaiting forwarders");
                handle.abort();
                continue;
            }
            match tokio::time::timeout(remaining, &mut handle).await {
                Ok(_) => {}
                Err(_) => {
                    log::warn!("Forwarder drain timed out against absolute deadline");
                    handle.abort();
                }
            }
        }

        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            log::error!("No time left for publisher drain after forwarders");
            publisher_handle.abort();
        } else {
            match tokio::time::timeout(remaining, &mut publisher_handle).await {
                Ok(Ok(Ok(()))) => log::info!("Publisher drained and exited cleanly"),
                Ok(Ok(Err(e))) => {
                    log::error!("Publisher exited with error during drain: {}", e);
                    exit_result = Err(e);
                }
                Ok(Err(e)) => {
                    log::error!("Publisher task panicked during drain: {}", e);
                    exit_result = Err(anyhow::anyhow!("publisher task panicked: {e}"));
                }
                Err(_) => {
                    log::error!("Timed out waiting for publisher drain against absolute deadline");
                    publisher_handle.abort();
                }
            }
        }
    } else {
        for handle in listener_handles {
            handle.abort();
        }
        for handle in forwarder_handles {
            handle.abort();
        }
        publisher_handle.abort();
    }

    metrics_handle.abort();
    if let Some(handle) = prom_handle {
        handle.abort();
    }

    log::info!("Flow collector shutting down");
    exit_result
}
