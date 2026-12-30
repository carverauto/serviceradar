//! Unified log collector library for ServiceRadar.
//!
//! Logging uses the `log` facade only so embedders (such as the native
//! agent-sidecar add-on) control log routing and keep stdout clean for the
//! go-plugin handshake.

pub mod config;
#[cfg(feature = "otel")]
pub mod otel_pipeline;
pub mod rules;

pub use config::{Config, validate_nats_url};

use std::net::SocketAddr;
use std::sync::Once;
use std::time::Duration;

#[cfg(feature = "syslog")]
use anyhow::Context;
use anyhow::Result;
#[cfg(feature = "otel")]
use log::error;
use log::info;
use tokio::sync::watch;
use tokio::task::{JoinError, JoinHandle, JoinSet};
use tonic_health::ServingStatus;
use tonic_health::server::health_reporter;

const HEALTH_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(2);

/// Optional CLI/bootstrap overrides supplied by the standalone binary.
#[derive(Default)]
pub struct RuntimeOptions {
    /// Pre-loaded Flowgger TOML content (used by the CLI after env/pinned merge).
    #[cfg(feature = "syslog")]
    pub flowgger_config: Option<String>,
    /// OTEL environment overrides (used by the CLI after env/pinned merge).
    #[cfg(feature = "otel")]
    pub otel_overrides: Option<otel_pipeline::OtelEnvOverrides>,
}

/// Install the process-wide `ring` rustls crypto provider once.
pub fn ensure_rustls_provider_installed() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

/// Run the enabled syslog (Flowgger) and OTEL pipelines plus the gRPC health
/// server until `shutdown_rx` signals `true` (or its sender drops) or a
/// pipeline exits unexpectedly.
pub async fn run_with_shutdown(cfg: Config, shutdown_rx: watch::Receiver<bool>) -> Result<()> {
    run_with_options(cfg, RuntimeOptions::default(), shutdown_rx).await
}

/// Run the collector with optional pre-loaded Flowgger config / OTEL overrides.
pub async fn run_with_options(
    cfg: Config,
    options: RuntimeOptions,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    ensure_rustls_provider_installed();
    cfg.validate()?;

    if *shutdown_rx.borrow() {
        return Ok(());
    }

    #[cfg(feature = "syslog")]
    let flowgger_config = if cfg.flowgger.enabled {
        match options.flowgger_config {
            Some(content) => Some(content),
            None => Some(
                std::fs::read_to_string(&cfg.flowgger.config_file).with_context(|| {
                    format!(
                        "failed to read flowgger config {}",
                        cfg.flowgger.config_file
                    )
                })?,
            ),
        }
    } else {
        None
    };

    let mut health_server = tonic::transport::Server::builder();
    #[cfg(feature = "syslog")]
    if let Some(flowgger_config) = flowgger_config.as_deref()
        && let Some(tls) = flowgger::health_tls_config(flowgger_config)?
    {
        health_server = health_server.tls_config(tls)?;
    }

    #[cfg(feature = "syslog")]
    let (rules, rules_task): (_, Option<JoinHandle<()>>) = match cfg.rules.as_ref() {
        Some(rules_cfg) => {
            let source = rules_cfg.source()?;
            let active = std::sync::Arc::new(serviceradar_zen_normalize::ActiveRules::new(
                rules_cfg.stream_name.clone(),
                rules_cfg.subject.clone(),
            ));
            let following = std::sync::Arc::clone(&active);
            let handle = match source {
                config::RulesSource::Nats(nats) => {
                    info!(
                        "Following Zen ruleset {} in NATS bucket {}",
                        active.key(),
                        nats.bucket
                    );
                    tokio::spawn(rules::follow(rules::NatsBucket(nats.clone()), following))
                }
                config::RulesSource::Datasvc(datasvc) => {
                    info!("Following Zen ruleset {} in datasvc", active.key());
                    tokio::spawn(rules::follow(rules::Datasvc(datasvc.endpoint()), following))
                }
            };
            (Some(active), Some(handle))
        }
        None => (None, None),
    };
    #[cfg(not(feature = "syslog"))]
    let rules_task: Option<JoinHandle<()>> = None;

    let mut pipelines: JoinSet<Result<&'static str>> = JoinSet::new();

    // --- Flowgger (syslog) pipeline ---
    // Note: Flowgger owns blocking OS listener threads with no cancellation
    // channel; on shutdown the add-on wrapper bounds the thread join wait.
    #[cfg(feature = "syslog")]
    if let Some(flowgger_config) = flowgger_config {
        info!(
            "Starting Flowgger pipeline with config: {}",
            cfg.flowgger.config_file
        );
        let normalization = rules.map(|rules| flowgger::normalized::Normalization { rules });

        pipelines.spawn_blocking(move || {
            match normalization {
                Some(normalization) => {
                    flowgger::start_normalized_pipeline(&flowgger_config, normalization)
                }
                None => flowgger::start_pipeline(&flowgger_config),
            }
            Ok("flowgger")
        });
    }

    // --- OTEL gRPC collector ---
    #[cfg(feature = "otel")]
    if cfg.otel.enabled {
        let otel_config_path = cfg.otel.config_file.clone();
        let otel_overrides = options.otel_overrides;
        let mut otel_shutdown_rx = shutdown_rx.clone();
        info!("Starting OTEL collector with config: {otel_config_path}");

        pipelines.spawn(async move {
            let mut backoff_secs: u64 = 1;
            loop {
                tokio::select! {
                    biased;
                    _ = wait_for_shutdown(&mut otel_shutdown_rx) => {
                        return Ok("otel");
                    }
                    result = otel_pipeline::start_otel(&otel_config_path, otel_overrides.as_ref()) => {
                        match result {
                            Err(e) => error!("OTEL collector error: {e}"),
                            Ok(()) => error!("OTEL collector exited unexpectedly; restarting"),
                        }
                    }
                }
                tokio::select! {
                    biased;
                    _ = wait_for_shutdown(&mut otel_shutdown_rx) => {
                        return Ok("otel");
                    }
                    _ = tokio::time::sleep(Duration::from_secs(backoff_secs)) => {}
                }
                backoff_secs = (backoff_secs * 2).min(30);
            }
        });
    }

    if pipelines.is_empty() {
        if let Some(task) = rules_task {
            task.abort();
        }
        anyhow::bail!("No inputs enabled — enable at least one of [flowgger] or [otel]");
    }

    // --- Unified gRPC health check ---
    let health_addr: SocketAddr = cfg.health.listen_addr.parse()?;
    let (reporter, health_service) = health_reporter();

    reporter
        .set_service_status("", ServingStatus::Serving)
        .await;
    reporter
        .set_service_status("log-collector", ServingStatus::Serving)
        .await;

    #[cfg(feature = "syslog")]
    if cfg.flowgger.enabled {
        reporter
            .set_service_status("flowgger", ServingStatus::Serving)
            .await;
    }
    #[cfg(feature = "otel")]
    if cfg.otel.enabled {
        reporter
            .set_service_status("otel", ServingStatus::Serving)
            .await;
    }

    let (health_shutdown_tx, mut health_shutdown_rx) = watch::channel(false);
    info!("gRPC health server on {health_addr}");
    let health_task = tokio::spawn(async move {
        health_server
            .add_service(health_service)
            .serve_with_shutdown(health_addr, wait_for_shutdown(&mut health_shutdown_rx))
            .await
    });
    let mut health_task = Some(health_task);

    let outcome = tokio::select! {
        _ = wait_for_shutdown(&mut shutdown_rx) => {
            info!("Shutdown signal received, stopping...");
            Ok(())
        }
        completed = pipelines.join_next() => unexpected_pipeline_exit(completed),
        health_done = async {
            health_task.as_mut().expect("health task running").await
        } => {
            health_task = None;
            unexpected_pipeline_exit(Some(
                health_done.map(|result| result.map(|()| "health").map_err(anyhow::Error::from)),
            ))
        },
    };

    let _ = health_shutdown_tx.send(true);
    if let Some(task) = rules_task {
        task.abort();
    }
    if let Some(mut task) = health_task.take()
        && !task.is_finished()
        && tokio::time::timeout(HEALTH_SHUTDOWN_TIMEOUT, &mut task)
            .await
            .is_err()
    {
        task.abort();
    }
    pipelines.abort_all();

    outcome
}

async fn wait_for_shutdown(rx: &mut watch::Receiver<bool>) {
    while !*rx.borrow() {
        if rx.changed().await.is_err() {
            return;
        }
    }
}

/// Convert an unexpected pipeline completion into a contextual error.
pub fn unexpected_pipeline_exit(
    completed: Option<std::result::Result<Result<&'static str>, JoinError>>,
) -> Result<()> {
    match completed {
        Some(Ok(Ok(name))) => anyhow::bail!("{name} pipeline exited unexpectedly"),
        Some(Ok(Err(err))) => Err(err.context("log collector service failed")),
        Some(Err(err)) => anyhow::bail!("log collector pipeline task failed: {err}"),
        None => anyhow::bail!("all log collector pipelines exited unexpectedly"),
    }
}
