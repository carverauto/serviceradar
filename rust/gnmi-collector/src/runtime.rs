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
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::Context as JsContext;
use bytes::BytesMut;
use futures::StreamExt;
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
    batch::{BatchBuilder, BatchConfig, Route},
    client::{Subscription, probe_capabilities},
    config::{CapabilitiesReport, Event, MetricId},
    credentials::{
        CREDENTIAL_REDEEM_SUBJECT, CredentialLease, RedeemCredentialRequest, redeem_credential,
    },
    desired::{
        CredentialGrantRef, DEFAULT_DESIRED_BUCKET, DesiredEvent, DesiredTarget, DesiredWatcher,
        TargetConnectMode,
    },
    dialout::{DialOutArrival, DialOutTargetIndex, DialOutTlsConfig, run_dialout_listener},
    leases::{DEFAULT_LEASE_BUCKET, LeaseOwnershipMask, PoolLeaseManager, validate_pool_id},
    ocsf::{
        build_capabilities_probe_event, build_lifecycle_gap_event, build_notification_ocsf_event,
        publish_ocsf_event,
    },
    projection::{MappedSample, SampleValue},
};

pub const PROBE_SUBJECT_PREFIX: &str = "serviceradar.control.gnmi.probe";
pub const PROBE_REQUEST_SCHEMA_V1: &str = "serviceradar.gnmi.capabilities_probe_request.v1";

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
    pub desired_bucket: String,
    pub lease_bucket: String,
    pub metrics_stream: String,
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
            desired_bucket: DEFAULT_DESIRED_BUCKET.to_owned(),
            lease_bucket: DEFAULT_LEASE_BUCKET.to_owned(),
            metrics_stream: "metrics".to_owned(),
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

pub fn probe_subject(pool_id: &str) -> String {
    format!("{PROBE_SUBJECT_PREFIX}.{pool_id}")
}

#[derive(Debug, Serialize, Deserialize, Default)]
pub struct ProbeRequest {
    #[serde(default)]
    pub schema: Option<String>,
    #[serde(default)]
    pub pool_id: Option<String>,
    #[serde(alias = "target_addr")]
    pub endpoint: String,
    #[serde(default)]
    pub device_uid: Option<String>,
    #[serde(default)]
    pub tls_mode: Option<String>,
    #[serde(default)]
    pub server_name: Option<String>,
    #[serde(default)]
    pub credential_grant_id: Option<String>,
    #[serde(default)]
    pub ca_pem: Option<String>,
    #[serde(default)]
    pub client_cert_pem: Option<String>,
    #[serde(default)]
    pub client_key_pem: Option<String>,
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

#[derive(Debug, Serialize)]
struct ProbeErrorResponse {
    supported: bool,
    has_proto: bool,
    openconfig_interfaces_supported: bool,
    supported_models: Vec<crate::config::CapabilitiesModel>,
    gnmi_version: String,
    latency_ms: u64,
    error_code: String,
    error_detail: String,
}

#[derive(Clone, Copy, Default)]
struct WorkerCounters {
    active_sessions: u64,
    reconnects: u64,
    dropped_points: u64,
    gap_events: u64,
    last_puback_latency_ns: u64,
}

struct DialOutTunnelHandle {
    channel: tonic::transport::Channel,
    tunnel_cancel: watch::Sender<bool>,
}

struct ActiveTarget {
    desired: DesiredTarget,
    cancel_tx: watch::Sender<bool>,
    grant_tx: watch::Sender<Option<CredentialGrantRef>>,
    dialout: Option<DialOutTunnelHandle>,
    task: JoinHandle<()>,
}

enum TargetControl {
    Upsert(Box<DesiredTarget>),
    RemoveByKey(String),
    DialOut(Box<DialOutArrival>),
}

pub struct CollectorDaemon;

impl CollectorDaemon {
    pub fn run(config: DaemonConfig) -> Result<()> {
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        Self::run_with_shutdown(config, shutdown_tx, shutdown_rx)
    }

    pub fn run_with_shutdown(
        config: DaemonConfig,
        shutdown_tx: watch::Sender<bool>,
        shutdown_rx: watch::Receiver<bool>,
    ) -> Result<()> {
        validate_pool_id(&config.pool_id)?;
        ensure!(config.workers >= 1, "workers must be >= 1");

        let worker_count = config.workers;
        let lease_mask = Arc::new(LeaseOwnershipMask::new());
        let dialout_index = Arc::new(DialOutTargetIndex::new());

        let mut worker_txs = Vec::with_capacity(worker_count);
        let mut worker_rxs = Vec::with_capacity(worker_count);
        for _ in 0..worker_count {
            let (tx, rx) = mpsc::channel::<DialOutArrival>(256);
            worker_txs.push(tx);
            worker_rxs.push(rx);
        }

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

        let (exit_tx, exit_rx) = std::sync::mpsc::channel::<()>();
        let mut handles: Vec<(String, thread::JoinHandle<Result<()>>)> =
            Vec::with_capacity(worker_count + 1);

        // Spawn control thread (signals, NATS capabilities probe responder, dial-out mTLS server).
        {
            let ctrl_cfg = config.clone();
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
                        dialout_tls,
                        ctrl_mask,
                        ctrl_index,
                        worker_txs,
                        ctrl_shutdown_tx,
                        ctrl_stop,
                    )))
                })
                .context("spawn gnmi-control thread")?;
            handles.push(("gnmi-control".to_owned(), handle));
        }

        // Spawn one shared-nothing OS thread + current_thread runtime + LocalSet per worker.
        for (worker_id, dialout_rx) in worker_rxs.into_iter().enumerate() {
            let w_cfg = config.clone();
            let w_mask = Arc::clone(&lease_mask);
            let w_index = Arc::clone(&dialout_index);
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
                        worker_id, w_cfg, w_mask, w_index, dialout_rx, w_stop,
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

async fn run_control_plane(
    config: DaemonConfig,
    dialout_tls: Option<DialOutTlsConfig>,
    lease_mask: Arc<LeaseOwnershipMask>,
    dialout_index: Arc<DialOutTargetIndex>,
    worker_txs: Vec<mpsc::Sender<DialOutArrival>>,
    shutdown_tx: watch::Sender<bool>,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    let probe_task = {
        let cfg = config.clone();
        let stop = shutdown_rx.clone();
        tokio::task::spawn_local(async move {
            run_probe_responder(&cfg, stop).await;
        })
    };

    let dialout_task = match (config.dialout_listen_addr, dialout_tls) {
        (Some(addr), Some(tls)) => {
            let stop = shutdown_rx.clone();
            Some(tokio::task::spawn_local(async move {
                if let Err(err) =
                    run_dialout_listener(addr, tls, lease_mask, dialout_index, worker_txs, stop)
                        .await
                {
                    error!(error = %format!("{err:#}"), "dialout listener exited");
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

    let _ = tokio::time::timeout(config.shutdown_drain_timeout, probe_task).await;
    if let Some(dt) = dialout_task {
        let _ = tokio::time::timeout(config.shutdown_drain_timeout, dt).await;
    }
    Ok(())
}

async fn run_probe_responder(config: &DaemonConfig, mut stop: watch::Receiver<bool>) {
    let subject = probe_subject(&config.pool_id);
    loop {
        let Some(client) = connect_nats_until_shutdown(config, "probe", &mut stop).await else {
            return;
        };
        let mut sub = match client.subscribe(subject.clone()).await {
            Ok(s) => s,
            Err(err) => {
                warn!(subject = %subject, error = %err, "failed to subscribe probe subject");
                tokio::select! {
                    _ = stop.wait_for(|&s| s) => return,
                    _ = tokio::time::sleep(Duration::from_secs(1)) => continue,
                }
            }
        };
        info!(subject = %subject, "listening for gNMI Capabilities probe requests");
        loop {
            let msg = tokio::select! {
                biased;
                _ = stop.wait_for(|&s| s) => return,
                msg = sub.next() => match msg {
                    Some(m) => m,
                    None => break,
                }
            };
            let reply_to = msg.reply.clone();
            let cfg = config.clone();
            let nats_client = client.clone();
            tokio::task::spawn_local(async move {
                handle_probe_message(&cfg, &nats_client, &msg.payload, reply_to).await;
            });
        }
    }
}

pub async fn handle_probe_message(
    config: &DaemonConfig,
    nats_client: &async_nats::Client,
    payload: &[u8],
    reply_to: Option<async_nats::Subject>,
) {
    let req: ProbeRequest = match serde_json::from_slice(payload) {
        Ok(r) => r,
        Err(err) => {
            if let Some(reply) = reply_to {
                let body = serde_json::to_vec(&ProbeErrorResponse {
                    supported: false,
                    has_proto: false,
                    openconfig_interfaces_supported: false,
                    supported_models: Vec::new(),
                    gnmi_version: String::new(),
                    latency_ms: 0,
                    error_code: "invalid_probe_request".to_owned(),
                    error_detail: format!("invalid probe request JSON: {err}"),
                })
                .unwrap_or_default();
                let _ = nats_client.publish(reply, body.into()).await;
            }
            return;
        }
    };

    let timeout_dur = Duration::from_millis(req.timeout_ms.unwrap_or(5_000).max(100));
    let started = Instant::now();
    let report = match execute_probe_request(config, nats_client, &req, timeout_dur).await {
        Ok(r) => r,
        Err(err) => CapabilitiesReport {
            endpoint: req.endpoint.clone(),
            supported: false,
            has_proto: false,
            openconfig_interfaces_supported: false,
            openconfig_qos: false,
            openconfig_platform_transceiver: false,
            wjh_supported: false,
            supported_encodings: Vec::new(),
            supported_models: Vec::new(),
            gnmi_version: String::new(),
            latency_ms: started.elapsed().as_millis().min(u128::from(u64::MAX)) as u64,
            error_code: Some("probe_failed".to_owned()),
            error_detail: Some(err.to_string()),
        },
    };

    let ocsf_ev = build_capabilities_probe_event(
        &config.pool_id,
        &config.replica_id,
        req.device_uid.as_deref(),
        &report,
    );
    publish_ocsf_event(nats_client, &ocsf_ev).await;

    if let Some(reply) = reply_to
        && let Ok(body) = serde_json::to_vec(&report)
    {
        let _ = nats_client.publish(reply, body.into()).await;
    }
}

async fn execute_probe_request(
    config: &DaemonConfig,
    nats_client: &async_nats::Client,
    req: &ProbeRequest,
    timeout_dur: Duration,
) -> Result<CapabilitiesReport> {
    if let Some(schema) = req.schema.as_deref() {
        ensure!(
            schema == PROBE_REQUEST_SCHEMA_V1,
            "unexpected capabilities probe request schema '{schema}'"
        );
    }
    let redeemed = if let Some(grant_id) = req
        .credential_grant_id
        .as_deref()
        .filter(|s| !s.trim().is_empty())
    {
        let redeem_req = RedeemCredentialRequest {
            component_id: &config.replica_id,
            grant_id,
            device_uid: req.device_uid.as_deref().unwrap_or(&req.endpoint),
            endpoint: &req.endpoint,
            pool_id: req.pool_id.as_deref().unwrap_or(&config.pool_id),
        };
        Some(
            redeem_credential(
                nats_client,
                CREDENTIAL_REDEEM_SUBJECT,
                &redeem_req,
                timeout_dur,
            )
            .await?,
        )
    } else {
        None
    };

    let addr = tokio::net::lookup_host(&req.endpoint)
        .await
        .with_context(|| format!("resolve probe target '{}'", req.endpoint))?
        .next()
        .with_context(|| format!("no address resolved for '{}'", req.endpoint))?;
    let server_name = req
        .server_name
        .as_deref()
        .filter(|s| !s.is_empty())
        .or_else(|| {
            redeemed
                .as_ref()
                .and_then(|r| r.tls_server_name.as_deref())
                .filter(|s| !s.is_empty())
        })
        .unwrap_or_else(|| {
            req.endpoint
                .rsplit_once(':')
                .map_or(req.endpoint.as_str(), |(h, _)| h)
        });
    let inline_ca = req
        .ca_pem
        .as_deref()
        .filter(|s| !s.is_empty())
        .or_else(|| redeemed.as_ref().and_then(|r| r.ca_pem.as_deref()))
        .map(str::as_bytes);
    let roots = load_root_store(inline_ca, config.nats_ca_file.as_deref())?;
    let identity = match (&req.client_cert_pem, &req.client_key_pem) {
        (Some(c), Some(k)) => Some((c.as_bytes().to_vec(), k.as_bytes().to_vec())),
        _ => redeemed.as_ref().and_then(|r| r.client_identity_pem()),
    };
    let auth = redeemed.as_ref().and_then(|r| r.grpc_auth());
    probe_capabilities(
        addr,
        server_name,
        roots,
        identity,
        auth.as_ref(),
        timeout_dur,
    )
    .await
}

async fn run_worker(
    worker_id: usize,
    mut config: DaemonConfig,
    lease_mask: Arc<LeaseOwnershipMask>,
    dialout_index: Arc<DialOutTargetIndex>,
    mut dialout_rx: mpsc::Receiver<DialOutArrival>,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let Some(nats_client) =
        connect_nats_until_shutdown(&config, &format!("core-{worker_id}"), &mut stop).await
    else {
        return Ok(());
    };
    let js: JsContext = async_nats::jetstream::new(nats_client.clone());

    let mut publisher = match connect_push_publisher(&config, &mut stop).await {
        Some(p) => p,
        None => return Ok(()),
    };
    let base_max_bytes = config.batch.max_bytes;
    let payload_ceil = publisher.max_payload_for(config.metrics_stream.len(), 32);
    if payload_ceil > 0 {
        config.batch.max_bytes = base_max_bytes.min(payload_ceil);
    }

    let mut leases = PoolLeaseManager::new(
        worker_id,
        config.workers,
        &config.pool_id,
        &config.replica_id,
        &config.lease_bucket,
        config.lease_ttl,
        config.lease_renew_interval,
    );

    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<TargetControl>(512);
    let mut active_targets: HashMap<String, ActiveTarget> = HashMap::new();
    let mut desired_by_key: HashMap<String, DesiredTarget> = HashMap::new();
    let mut key_by_device: HashMap<String, String> = HashMap::new();
    let counters = Rc::new(RefCell::new(WorkerCounters::default()));

    let mut watcher = match DesiredWatcher::bind(&js, &config.desired_bucket, &config.pool_id).await
    {
        Ok(w) => Some(w),
        Err(err) => {
            warn!(worker_id, bucket = %config.desired_bucket, error = %err, "desired KV bucket unavailable on startup; will retry");
            None
        }
    };

    let mut reconcile_tick = tokio::time::interval(Duration::from_secs(1));
    reconcile_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut desired_retry_tick = tokio::time::interval(Duration::from_secs(2));
    desired_retry_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut self_telemetry_tick = tokio::time::interval(config.self_telemetry_interval);
    self_telemetry_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut self_id_gen = IngressIdGenerator::new();
    let mut self_buf = BytesMut::with_capacity(4096);
    let self_device = format!("gnmi-collector:{}:{}", config.pool_id, config.replica_id);
    let self_route = Route::new(&config.partition, &config.replica_id, &self_device).ok();
    let mut self_builder = self_route.as_ref().map(|r| {
        let mut mask = [false; MetricId::COUNT];
        mask[MetricId::CollectorActiveSessions.index()] = true;
        mask[MetricId::CollectorPublishQueueDepth.index()] = true;
        mask[MetricId::CollectorReconnects.index()] = true;
        mask[MetricId::CollectorDroppedPoints.index()] = true;
        mask[MetricId::CollectorGapEvents.index()] = true;
        mask[MetricId::CollectorPubackLatencyNs.index()] = true;
        BatchBuilder::for_compiled_profile(r, config.batch, mask)
    });
    let worker_label = format!("core-{worker_id}");
    let mut reconnect_stop = stop.clone();

    loop {
        tokio::select! {
            biased;
            _ = stop.wait_for(|&s| s) => {
                info!(worker_id, "worker received shutdown; closing active subscriptions and releasing block leases");
                break;
            }
            Some(arrival) = dialout_rx.recv() => {
                let _ = ctrl_tx.try_send(TargetControl::DialOut(Box::new(arrival)));
            }
            ev = async {
                match watcher.as_mut() {
                    Some(w) => w.next_event().await,
                    None => std::future::pending().await,
                }
            } => {
                match ev {
                    Some(DesiredEvent::Upsert { key, target }) => {
                        if worker_id == 0 {
                            dialout_index.upsert(&key, &target);
                        }
                        let block = target.block_id();
                        if usize::from(block) % config.workers == worker_id {
                            desired_by_key.insert(key.clone(), (*target).clone());
                            key_by_device.insert(target.device_uid.clone(), key);
                            let _ = ctrl_tx.try_send(TargetControl::Upsert(target));
                        }
                    }
                    Some(DesiredEvent::Delete { key }) => {
                        if worker_id == 0 {
                            dialout_index.remove_by_key(&key);
                        }
                        if let Some(old) = desired_by_key.remove(&key) {
                            key_by_device.remove(&old.device_uid);
                            let _ = ctrl_tx.try_send(TargetControl::RemoveByKey(old.device_uid));
                        }
                    }
                    None => {
                        watcher = None;
                    }
                }
            }
            _ = desired_retry_tick.tick(), if watcher.is_none() => {
                if let Ok(w) = DesiredWatcher::bind(&js, &config.desired_bucket, &config.pool_id).await {
                    watcher = Some(w);
                }
            }
            Some(ctrl) = ctrl_rx.recv() => {
                match ctrl {
                    TargetControl::Upsert(target) => {
                        reconcile_single_target(
                            worker_id,
                            &config,
                            &leases,
                            &publisher,
                            &nats_client,
                            &counters,
                            &mut active_targets,
                            *target,
                        )
                        .await;
                    }
                    TargetControl::RemoveByKey(device_uid) => {
                        stop_active_target(&mut active_targets, &device_uid, &counters).await;
                    }
                    TargetControl::DialOut(arrival) => {
                        if !leases.holds_device(&arrival.device_uid) {
                            let _ = arrival.cancel_tx.send(true);
                            continue;
                        }
                        let desired = key_by_device
                            .get(&arrival.device_uid)
                            .and_then(|k| desired_by_key.get(k))
                            .cloned()
                            .unwrap_or(arrival.desired.clone());
                        if !desired.enabled {
                            let _ = arrival.cancel_tx.send(true);
                            continue;
                        }
                        stop_active_target(&mut active_targets, &arrival.device_uid, &counters).await;
                        spawn_dialout_target_task(
                            &config,
                            &publisher,
                            &nats_client,
                            &counters,
                            &mut active_targets,
                            desired,
                            arrival.channel,
                            arrival.cancel_tx,
                        );
                    }
                }
            }
            _ = reconcile_tick.tick() => {
                let (acquired, mut lost) = leases.reconcile(&js, &lease_mask).await;
                lost.extend(leases.renew_due(&lease_mask).await);
                if !lost.is_empty() {
                    let lost_set: HashSet<u16> = lost.into_iter().collect();
                    let to_stop: Vec<String> = active_targets
                        .iter()
                        .filter(|(_, t)| lost_set.contains(&t.desired.block_id()))
                        .map(|(dev, _)| dev.clone())
                        .collect();
                    for dev in to_stop {
                        stop_active_target(&mut active_targets, &dev, &counters).await;
                    }
                    leases.release_draining(&lease_mask).await;
                }
                if !acquired.is_empty() {
                    let acq_set: HashSet<u16> = acquired.into_iter().collect();
                    let to_start: Vec<DesiredTarget> = desired_by_key
                        .values()
                        .filter(|t| acq_set.contains(&t.block_id()))
                        .cloned()
                        .collect();
                    for t in to_start {
                        reconcile_single_target(
                            worker_id,
                            &config,
                            &leases,
                            &publisher,
                            &nats_client,
                            &counters,
                            &mut active_targets,
                            t,
                        )
                        .await;
                    }
                }
            }
            _ = self_telemetry_tick.tick() => {
                if let (Some(route), Some(builder)) = (self_route.as_ref(), self_builder.as_mut()) {
                    let snapshot = *counters.borrow();
                    emit_self_telemetry(
                        route,
                        builder,
                        &publisher,
                        &config.metrics_stream,
                        &worker_label,
                        &snapshot,
                        &mut self_id_gen,
                        &mut self_buf,
                    )
                    .await;
                }
            }
            idle_res = publisher.drive_idle() => {
                if let Err(err) = idle_res {
                    warn!(worker_id, error = %err, "jetstream-push publisher disconnected; reconnecting");
                    let keys: Vec<String> = active_targets.keys().cloned().collect();
                    for dev in keys {
                        stop_active_target(&mut active_targets, &dev, &counters).await;
                    }
                    let Some(new_pub) = connect_push_publisher(&config, &mut reconnect_stop).await
                    else {
                        break;
                    };
                    publisher = new_pub;
                    let ceil = publisher.max_payload_for(config.metrics_stream.len(), 32);
                    if ceil > 0 {
                        config.batch.max_bytes = base_max_bytes.min(ceil);
                    }
                    let existing: Vec<DesiredTarget> = desired_by_key.values().cloned().collect();
                    for t in existing {
                        reconcile_single_target(
                            worker_id,
                            &config,
                            &leases,
                            &publisher,
                            &nats_client,
                            &counters,
                            &mut active_targets,
                            t,
                        )
                        .await;
                    }
                }
            }
        }
    }

    // Graceful drain: stop every target session (`Subscription::close(&publisher)`),
    // zeroize credentials on drop, and hand off every held lease before deadline.
    let deadline = Instant::now() + config.shutdown_drain_timeout;
    let keys: Vec<String> = active_targets.keys().cloned().collect();
    for dev in keys {
        stop_active_target(&mut active_targets, &dev, &counters).await;
    }
    leases
        .release_all_with_deadline(deadline, &lease_mask)
        .await;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn reconcile_single_target(
    worker_id: usize,
    config: &DaemonConfig,
    leases: &PoolLeaseManager,
    publisher: &Publisher,
    nats_client: &async_nats::Client,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
) {
    let device_uid = desired.device_uid.clone();
    if !desired.enabled || !leases.holds_block(desired.block_id()) {
        stop_active_target(active_targets, &device_uid, counters).await;
        return;
    }

    if let Some(existing) = active_targets.get_mut(&device_uid)
        && existing.desired.stream_config_eq(&desired)
    {
        if existing.desired.credential_grant != desired.credential_grant {
            let _ = existing.grant_tx.send(desired.credential_grant.clone());
        }
        existing.desired = desired;
        return;
    }

    if desired.connection_mode == TargetConnectMode::DialOutGrpctunnel {
        if let Some(mut entry) = active_targets.remove(&device_uid) {
            let dialout = entry.dialout.take();
            let _ = entry.cancel_tx.send(true);
            let _ = tokio::time::timeout(Duration::from_secs(2), entry.task).await;
            if let Some(tunnel) = dialout
                && !*tunnel.tunnel_cancel.borrow()
            {
                debug!(worker_id, device_uid = %device_uid, "restarting dial-out gNMI Subscribe on live tunnel with updated profile");
                spawn_dialout_target_task(
                    config,
                    publisher,
                    nats_client,
                    counters,
                    active_targets,
                    desired,
                    tunnel.channel,
                    tunnel.tunnel_cancel,
                );
                return;
            }
            counters.borrow_mut().active_sessions = active_targets.len() as u64;
        }
        // No live tunnel yet: wait for inbound switch registration on gnmidialout listener.
        return;
    }

    stop_active_target(active_targets, &device_uid, counters).await;
    debug!(worker_id, device_uid = %device_uid, "starting dial-in gNMI target task");
    spawn_dialin_target_task(
        config,
        publisher,
        nats_client,
        counters,
        active_targets,
        desired,
    );
}

async fn stop_active_target(
    active_targets: &mut HashMap<String, ActiveTarget>,
    device_uid: &str,
    counters: &Rc<RefCell<WorkerCounters>>,
) {
    if let Some(entry) = active_targets.remove(device_uid) {
        let _ = entry.cancel_tx.send(true);
        if let Some(dialout) = entry.dialout {
            let _ = dialout.tunnel_cancel.send(true);
        }
        let _ = tokio::time::timeout(Duration::from_secs(2), entry.task).await;
        counters.borrow_mut().active_sessions = active_targets.len() as u64;
    }
}

fn spawn_dialin_target_task(
    config: &DaemonConfig,
    publisher: &Publisher,
    nats_client: &async_nats::Client,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
) {
    let (cancel_tx, cancel_rx) = watch::channel(false);
    let (grant_tx, grant_rx) = watch::channel(desired.credential_grant.clone());
    let device_uid = desired.device_uid.clone();
    let cfg = config.clone();
    let pub_handle = publisher.clone();
    let nats = nats_client.clone();
    let ctrs = Rc::clone(counters);
    let desired_clone = desired.clone();

    let task = tokio::task::spawn_local(async move {
        run_dialin_target_loop(
            cfg,
            desired_clone,
            pub_handle,
            nats,
            ctrs,
            cancel_rx,
            grant_rx,
        )
        .await;
    });

    active_targets.insert(
        device_uid,
        ActiveTarget {
            desired,
            cancel_tx,
            grant_tx,
            dialout: None,
            task,
        },
    );
    counters.borrow_mut().active_sessions = active_targets.len() as u64;
}

#[allow(clippy::too_many_arguments)]
fn spawn_dialout_target_task(
    config: &DaemonConfig,
    publisher: &Publisher,
    nats_client: &async_nats::Client,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
    channel: tonic::transport::Channel,
    tunnel_cancel: watch::Sender<bool>,
) {
    let (cancel_tx, mut cancel_rx) = watch::channel(false);
    let (grant_tx, grant_rx) = watch::channel(desired.credential_grant.clone());
    let device_uid = desired.device_uid.clone();
    let cfg = config.clone();
    let pub_handle = publisher.clone();
    let nats = nats_client.clone();
    let ctrs = Rc::clone(counters);
    let desired_clone = desired.clone();
    let session_channel = channel.clone();
    let mut arrival_cancel = tunnel_cancel.subscribe();

    let task = tokio::task::spawn_local(async move {
        let (merged_tx, merged_rx) = watch::channel(false);
        let merger = tokio::task::spawn_local(async move {
            tokio::select! {
                _ = cancel_rx.wait_for(|&c| c) => {}
                _ = arrival_cancel.wait_for(|&c| c) => {}
            }
            let _ = merged_tx.send(true);
        });
        run_dialout_session(
            cfg,
            desired_clone,
            session_channel,
            pub_handle,
            nats,
            ctrs,
            merged_rx,
            grant_rx,
        )
        .await;
        merger.abort();
    });

    active_targets.insert(
        device_uid,
        ActiveTarget {
            desired,
            cancel_tx,
            grant_tx,
            dialout: Some(DialOutTunnelHandle {
                channel,
                tunnel_cancel,
            }),
            task,
        },
    );
    counters.borrow_mut().active_sessions = active_targets.len() as u64;
}

async fn redeem_grant_into_lease(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    grant: &CredentialGrantRef,
    nats: &async_nats::Client,
) -> Result<CredentialLease> {
    let subject = grant
        .redeem_subject
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(CREDENTIAL_REDEEM_SUBJECT);
    let req = RedeemCredentialRequest {
        component_id: &config.replica_id,
        grant_id: &grant.grant_id,
        device_uid: &desired.device_uid,
        endpoint: &desired.endpoint,
        pool_id: &config.pool_id,
    };
    let cred = redeem_credential(nats, subject, &req, Duration::from_secs(5)).await?;
    CredentialLease::from_redeemed(grant.grant_id.clone(), cred, Instant::now())
}

async fn redeem_initial_or_wait(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    grant_opt: Option<&CredentialGrantRef>,
    nats: &async_nats::Client,
    cancel: &mut watch::Receiver<bool>,
) -> Option<Option<CredentialLease>> {
    let Some(grant) = grant_opt else {
        return Some(None);
    };
    match redeem_grant_into_lease(config, desired, grant, nats).await {
        Ok(lease) => Some(Some(lease)),
        Err(err) => {
            warn!(device_uid = %desired.device_uid, error = %err, "credential grant redemption failed");
            let ev = build_lifecycle_gap_event(
                &config.pool_id,
                &config.replica_id,
                &desired.device_uid,
                Some(&desired.endpoint),
                2,
                4,
                2,
                "gNMI credential grant redemption failed",
                "credential_redeem_failed",
                0,
            );
            publish_ocsf_event(nats, &ev).await;
            let _ = tokio::time::timeout(Duration::from_secs(2), cancel.wait_for(|&c| c)).await;
            None
        }
    }
}

async fn run_dialin_target_loop(
    config: DaemonConfig,
    desired: DesiredTarget,
    publisher: Publisher,
    nats: async_nats::Client,
    counters: Rc<RefCell<WorkerCounters>>,
    mut cancel: watch::Receiver<bool>,
    mut grant_rx: watch::Receiver<Option<CredentialGrantRef>>,
) {
    let route = match Route::new(
        &desired.partition_id,
        &config.replica_id,
        &desired.device_uid,
    ) {
        Ok(r) => r,
        Err(err) => {
            warn!(device_uid = %desired.device_uid, error = %err, "invalid gNMI route");
            return;
        }
    };
    let compiled = match desired.compile_profile(config.batch) {
        Ok(c) => c,
        Err(err) => {
            warn!(device_uid = %desired.device_uid, error = %err, "invalid gNMI target profile");
            return;
        }
    };

    let mut backoff = Duration::from_millis(250);
    let mut attempt = 0u64;

    loop {
        if *cancel.borrow() {
            return;
        }
        let current_grant = grant_rx.borrow_and_update().clone();
        let mut cred_lease = match redeem_initial_or_wait(
            &config,
            &desired,
            current_grant.as_ref(),
            &nats,
            &mut cancel,
        )
        .await
        {
            Some(c) => c,
            None => {
                if *cancel.borrow() {
                    return;
                }
                tokio::select! {
                    _ = cancel.wait_for(|&c| c) => return,
                    _ = tokio::time::sleep(backoff) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };

        let addr = match tokio::net::lookup_host(&desired.endpoint).await {
            Ok(mut addrs) => match addrs.next() {
                Some(a) => a,
                None => {
                    warn!(device_uid = %desired.device_uid, endpoint = %desired.endpoint, "no address resolved");
                    tokio::select! {
                        _ = cancel.wait_for(|&c| c) => return,
                        _ = tokio::time::sleep(backoff) => {}
                    }
                    backoff = (backoff * 2).min(Duration::from_secs(30));
                    continue;
                }
            },
            Err(err) => {
                warn!(device_uid = %desired.device_uid, endpoint = %desired.endpoint, error = %err, "DNS lookup failed");
                tokio::select! {
                    _ = cancel.wait_for(|&c| c) => return,
                    _ = tokio::time::sleep(backoff) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };
        let server_name = desired
            .server_name
            .as_deref()
            .filter(|s| !s.is_empty())
            .or_else(|| {
                cred_lease
                    .as_ref()
                    .and_then(|c| c.cred.tls_server_name.as_deref())
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or_else(|| {
                desired
                    .endpoint
                    .rsplit_once(':')
                    .map_or(desired.endpoint.as_str(), |(h, _)| h)
            });
        let ca_bytes = cred_lease
            .as_ref()
            .and_then(|c| c.cred.ca_pem.as_deref().map(str::as_bytes))
            .or_else(|| desired.effective_ca_pem().map(str::as_bytes));
        let roots = match load_root_store(ca_bytes, config.nats_ca_file.as_deref()) {
            Ok(r) => r,
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %err, "missing trust roots");
                return;
            }
        };
        let client_id = cred_lease
            .as_ref()
            .and_then(|c| c.cred.client_identity_pem());
        let auth = cred_lease.as_ref().and_then(|c| c.cred.grpc_auth());
        let route_clone = Route::new(
            &desired.partition_id,
            &config.replica_id,
            &desired.device_uid,
        )
        .expect("already validated");

        let sub = match Subscription::open_with_profile(
            addr,
            server_name,
            roots,
            client_id,
            auth.as_ref(),
            route_clone,
            compiled.clone(),
            desired.connect_timeout(),
            desired.setup_timeout(),
        )
        .await
        {
            Ok(s) => s,
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "gNMI connect/subscribe failed");
                counters.borrow_mut().reconnects += 1;
                let ev = build_lifecycle_gap_event(
                    &config.pool_id,
                    &config.replica_id,
                    &desired.device_uid,
                    Some(&desired.endpoint),
                    2,
                    3,
                    2,
                    "gNMI dial-in subscription setup failed",
                    "subscribe_setup_failed",
                    0,
                );
                publish_ocsf_event(&nats, &ev).await;
                let jitter = Duration::from_millis((attempt.wrapping_mul(37)) % 250);
                attempt += 1;
                tokio::select! {
                    _ = cancel.wait_for(|&c| c) => return,
                    _ = tokio::time::sleep(backoff + jitter) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };
        let _ = &route;

        backoff = Duration::from_millis(250);
        let outcome = drive_subscription_with_credentials(
            &config,
            &desired,
            sub,
            &publisher,
            &nats,
            &counters,
            &mut cred_lease,
            current_grant,
            &mut grant_rx,
            &mut cancel,
        )
        .await;
        drop(cred_lease); // ZeroizeOnDrop

        match outcome {
            SessionLoopOutcome::Cancelled => return,
            SessionLoopOutcome::CredentialRevokedOrExpired => {
                let ev = build_lifecycle_gap_event(
                    &config.pool_id,
                    &config.replica_id,
                    &desired.device_uid,
                    Some(&desired.endpoint),
                    2,
                    4,
                    2,
                    "gNMI credential expired or revoked; session torn down",
                    "credential_expired_or_revoked",
                    0,
                );
                publish_ocsf_event(&nats, &ev).await;
                tokio::select! {
                    _ = cancel.wait_for(|&c| c) => return,
                    _ = tokio::time::sleep(Duration::from_secs(2)) => {}
                }
            }
            SessionLoopOutcome::ReconnectRequested => {
                counters.borrow_mut().reconnects += 1;
                let jitter = Duration::from_millis((attempt.wrapping_mul(37)) % 250);
                attempt += 1;
                tokio::select! {
                    _ = cancel.wait_for(|&c| c) => return,
                    _ = tokio::time::sleep(backoff + jitter) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_dialout_session(
    config: DaemonConfig,
    desired: DesiredTarget,
    channel: tonic::transport::Channel,
    publisher: Publisher,
    nats: async_nats::Client,
    counters: Rc<RefCell<WorkerCounters>>,
    mut cancel: watch::Receiver<bool>,
    mut grant_rx: watch::Receiver<Option<CredentialGrantRef>>,
) {
    let Ok(route) = Route::new(
        &desired.partition_id,
        &config.replica_id,
        &desired.device_uid,
    ) else {
        return;
    };
    let Ok(compiled) = desired.compile_profile(config.batch) else {
        return;
    };
    let current_grant = grant_rx.borrow_and_update().clone();
    let Some(mut cred_lease) = redeem_initial_or_wait(
        &config,
        &desired,
        current_grant.as_ref(),
        &nats,
        &mut cancel,
    )
    .await
    else {
        return;
    };
    let auth = cred_lease.as_ref().and_then(|c| c.cred.grpc_auth());
    match Subscription::open_on_channel(
        channel,
        auth.as_ref(),
        route,
        compiled,
        desired.setup_timeout(),
    )
    .await
    {
        Ok(sub) => {
            let _ = drive_subscription_with_credentials(
                &config,
                &desired,
                sub,
                &publisher,
                &nats,
                &counters,
                &mut cred_lease,
                current_grant,
                &mut grant_rx,
                &mut cancel,
            )
            .await;
        }
        Err(err) => {
            warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "dial-out reverse Subscribe failed");
        }
    }
}

enum SessionLoopOutcome {
    Cancelled,
    CredentialRevokedOrExpired,
    ReconnectRequested,
}

#[allow(clippy::too_many_arguments)]
async fn drive_subscription_with_credentials(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    mut sub: Subscription,
    publisher: &Publisher,
    nats: &async_nats::Client,
    counters: &Rc<RefCell<WorkerCounters>>,
    cred_lease: &mut Option<CredentialLease>,
    mut active_grant: Option<CredentialGrantRef>,
    grant_rx: &mut watch::Receiver<Option<CredentialGrantRef>>,
    cancel: &mut watch::Receiver<bool>,
) -> SessionLoopOutcome {
    let mut prev_dropped = 0u64;
    let mut prev_gaps = 0u64;
    let mut cred_timer = tokio::time::interval(Duration::from_millis(200));
    cred_timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        let now = Instant::now();
        if let Some(lease) = cred_lease.as_ref()
            && lease.is_expired(now)
        {
            sub.close(publisher);
            return SessionLoopOutcome::CredentialRevokedOrExpired;
        }

        tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => {
                sub.close(publisher);
                return SessionLoopOutcome::Cancelled;
            }
            res = grant_rx.changed() => {
                if res.is_ok() {
                    let next_grant = grant_rx.borrow_and_update().clone();
                    if next_grant != active_grant {
                        active_grant = next_grant.clone();
                        match next_grant {
                            Some(new_grant) => {
                                let old_fp = cred_lease.as_ref().map(|l| l.fingerprint);
                                match redeem_grant_into_lease(config, desired, &new_grant, nats).await {
                                    Ok(new_lease) => {
                                        let changed = old_fp.is_some() && old_fp != Some(new_lease.fingerprint);
                                        *cred_lease = Some(new_lease);
                                        if changed {
                                            info!(device_uid = %desired.device_uid, "gNMI KV credential rotated; replacing session");
                                            sub.close(publisher);
                                            return SessionLoopOutcome::ReconnectRequested;
                                        }
                                    }
                                    Err(err) => {
                                        warn!(device_uid = %desired.device_uid, error = %err, "proactive KV grant re-redemption failed; tearing down session");
                                        sub.close(publisher);
                                        return SessionLoopOutcome::CredentialRevokedOrExpired;
                                    }
                                }
                            }
                            None => {
                                if cred_lease.is_some() {
                                    sub.close(publisher);
                                    return SessionLoopOutcome::CredentialRevokedOrExpired;
                                }
                            }
                        }
                    }
                }
            }
            _ = cred_timer.tick(), if cred_lease.is_some() => {
                let now = Instant::now();
                let should_renew = cred_lease.as_ref().is_some_and(|l| l.needs_renewal(now));
                if should_renew {
                    let Some(grant) = active_grant.as_ref() else {
                        sub.close(publisher);
                        return SessionLoopOutcome::CredentialRevokedOrExpired;
                    };
                    let old_fp = cred_lease.as_ref().map(|l| l.fingerprint);
                    match redeem_grant_into_lease(config, desired, grant, nats).await {
                        Ok(new_lease) => {
                            let changed = old_fp != Some(new_lease.fingerprint);
                            *cred_lease = Some(new_lease);
                            if changed {
                                info!(device_uid = %desired.device_uid, "gNMI credential rotated; replacing session");
                                sub.close(publisher);
                                return SessionLoopOutcome::ReconnectRequested;
                            }
                        }
                        Err(err) => {
                            warn!(device_uid = %desired.device_uid, error = %err, "proactive credential renewal failed");
                            if cred_lease.as_ref().is_some_and(|l| l.is_expired(Instant::now())) {
                                sub.close(publisher);
                                return SessionLoopOutcome::CredentialRevokedOrExpired;
                            }
                        }
                    }
                }
            }
            step_res = sub.step(publisher, &config.metrics_stream) => {
                let st = sub.stats();
                {
                    let mut c = counters.borrow_mut();
                    c.dropped_points += st.dropped_points.saturating_sub(prev_dropped);
                    c.gap_events += st.gap_events.saturating_sub(prev_gaps);
                    if st.last_puback_latency_ns > 0 {
                        c.last_puback_latency_ns = st.last_puback_latency_ns;
                    }
                }
                prev_dropped = st.dropped_points;
                prev_gaps = st.gap_events;

                match step_res {
                    Ok(Event::Synchronized) => {
                        let ev = build_lifecycle_gap_event(
                            &config.pool_id,
                            &config.replica_id,
                            &desired.device_uid,
                            Some(&desired.endpoint),
                            1,
                            1,
                            1,
                            "gNMI subscription synchronized",
                            "synchronized",
                            0,
                        );
                        publish_ocsf_event(nats, &ev).await;
                    }
                    Ok(Event::Stored { .. }) => {}
                    Ok(Event::Gap { dropped_points, reason }) => {
                        let ev = build_lifecycle_gap_event(
                            &config.pool_id,
                            &config.replica_id,
                            &desired.device_uid,
                            Some(&desired.endpoint),
                            2,
                            3,
                            2,
                            "gNMI subscription gap detected",
                            reason,
                            dropped_points,
                        );
                        publish_ocsf_event(nats, &ev).await;
                    }
                    Ok(Event::NotificationEvent { kind, timestamp_ns, value, attrs }) => {
                        let ev = build_notification_ocsf_event(
                            &config.pool_id,
                            &config.replica_id,
                            &desired.device_uid,
                            Some(&desired.endpoint),
                            kind,
                            timestamp_ns,
                            &value,
                            &attrs,
                        );
                        publish_ocsf_event(nats, &ev).await;
                    }
                    Err(err) => {
                        warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "gNMI session error; marking gap and reconnecting");
                        counters.borrow_mut().gap_events += 1;
                        let ev = build_lifecycle_gap_event(
                            &config.pool_id,
                            &config.replica_id,
                            &desired.device_uid,
                            Some(&desired.endpoint),
                            2,
                            3,
                            2,
                            "gNMI stream disconnected",
                            "stream_error",
                            0,
                        );
                        publish_ocsf_event(nats, &ev).await;
                        sub.close(publisher);
                        return SessionLoopOutcome::ReconnectRequested;
                    }
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn emit_self_telemetry(
    route: &Route,
    builder: &mut BatchBuilder,
    publisher: &Publisher,
    stream: &str,
    worker_label: &str,
    counters: &WorkerCounters,
    id_gen: &mut IngressIdGenerator,
    out_buf: &mut BytesMut,
) {
    let now_ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
        .min(i64::MAX as u128) as u64;
    if now_ns == 0 {
        return;
    }
    let attrs = [("worker", worker_label), ("", ""), ("", ""), ("", "")];
    let queue_depth = publisher.in_flight() as u64;

    builder.clear();
    for (metric, val) in [
        (MetricId::CollectorActiveSessions, counters.active_sessions),
        (MetricId::CollectorPublishQueueDepth, queue_depth),
        (MetricId::CollectorReconnects, counters.reconnects),
        (MetricId::CollectorDroppedPoints, counters.dropped_points),
        (MetricId::CollectorGapEvents, counters.gap_events),
        (
            MetricId::CollectorPubackLatencyNs,
            counters.last_puback_latency_ns,
        ),
    ] {
        let sample = MappedSample {
            metric,
            value: SampleValue::Uint64(val),
            timestamp_ns: now_ns,
            attrs,
            attr_len: 1,
        };
        let _ = builder.push_mapped(&sample, now_ns);
    }

    let mut id_buf = [0u8; 32];
    let msg_id = id_gen.next_into(&mut id_buf);
    if out_buf.capacity() < builder.max_bytes() {
        out_buf.reserve(builder.max_bytes() - out_buf.capacity());
    }
    if builder.finish(route, msg_id, now_ns, out_buf).is_ok() {
        let _ = publisher
            .publish_slice(
                route.subject_bytes(),
                stream.as_bytes(),
                None,
                msg_id.as_bytes(),
                out_buf,
            )
            .await;
        out_buf.clear();
    }
}

pub fn load_root_store(
    inline_ca_pem: Option<&[u8]>,
    fallback_ca_file: Option<&str>,
) -> Result<rustls::RootCertStore> {
    let mut roots = rustls::RootCertStore::empty();
    let pem_bytes = if let Some(inline) = inline_ca_pem.filter(|b| !b.is_empty()) {
        Some(inline.to_vec())
    } else if let Some(path) = fallback_ca_file.filter(|p| !p.trim().is_empty()) {
        Some(std::fs::read(path).with_context(|| format!("read CA file {path}"))?)
    } else {
        [
            "/etc/ssl/certs/ca-certificates.crt",
            "/etc/pki/tls/certs/ca-bundle.crt",
            "/etc/ssl/cert.pem",
        ]
        .into_iter()
        .find_map(|p| std::fs::read(p).ok().filter(|b| !b.is_empty()))
    };
    if let Some(bytes) = pem_bytes {
        let mut cursor = std::io::Cursor::new(bytes);
        let certs: Vec<_> = rustls_pemfile::certs(&mut cursor)
            .collect::<std::result::Result<Vec<_>, _>>()
            .context("parse CA PEM")?;
        for cert in certs {
            roots.add(cert).context("add CA cert")?;
        }
    }
    ensure!(!roots.is_empty(), "no trust anchor CA certificates loaded");
    Ok(roots)
}

pub fn parse_nats_creds_file(path: &str) -> Result<AuthConfig> {
    let text =
        std::fs::read_to_string(path).with_context(|| format!("read NATS creds file {path}"))?;
    let jwt = extract_pem_block(&text, "NATS USER JWT")
        .context("missing NATS USER JWT block in creds file")?;
    let seed = extract_pem_block(&text, "USER NKEY SEED")
        .context("missing USER NKEY SEED block in creds file")?;
    Ok(AuthConfig::Creds { jwt, seed })
}

fn extract_pem_block(text: &str, label: &str) -> Option<String> {
    let begin = format!("BEGIN {label}");
    let end = format!("END {label}");
    let start_idx = text.find(&begin)?;
    let after_begin = text[start_idx..].find('\n')? + start_idx + 1;
    let end_idx = text[after_begin..].find(&end)? + after_begin;
    let line_start = text[after_begin..end_idx]
        .rfind('\n')
        .map_or(end_idx, |p| after_begin + p);
    let body: String = text[after_begin..line_start]
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with("---"))
        .collect();
    (!body.is_empty()).then_some(body)
}

async fn connect_nats_until_shutdown(
    config: &DaemonConfig,
    role: &str,
    stop: &mut watch::Receiver<bool>,
) -> Option<async_nats::Client> {
    tokio::select! {
        biased;
        _ = stop.wait_for(|&s| s) => None,
        client = async {
            let mut backoff = Duration::from_millis(250);
            loop {
                match connect_nats(config, role).await {
                    Ok(c) => break c,
                    Err(err) => warn!(role, error = %format!("{err:#}"), "NATS connect failed; retrying"),
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(10));
            }
        } => Some(client),
    }
}

async fn connect_nats(config: &DaemonConfig, role: &str) -> Result<async_nats::Client> {
    let mut opts =
        async_nats::ConnectOptions::new().name(format!("gnmi-{}-{role}", config.replica_id));
    if let Some(ca) = &config.nats_ca_file {
        opts = opts.add_root_certificates(ca.into()).require_tls(true);
    }
    if let (Some(cert), Some(key)) = (&config.nats_cert_file, &config.nats_key_file) {
        opts = opts.add_client_certificate(cert.into(), key.into());
    }
    if config.nats_tls_first {
        opts = opts.tls_first();
    }
    if let Some(creds) = &config.nats_creds_file {
        opts = opts
            .credentials_file(creds)
            .await
            .with_context(|| format!("load NATS creds {creds}"))?;
    }
    opts.connect(&config.nats_url)
        .await
        .with_context(|| format!("connect NATS at {}", config.nats_url))
}

async fn connect_push_publisher(
    config: &DaemonConfig,
    stop: &mut watch::Receiver<bool>,
) -> Option<Publisher> {
    let host_port = config
        .nats_url
        .trim_start_matches("nats://")
        .trim_start_matches("tls://");
    let server_host = host_port
        .rsplit_once(':')
        .map(|(h, _)| h.to_owned())
        .filter(|h| !h.is_empty());

    tokio::select! {
        biased;
        _ = stop.wait_for(|&s| s) => None,
        pub_res = async {
            let mut backoff = Duration::from_millis(250);
            loop {
                match try_connect_publisher(config, host_port, server_host.as_deref()).await {
                    Ok(p) => break p,
                    Err(err) => warn!(error = %format!("{err:#}"), "jetstream-push Publisher connect failed; retrying"),
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(10));
            }
        } => Some(pub_res),
    }
}

async fn try_connect_publisher(
    config: &DaemonConfig,
    host_port: &str,
    server_host: Option<&str>,
) -> Result<Publisher> {
    let addr = tokio::net::lookup_host(host_port)
        .await
        .with_context(|| format!("resolve NATS host '{host_port}'"))?
        .next()
        .with_context(|| format!("no IP resolved for '{host_port}'"))?;

    let mut cfg = PublisherConfig::plain(addr);
    cfg.server_name = server_host.map(str::to_owned);
    if let Some(ca) = &config.nats_ca_file {
        let ca_pem = std::fs::read(ca).with_context(|| format!("read NATS CA {ca}"))?;
        let client_cert_pem = match &config.nats_cert_file {
            Some(p) => Some(std::fs::read(p).with_context(|| format!("read NATS cert {p}"))?),
            None => None,
        };
        let client_key_pem = match &config.nats_key_file {
            Some(p) => Some(std::fs::read(p).with_context(|| format!("read NATS key {p}"))?),
            None => None,
        };
        cfg.tls = Some(PushTlsConfig {
            ca_pem,
            client_cert_pem,
            client_key_pem,
            tls_first: config.nats_tls_first,
        });
    }
    if let Some(creds) = &config.nats_creds_file {
        cfg.auth = parse_nats_creds_file(creds)?;
    }
    Publisher::connect(cfg)
        .await
        .map_err(|e| anyhow::anyhow!("jetstream-push connect: {e}"))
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

pub fn atomic_metric_touch() -> u64 {
    static SEQ: AtomicU64 = AtomicU64::new(0);
    SEQ.fetch_add(1, Ordering::Relaxed)
}
