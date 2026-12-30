// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Shared-nothing per-core gNMI collector runtime and NATS control responder.
//!
//! Each worker runs on its own OS thread with a `current_thread` Tokio runtime,
//! `LocalSet`, one dedicated `jetstream_push::Publisher`, one `PoolLeaseManager`
//! for `block_id % workers == worker_id`, exclusive target ownership, and zero
//! shared mutable target maps or cross-core sample queues.

use std::{
    cell::RefCell,
    collections::{HashMap, HashSet},
    net::SocketAddr,
    rc::Rc,
    sync::Arc,
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::Context as JsContext;
use bytes::BytesMut;
use futures::{StreamExt, future::join_all};
use jetstream_push::{
    AuthConfig, IngressIdGenerator, Publisher, PublisherConfig, TlsConfig as PushTlsConfig,
};
use serde::{Deserialize, Serialize};
use tokio::{
    sync::{mpsc, watch},
    task::{JoinHandle, LocalSet},
};
use tracing::{debug, error, info, warn};

use crate::{
    batch::{BatchBuilder, BatchConfig, BatchPushError, Route},
    client::{ReconnectGate, Subscription, is_fatal_publish_error, probe_capabilities},
    config::{CapabilitiesReport, Event, MetricId, sync_sleep},
    credentials::{CredentialLease, RedeemCredentialRequest, RedeemError, redeem_credential},
    desired::{
        CredentialGrantRef, DEFAULT_DESIRED_BUCKET, DesiredEvent, DesiredTarget, DesiredWatcher,
        TargetConnectMode,
    },
    dialout::{
        DialOutArrival, DialOutTargetIndex, DialOutTlsConfig, attach_dialout_channel,
        run_dialout_listener,
    },
    leases::{DEFAULT_LEASE_BUCKET, LeaseOwnershipMask, PoolLeaseManager, validate_pool_id},
    ocsf::{
        OcsfIdGenerator, build_capabilities_probe_event_with_id_gen,
        build_lifecycle_gap_event_with_id_gen, notification_from_attrs,
    },
    projection::{MappedSample, SampleValue},
};

pub const PROBE_SUBJECT_PREFIX: &str = "serviceradar.control.gnmi.probe";
pub const PROBE_REQUEST_SCHEMA_V1: &str = "serviceradar.gnmi.capabilities_probe_request.v1";

const TASK_STOP_TIMEOUT: Duration = Duration::from_secs(2);
const CREDENTIAL_RETRY_INTERVAL: Duration = Duration::from_millis(200);
const MAX_CONCURRENT_PROBES: usize = 16;
const MAX_PROBE_TIMEOUT_MS: u64 = 60_000;
const DESIRED_FANOUT_QUEUE_CAP: usize = 1024;
const LEASE_EXPIRY_JITTER_GUARD: Duration = Duration::from_millis(1);
const SELF_TELEMETRY_BATCH_CONFIG: BatchConfig = BatchConfig {
    max_points: 16,
    max_bytes: 4096,
    max_age: Duration::from_secs(1),
};

mod connection;
mod dialout_session;
mod events;
mod probes;
mod sessions;
mod subscription;
mod targets;
mod telemetry;
mod worker;

pub use connection::{connect_nats, load_root_store, parse_nats_creds_file};
pub use probes::{
    ProbeRequest, probe_queue_group, probe_subject, run_probe_and_emit, serve_probe_requests,
};

use connection::{
    ValidatedNatsEndpoint, connect_nats_until_shutdown, connect_push_publisher,
    try_connect_publisher,
};
use dialout_session::run_dialout_session;
use events::{EventOutput, WorkerNats};
use probes::run_probe_responder;
use sessions::{
    GrantAcquireResult, redeem_grant_into_lease, require_and_redeem_grant, run_dialin_target_loop,
    wait_for_lease_expiry,
};
use subscription::{SessionLoopOutcome, drive_subscription_with_credentials};
use targets::{
    apply_desired_snapshot, handle_dialout_arrival, prune_finished_targets,
    reconcile_single_target, stop_active_target, stop_all_active_targets, stop_targets_for_blocks,
    terminate_tasks_concurrently,
};
use telemetry::{build_self_telemetry_builder, effective_batch_max_bytes, emit_self_telemetry};
use worker::run_worker;

#[derive(Clone, Debug)]
pub struct DaemonConfig {
    pub pool_id: String,
    pub replica_id: String,
    pub nats_url: String,
    pub nats_ca_file: Option<String>,
    pub nats_cert_file: Option<String>,
    pub nats_key_file: Option<String>,
    pub nats_creds_file: Option<String>,
    pub nats_tls_first: bool,
    pub nats_inbox_prefix: Option<String>,
    pub desired_bucket: String,
    pub lease_bucket: String,
    pub metrics_stream: String,
    pub events_stream: String,
    pub nats_domain: Option<String>,
    pub partition: String,
    pub workers: usize,
    pub dialout_listen_addr: Option<SocketAddr>,
    pub dialout_ca_file: Option<String>,
    pub dialout_cert_file: Option<String>,
    pub dialout_key_file: Option<String>,
    pub lease_ttl: Duration,
    pub lease_renew_interval: Duration,
    pub shutdown_drain_timeout: Duration,
    pub self_telemetry_interval: Duration,
    pub batch: BatchConfig,
}

impl Default for DaemonConfig {
    fn default() -> Self {
        Self {
            pool_id: "default".to_owned(),
            replica_id: default_replica_id(),
            nats_url: "nats://127.0.0.1:4222".to_owned(),
            nats_ca_file: None,
            nats_cert_file: None,
            nats_key_file: None,
            nats_creds_file: None,
            nats_tls_first: false,
            nats_inbox_prefix: None,
            desired_bucket: DEFAULT_DESIRED_BUCKET.to_owned(),
            lease_bucket: DEFAULT_LEASE_BUCKET.to_owned(),
            metrics_stream: "metrics".to_owned(),
            events_stream: "events".to_owned(),
            nats_domain: None,
            partition: "default".to_owned(),
            workers: default_worker_count(),
            dialout_listen_addr: None,
            dialout_ca_file: None,
            dialout_cert_file: None,
            dialout_key_file: None,
            lease_ttl: Duration::from_secs(15),
            lease_renew_interval: Duration::from_secs(5),
            shutdown_drain_timeout: Duration::from_secs(10),
            self_telemetry_interval: Duration::from_secs(15),
            batch: BatchConfig::default(),
        }
    }
}

pub fn default_replica_id() -> String {
    std::env::var("HOSTNAME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| format!("gnmi-{}", std::process::id()))
}

pub fn default_worker_count() -> usize {
    thread::available_parallelism()
        .map(std::num::NonZeroUsize::get)
        .unwrap_or(1)
        .max(1)
}

#[derive(Clone, Copy, Default)]
struct WorkerCounters {
    active_sessions: u64,
    reconnects: u64,
    dropped_points: u64,
    gap_events: u64,
    last_puback_latency_ns: u64,
}

enum WorkerDesiredMsg {
    Snapshot(Vec<(String, u64, DesiredTarget)>),
    Event(DesiredEvent),
}

struct ActiveSessionGuard(Rc<RefCell<WorkerCounters>>);

impl ActiveSessionGuard {
    fn acquire(counters: &Rc<RefCell<WorkerCounters>>) -> Self {
        {
            let mut c = counters.borrow_mut();
            c.active_sessions = c.active_sessions.saturating_add(1);
        }
        Self(Rc::clone(counters))
    }
}

impl Drop for ActiveSessionGuard {
    fn drop(&mut self) {
        let mut c = self.0.borrow_mut();
        c.active_sessions = c.active_sessions.saturating_sub(1);
    }
}

struct DialOutTunnelHandle {
    tunnel_target_id: String,
    peer_identity: String,
    channel: Rc<RefCell<Option<tonic::transport::Channel>>>,
    tunnel_cancel: watch::Sender<bool>,
}

struct ActiveTarget {
    desired: DesiredTarget,
    effective_max_bytes: usize,
    cancel_tx: watch::Sender<bool>,
    grant_tx: watch::Sender<Option<CredentialGrantRef>>,
    dialout: Option<DialOutTunnelHandle>,
    task: JoinHandle<()>,
}

pub struct CollectorDaemon;

impl CollectorDaemon {
    pub fn validate_config(config: &DaemonConfig) -> Result<()> {
        Self::validate_config_internal(config).map(|_| ())
    }

    fn validate_config_internal(
        config: &DaemonConfig,
    ) -> Result<(ValidatedNatsEndpoint, Option<DialOutTlsConfig>)> {
        validate_pool_id(&config.pool_id)?;
        ensure!(config.workers >= 1, "workers must be >= 1");
        ensure!(config.batch.max_points > 0, "batch.max_points must be > 0");
        ensure!(config.batch.max_bytes > 0, "batch.max_bytes must be > 0");
        let nats_cfg = ValidatedNatsEndpoint::parse(config)?;
        let dialout_tls = match (
            config.dialout_listen_addr,
            config.dialout_ca_file.as_deref(),
            config.dialout_cert_file.as_deref(),
            config.dialout_key_file.as_deref(),
        ) {
            (Some(_), Some(ca), Some(cert), Some(key)) => {
                Some(DialOutTlsConfig::from_files(ca, cert, key)?)
            }
            (Some(_), _, _, _) => {
                anyhow::bail!(
                    "dialout_listen_addr requires dialout_ca_file, dialout_cert_file, and dialout_key_file for mTLS"
                );
            }
            (None, _, _, _) => None,
        };
        Ok((nats_cfg, dialout_tls))
    }

    pub fn run(config: DaemonConfig) -> Result<()> {
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        Self::run_with_shutdown(config, shutdown_tx, shutdown_rx)
    }

    pub fn run_with_shutdown(
        config: DaemonConfig,
        shutdown_tx: watch::Sender<bool>,
        shutdown_rx: watch::Receiver<bool>,
    ) -> Result<()> {
        let (nats_cfg, dialout_tls) = Self::validate_config_internal(&config)?;

        let worker_count = config.workers;
        let lease_mask = Arc::new(LeaseOwnershipMask::new());
        let dialout_index = Arc::new(DialOutTargetIndex::new());

        let mut worker_txs = Vec::with_capacity(worker_count);
        let mut worker_rxs = Vec::with_capacity(worker_count);
        let mut desired_txs = Vec::with_capacity(worker_count);
        let mut desired_rxs = Vec::with_capacity(worker_count);
        for _ in 0..worker_count {
            let (tx, rx) = mpsc::channel::<DialOutArrival>(256);
            worker_txs.push(tx);
            worker_rxs.push(rx);
            let (dtx, drx) = mpsc::channel::<WorkerDesiredMsg>(DESIRED_FANOUT_QUEUE_CAP);
            desired_txs.push(dtx);
            desired_rxs.push(drx);
        }

        let (exit_tx, exit_rx) = std::sync::mpsc::channel::<()>();
        let mut handles: Vec<(String, thread::JoinHandle<Result<()>>)> =
            Vec::with_capacity(worker_count + 1);

        {
            let ctrl_cfg = config.clone();
            let ctrl_nats = nats_cfg.clone();
            let ctrl_mask = Arc::clone(&lease_mask);
            let ctrl_index = Arc::clone(&dialout_index);
            let ctrl_stop = shutdown_rx.clone();
            let ctrl_shutdown_tx = shutdown_tx.clone();
            let ctrl_exit = exit_tx.clone();
            let handle = thread::Builder::new()
                .name("gnmi-control".to_owned())
                .spawn(move || {
                    let _notify = ExitNotifier(ctrl_exit);
                    let rt = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .context("build gnmi-control current_thread runtime")?;
                    let local = LocalSet::new();
                    rt.block_on(local.run_until(run_control_plane(
                        ctrl_cfg,
                        ctrl_nats,
                        dialout_tls,
                        ctrl_mask,
                        ctrl_index,
                        worker_txs,
                        desired_txs,
                        ctrl_shutdown_tx,
                        ctrl_stop,
                    )))
                })
                .context("spawn gnmi-control thread")?;
            handles.push(("gnmi-control".to_owned(), handle));
        }

        for (worker_id, (dialout_rx, desired_rx)) in
            worker_rxs.into_iter().zip(desired_rxs).enumerate()
        {
            let w_cfg = config.clone();
            let w_nats = nats_cfg.clone();
            let w_mask = Arc::clone(&lease_mask);
            let w_stop = shutdown_rx.clone();
            let w_exit = exit_tx.clone();
            let name = format!("gnmi-core-{worker_id}");
            let tname = name.clone();
            let handle = thread::Builder::new()
                .name(tname.clone())
                .spawn(move || {
                    let _notify = ExitNotifier(w_exit);
                    let rt = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .with_context(|| format!("build {tname} current_thread runtime"))?;
                    let local = LocalSet::new();
                    rt.block_on(local.run_until(run_worker(
                        worker_id, w_cfg, w_nats, w_mask, dialout_rx, desired_rx, w_stop,
                    )))
                })
                .with_context(|| format!("spawn {name} thread"))?;
            handles.push((name, handle));
        }
        drop(exit_tx);

        let _ = exit_rx.recv();
        let _ = shutdown_tx.send(true);
        let mut first_err = None;
        for (name, handle) in handles {
            match handle.join() {
                Ok(Ok(())) => {}
                Ok(Err(err)) => {
                    error!(thread = %name, error = %format!("{err:#}"), "gNMI collector thread failed");
                    if first_err.is_none() {
                        first_err = Some(err);
                    }
                }
                Err(_) => {
                    error!(thread = %name, "gNMI collector thread panicked");
                    if first_err.is_none() {
                        first_err = Some(anyhow::anyhow!("thread {name} panicked"));
                    }
                }
            }
        }
        match first_err {
            Some(err) => Err(err),
            None => Ok(()),
        }
    }
}

struct ExitNotifier(std::sync::mpsc::Sender<()>);
impl Drop for ExitNotifier {
    fn drop(&mut self) {
        let _ = self.0.send(());
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_control_plane(
    config: DaemonConfig,
    nats_cfg: ValidatedNatsEndpoint,
    dialout_tls: Option<DialOutTlsConfig>,
    lease_mask: Arc<LeaseOwnershipMask>,
    dialout_index: Arc<DialOutTargetIndex>,
    worker_txs: Vec<mpsc::Sender<DialOutArrival>>,
    desired_txs: Vec<mpsc::Sender<WorkerDesiredMsg>>,
    shutdown_tx: watch::Sender<bool>,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    let probe_task = {
        let cfg = config.clone();
        let nats = nats_cfg.clone();
        let stop = shutdown_rx.clone();
        tokio::task::spawn_local(async move { run_probe_responder(&cfg, &nats, stop).await })
    };

    let desired_task = {
        let cfg = config.clone();
        let nats = nats_cfg.clone();
        let index = Arc::clone(&dialout_index);
        let stop = shutdown_rx.clone();
        tokio::task::spawn_local(async move {
            run_desired_fanout(&cfg, &nats, index, desired_txs, stop).await;
        })
    };

    let dialout_err: Rc<RefCell<Option<anyhow::Error>>> = Rc::new(RefCell::new(None));
    let dialout_task = match (config.dialout_listen_addr, dialout_tls) {
        (Some(addr), Some(tls)) => {
            let stop = shutdown_rx.clone();
            let err_slot = Rc::clone(&dialout_err);
            let fatal_tx = shutdown_tx.clone();
            Some(tokio::task::spawn_local(async move {
                let stop_check = stop.clone();
                if let Err(err) =
                    run_dialout_listener(addr, tls, lease_mask, dialout_index, worker_txs, stop)
                        .await
                    && !*stop_check.borrow()
                {
                    error!(error = %format!("{err:#}"), "dialout listener exited");
                    *err_slot.borrow_mut() = Some(err);
                    let _ = fatal_tx.send(true);
                }
            }))
        }
        _ => None,
    };

    tokio::select! {
        biased;
        () = wait_for_shutdown_signal() => {
            info!("shutdown signal received; draining gNMI collector");
            let _ = shutdown_tx.send(true);
        }
        _ = shutdown_rx.wait_for(|&s| s) => {}
    }

    let deadline = Instant::now() + config.shutdown_drain_timeout;
    let mut control_tasks = vec![desired_task];
    if let Some(dt) = dialout_task {
        control_tasks.push(dt);
    }
    let (probe_result, ()) = tokio::join!(
        events::drain(probe_task, deadline, "gNMI probe scan acknowledgements"),
        terminate_tasks_concurrently(control_tasks, deadline),
    );
    match dialout_err.borrow_mut().take() {
        Some(err) => Err(err),
        None => probe_result,
    }
}

fn route_desired_snapshot(
    worker_count: usize,
    dialout_index: &DialOutTargetIndex,
    owner_by_key: &mut HashMap<String, (u64, usize)>,
    snapshot: Vec<(String, u64, DesiredTarget)>,
) -> Vec<Vec<(String, u64, DesiredTarget)>> {
    dialout_index.replace_all(&snapshot);
    owner_by_key.clear();
    let mut per_worker: Vec<Vec<(String, u64, DesiredTarget)>> =
        (0..worker_count).map(|_| Vec::new()).collect();
    for (key, kv_rev, target) in snapshot {
        let worker_id = usize::from(target.block_id()) % worker_count;
        owner_by_key.insert(key.clone(), (kv_rev, worker_id));
        per_worker[worker_id].push((key, kv_rev, target));
    }
    per_worker
}

fn route_desired_event(
    worker_count: usize,
    dialout_index: &DialOutTargetIndex,
    owner_by_key: &mut HashMap<String, (u64, usize)>,
    ev: DesiredEvent,
) -> Vec<(usize, DesiredEvent)> {
    let mut out = Vec::with_capacity(2);
    match ev {
        DesiredEvent::Upsert {
            key,
            kv_revision,
            target,
        } => {
            if let Some(&(prev_rev, _)) = owner_by_key.get(&key)
                && kv_revision <= prev_rev
            {
                return out;
            }
            dialout_index.upsert_rev(&key, kv_revision, &target);
            let new_worker = usize::from(target.block_id()) % worker_count;
            if let Some((_, old_worker)) = owner_by_key.remove(&key)
                && old_worker != new_worker
            {
                out.push((
                    old_worker,
                    DesiredEvent::Delete {
                        key: key.clone(),
                        kv_revision,
                    },
                ));
            }
            owner_by_key.insert(key.clone(), (kv_revision, new_worker));
            out.push((
                new_worker,
                DesiredEvent::Upsert {
                    key,
                    kv_revision,
                    target,
                },
            ));
        }
        DesiredEvent::Delete { key, kv_revision } => {
            let should_remove = owner_by_key
                .get(&key)
                .is_some_and(|&(prev_rev, _)| kv_revision >= prev_rev);
            if should_remove {
                dialout_index.remove_by_key_rev(&key, kv_revision);
                if let Some((_, old_worker)) = owner_by_key.remove(&key) {
                    out.push((old_worker, DesiredEvent::Delete { key, kv_revision }));
                }
            }
        }
    }
    out
}

async fn run_desired_fanout(
    config: &DaemonConfig,
    nats_cfg: &ValidatedNatsEndpoint,
    dialout_index: Arc<DialOutTargetIndex>,
    desired_txs: Vec<mpsc::Sender<WorkerDesiredMsg>>,
    mut stop: watch::Receiver<bool>,
) {
    let worker_count = desired_txs.len().max(1);
    let mut owner_by_key: HashMap<String, (u64, usize)> = HashMap::new();
    let Some(client) = connect_nats_until_shutdown(config, nats_cfg, "desired", &mut stop).await
    else {
        return;
    };
    let js: JsContext = async_nats::jetstream::new(client);
    let mut watcher: Option<DesiredWatcher> = None;
    let mut retry_tick = tokio::time::interval(Duration::from_secs(2));
    retry_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        if watcher.is_none() {
            match tokio::select! {
                biased;
                _ = stop.wait_for(|&s| s) => return,
                res = DesiredWatcher::bind_with_snapshot(
                    &js,
                    &config.desired_bucket,
                    &config.pool_id,
                ) => res,
            } {
                Ok((w, snapshot)) => {
                    let per_worker = route_desired_snapshot(
                        worker_count,
                        &dialout_index,
                        &mut owner_by_key,
                        snapshot,
                    );
                    for (worker_id, entries) in per_worker.into_iter().enumerate() {
                        if let Some(tx) = desired_txs.get(worker_id) {
                            tokio::select! {
                                biased;
                                _ = stop.wait_for(|&s| s) => return,
                                res = tx.send(WorkerDesiredMsg::Snapshot(entries)) => {
                                    if res.is_err() {
                                        return;
                                    }
                                }
                            }
                        }
                    }
                    watcher = Some(w);
                }
                Err(err) => {
                    warn!(bucket = %config.desired_bucket, error = %err, "desired KV bucket unavailable; will retry");
                    tokio::select! {
                        biased;
                        _ = stop.wait_for(|&s| s) => return,
                        _ = retry_tick.tick() => continue,
                    }
                }
            }
        }

        let ev = tokio::select! {
            biased;
            _ = stop.wait_for(|&s| s) => return,
            ev = async {
                match watcher.as_mut() {
                    Some(w) => w.next_event().await,
                    None => std::future::pending().await,
                }
            } => ev,
        };
        match ev {
            Some(ev) => {
                for (worker_id, routed) in
                    route_desired_event(worker_count, &dialout_index, &mut owner_by_key, ev)
                {
                    if let Some(tx) = desired_txs.get(worker_id) {
                        tokio::select! {
                            biased;
                            _ = stop.wait_for(|&s| s) => return,
                            res = tx.send(WorkerDesiredMsg::Event(routed)) => {
                                if res.is_err() {
                                    return;
                                }
                            }
                        }
                    }
                }
            }
            None => {
                watcher = None;
                tokio::select! {
                    biased;
                    _ = stop.wait_for(|&s| s) => return,
                    _ = retry_tick.tick() => {}
                }
            }
        }
    }
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut sigterm = signal(SignalKind::terminate()).ok();
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = async {
                match sigterm.as_mut() {
                    Some(s) => { s.recv().await; }
                    None => std::future::pending::<()>().await,
                }
            } => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn desired_fanout_routes_authoritatively_to_owning_worker_and_updates_dialout_index() {
        use crate::desired::{DESIRED_SCHEMA_V1, DesiredProfile};

        let make_target = |dev: &str, mode: TargetConnectMode, tid: Option<&str>| DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "pool-f".into(),
            partition_id: "p1".into(),
            device_uid: dev.into(),
            connection_mode: mode,
            endpoint: "127.0.0.1:6030".into(),
            server_name: None,
            tunnel_target_id: tid.map(str::to_owned),
            tls: None,
            ca_pem: None,
            profile: DesiredProfile::default(),
            block_id: None,
            enabled: true,
            credential_grant: None,
        };

        let dialout_index = DialOutTargetIndex::new();
        let mut owner_by_key = HashMap::new();
        let workers = 3usize;
        let t_a = make_target(
            "dev-alpha",
            TargetConnectMode::DialOutGrpctunnel,
            Some("t-a"),
        );
        let w_a = usize::from(t_a.block_id()) % workers;
        let snap = vec![("pool.pool-f.target.a".into(), 10, t_a.clone())];
        let per_worker = route_desired_snapshot(workers, &dialout_index, &mut owner_by_key, snap);
        assert_eq!(per_worker[w_a].len(), 1);
        for (idx, bucket) in per_worker.iter().enumerate() {
            if idx != w_a {
                assert!(bucket.is_empty());
            }
        }
        assert!(dialout_index.resolve("t-a").is_some());

        // Move same key to a device owned by another worker: emits Delete to old worker + Upsert to new.
        let t_b = (0..100)
            .map(|i| {
                make_target(
                    &format!("dev-move-{i}"),
                    TargetConnectMode::DialOutGrpctunnel,
                    Some("t-b"),
                )
            })
            .find(|t| usize::from(t.block_id()) % workers != w_a)
            .expect("distinct worker");
        let w_b = usize::from(t_b.block_id()) % workers;
        let routed = route_desired_event(
            workers,
            &dialout_index,
            &mut owner_by_key,
            DesiredEvent::Upsert {
                key: "pool.pool-f.target.a".into(),
                kv_revision: 11,
                target: Box::new(t_b),
            },
        );
        assert_eq!(routed.len(), 2);
        assert!(matches!(
            &routed[0],
            (w, DesiredEvent::Delete { key, kv_revision: 11 }) if *w == w_a && key == "pool.pool-f.target.a"
        ));
        assert!(matches!(
            &routed[1],
            (w, DesiredEvent::Upsert { key, kv_revision: 11, .. }) if *w == w_b && key == "pool.pool-f.target.a"
        ));
        assert!(dialout_index.resolve("t-a").is_none());
        assert!(dialout_index.resolve("t-b").is_some());

        // Delete routes only to current owner w_b.
        let del = route_desired_event(
            workers,
            &dialout_index,
            &mut owner_by_key,
            DesiredEvent::Delete {
                key: "pool.pool-f.target.a".into(),
                kv_revision: 12,
            },
        );
        assert_eq!(del.len(), 1);
        assert_eq!(del[0].0, w_b);
        assert!(dialout_index.resolve("t-b").is_none());
    }
}
