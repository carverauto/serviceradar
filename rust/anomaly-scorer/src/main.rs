// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

use std::sync::Arc;
use std::sync::atomic::Ordering;

use clap::Parser as _;
use serviceradar_anomaly_scorer::{
    config::ScorerConfig,
    health::{ScorerHealth, serve_health},
    runtime::{install_tls_crypto_provider, run},
};
use tokio::sync::watch;
use tracing::{info, warn};

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    install_tls_crypto_provider();
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .init();

    let config = ScorerConfig::parse();
    info!(
        enabled = config.enabled,
        replica_id = %config.replica_id,
        worker_count = config.worker_count,
        metrics_stream = %config.metrics_stream,
        predictions_stream = %config.predictions_stream,
        lease_bucket = %config.lease_bucket,
        eval_interval_secs = config.evaluation_interval_secs,
        max_series = config.max_series,
        "starting serviceradar-anomaly-scorer"
    );

    let health = Arc::new(ScorerHealth::new(config.enabled, config.max_series));
    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    let health_addr = config.health_addr.clone();
    let health_clone = Arc::clone(&health);
    let health_shutdown = shutdown_rx.clone();
    let health_task = tokio::spawn(async move {
        if let Err(err) = serve_health(&health_addr, health_clone, health_shutdown).await {
            warn!(addr = %health_addr, error = %err, "health server exited");
        }
    });

    let signal_tx = shutdown_tx.clone();
    tokio::spawn(async move {
        let _ = wait_for_shutdown_signal().await;
        info!("shutdown signal received; handing off block leases");
        let _ = signal_tx.send(true);
    });

    let result = run(config, Arc::clone(&health), shutdown_rx).await;
    health.shutting_down.store(true, Ordering::Release);
    health.ready.store(false, Ordering::Release);
    let _ = shutdown_tx.send(true);
    health_task.abort();
    result
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .expect("register SIGTERM handler");
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = term.recv() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
