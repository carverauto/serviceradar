// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License").
// SPDX-License-Identifier: Apache-2.0

//! Live JetStream worker loop:
//! - binds per-block pull consumers via `jetstream-pull` (`BindOnlyConsumer`, `PullSession`, `AckBatcher`)
//! - watches `SnapshotName::AnomalyConfig` via `NatsSnapshotWatcher` and hot-reloads between batches
//! - publishes confirmed spike/drift signals via `jetstream-push` (`Publisher`)
//! - performs atomic per-block checkpointing and graceful shutdown handoff.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use anyhow::{Context as _, Result};
use async_nats::jetstream;
use jetstream_pull::lease::ReturnedDeliveries;
use jetstream_pull::{AckHandle, BindOnlyConsumer, PullConfig, PullSession};
use jetstream_push::{AuthConfig, Publisher, PublisherConfig, TlsConfig};
use snapshot_client::{NatsSnapshotWatcher, SnapshotName, SnapshotRegistry};
use tokio::sync::watch;
use tracing::{debug, info, warn};

use crate::checkpoint::{load_block_checkpoint, now_unix_nano, save_block_checkpoint};
use crate::config::{ResolvedRuntimeConfig, ScorerConfig};
use crate::health::ScorerHealth;
use crate::leases::ScorerLeaseManager;
use crate::scorer::{EmittedSignal, ScorerBlockState};
use crate::subject::{block_durable_name, gnmi_block_filter};

const PULL_BATCH_WAIT: Duration = Duration::from_millis(250);
const RECONCILE_INTERVAL: Duration = Duration::from_secs(2);
const PUBLISH_MAX_ATTEMPTS: usize = 3;

struct ActiveBlock {
    session: PullSession,
    state: ScorerBlockState,
}

/// Installs the process-level `rustls` `ring` `CryptoProvider` once.
///
/// Both `ring` and `aws-lc-rs` can be enabled in the workspace feature graph,
/// so `rustls` cannot auto-select a default provider for `async-nats`.
pub fn install_tls_crypto_provider() {
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();
}

/// Runs the full anomaly-scorer runtime until `shutdown` flips to `true`.
pub async fn run(
    config: ScorerConfig,
    health: Arc<ScorerHealth>,
    shutdown: watch::Receiver<bool>,
) -> Result<()> {
    if !config.enabled {
        info!("ANOMALY_SCORER_ENABLED=false; anomaly scorer staying disabled");
        health.enabled.store(false, Ordering::Release);
        health.ready.store(true, Ordering::Release);
        let mut rx = shutdown;
        while !*rx.borrow() {
            if rx.changed().await.is_err() {
                break;
            }
        }
        return Ok(());
    }

    let client = connect_async_nats(&config).await?;
    let js = jetstream::new(client.clone());

    let registry = Arc::new(SnapshotRegistry::new());
    let watcher = Arc::new(NatsSnapshotWatcher::new(
        js.clone(),
        config.snapshot_bucket.clone(),
        Arc::clone(&registry),
    ));

    match watcher.load_initial(&[SnapshotName::AnomalyConfig]).await {
        Ok(()) => {
            if let Some(entry) = registry.anomaly_config.load() {
                info!(
                    version = entry.version,
                    "loaded initial anomaly_config snapshot"
                );
            }
        }
        Err(err) if config.require_config => {
            return Err(err)
                .context("ANOMALY_SCORER_REQUIRE_CONFIG=true and anomaly_config unavailable");
        }
        Err(err) => {
            warn!(error = %err, "anomaly_config snapshot not yet available; starting with safe defaults");
        }
    }

    let watcher_shutdown = shutdown.clone();
    let watcher_task = tokio::spawn(async move {
        if let Err(err) = watcher.watch_loop(watcher_shutdown).await {
            warn!(error = %err, "anomaly_config snapshot watch loop exited");
        }
    });

    let worker_count = config.worker_count.max(1);
    let mut threads = Vec::with_capacity(worker_count);
    for worker_id in 0..worker_count {
        let w_cfg = config.clone();
        let w_js = js.clone();
        let w_reg = Arc::clone(&registry);
        let w_health = Arc::clone(&health);
        let w_shutdown = shutdown.clone();
        let handle = std::thread::Builder::new()
            .name(format!("anomaly-scorer-{worker_id}"))
            .spawn(move || {
                let rt = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .expect("build worker current-thread runtime");
                let local = tokio::task::LocalSet::new();
                local.block_on(&rt, async move {
                    if let Err(err) = run_worker(
                        worker_id,
                        worker_count,
                        w_cfg,
                        w_js,
                        w_reg,
                        w_health,
                        w_shutdown,
                    )
                    .await
                    {
                        warn!(worker_id, error = %format!("{err:#}"), "anomaly-scorer worker exited with error");
                    }
                });
            })
            .context("spawn anomaly-scorer worker thread")?;
        threads.push(handle);
    }

    health.ready.store(true, Ordering::Release);
    for handle in threads {
        let _ = handle.join();
    }
    health.shutting_down.store(true, Ordering::Release);
    health.ready.store(false, Ordering::Release);
    watcher_task.abort();
    Ok(())
}

async fn run_worker(
    worker_id: usize,
    worker_count: usize,
    config: ScorerConfig,
    js: jetstream::Context,
    registry: Arc<SnapshotRegistry>,
    health: Arc<ScorerHealth>,
    mut shutdown: watch::Receiver<bool>,
) -> Result<()> {
    let mut applied_snapshot_version: u64 = 0;
    let mut runtime_cfg =
        resolve_current_config(&config, &registry, &mut applied_snapshot_version, &health);

    let mut lease_mgr = ScorerLeaseManager::new(
        worker_id,
        worker_count,
        &config.replica_id,
        &config.lease_bucket,
        config.lease_ttl(),
        config.lease_renew_interval(),
    );
    let pull_cfg = PullConfig::default();
    let mut blocks: HashMap<u16, ActiveBlock> = HashMap::new();
    let mut publisher: Option<Publisher> = None;
    let mut last_reconcile = Instant::now() - RECONCILE_INTERVAL;

    loop {
        if *shutdown.borrow() {
            break;
        }

        // Hot-reload anomaly_config snapshot between batches without restarting workers.
        if registry.anomaly_config.active_version() != applied_snapshot_version {
            runtime_cfg =
                resolve_current_config(&config, &registry, &mut applied_snapshot_version, &health);
            for active in blocks.values_mut() {
                active.state.apply_runtime_config(runtime_cfg.clone());
            }
            health
                .max_series
                .store(runtime_cfg.engine.max_series, Ordering::Relaxed);
            info!(
                worker_id,
                version = applied_snapshot_version,
                enabled = runtime_cfg.scorer_enabled,
                eval_interval_ns = runtime_cfg.gnmi_evaluation_interval_ns,
                "hot-reloaded anomaly_config snapshot"
            );
        }

        if last_reconcile.elapsed() >= RECONCILE_INTERVAL {
            last_reconcile = Instant::now();
            let (acquired, draining) = lease_mgr.reconcile(&js).await;
            for block_id in draining {
                if let Some(mut active) = blocks.remove(&block_id) {
                    if let Some(dir) = config.checkpoint_dir.as_deref()
                        && active.state.dirty
                    {
                        let _ = save_block_checkpoint(dir, block_id, &active.state.engine);
                    }
                    let returned = active
                        .session
                        .shutdown_handoff(Vec::new())
                        .await
                        .map(|(_, ret)| ret)
                        .unwrap_or_default();
                    lease_mgr.release_block_handoff(block_id, returned).await;
                }
            }
            for block_id in acquired {
                match bind_block_consumer(&js, &config, block_id, &pull_cfg).await {
                    Ok(session) => {
                        let mut state = ScorerBlockState::new(block_id, runtime_cfg.clone());
                        if let Some(dir) = config.checkpoint_dir.as_deref() {
                            load_block_checkpoint(
                                dir,
                                block_id,
                                &mut state.engine,
                                now_unix_nano(),
                                config.checkpoint_max_age_ns(),
                            );
                        }
                        debug!(
                            block_id,
                            filter = %gnmi_block_filter(block_id),
                            "bound gNMI pull consumer for owned block"
                        );
                        blocks.insert(block_id, ActiveBlock { session, state });
                    }
                    Err(err) => {
                        warn!(block_id, error = %err, "failed to bind pull consumer; releasing lease");
                        lease_mgr
                            .release_block_handoff(block_id, ReturnedDeliveries::default())
                            .await;
                    }
                }
            }

            for lost_id in lease_mgr.renew_due().await {
                if let Some(mut active) = blocks.remove(&lost_id) {
                    if let Some(dir) = config.checkpoint_dir.as_deref()
                        && active.state.dirty
                    {
                        let _ = save_block_checkpoint(dir, lost_id, &active.state.engine);
                    }
                    let _ = active.session.shutdown_handoff(Vec::new()).await;
                }
            }

            health.active_blocks.store(blocks.len(), Ordering::Relaxed);
        }

        if blocks.is_empty() {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tokio::time::sleep(Duration::from_millis(200)) => continue,
            }
        }

        let mut total_series = 0usize;
        let mut total_counters = 0usize;
        let mut total_dropped = 0u64;
        let mut total_evicted = 0u64;
        let mut total_excluded = 0u64;
        let mut total_scored = 0u64;
        let mut total_drops = serviceradar_anomaly_engine::engine::CounterDropCounts::default();

        let block_ids: Vec<u16> = blocks.keys().copied().collect();
        for block_id in block_ids {
            if *shutdown.borrow() {
                break;
            }
            let Some(active) = blocks.get_mut(&block_id) else {
                continue;
            };

            let _ = active.session.pull(64, 1024 * 1024).await;
            let mut ack_batcher = active.session.create_ack_batcher();
            let mut held_handles: Vec<AckHandle> = Vec::new();
            let mut emitted_all: Vec<EmittedSignal> = Vec::new();

            loop {
                match active.session.next_message_timeout(PULL_BATCH_WAIT).await {
                    Ok(Some(pulled)) => {
                        let (signals, _summary) =
                            active.state.score_batch_bytes(&pulled.message.payload);
                        emitted_all.extend(signals);
                        held_handles.push(pulled.handle);
                        if held_handles.len() >= 64 {
                            break;
                        }
                    }
                    Ok(None) => break,
                    Err(err) => {
                        warn!(block_id, error = %err, "pull session error");
                        break;
                    }
                }
            }

            if !held_handles.is_empty() {
                let mut publish_ok = true;
                if !emitted_all.is_empty() {
                    if publisher.is_none() {
                        match connect_push_publisher(&config).await {
                            Ok(pub_conn) => publisher = Some(pub_conn),
                            Err(err) => {
                                warn!(error = %err, "jetstream-push connect failed");
                                publish_ok = false;
                            }
                        }
                    }
                    if let Some(pub_conn) = publisher.as_ref() {
                        for sig in &emitted_all {
                            if let Err(err) = publish_signal(pub_conn, &config, sig).await {
                                warn!(
                                    block_id,
                                    subject = %sig.subject,
                                    error = %err,
                                    "failed to publish anomaly signal; nacking batch"
                                );
                                health
                                    .publish_failures_total
                                    .fetch_add(1, Ordering::Relaxed);
                                publish_ok = false;
                                publisher = None;
                                break;
                            }
                            health.emitted_signals_total.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                }

                for handle in held_handles {
                    active.session.mark_settled(&handle);
                    if publish_ok {
                        ack_batcher.queue_ack(handle);
                    } else {
                        ack_batcher.queue_backoff_nak_for_attempt(handle, &pull_cfg);
                    }
                }
                if let Err(err) = ack_batcher.flush().await {
                    warn!(block_id, error = %err, "ack/nak batch flush failed");
                }
            }

            if let Some(dir) = config.checkpoint_dir.as_deref()
                && active.state.dirty
                && config.checkpoint_every_batches > 0
                && active.state.batches_since_checkpoint >= config.checkpoint_every_batches
                && save_block_checkpoint(dir, block_id, &active.state.engine).is_ok()
            {
                active.state.dirty = false;
                active.state.batches_since_checkpoint = 0;
            }

            total_series = total_series.saturating_add(active.state.engine.series_count());
            total_counters = total_counters.saturating_add(active.state.engine.counter_count());
            total_dropped = total_dropped.saturating_add(active.state.engine.dropped_at_capacity);
            total_evicted = total_evicted.saturating_add(active.state.evicted_series_total);
            total_excluded = total_excluded.saturating_add(active.state.excluded_points_total);
            total_scored = total_scored.saturating_add(active.state.scored_points_total);
            let drops = active.state.counter_drop_counts();
            total_drops.warmup = total_drops.warmup.saturating_add(drops.warmup);
            total_drops.invalid_sample = total_drops
                .invalid_sample
                .saturating_add(drops.invalid_sample);
            total_drops.at_capacity = total_drops.at_capacity.saturating_add(drops.at_capacity);
            total_drops.reset_lineage = total_drops
                .reset_lineage
                .saturating_add(drops.reset_lineage);
            total_drops.non_monotonic_time = total_drops
                .non_monotonic_time
                .saturating_add(drops.non_monotonic_time);
            total_drops.gap = total_drops.gap.saturating_add(drops.gap);
            total_drops.implausible_delta = total_drops
                .implausible_delta
                .saturating_add(drops.implausible_delta);
        }

        health.active_series.store(total_series, Ordering::Relaxed);
        health
            .active_counters
            .store(total_counters, Ordering::Relaxed);
        health
            .dropped_at_capacity
            .store(total_dropped, Ordering::Relaxed);
        health
            .evicted_series_total
            .store(total_evicted, Ordering::Relaxed);
        health
            .excluded_points_total
            .store(total_excluded, Ordering::Relaxed);
        health
            .scored_points_total
            .store(total_scored, Ordering::Relaxed);
        health.update_counter_drops(total_drops);
    }

    // Graceful shutdown: save dirty checkpoints, NAK held messages, hand off leases.
    let mut returned_map = HashMap::new();
    for (block_id, mut active) in blocks {
        if let Some(dir) = config.checkpoint_dir.as_deref()
            && active.state.dirty
        {
            let _ = save_block_checkpoint(dir, block_id, &active.state.engine);
        }
        let returned = active
            .session
            .shutdown_handoff(Vec::new())
            .await
            .map(|(_, ret)| ret)
            .unwrap_or_default();
        returned_map.insert(block_id, returned);
    }
    lease_mgr.release_all_handoff(returned_map).await;
    Ok(())
}

fn resolve_current_config(
    scorer: &ScorerConfig,
    registry: &SnapshotRegistry,
    applied_version: &mut u64,
    health: &ScorerHealth,
) -> ResolvedRuntimeConfig {
    if let Some(entry) = registry.anomaly_config.load() {
        *applied_version = entry.version;
        health
            .config_version
            .store(entry.version, Ordering::Relaxed);
        ResolvedRuntimeConfig::from_snapshot(scorer, &entry.value)
    } else {
        ResolvedRuntimeConfig::from_defaults(scorer)
    }
}

async fn bind_block_consumer(
    js: &jetstream::Context,
    config: &ScorerConfig,
    block_id: u16,
    pull_cfg: &PullConfig,
) -> Result<PullSession> {
    let durable = block_durable_name(&config.consumer_base, block_id);
    let mut consumer = BindOnlyConsumer::new(
        js.clone(),
        config.metrics_stream.clone(),
        durable.as_str(),
        pull_cfg.clone(),
    )?;
    if !consumer.try_bind_once().await? {
        anyhow::bail!(
            "consumer '{durable}' on stream '{}' not provisioned",
            config.metrics_stream
        );
    }
    Ok(consumer.start_session(true)?)
}

async fn publish_signal(
    publisher: &Publisher,
    config: &ScorerConfig,
    signal: &EmittedSignal,
) -> Result<()> {
    let stream = config.predictions_stream.as_bytes();
    let domain = config.nats_domain.as_deref().map(str::as_bytes);
    let subject = signal.subject.as_bytes();
    let msg_id = signal.event_id.as_bytes();

    let mut last_err = None;
    for attempt in 1..=PUBLISH_MAX_ATTEMPTS {
        match publisher
            .publish_slice(subject, stream, domain, msg_id, &signal.payload_otlp)
            .await
        {
            Ok(ack) if ack.sequence > 0 => return Ok(()),
            Ok(_) => {
                last_err = Some(anyhow::anyhow!("unexpected zero JetStream ack sequence"));
            }
            Err(err) => {
                last_err = Some(err.into());
            }
        }
        if attempt < PUBLISH_MAX_ATTEMPTS {
            tokio::time::sleep(Duration::from_millis(50 << (attempt - 1))).await;
        }
    }
    Err(last_err.unwrap_or_else(|| anyhow::anyhow!("signal publish failed")))
}

async fn connect_async_nats(config: &ScorerConfig) -> Result<async_nats::Client> {
    install_tls_crypto_provider();
    let mut opts = async_nats::ConnectOptions::new();
    if let Some(creds) = config.nats_creds_file.as_deref() {
        opts = opts
            .credentials_file(creds)
            .await
            .with_context(|| format!("load NATS credentials from {}", creds.display()))?;
    }
    if let Some(ca) = config.nats_ca_file.as_deref() {
        opts = opts
            .add_root_certificates(ca.to_path_buf())
            .require_tls(true);
    }
    if let (Some(cert), Some(key)) = (
        config.nats_cert_file.as_deref(),
        config.nats_key_file.as_deref(),
    ) {
        opts = opts.add_client_certificate(cert.to_path_buf(), key.to_path_buf());
    }
    opts.connect(&config.nats_url)
        .await
        .with_context(|| format!("connect to NATS at {}", config.nats_url))
}

async fn connect_push_publisher(config: &ScorerConfig) -> Result<Publisher> {
    install_tls_crypto_provider();
    let (scheme, host_port) = config
        .nats_url
        .split_once("://")
        .unwrap_or(("nats", config.nats_url.as_str()));
    let host_port = host_port.split('/').next().unwrap_or(host_port);
    let addr: SocketAddr = tokio::net::lookup_host(host_port)
        .await
        .with_context(|| format!("resolve NATS host '{host_port}'"))?
        .next()
        .with_context(|| format!("no address for NATS host '{host_port}'"))?;

    let mut pub_cfg = PublisherConfig::plain(addr);
    if matches!(scheme, "tls" | "nats+tls") || config.nats_ca_file.is_some() {
        let ca_path = config
            .nats_ca_file
            .as_deref()
            .context("TLS NATS URL requires NATS_CA_FILE")?;
        let ca_pem = std::fs::read(ca_path)
            .with_context(|| format!("read CA cert {}", ca_path.display()))?;
        let client_cert_pem = match config.nats_cert_file.as_deref() {
            Some(p) => Some(std::fs::read(p)?),
            None => None,
        };
        let client_key_pem = match config.nats_key_file.as_deref() {
            Some(p) => Some(std::fs::read(p)?),
            None => None,
        };
        let server_name = host_port
            .rsplit_once(':')
            .map_or(host_port, |(h, _)| h)
            .trim_matches(|c| c == '[' || c == ']');
        pub_cfg.server_name = Some(server_name.to_owned());
        pub_cfg.tls = Some(TlsConfig {
            ca_pem,
            client_cert_pem,
            client_key_pem,
            tls_first: false,
            client_config: None,
        });
    }
    if let Some(creds_path) = config.nats_creds_file.as_deref() {
        pub_cfg.auth = parse_creds_file(creds_path)?;
    }
    Publisher::connect(pub_cfg)
        .await
        .context("connect jetstream-push publisher")
}

fn parse_creds_file(path: &Path) -> Result<AuthConfig> {
    let raw = std::fs::read_to_string(path)
        .with_context(|| format!("read NATS creds {}", path.display()))?;
    let jwt = extract_pem_block(&raw, "NATS USER JWT")
        .context("missing NATS USER JWT block in creds file")?;
    let seed = extract_pem_block(&raw, "USER NKEY SEED")
        .context("missing USER NKEY SEED block in creds file")?;
    Ok(AuthConfig::Creds { jwt, seed })
}

fn extract_pem_block(contents: &str, label: &str) -> Option<String> {
    let begin = format!("-----BEGIN {label}-----");
    let end = format!("-----END {label}-----");
    let start = contents.find(&begin)? + begin.len();
    let tail = &contents[start..];
    let stop = tail.find(&end)?;
    Some(tail[..stop].trim().to_owned())
}

#[cfg(test)]
mod tests {
    use super::install_tls_crypto_provider;

    #[test]
    fn install_tls_crypto_provider_is_idempotent_and_sets_default() {
        install_tls_crypto_provider();
        install_tls_crypto_provider();
        assert!(rustls::crypto::CryptoProvider::get_default().is_some());
    }
}
