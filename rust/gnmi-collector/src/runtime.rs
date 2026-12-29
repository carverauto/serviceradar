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
use bytes::{Bytes, BytesMut};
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
    config::{CapabilitiesReport, Event, MetricId, OnChangeEventKind, SmallStr, sync_sleep},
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
        OcsfIdGenerator, publish_ocsf_bytes, write_capabilities_probe_event,
        write_lifecycle_gap_event, write_notification_ocsf_event,
    },
    projection::{MappedSample, SampleValue},
};

pub const PROBE_SUBJECT_PREFIX: &str = "serviceradar.control.gnmi.probe";
pub const PROBE_REQUEST_SCHEMA_V1: &str = "serviceradar.gnmi.capabilities_probe_request.v1";

const TASK_STOP_TIMEOUT: Duration = Duration::from_secs(2);
const CREDENTIAL_RETRY_INTERVAL: Duration = Duration::from_millis(200);
const OCSF_BUF_CAP: usize = 64 * 1024;
const OCSF_REFILL_THRESHOLD: usize = 4096;
const MAX_CONCURRENT_PROBES: usize = 16;
const MAX_PROBE_TIMEOUT_MS: u64 = 60_000;
const DESIRED_FANOUT_QUEUE_CAP: usize = 1024;
const LEASE_EXPIRY_JITTER_GUARD: Duration = Duration::from_millis(1);
const SELF_TELEMETRY_BATCH_CONFIG: BatchConfig = BatchConfig {
    max_points: 16,
    max_bytes: 4096,
    max_age: Duration::from_secs(1),
};
const SYSTEM_CA_PATHS: [&str; 3] = [
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/cert.pem",
];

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

pub fn probe_queue_group(pool_id: &str) -> String {
    format!("gnmi-probe-{pool_id}")
}

#[derive(Debug, Serialize, Deserialize, Default)]
pub struct ProbeRequest {
    #[serde(default)]
    pub schema: Option<String>,
    #[serde(default)]
    pub pool_id: Option<String>,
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

enum WorkerDesiredMsg {
    Snapshot(Vec<(String, u64, DesiredTarget)>),
    Event(DesiredEvent),
}

struct OcsfEmitter {
    id_gen: OcsfIdGenerator,
    buf: BytesMut,
}

impl OcsfEmitter {
    fn new() -> Self {
        Self {
            id_gen: OcsfIdGenerator::new(),
            buf: BytesMut::with_capacity(OCSF_BUF_CAP),
        }
    }

    #[inline]
    fn prepare_buf(&mut self) {
        self.buf.clear();
        if self.buf.capacity() < OCSF_REFILL_THRESHOLD {
            self.buf.reserve(OCSF_BUF_CAP);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn encode_lifecycle(
        &mut self,
        pool_id: &str,
        replica_id: &str,
        device_uid: &str,
        endpoint: Option<&str>,
        activity_id: i32,
        severity_id: i32,
        status_id: i32,
        message: &str,
        reason: &str,
        dropped_points: usize,
    ) -> Bytes {
        self.prepare_buf();
        write_lifecycle_gap_event(
            &mut self.buf,
            &mut self.id_gen,
            pool_id,
            replica_id,
            device_uid,
            endpoint,
            activity_id,
            severity_id,
            status_id,
            message,
            reason,
            dropped_points,
        );
        self.buf.split().freeze()
    }

    #[allow(clippy::too_many_arguments)]
    fn encode_notification(
        &mut self,
        pool_id: &str,
        replica_id: &str,
        device_uid: &str,
        endpoint: Option<&str>,
        kind: OnChangeEventKind,
        timestamp_ns: u64,
        value: &str,
        attrs: &[(&'static str, SmallStr); crate::projection::MAX_POINT_ATTRS],
        attr_len: usize,
    ) -> Bytes {
        let mut stack_attrs = [("", ""); crate::projection::MAX_POINT_ATTRS];
        let count = attr_len.min(crate::projection::MAX_POINT_ATTRS);
        for (dst, (k, v)) in stack_attrs[..count].iter_mut().zip(attrs[..count].iter()) {
            *dst = (*k, v.as_str());
        }
        self.prepare_buf();
        write_notification_ocsf_event(
            &mut self.buf,
            &mut self.id_gen,
            pool_id,
            replica_id,
            device_uid,
            endpoint,
            kind,
            timestamp_ns,
            value,
            &stack_attrs[..count],
        );
        self.buf.split().freeze()
    }
}

#[allow(clippy::too_many_arguments)]
async fn emit_lifecycle_ocsf(
    ocsf: &Rc<RefCell<OcsfEmitter>>,
    nats: &async_nats::Client,
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    activity_id: i32,
    severity_id: i32,
    status_id: i32,
    message: &str,
    reason: &str,
    dropped_points: usize,
) {
    let payload = ocsf.borrow_mut().encode_lifecycle(
        pool_id,
        replica_id,
        device_uid,
        endpoint,
        activity_id,
        severity_id,
        status_id,
        message,
        reason,
        dropped_points,
    );
    publish_ocsf_bytes(nats, payload).await;
}

#[allow(clippy::too_many_arguments)]
async fn emit_notification_ocsf(
    ocsf: &Rc<RefCell<OcsfEmitter>>,
    nats: &async_nats::Client,
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    kind: OnChangeEventKind,
    timestamp_ns: u64,
    value: &str,
    attrs: &[(&'static str, SmallStr); crate::projection::MAX_POINT_ATTRS],
    attr_len: usize,
) {
    let payload = ocsf.borrow_mut().encode_notification(
        pool_id,
        replica_id,
        device_uid,
        endpoint,
        kind,
        timestamp_ns,
        value,
        attrs,
        attr_len,
    );
    publish_ocsf_bytes(nats, payload).await;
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

#[derive(Clone)]
struct ValidatedNatsEndpoint {
    sanitized_url: String,
    host_port: String,
    server_host: Option<String>,
    use_tls: bool,
    tls_first: bool,
    ca_file: Option<String>,
    ca_pem: Option<Vec<u8>>,
    cert_file: Option<String>,
    key_file: Option<String>,
    client_cert_pem: Option<Vec<u8>>,
    client_key_pem: Option<Vec<u8>>,
    creds_file: Option<String>,
    inbox_prefix: Option<String>,
    push_auth: AuthConfig,
}

impl ValidatedNatsEndpoint {
    fn parse(config: &DaemonConfig) -> Result<Self> {
        let raw = config.nats_url.trim();
        let (is_tls_scheme, rest) = if let Some(r) = raw.strip_prefix("tls://") {
            (true, r)
        } else if let Some(r) = raw.strip_prefix("nats://") {
            (false, r)
        } else {
            anyhow::bail!("unsupported NATS URL scheme; expected nats:// or tls://");
        };
        let authority = rest.split('/').next().unwrap_or("");
        ensure!(
            !authority.contains('@'),
            "NATS URL userinfo credentials are unsupported; use nats_creds_file"
        );
        ensure!(!authority.is_empty(), "empty NATS server host:port");
        let host_port = authority.to_owned();
        let server_host = if let Some(stripped) = authority.strip_prefix('[') {
            stripped.split_once(']').map(|(h, _)| h.to_owned())
        } else {
            authority
                .rsplit_once(':')
                .map(|(h, _)| h.to_owned())
                .filter(|h| !h.is_empty())
        };
        let sanitized_url = format!(
            "{}://{host_port}",
            if is_tls_scheme { "tls" } else { "nats" }
        );

        ensure!(
            config.nats_cert_file.is_some() == config.nats_key_file.is_some(),
            "nats_cert_file and nats_key_file must both be configured for NATS mTLS"
        );

        let use_tls = is_tls_scheme
            || config.nats_tls_first
            || config.nats_ca_file.is_some()
            || config.nats_cert_file.is_some();

        let (ca_pem, client_cert_pem, client_key_pem) = if use_tls {
            let ca_bytes = if let Some(path) = config.nats_ca_file.as_deref() {
                let bytes =
                    std::fs::read(path).with_context(|| format!("read NATS CA file '{path}'"))?;
                ensure!(!bytes.is_empty(), "empty NATS CA file '{path}'");
                bytes
            } else {
                load_system_ca_pem()
                    .context("NATS TLS requires nats_ca_file or readable system trust roots")?
            };
            let cert_bytes = match config.nats_cert_file.as_deref() {
                Some(path) => {
                    let bytes = std::fs::read(path)
                        .with_context(|| format!("read NATS client cert '{path}'"))?;
                    ensure!(!bytes.is_empty(), "empty NATS client cert '{path}'");
                    Some(bytes)
                }
                None => None,
            };
            let key_bytes = match config.nats_key_file.as_deref() {
                Some(path) => {
                    let bytes = std::fs::read(path)
                        .with_context(|| format!("read NATS client key '{path}'"))?;
                    ensure!(!bytes.is_empty(), "empty NATS client key '{path}'");
                    Some(bytes)
                }
                None => None,
            };
            (Some(ca_bytes), cert_bytes, key_bytes)
        } else {
            (None, None, None)
        };

        let inbox_prefix = match config.nats_inbox_prefix.as_deref() {
            Some(raw) => {
                let trimmed = raw.trim().trim_end_matches('.');
                ensure!(
                    !trimmed.is_empty()
                        && !trimmed.starts_with('.')
                        && !trimmed.contains("..")
                        && !trimmed.contains('*')
                        && !trimmed.contains('>')
                        && trimmed
                            .bytes()
                            .all(|b| b.is_ascii_graphic() && b != b'*' && b != b'>'),
                    "invalid nats_inbox_prefix '{raw}'"
                );
                Some(trimmed.to_owned())
            }
            None => None,
        };

        let push_auth = match config.nats_creds_file.as_deref() {
            Some(path) => parse_nats_creds_file(path)?,
            None => AuthConfig::None,
        };

        Ok(Self {
            sanitized_url,
            host_port,
            server_host,
            use_tls,
            tls_first: config.nats_tls_first,
            ca_file: config.nats_ca_file.clone(),
            ca_pem,
            cert_file: config.nats_cert_file.clone(),
            key_file: config.nats_key_file.clone(),
            client_cert_pem,
            client_key_pem,
            creds_file: config.nats_creds_file.clone(),
            inbox_prefix,
            push_auth,
        })
    }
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
        ensure!(config.batch.max_points > 0, "batch.max_points must be > 0");
        ensure!(config.batch.max_bytes > 0, "batch.max_bytes must be > 0");
        let nats_cfg = ValidatedNatsEndpoint::parse(&config)?;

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
        tokio::task::spawn_local(async move {
            run_probe_responder(&cfg, &nats, stop).await;
        })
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
    let mut control_tasks = vec![probe_task, desired_task];
    if let Some(dt) = dialout_task {
        control_tasks.push(dt);
    }
    terminate_tasks_concurrently(control_tasks, deadline).await;
    match dialout_err.borrow_mut().take() {
        Some(err) => Err(err),
        None => Ok(()),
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

async fn run_probe_responder(
    config: &DaemonConfig,
    nats_cfg: &ValidatedNatsEndpoint,
    mut stop: watch::Receiver<bool>,
) {
    let subject = probe_subject(&config.pool_id);
    let queue_group = probe_queue_group(&config.pool_id);
    loop {
        let Some(client) = connect_nats_until_shutdown(config, nats_cfg, "probe", &mut stop).await
        else {
            return;
        };
        let mut sub = match client
            .queue_subscribe(subject.clone(), queue_group.clone())
            .await
        {
            Ok(s) => s,
            Err(err) => {
                warn!(subject = %subject, queue_group = %queue_group, error = %err, "failed to subscribe probe subject");
                tokio::select! {
                    _ = stop.wait_for(|&s| s) => return,
                    _ = tokio::time::sleep(Duration::from_secs(1)) => continue,
                }
            }
        };
        info!(subject = %subject, queue_group = %queue_group, "listening for gNMI Capabilities probe requests");
        let probe_sem = Arc::new(tokio::sync::Semaphore::new(MAX_CONCURRENT_PROBES));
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
            let Ok(permit) = probe_sem.clone().try_acquire_owned() else {
                if let Some(reply) = reply_to {
                    let body = serde_json::to_vec(&ProbeErrorResponse {
                        supported: false,
                        has_proto: false,
                        openconfig_interfaces_supported: false,
                        supported_models: Vec::new(),
                        gnmi_version: String::new(),
                        latency_ms: 0,
                        error_code: "probe_busy".to_owned(),
                        error_detail: "max concurrent gNMI Capabilities probes reached".to_owned(),
                    })
                    .unwrap_or_default();
                    let _ = client.publish(reply, body.into()).await;
                }
                continue;
            };
            let cfg = config.clone();
            let nats_client = client.clone();
            tokio::task::spawn_local(async move {
                let _permit = permit;
                handle_probe_message(&cfg, &nats_client, &msg.payload, reply_to).await;
            });
        }
    }
}

pub async fn run_probe_and_emit(
    config: &DaemonConfig,
    nats_client: &async_nats::Client,
    req: &ProbeRequest,
) -> CapabilitiesReport {
    let timeout_dur = Duration::from_millis(
        req.timeout_ms
            .unwrap_or(5_000)
            .clamp(100, MAX_PROBE_TIMEOUT_MS),
    );
    let started = Instant::now();
    let report = match execute_probe_request(config, nats_client, req, timeout_dur).await {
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

    let mut id_gen = OcsfIdGenerator::new();
    let mut buf = BytesMut::with_capacity(2048);
    write_capabilities_probe_event(
        &mut buf,
        &mut id_gen,
        &config.pool_id,
        &config.replica_id,
        req.device_uid.as_deref(),
        &report,
    );
    publish_ocsf_bytes(nats_client, buf.freeze()).await;
    report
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

    let report = run_probe_and_emit(config, nats_client, &req).await;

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
        let (cred, _ttl) = redeem_credential(nats_client, &redeem_req, timeout_dur)
            .await
            .map_err(|e| anyhow::anyhow!("{e}"))?;
        Some(cred)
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
    let identity = redeemed.as_ref().and_then(|r| r.client_identity_pem());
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

fn effective_batch_max_bytes(
    base_max_bytes: usize,
    publisher: &Publisher,
    metrics_stream: &str,
) -> Result<usize> {
    let ceil = publisher.max_payload_for(metrics_stream.len(), 32);
    ensure!(ceil > 0, "NATS broker max_payload ceiling is zero");
    let effective = base_max_bytes.min(ceil);
    ensure!(effective > 0, "effective batch max_bytes is zero");
    Ok(effective)
}

fn build_self_telemetry_builder(route: &Route, max_bytes_cap: usize) -> BatchBuilder {
    let mut mask = [false; MetricId::COUNT];
    mask[MetricId::CollectorActiveSessions.index()] = true;
    mask[MetricId::CollectorPublishQueueDepth.index()] = true;
    mask[MetricId::CollectorReconnects.index()] = true;
    mask[MetricId::CollectorDroppedPoints.index()] = true;
    mask[MetricId::CollectorGapEvents.index()] = true;
    mask[MetricId::CollectorPubackLatencyNs.index()] = true;
    let batch = BatchConfig {
        max_bytes: SELF_TELEMETRY_BATCH_CONFIG.max_bytes.min(max_bytes_cap),
        ..SELF_TELEMETRY_BATCH_CONFIG
    };
    BatchBuilder::for_compiled_profile(route, batch, mask)
}

#[allow(clippy::too_many_arguments)]
async fn run_worker(
    worker_id: usize,
    mut config: DaemonConfig,
    nats_cfg: ValidatedNatsEndpoint,
    lease_mask: Arc<LeaseOwnershipMask>,
    mut dialout_rx: mpsc::Receiver<DialOutArrival>,
    mut desired_rx: mpsc::Receiver<WorkerDesiredMsg>,
    mut stop: watch::Receiver<bool>,
) -> Result<()> {
    let Some(nats_client) =
        connect_nats_until_shutdown(&config, &nats_cfg, &format!("core-{worker_id}"), &mut stop)
            .await
    else {
        return Ok(());
    };
    let js: JsContext = async_nats::jetstream::new(nats_client.clone());

    let publisher = match connect_push_publisher(&nats_cfg, &mut stop).await {
        Some(p) => p,
        None => return Ok(()),
    };
    let reconnect_gate = ReconnectGate::default();
    let base_max_bytes = config.batch.max_bytes;
    config.batch.max_bytes =
        effective_batch_max_bytes(base_max_bytes, &publisher, &config.metrics_stream)?;

    let mut leases = PoolLeaseManager::new(
        worker_id,
        config.workers,
        &config.pool_id,
        &config.replica_id,
        &config.lease_bucket,
        config.lease_ttl,
        config.lease_renew_interval,
    );

    let mut active_targets: HashMap<String, ActiveTarget> = HashMap::new();
    let mut desired_by_key: HashMap<String, (u64, DesiredTarget)> = HashMap::new();
    let mut key_by_device: HashMap<String, String> = HashMap::new();
    let counters = Rc::new(RefCell::new(WorkerCounters::default()));
    let ocsf_emitter = Rc::new(RefCell::new(OcsfEmitter::new()));

    let mut reconcile_tick = tokio::time::interval(Duration::from_secs(1));
    reconcile_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut self_telemetry_tick = tokio::time::interval(config.self_telemetry_interval);
    self_telemetry_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut self_id_gen = IngressIdGenerator::new();
    let mut self_buf = BytesMut::with_capacity(SELF_TELEMETRY_BATCH_CONFIG.max_bytes);
    let self_device = format!("gnmi-collector:{}:{}", config.pool_id, config.replica_id);
    let self_route = Route::new(&config.partition, &config.replica_id, &self_device).ok();
    let mut self_builder = self_route
        .as_ref()
        .map(|r| build_self_telemetry_builder(r, config.batch.max_bytes));
    let worker_label = format!("core-{worker_id}");

    let mut pub_backoff = Duration::from_millis(250);
    let mut next_pub_reconnect: Option<Instant> = None;
    let pub_reconnect_sleep = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(pub_reconnect_sleep);
    let mut pub_reconnect_armed_at: Option<Instant> = None;
    let mut reconnect_stop = stop.clone();
    let mut last_pub_gen = publisher.generation();
    let mut fatal_err: Option<anyhow::Error> = None;

    loop {
        sync_sleep(
            pub_reconnect_sleep.as_mut(),
            &mut pub_reconnect_armed_at,
            next_pub_reconnect,
        );
        tokio::select! {
            biased;
            _ = stop.wait_for(|&s| s) => {
                info!(worker_id, "worker received shutdown; closing active subscriptions and releasing block leases");
                break;
            }
            Some(msg) = desired_rx.recv() => {
                match msg {
                    WorkerDesiredMsg::Snapshot(snapshot) => {
                        apply_desired_snapshot(
                            worker_id,
                            &config,
                            &leases,
                            &lease_mask,
                            &publisher,
                            &reconnect_gate,
                            &nats_client,
                            &ocsf_emitter,
                            &counters,
                            &mut desired_by_key,
                            &mut key_by_device,
                            &mut active_targets,
                            snapshot,
                        )
                        .await;
                    }
                    WorkerDesiredMsg::Event(DesiredEvent::Upsert { key, kv_revision, target }) => {
                        if let Some((prev_rev, _)) = desired_by_key.get(&key)
                            && kv_revision <= *prev_rev
                        {
                            continue;
                        }
                        if let Some((_, old)) = desired_by_key.remove(&key) {
                            let old_dev = old.device_uid;
                            if old_dev != target.device_uid
                                || usize::from(target.block_id()) % config.workers != worker_id
                            {
                                if key_by_device.get(&old_dev).is_some_and(|k| k == &key) {
                                    key_by_device.remove(&old_dev);
                                }
                                stop_active_target(&mut active_targets, &old_dev).await;
                            }
                        }
                        let block = target.block_id();
                        if usize::from(block) % config.workers == worker_id {
                            if let Some(prev_key) = key_by_device.get(&target.device_uid)
                                && prev_key != &key
                            {
                                let prev_key = prev_key.clone();
                                desired_by_key.remove(&prev_key);
                            }
                            desired_by_key.insert(key.clone(), (kv_revision, (*target).clone()));
                            key_by_device.insert(target.device_uid.clone(), key);
                            reconcile_single_target(
                                worker_id,
                                &config,
                                &leases,
                                &lease_mask,
                                &publisher,
                                &reconnect_gate,
                                &nats_client,
                                &ocsf_emitter,
                                &counters,
                                &mut active_targets,
                                *target,
                            )
                            .await;
                        }
                    }
                    WorkerDesiredMsg::Event(DesiredEvent::Delete { key, kv_revision }) => {
                        let should_remove = desired_by_key
                            .get(&key)
                            .is_some_and(|(prev_rev, _)| kv_revision >= *prev_rev);
                        if should_remove && let Some((_, old)) = desired_by_key.remove(&key) {
                            if key_by_device.get(&old.device_uid).is_some_and(|k| k == &key) {
                                key_by_device.remove(&old.device_uid);
                            }
                            stop_active_target(&mut active_targets, &old.device_uid).await;
                        }
                    }
                }
            }
            Some(arrival) = dialout_rx.recv() => {
                handle_dialout_arrival(
                    &config,
                    &leases,
                    &lease_mask,
                    &publisher,
                    &reconnect_gate,
                    &nats_client,
                    &ocsf_emitter,
                    &counters,
                    &desired_by_key,
                    &key_by_device,
                    &mut active_targets,
                    arrival,
                )
                .await;
            }
            _ = reconcile_tick.tick() => {
                prune_finished_targets(&mut active_targets);

                let cur_pub_gen = publisher.generation();
                if cur_pub_gen != last_pub_gen && publisher.is_connected() {
                    last_pub_gen = cur_pub_gen;
                    if let Err(err) = apply_reconnected_max_bytes(
                        worker_id,
                        base_max_bytes,
                        &mut config,
                        &publisher,
                        &leases,
                        &lease_mask,
                        &reconnect_gate,
                        &nats_client,
                        &ocsf_emitter,
                        &counters,
                        &desired_by_key,
                        &key_by_device,
                        &mut active_targets,
                        self_route.as_ref(),
                        &mut self_builder,
                    )
                    .await
                    {
                        fatal_err = Some(err);
                        break;
                    }
                }

                let expired_first = leases.prune_expired(&lease_mask);
                if !expired_first.is_empty() {
                    stop_targets_for_blocks(&mut active_targets, &expired_first, TASK_STOP_TIMEOUT)
                        .await;
                }

                let kv_budget = config.lease_renew_interval.min(Duration::from_secs(5));
                let mut acquired = Vec::new();
                let mut lost = Vec::new();
                let mut reconcile_timed_out = false;
                match tokio::time::timeout(kv_budget, leases.reconcile(&js, &lease_mask)).await {
                    Ok((a, l)) => {
                        acquired.extend(a);
                        lost.extend(l);
                    }
                    Err(_) => {
                        reconcile_timed_out = true;
                        warn!(worker_id, "lease reconcile timed out; recovering pending events and pruning expired leases");
                        leases.take_pending(&mut acquired, &mut lost);
                        lost.extend(leases.prune_expired(&lease_mask));
                    }
                }
                match tokio::time::timeout(kv_budget, leases.renew_due(&lease_mask)).await {
                    Ok(renew_lost) => lost.extend(renew_lost),
                    Err(_) => {
                        warn!(worker_id, "lease renewal timed out; recovering pending events and pruning expired leases");
                        leases.take_pending(&mut acquired, &mut lost);
                        lost.extend(leases.prune_expired(&lease_mask));
                    }
                }
                lost.extend(leases.prune_expired(&lease_mask));
                lost.extend(leases.draining.iter().copied());
                lost.sort_unstable();
                lost.dedup();

                if !lost.is_empty() {
                    stop_targets_for_blocks(&mut active_targets, &lost, TASK_STOP_TIMEOUT).await;
                }
                if !leases.draining.is_empty() {
                    let _ =
                        tokio::time::timeout(kv_budget, leases.release_draining(&lease_mask)).await;
                }
                if reconcile_timed_out || !acquired.is_empty() {
                    let acq_set: HashSet<u16> = acquired.into_iter().collect();
                    let to_start: Vec<DesiredTarget> = desired_by_key
                        .values()
                        .filter(|(_, t)| {
                            acq_set.contains(&t.block_id())
                                || (reconcile_timed_out
                                    && t.enabled
                                    && t.connection_mode == TargetConnectMode::DialIn
                                    && leases.holds_block(t.block_id()))
                        })
                        .map(|(_, t)| t.clone())
                        .collect();
                    for t in to_start {
                        reconcile_single_target(
                            worker_id,
                            &config,
                            &leases,
                            &lease_mask,
                            &publisher,
                            &reconnect_gate,
                            &nats_client,
                            &ocsf_emitter,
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
                    tokio::select! {
                        biased;
                        _ = reconnect_stop.wait_for(|&s| s) => break,
                        () = emit_self_telemetry(
                            route,
                            builder,
                            &publisher,
                            &config.metrics_stream,
                            &worker_label,
                            &snapshot,
                            &mut self_id_gen,
                            &mut self_buf,
                        ) => {}
                    }
                }
            }
            _ = pub_reconnect_sleep.as_mut(), if pub_reconnect_armed_at.is_some() => {
                pub_reconnect_armed_at = None;
                next_pub_reconnect = None;
                let res = tokio::select! {
                    biased;
                    _ = reconnect_stop.wait_for(|&s| s) => break,
                    r = reconnect_gate.reconnect_once(&publisher) => r,
                };
                match res {
                    Ok(()) => {
                        pub_backoff = Duration::from_millis(250);
                        last_pub_gen = publisher.generation();
                        match apply_reconnected_max_bytes(
                            worker_id,
                            base_max_bytes,
                            &mut config,
                            &publisher,
                            &leases,
                            &lease_mask,
                            &reconnect_gate,
                            &nats_client,
                            &ocsf_emitter,
                            &counters,
                            &desired_by_key,
                            &key_by_device,
                            &mut active_targets,
                            self_route.as_ref(),
                            &mut self_builder,
                        )
                        .await
                        {
                            Ok(()) => {}
                            Err(err) => {
                                fatal_err = Some(err);
                                break;
                            }
                        }
                    }
                    Err(err) if is_fatal_publish_error(&err) => {
                        error!(worker_id, error = %err, "unrecoverable publisher auth/protocol error");
                        fatal_err = Some(anyhow::Error::msg(err));
                        break;
                    }
                    Err(err) => {
                        warn!(worker_id, error = %err, retry_ms = pub_backoff.as_millis() as u64, "in-place publisher reconnect failed; retrying");
                        next_pub_reconnect = Some(Instant::now() + pub_backoff);
                        pub_backoff = (pub_backoff * 2).min(Duration::from_secs(10));
                    }
                }
            }
            idle_res = publisher.drive_idle(), if next_pub_reconnect.is_none() => {
                if let Err(err) = idle_res {
                    if is_fatal_publish_error(&err) {
                        error!(worker_id, error = %err, "fatal publisher error; stopping worker targets");
                        fatal_err = Some(anyhow::Error::msg(err));
                        break;
                    }
                    warn!(worker_id, error = %err, "jetstream-push publisher disconnected; reconnecting in-place without tearing down healthy gNMI streams");
                    let res = tokio::select! {
                        biased;
                        _ = reconnect_stop.wait_for(|&s| s) => break,
                        r = reconnect_gate.reconnect_once(&publisher) => r,
                    };
                    match res {
                        Ok(()) => {
                            pub_backoff = Duration::from_millis(250);
                            last_pub_gen = publisher.generation();
                            match apply_reconnected_max_bytes(
                                worker_id,
                                base_max_bytes,
                                &mut config,
                                &publisher,
                                &leases,
                                &lease_mask,
                                &reconnect_gate,
                                &nats_client,
                                &ocsf_emitter,
                                &counters,
                                &desired_by_key,
                                &key_by_device,
                                &mut active_targets,
                                self_route.as_ref(),
                                &mut self_builder,
                            )
                            .await
                            {
                                Ok(()) => {}
                                Err(err) => {
                                    fatal_err = Some(err);
                                    break;
                                }
                            }
                        }
                        Err(err) if is_fatal_publish_error(&err) => {
                            error!(worker_id, error = %err, "unrecoverable publisher auth/protocol error");
                            fatal_err = Some(anyhow::Error::msg(err));
                            break;
                        }
                        Err(err) => {
                            warn!(worker_id, error = %err, retry_ms = pub_backoff.as_millis() as u64, "in-place publisher reconnect failed; scheduling retry");
                            next_pub_reconnect = Some(Instant::now() + pub_backoff);
                            pub_backoff = (pub_backoff * 2).min(Duration::from_secs(10));
                        }
                    }
                }
            }
        }
    }

    let deadline = Instant::now() + config.shutdown_drain_timeout;
    let target_stop_deadline = (Instant::now() + config.shutdown_drain_timeout / 2).min(deadline);
    stop_all_active_targets(&mut active_targets, target_stop_deadline).await;
    leases
        .release_all_with_deadline(deadline, &lease_mask)
        .await;
    match fatal_err {
        Some(err) => Err(err),
        None => Ok(()),
    }
}

#[allow(clippy::too_many_arguments)]
async fn apply_reconnected_max_bytes(
    worker_id: usize,
    base_max_bytes: usize,
    config: &mut DaemonConfig,
    publisher: &Publisher,
    leases: &PoolLeaseManager,
    lease_mask: &Arc<LeaseOwnershipMask>,
    reconnect_gate: &ReconnectGate,
    nats_client: &async_nats::Client,
    ocsf_emitter: &Rc<RefCell<OcsfEmitter>>,
    counters: &Rc<RefCell<WorkerCounters>>,
    desired_by_key: &HashMap<String, (u64, DesiredTarget)>,
    key_by_device: &HashMap<String, String>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    self_route: Option<&Route>,
    self_builder: &mut Option<BatchBuilder>,
) -> Result<()> {
    let new_max_bytes =
        effective_batch_max_bytes(base_max_bytes, publisher, &config.metrics_stream)?;
    if new_max_bytes < config.batch.max_bytes {
        warn!(
            worker_id,
            prev_max_bytes = config.batch.max_bytes,
            new_max_bytes,
            "broker lowered max_payload after reconnect; re-clamping affected targets"
        );
        config.batch.max_bytes = new_max_bytes;
        *self_builder = self_route.map(|r| build_self_telemetry_builder(r, new_max_bytes));
        let affected: Vec<DesiredTarget> = active_targets
            .iter()
            .filter(|(_, entry)| entry.effective_max_bytes > new_max_bytes)
            .filter_map(|(dev, _)| {
                key_by_device
                    .get(dev)
                    .and_then(|k| desired_by_key.get(k))
                    .map(|(_, t)| t.clone())
            })
            .collect();
        for t in affected {
            reconcile_single_target(
                worker_id,
                config,
                leases,
                lease_mask,
                publisher,
                reconnect_gate,
                nats_client,
                ocsf_emitter,
                counters,
                active_targets,
                t,
            )
            .await;
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn apply_desired_snapshot(
    worker_id: usize,
    config: &DaemonConfig,
    leases: &PoolLeaseManager,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &async_nats::Client,
    ocsf_emitter: &Rc<RefCell<OcsfEmitter>>,
    counters: &Rc<RefCell<WorkerCounters>>,
    desired_by_key: &mut HashMap<String, (u64, DesiredTarget)>,
    key_by_device: &mut HashMap<String, String>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    snapshot: Vec<(String, u64, DesiredTarget)>,
) {
    let mut next_by_key: HashMap<String, (u64, DesiredTarget)> = HashMap::new();
    let mut next_by_device: HashMap<String, String> = HashMap::new();
    for (key, kv_rev, target) in snapshot {
        if usize::from(target.block_id()) % config.workers == worker_id {
            if let Some(prev_key) = next_by_device.get(&target.device_uid) {
                let prev_key = prev_key.clone();
                if let Some((prev_rev, _)) = next_by_key.get(&prev_key)
                    && *prev_rev >= kv_rev
                {
                    continue;
                }
                next_by_key.remove(&prev_key);
            }
            next_by_device.insert(target.device_uid.clone(), key.clone());
            next_by_key.insert(key, (kv_rev, target));
        }
    }
    *desired_by_key = next_by_key;
    *key_by_device = next_by_device;

    let stale_devices: Vec<String> = active_targets
        .keys()
        .filter(|dev| !key_by_device.contains_key(*dev))
        .cloned()
        .collect();
    if !stale_devices.is_empty() {
        let mut entries = Vec::with_capacity(stale_devices.len());
        for dev in stale_devices {
            if let Some(entry) = active_targets.remove(&dev) {
                entries.push(entry);
            }
        }
        stop_entries_concurrently(entries, Instant::now() + TASK_STOP_TIMEOUT, true).await;
    }

    let to_reconcile: Vec<DesiredTarget> =
        desired_by_key.values().map(|(_, t)| t.clone()).collect();
    for target in to_reconcile {
        reconcile_single_target(
            worker_id,
            config,
            leases,
            lease_mask,
            publisher,
            reconnect_gate,
            nats_client,
            ocsf_emitter,
            counters,
            active_targets,
            target,
        )
        .await;
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_dialout_arrival(
    config: &DaemonConfig,
    leases: &PoolLeaseManager,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &async_nats::Client,
    ocsf_emitter: &Rc<RefCell<OcsfEmitter>>,
    counters: &Rc<RefCell<WorkerCounters>>,
    desired_by_key: &HashMap<String, (u64, DesiredTarget)>,
    key_by_device: &HashMap<String, String>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    arrival: DialOutArrival,
) {
    if !leases.holds_device(&arrival.device_uid) || !lease_mask.holds_device(&arrival.device_uid) {
        let _ = arrival.cancel_tx.send(true);
        return;
    }
    let Some(desired) = key_by_device
        .get(&arrival.device_uid)
        .and_then(|k| desired_by_key.get(k))
        .map(|(_, t)| t.clone())
    else {
        let _ = arrival.cancel_tx.send(true);
        return;
    };
    if !desired.enabled
        || desired.connection_mode != TargetConnectMode::DialOutGrpctunnel
        || desired.device_uid != arrival.device_uid
        || desired.dialout_lookup_key() != arrival.tunnel_target_id
        || desired.dialout_peer_identity() != arrival.desired.dialout_peer_identity()
    {
        let _ = arrival.cancel_tx.send(true);
        return;
    }
    let peer_identity = arrival.desired.dialout_peer_identity().to_owned();
    stop_active_target(active_targets, &arrival.device_uid).await;
    spawn_dialout_target_task(
        config,
        lease_mask,
        publisher,
        reconnect_gate,
        nats_client,
        ocsf_emitter,
        counters,
        active_targets,
        desired,
        arrival.tunnel_target_id,
        peer_identity,
        DialOutSource::Duplex(arrival.tunnel_io),
        arrival.cancel_tx,
    );
}

enum DialOutSource {
    Duplex(tokio::io::DuplexStream),
    Attached(tonic::transport::Channel),
}

fn prune_finished_targets(active_targets: &mut HashMap<String, ActiveTarget>) {
    let finished: Vec<String> = active_targets
        .iter()
        .filter(|(_, entry)| entry.task.is_finished())
        .map(|(dev, _)| dev.clone())
        .collect();
    for dev in finished {
        if let Some(entry) = active_targets.remove(&dev) {
            let _ = entry.cancel_tx.send(true);
            if let Some(dialout) = entry.dialout {
                let _ = dialout.tunnel_cancel.send(true);
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn reconcile_single_target(
    worker_id: usize,
    config: &DaemonConfig,
    leases: &PoolLeaseManager,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &async_nats::Client,
    ocsf_emitter: &Rc<RefCell<OcsfEmitter>>,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
) {
    let device_uid = desired.device_uid.clone();
    if active_targets
        .get(&device_uid)
        .is_some_and(|e| e.task.is_finished())
        && let Some(dead) = active_targets.remove(&device_uid)
        && let Some(dialout) = dead.dialout
    {
        let _ = dialout.tunnel_cancel.send(true);
    }

    if !desired.enabled
        || !leases.holds_block(desired.block_id())
        || !lease_mask.holds(desired.block_id())
    {
        stop_active_target(active_targets, &device_uid).await;
        return;
    }

    let desired_max_bytes = desired
        .profile
        .max_bytes
        .map_or(config.batch.max_bytes, |b| b.min(config.batch.max_bytes));
    if let Some(existing) = active_targets.get_mut(&device_uid)
        && existing.desired.stream_config_eq(&desired)
        && existing.effective_max_bytes <= config.batch.max_bytes
    {
        if existing.desired.credential_grant != desired.credential_grant {
            let _ = existing.grant_tx.send(desired.credential_grant.clone());
        }
        existing.desired = desired;
        return;
    }

    if desired.connection_mode == TargetConnectMode::DialOutGrpctunnel {
        if let Some(mut entry) = active_targets.remove(&device_uid) {
            let same_dialout_identity = entry.desired.connection_mode
                == TargetConnectMode::DialOutGrpctunnel
                && entry.dialout.as_ref().is_some_and(|t| {
                    t.tunnel_target_id == desired.dialout_lookup_key()
                        && t.peer_identity == desired.dialout_peer_identity()
                });
            let mut dialout = entry.dialout.take();
            let _ = entry.cancel_tx.send(true);
            if !same_dialout_identity && let Some(ref tunnel) = dialout {
                let _ = tunnel.tunnel_cancel.send(true);
            }
            terminate_task(entry.task, Instant::now() + TASK_STOP_TIMEOUT).await;
            if same_dialout_identity && dialout.as_ref().is_some_and(|t| !*t.tunnel_cancel.borrow())
            {
                let tunnel = dialout.take().expect("checked present");
                let attached = tunnel.channel.borrow().clone();
                if let Some(channel) = attached {
                    debug!(worker_id, device_uid = %device_uid, "restarting dial-out gNMI Subscribe on live tunnel with updated profile");
                    spawn_dialout_target_task(
                        config,
                        lease_mask,
                        publisher,
                        reconnect_gate,
                        nats_client,
                        ocsf_emitter,
                        counters,
                        active_targets,
                        desired,
                        tunnel.tunnel_target_id,
                        tunnel.peer_identity,
                        DialOutSource::Attached(channel),
                        tunnel.tunnel_cancel,
                    );
                    return;
                }
                let _ = tunnel.tunnel_cancel.send(true);
            } else if let Some(tunnel) = dialout {
                let _ = tunnel.tunnel_cancel.send(true);
            }
        }
        return;
    }

    stop_active_target(active_targets, &device_uid).await;
    debug!(worker_id, device_uid = %device_uid, max_bytes = desired_max_bytes, "starting dial-in gNMI target task");
    spawn_dialin_target_task(
        config,
        lease_mask,
        publisher,
        reconnect_gate,
        nats_client,
        ocsf_emitter,
        counters,
        active_targets,
        desired,
    );
}

async fn terminate_task(mut task: JoinHandle<()>, deadline: Instant) {
    if tokio::time::timeout_at(deadline.into(), &mut task)
        .await
        .is_err()
    {
        task.abort();
        let _ = task.await;
    }
}

async fn terminate_tasks_concurrently(tasks: Vec<JoinHandle<()>>, deadline: Instant) {
    if tasks.is_empty() {
        return;
    }
    join_all(tasks.into_iter().map(|t| terminate_task(t, deadline))).await;
}

async fn stop_entries_concurrently(
    entries: Vec<ActiveTarget>,
    deadline: Instant,
    close_tunnels: bool,
) {
    if entries.is_empty() {
        return;
    }
    let mut tasks = Vec::with_capacity(entries.len());
    for entry in entries {
        let _ = entry.cancel_tx.send(true);
        if close_tunnels && let Some(dialout) = entry.dialout {
            let _ = dialout.tunnel_cancel.send(true);
        }
        tasks.push(entry.task);
    }
    terminate_tasks_concurrently(tasks, deadline).await;
}

async fn stop_active_target(active_targets: &mut HashMap<String, ActiveTarget>, device_uid: &str) {
    if let Some(entry) = active_targets.remove(device_uid) {
        stop_entries_concurrently(vec![entry], Instant::now() + TASK_STOP_TIMEOUT, true).await;
    }
}

async fn stop_targets_for_blocks(
    active_targets: &mut HashMap<String, ActiveTarget>,
    blocks: &[u16],
    timeout_dur: Duration,
) {
    if blocks.is_empty() {
        return;
    }
    let block_set: HashSet<u16> = blocks.iter().copied().collect();
    let to_stop: Vec<String> = active_targets
        .iter()
        .filter(|(_, t)| block_set.contains(&t.desired.block_id()))
        .map(|(dev, _)| dev.clone())
        .collect();
    let mut entries = Vec::with_capacity(to_stop.len());
    for dev in to_stop {
        if let Some(entry) = active_targets.remove(&dev) {
            entries.push(entry);
        }
    }
    stop_entries_concurrently(entries, Instant::now() + timeout_dur, true).await;
}

async fn stop_all_active_targets(
    active_targets: &mut HashMap<String, ActiveTarget>,
    deadline: Instant,
) {
    let entries: Vec<ActiveTarget> = active_targets.drain().map(|(_, e)| e).collect();
    stop_entries_concurrently(entries, deadline, true).await;
}

#[allow(clippy::too_many_arguments)]
fn spawn_dialin_target_task(
    config: &DaemonConfig,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &async_nats::Client,
    ocsf_emitter: &Rc<RefCell<OcsfEmitter>>,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
) {
    let (cancel_tx, cancel_rx) = watch::channel(false);
    let (grant_tx, grant_rx) = watch::channel(desired.credential_grant.clone());
    let device_uid = desired.device_uid.clone();
    let effective_max_bytes = desired
        .profile
        .max_bytes
        .map_or(config.batch.max_bytes, |b| b.min(config.batch.max_bytes));
    let cfg = config.clone();
    let mask = Arc::clone(lease_mask);
    let pub_handle = publisher.clone();
    let gate = reconnect_gate.clone();
    let nats = nats_client.clone();
    let ocsf = Rc::clone(ocsf_emitter);
    let ctrs = Rc::clone(counters);
    let desired_clone = desired.clone();

    let task = tokio::task::spawn_local(async move {
        run_dialin_target_loop(
            cfg,
            desired_clone,
            mask,
            pub_handle,
            gate,
            nats,
            ocsf,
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
            effective_max_bytes,
            cancel_tx,
            grant_tx,
            dialout: None,
            task,
        },
    );
}

#[allow(clippy::too_many_arguments)]
fn spawn_dialout_target_task(
    config: &DaemonConfig,
    lease_mask: &Arc<LeaseOwnershipMask>,
    publisher: &Publisher,
    reconnect_gate: &ReconnectGate,
    nats_client: &async_nats::Client,
    ocsf_emitter: &Rc<RefCell<OcsfEmitter>>,
    counters: &Rc<RefCell<WorkerCounters>>,
    active_targets: &mut HashMap<String, ActiveTarget>,
    desired: DesiredTarget,
    tunnel_target_id: String,
    peer_identity: String,
    source: DialOutSource,
    tunnel_cancel: watch::Sender<bool>,
) {
    let (cancel_tx, mut cancel_rx) = watch::channel(false);
    let (grant_tx, grant_rx) = watch::channel(desired.credential_grant.clone());
    let device_uid = desired.device_uid.clone();
    let effective_max_bytes = desired
        .profile
        .max_bytes
        .map_or(config.batch.max_bytes, |b| b.min(config.batch.max_bytes));
    let cfg = config.clone();
    let mask = Arc::clone(lease_mask);
    let pub_handle = publisher.clone();
    let gate = reconnect_gate.clone();
    let nats = nats_client.clone();
    let ocsf = Rc::clone(ocsf_emitter);
    let ctrs = Rc::clone(counters);
    let desired_clone = desired.clone();
    let session_peer_identity = peer_identity.clone();
    let channel_slot = Rc::new(RefCell::new(match &source {
        DialOutSource::Duplex(_) => None,
        DialOutSource::Attached(ch) => Some(ch.clone()),
    }));
    let session_channel_slot = Rc::clone(&channel_slot);
    let session_tunnel_cancel = tunnel_cancel.clone();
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
        let channel = match source {
            DialOutSource::Attached(ch) => ch,
            DialOutSource::Duplex(tunnel_io) => {
                let stream_win = desired_clone
                    .profile
                    .stream_window_bytes
                    .unwrap_or(256 * 1024);
                let conn_win = desired_clone
                    .profile
                    .connection_window_bytes
                    .unwrap_or(1024 * 1024);
                let mut attach_cancel = merged_rx.clone();
                let res = tokio::select! {
                    biased;
                    _ = attach_cancel.wait_for(|&c| c) => {
                        merger.abort();
                        return;
                    }
                    r = attach_dialout_channel(tunnel_io, stream_win, conn_win) => r,
                };
                match res {
                    Ok(ch) => {
                        *session_channel_slot.borrow_mut() = Some(ch.clone());
                        ch
                    }
                    Err(err) => {
                        warn!(device_uid = %desired_clone.device_uid, error = %format!("{err:#}"), "dial-out HTTP/2 attach on worker failed");
                        let _ = session_tunnel_cancel.send(true);
                        merger.abort();
                        return;
                    }
                }
            }
        };
        run_dialout_session(
            cfg,
            desired_clone,
            session_peer_identity,
            mask,
            channel,
            session_tunnel_cancel,
            pub_handle,
            gate,
            nats,
            ocsf,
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
            effective_max_bytes,
            cancel_tx,
            grant_tx,
            dialout: Some(DialOutTunnelHandle {
                tunnel_target_id,
                peer_identity,
                channel: channel_slot,
                tunnel_cancel,
            }),
            task,
        },
    );
}

async fn redeem_grant_into_lease(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    grant: &CredentialGrantRef,
    nats: &async_nats::Client,
) -> std::result::Result<CredentialLease, RedeemError> {
    if grant.grant_id.trim().is_empty() {
        return Err(RedeemError::Denied("empty credential grant_id".into()));
    }
    let req = RedeemCredentialRequest {
        component_id: &config.replica_id,
        grant_id: &grant.grant_id,
        device_uid: &desired.device_uid,
        endpoint: &desired.endpoint,
        pool_id: &config.pool_id,
    };
    let (cred, ttl) = redeem_credential(nats, &req, Duration::from_secs(5)).await?;
    Ok(CredentialLease::from_validated(
        grant.grant_id.clone(),
        cred,
        Instant::now(),
        ttl,
    ))
}

async fn wait_for_lease_expiry(lease_mask: &LeaseOwnershipMask, block_id: u16) {
    loop {
        let now = Instant::now();
        match lease_mask.deadline_at(block_id, now) {
            Some(dl) if dl.saturating_duration_since(now) > LEASE_EXPIRY_JITTER_GUARD => {
                tokio::time::sleep_until(dl.into()).await;
            }
            _ => return,
        }
    }
}

enum GrantAcquireResult {
    Ready(CredentialGrantRef, Box<CredentialLease>),
    Stopped,
    RetryAfterBackoff,
}

#[allow(clippy::too_many_arguments)]
async fn require_and_redeem_grant(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    lease_mask: &LeaseOwnershipMask,
    block_id: u16,
    nats: &async_nats::Client,
    ocsf: &Rc<RefCell<OcsfEmitter>>,
    grant_rx: &mut watch::Receiver<Option<CredentialGrantRef>>,
    cancel: &mut watch::Receiver<bool>,
) -> GrantAcquireResult {
    loop {
        if *cancel.borrow() || !lease_mask.holds(block_id) {
            return GrantAcquireResult::Stopped;
        }
        let current_grant = grant_rx.borrow_and_update().clone();
        let Some(grant) = current_grant.filter(|g| !g.grant_id.trim().is_empty()) else {
            warn!(device_uid = %desired.device_uid, "missing gNMI credential grant; refusing to subscribe");
            emit_lifecycle_ocsf(
                ocsf,
                nats,
                &config.pool_id,
                &config.replica_id,
                &desired.device_uid,
                Some(&desired.endpoint),
                2,
                4,
                2,
                "gNMI credential grant missing; refusing to subscribe",
                "missing_credential_grant",
                0,
            )
            .await;
            tokio::select! {
                biased;
                _ = cancel.wait_for(|&c| c) => return GrantAcquireResult::Stopped,
                () = wait_for_lease_expiry(lease_mask, block_id) => return GrantAcquireResult::Stopped,
                res = grant_rx.changed() => {
                    if res.is_err() {
                        return GrantAcquireResult::Stopped;
                    }
                    continue;
                }
            }
        };

        let redeem_res = tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => return GrantAcquireResult::Stopped,
            () = wait_for_lease_expiry(lease_mask, block_id) => return GrantAcquireResult::Stopped,
            res = redeem_grant_into_lease(config, desired, &grant, nats) => res,
        };

        match redeem_res {
            Ok(lease) => return GrantAcquireResult::Ready(grant, Box::new(lease)),
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %err, "credential grant redemption failed");
                emit_lifecycle_ocsf(
                    ocsf,
                    nats,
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
                )
                .await;
                return GrantAcquireResult::RetryAfterBackoff;
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_dialin_target_loop(
    config: DaemonConfig,
    desired: DesiredTarget,
    lease_mask: Arc<LeaseOwnershipMask>,
    publisher: Publisher,
    reconnect_gate: ReconnectGate,
    nats: async_nats::Client,
    ocsf: Rc<RefCell<OcsfEmitter>>,
    counters: Rc<RefCell<WorkerCounters>>,
    mut cancel: watch::Receiver<bool>,
    mut grant_rx: watch::Receiver<Option<CredentialGrantRef>>,
) {
    let block_id = desired.block_id();
    let Ok(_) = Route::new(
        &desired.partition_id,
        &config.replica_id,
        &desired.device_uid,
    ) else {
        warn!(device_uid = %desired.device_uid, "invalid gNMI route");
        return;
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
        if *cancel.borrow() || !lease_mask.holds(block_id) {
            return;
        }
        let (current_grant, mut cred_lease) = match require_and_redeem_grant(
            &config,
            &desired,
            &lease_mask,
            block_id,
            &nats,
            &ocsf,
            &mut grant_rx,
            &mut cancel,
        )
        .await
        {
            GrantAcquireResult::Ready(g, l) => (g, *l),
            GrantAcquireResult::Stopped => return,
            GrantAcquireResult::RetryAfterBackoff => {
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = grant_rx.changed() => {
                        backoff = Duration::from_millis(250);
                        continue;
                    }
                    _ = tokio::time::sleep(backoff) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };

        let lookup_res = tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => return,
            () = wait_for_lease_expiry(&lease_mask, block_id) => return,
            res = tokio::net::lookup_host(&desired.endpoint) => res,
        };
        let addr = match lookup_res {
            Ok(mut addrs) => match addrs.next() {
                Some(a) => a,
                None => {
                    warn!(device_uid = %desired.device_uid, endpoint = %desired.endpoint, "no address resolved");
                    tokio::select! {
                        biased;
                        _ = cancel.wait_for(|&c| c) => return,
                        () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                        _ = tokio::time::sleep(backoff) => {}
                    }
                    backoff = (backoff * 2).min(Duration::from_secs(30));
                    continue;
                }
            },
            Err(err) => {
                warn!(device_uid = %desired.device_uid, endpoint = %desired.endpoint, error = %err, "DNS lookup failed");
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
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
                    .cred
                    .tls_server_name
                    .as_deref()
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or_else(|| {
                desired
                    .endpoint
                    .rsplit_once(':')
                    .map_or(desired.endpoint.as_str(), |(h, _)| h)
            });
        let ca_bytes = cred_lease
            .cred
            .ca_pem
            .as_deref()
            .map(str::as_bytes)
            .or_else(|| desired.effective_ca_pem().map(str::as_bytes));
        let roots = match load_root_store(ca_bytes, config.nats_ca_file.as_deref()) {
            Ok(r) => r,
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %err, "missing trust roots");
                return;
            }
        };
        let client_id = cred_lease.cred.client_identity_pem();
        let auth = cred_lease.cred.grpc_auth();
        let route = Route::new(
            &desired.partition_id,
            &config.replica_id,
            &desired.device_uid,
        )
        .expect("already validated");

        let open_res = tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => return,
            () = wait_for_lease_expiry(&lease_mask, block_id) => return,
            res = Subscription::open_with_profile(
                addr,
                server_name,
                roots,
                client_id,
                auth.as_ref(),
                route,
                compiled.clone(),
                desired.connect_timeout(),
                desired.setup_timeout(),
            ) => res,
        };

        let mut sub = match open_res {
            Ok(s) => s,
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "gNMI connect/subscribe failed");
                counters.borrow_mut().reconnects += 1;
                emit_lifecycle_ocsf(
                    &ocsf,
                    &nats,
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
                )
                .await;
                let jitter = Duration::from_millis((attempt.wrapping_mul(37)) % 250);
                attempt += 1;
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = tokio::time::sleep(backoff + jitter) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };
        sub.set_lease_guard(Arc::clone(&lease_mask), block_id);
        sub.set_reconnect_gate(reconnect_gate.clone());
        let _active_guard = ActiveSessionGuard::acquire(&counters);
        let session_started = Instant::now();

        let outcome = drive_subscription_with_credentials(
            &config,
            &desired,
            &lease_mask,
            block_id,
            sub,
            &publisher,
            &nats,
            &ocsf,
            &counters,
            &mut cred_lease,
            current_grant,
            &mut grant_rx,
            &mut cancel,
        )
        .await;
        drop(_active_guard);
        drop(cred_lease);

        match outcome {
            SessionLoopOutcome::Cancelled | SessionLoopOutcome::LeaseExpired => return,
            SessionLoopOutcome::CredentialRevokedOrExpired => {
                emit_lifecycle_ocsf(
                    &ocsf,
                    &nats,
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
                )
                .await;
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = grant_rx.changed() => {}
                    _ = tokio::time::sleep(Duration::from_secs(2)) => {}
                }
            }
            SessionLoopOutcome::ReconnectRequested => {
                counters.borrow_mut().reconnects += 1;
                if session_started.elapsed() >= Duration::from_secs(30) {
                    backoff = Duration::from_millis(250);
                }
                let jitter = Duration::from_millis((attempt.wrapping_mul(37)) % 250);
                attempt += 1;
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => return,
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = tokio::time::sleep(backoff + jitter) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
            }
        }
    }
}

struct TunnelCloseGuard {
    tx: watch::Sender<bool>,
    armed: bool,
}

impl TunnelCloseGuard {
    fn new(tx: watch::Sender<bool>) -> Self {
        Self { tx, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for TunnelCloseGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = self.tx.send(true);
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_dialout_session(
    config: DaemonConfig,
    desired: DesiredTarget,
    authenticated_peer_identity: String,
    lease_mask: Arc<LeaseOwnershipMask>,
    channel: tonic::transport::Channel,
    tunnel_cancel: watch::Sender<bool>,
    publisher: Publisher,
    reconnect_gate: ReconnectGate,
    nats: async_nats::Client,
    ocsf: Rc<RefCell<OcsfEmitter>>,
    counters: Rc<RefCell<WorkerCounters>>,
    mut cancel: watch::Receiver<bool>,
    mut grant_rx: watch::Receiver<Option<CredentialGrantRef>>,
) {
    let tunnel_cancel_check = tunnel_cancel.clone();
    let mut close_guard = TunnelCloseGuard::new(tunnel_cancel);
    if desired.dialout_peer_identity() != authenticated_peer_identity
        || *tunnel_cancel_check.borrow()
    {
        return;
    }
    let block_id = desired.block_id();
    if Route::new(
        &desired.partition_id,
        &config.replica_id,
        &desired.device_uid,
    )
    .is_err()
    {
        return;
    }
    let Ok(compiled) = desired.compile_profile(config.batch) else {
        return;
    };

    let mut backoff = Duration::from_millis(250);
    let mut attempt = 0u64;

    loop {
        if *tunnel_cancel_check.borrow() {
            return;
        }
        if *cancel.borrow() {
            if !*tunnel_cancel_check.borrow() {
                close_guard.disarm();
            }
            return;
        }
        if !lease_mask.holds(block_id) {
            return;
        }
        let (current_grant, mut cred_lease) = match require_and_redeem_grant(
            &config,
            &desired,
            &lease_mask,
            block_id,
            &nats,
            &ocsf,
            &mut grant_rx,
            &mut cancel,
        )
        .await
        {
            GrantAcquireResult::Ready(g, l) => (g, *l),
            GrantAcquireResult::Stopped => {
                if *cancel.borrow() && !*tunnel_cancel_check.borrow() {
                    close_guard.disarm();
                }
                return;
            }
            GrantAcquireResult::RetryAfterBackoff => {
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => {
                        if !*tunnel_cancel_check.borrow() {
                            close_guard.disarm();
                        }
                        return;
                    }
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = grant_rx.changed() => {
                        backoff = Duration::from_millis(250);
                        continue;
                    }
                    _ = tokio::time::sleep(backoff) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
                continue;
            }
        };

        if desired.dialout_peer_identity() != authenticated_peer_identity
            || *tunnel_cancel_check.borrow()
        {
            return;
        }
        let auth = cred_lease.cred.grpc_auth();
        let route = Route::new(
            &desired.partition_id,
            &config.replica_id,
            &desired.device_uid,
        )
        .expect("already validated");
        let open_res = tokio::select! {
            biased;
            _ = cancel.wait_for(|&c| c) => {
                if !*tunnel_cancel_check.borrow() {
                    close_guard.disarm();
                }
                return;
            }
            () = wait_for_lease_expiry(&lease_mask, block_id) => return,
            res = Subscription::open_on_channel(
                channel.clone(),
                auth.as_ref(),
                route,
                compiled.clone(),
                desired.setup_timeout(),
            ) => res,
        };

        let mut sub = match open_res {
            Ok(s) => s,
            Err(err) => {
                warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "dial-out reverse Subscribe failed; closing tunnel for replacement registration");
                counters.borrow_mut().reconnects += 1;
                emit_lifecycle_ocsf(
                    &ocsf,
                    &nats,
                    &config.pool_id,
                    &config.replica_id,
                    &desired.device_uid,
                    Some(&desired.endpoint),
                    2,
                    3,
                    2,
                    "gNMI dial-out reverse Subscribe failed",
                    "dialout_subscribe_failed",
                    0,
                )
                .await;
                return;
            }
        };
        sub.set_lease_guard(Arc::clone(&lease_mask), block_id);
        sub.set_reconnect_gate(reconnect_gate.clone());
        let _active_guard = ActiveSessionGuard::acquire(&counters);
        let session_started = Instant::now();

        let outcome = drive_subscription_with_credentials(
            &config,
            &desired,
            &lease_mask,
            block_id,
            sub,
            &publisher,
            &nats,
            &ocsf,
            &counters,
            &mut cred_lease,
            current_grant,
            &mut grant_rx,
            &mut cancel,
        )
        .await;
        drop(_active_guard);
        drop(cred_lease);

        match outcome {
            SessionLoopOutcome::ReconnectRequested => {
                counters.borrow_mut().reconnects += 1;
                if session_started.elapsed() >= Duration::from_secs(30) {
                    backoff = Duration::from_millis(250);
                }
                let jitter = Duration::from_millis((attempt.wrapping_mul(37)) % 250);
                attempt += 1;
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => {
                        if !*tunnel_cancel_check.borrow() {
                            close_guard.disarm();
                        }
                        return;
                    }
                    () = wait_for_lease_expiry(&lease_mask, block_id) => return,
                    _ = grant_rx.changed() => {
                        backoff = Duration::from_millis(250);
                    }
                    _ = tokio::time::sleep(backoff + jitter) => {
                        backoff = (backoff * 2).min(Duration::from_secs(30));
                    }
                }
            }
            SessionLoopOutcome::CredentialRevokedOrExpired => {
                emit_lifecycle_ocsf(
                    &ocsf,
                    &nats,
                    &config.pool_id,
                    &config.replica_id,
                    &desired.device_uid,
                    Some(&desired.endpoint),
                    2,
                    4,
                    2,
                    "gNMI dial-out credential expired or revoked; closing tunnel",
                    "credential_expired_or_revoked",
                    0,
                )
                .await;
                return;
            }
            SessionLoopOutcome::Cancelled => {
                if !*tunnel_cancel_check.borrow() {
                    close_guard.disarm();
                }
                return;
            }
            SessionLoopOutcome::LeaseExpired => return,
        }
    }
}

enum SessionLoopOutcome {
    Cancelled,
    LeaseExpired,
    CredentialRevokedOrExpired,
    ReconnectRequested,
}

#[allow(clippy::large_enum_variant)]
enum InnerStepAction {
    Close(SessionLoopOutcome),
    Stepped(Result<Event>),
}

fn sync_counters_and_drop_delta(
    sub: &Subscription,
    counters: &Rc<RefCell<WorkerCounters>>,
    prev_dropped: &mut u64,
    prev_gaps: &mut u64,
) -> usize {
    let st = sub.stats();
    let dropped_delta = st.dropped_points.saturating_sub(*prev_dropped);
    let gaps_delta = st.gap_events.saturating_sub(*prev_gaps);
    {
        let mut c = counters.borrow_mut();
        c.dropped_points = c.dropped_points.saturating_add(dropped_delta);
        c.gap_events = c.gap_events.saturating_add(gaps_delta);
        if st.last_puback_latency_ns > 0 {
            c.last_puback_latency_ns = st.last_puback_latency_ns;
        }
    }
    *prev_dropped = st.dropped_points;
    *prev_gaps = st.gap_events;
    usize::try_from(dropped_delta).unwrap_or(usize::MAX)
}

#[allow(clippy::too_many_arguments)]
async fn drive_subscription_with_credentials(
    config: &DaemonConfig,
    desired: &DesiredTarget,
    lease_mask: &LeaseOwnershipMask,
    block_id: u16,
    mut sub: Subscription,
    publisher: &Publisher,
    nats: &async_nats::Client,
    ocsf: &Rc<RefCell<OcsfEmitter>>,
    counters: &Rc<RefCell<WorkerCounters>>,
    cred_lease: &mut CredentialLease,
    mut active_grant: CredentialGrantRef,
    grant_rx: &mut watch::Receiver<Option<CredentialGrantRef>>,
    cancel: &mut watch::Receiver<bool>,
) -> SessionLoopOutcome {
    let mut prev_dropped = 0u64;
    let mut prev_gaps = 0u64;
    let mut next_cred_check = cred_lease.renew_at.min(cred_lease.expires_at);

    // Hoist timers and any in-flight credential redemption outside the per-batch loop
    // so step_fut keeps driving Publisher::io_owner uninterrupted during renewal/rotation.
    type RedeemFuture<'a> = std::pin::Pin<
        Box<
            dyn std::future::Future<Output = std::result::Result<CredentialLease, RedeemError>>
                + 'a,
        >,
    >;
    struct InFlightRedeem<'a> {
        grant: CredentialGrantRef,
        is_rotation: bool,
        old_fp: [u8; 32],
        fut: RedeemFuture<'a>,
    }

    let cred_sleep = tokio::time::sleep_until(next_cred_check.into());
    tokio::pin!(cred_sleep);
    let mut cred_armed_at: Option<Instant> = Some(next_cred_check);
    let lease_sleep = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(lease_sleep);
    let mut lease_armed_at: Option<Instant> = None;
    let mut in_flight_redeem: Option<InFlightRedeem<'_>> = None;

    loop {
        let now = Instant::now();
        let Some(lease_dl) = lease_mask.deadline_at(block_id, now) else {
            sub.close(publisher);
            let unconfirmed =
                sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);
            if unconfirmed > 0 {
                emit_lifecycle_ocsf(
                    ocsf,
                    nats,
                    &config.pool_id,
                    &config.replica_id,
                    &desired.device_uid,
                    Some(&desired.endpoint),
                    2,
                    3,
                    2,
                    "gNMI lease expired with unconfirmed batches",
                    "lease_expired_unconfirmed",
                    unconfirmed,
                )
                .await;
            }
            return SessionLoopOutcome::LeaseExpired;
        };
        if cred_lease.is_expired(now) {
            sub.close(publisher);
            let _ = sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);
            return SessionLoopOutcome::CredentialRevokedOrExpired;
        }
        sync_sleep(lease_sleep.as_mut(), &mut lease_armed_at, Some(lease_dl));
        sync_sleep(
            cred_sleep.as_mut(),
            &mut cred_armed_at,
            Some(if in_flight_redeem.is_some() {
                cred_lease.expires_at
            } else {
                next_cred_check
            }),
        );

        let action = {
            let step_fut = sub.step_managed(publisher, &config.metrics_stream);
            tokio::pin!(step_fut);

            loop {
                tokio::select! {
                    biased;
                    _ = cancel.wait_for(|&c| c) => {
                        break InnerStepAction::Close(SessionLoopOutcome::Cancelled);
                    }
                    _ = lease_sleep.as_mut(), if lease_armed_at.is_some() => {
                        lease_armed_at = None;
                        let check_now = Instant::now();
                        match lease_mask.deadline_at(block_id, check_now) {
                            None => break InnerStepAction::Close(SessionLoopOutcome::LeaseExpired),
                            Some(dl)
                                if dl.saturating_duration_since(check_now)
                                    <= LEASE_EXPIRY_JITTER_GUARD =>
                            {
                                break InnerStepAction::Close(SessionLoopOutcome::LeaseExpired);
                            }
                            Some(dl) => {
                                sync_sleep(lease_sleep.as_mut(), &mut lease_armed_at, Some(dl));
                            }
                        }
                    }
                    res = grant_rx.changed() => {
                        if res.is_err() {
                            break InnerStepAction::Close(SessionLoopOutcome::Cancelled);
                        }
                        let next_grant = grant_rx.borrow_and_update().clone();
                        match next_grant {
                            Some(new_grant) if new_grant == active_grant => {
                                if in_flight_redeem.as_ref().is_some_and(|r| r.is_rotation) {
                                    in_flight_redeem = None;
                                    next_cred_check = cred_lease.renew_at.min(cred_lease.expires_at);
                                    sync_sleep(
                                        cred_sleep.as_mut(),
                                        &mut cred_armed_at,
                                        Some(next_cred_check),
                                    );
                                }
                            }
                            Some(new_grant) => {
                                let old_fp = cred_lease.fingerprint;
                                let grant_for_fut = new_grant.clone();
                                in_flight_redeem = Some(InFlightRedeem {
                                    grant: new_grant,
                                    is_rotation: true,
                                    old_fp,
                                    fut: Box::pin(async move {
                                        redeem_grant_into_lease(
                                            config,
                                            desired,
                                            &grant_for_fut,
                                            nats,
                                        )
                                        .await
                                    }),
                                });
                                sync_sleep(
                                    cred_sleep.as_mut(),
                                    &mut cred_armed_at,
                                    Some(cred_lease.expires_at),
                                );
                            }
                            None => {
                                break InnerStepAction::Close(
                                    SessionLoopOutcome::CredentialRevokedOrExpired,
                                );
                            }
                        }
                    }
                    redeem_res = async {
                        in_flight_redeem
                            .as_mut()
                            .expect("guarded by is_some")
                            .fut
                            .as_mut()
                            .await
                    }, if in_flight_redeem.is_some() => {
                        let finished = in_flight_redeem.take().expect("checked present");
                        match redeem_res {
                            Ok(new_lease) => {
                                let changed = finished.old_fp != new_lease.fingerprint;
                                if finished.is_rotation {
                                    active_grant = finished.grant;
                                }
                                *cred_lease = new_lease;
                                next_cred_check = cred_lease.renew_at.min(cred_lease.expires_at);
                                sync_sleep(
                                    cred_sleep.as_mut(),
                                    &mut cred_armed_at,
                                    Some(next_cred_check),
                                );
                                if changed {
                                    info!(device_uid = %desired.device_uid, "gNMI credential rotated; replacing session");
                                    break InnerStepAction::Close(
                                        SessionLoopOutcome::ReconnectRequested,
                                    );
                                }
                            }
                            Err(RedeemError::Denied(reason)) => {
                                warn!(device_uid = %desired.device_uid, reason = %reason, "credential redemption denied; tearing down session immediately");
                                break InnerStepAction::Close(
                                    SessionLoopOutcome::CredentialRevokedOrExpired,
                                );
                            }
                            Err(RedeemError::Transport(err)) => {
                                warn!(device_uid = %desired.device_uid, error = %err, "credential redemption transport error");
                                if finished.is_rotation {
                                    active_grant = finished.grant;
                                }
                                let retry_now = Instant::now();
                                if cred_lease.is_expired(retry_now) {
                                    break InnerStepAction::Close(
                                        SessionLoopOutcome::CredentialRevokedOrExpired,
                                    );
                                }
                                next_cred_check = (retry_now + CREDENTIAL_RETRY_INTERVAL)
                                    .min(cred_lease.expires_at);
                                sync_sleep(
                                    cred_sleep.as_mut(),
                                    &mut cred_armed_at,
                                    Some(next_cred_check),
                                );
                            }
                        }
                    }
                    _ = cred_sleep.as_mut(), if cred_armed_at.is_some() => {
                        cred_armed_at = None;
                        let now = Instant::now();
                        if cred_lease.is_expired(now) {
                            break InnerStepAction::Close(
                                SessionLoopOutcome::CredentialRevokedOrExpired,
                            );
                        }
                        if in_flight_redeem.is_none()
                            && (cred_lease.needs_renewal(now)
                                || cred_lease.grant_id != active_grant.grant_id)
                        {
                            let old_fp = cred_lease.fingerprint;
                            let grant_for_fut = active_grant.clone();
                            in_flight_redeem = Some(InFlightRedeem {
                                grant: active_grant.clone(),
                                is_rotation: false,
                                old_fp,
                                fut: Box::pin(async move {
                                    redeem_grant_into_lease(config, desired, &grant_for_fut, nats)
                                        .await
                                }),
                            });
                            sync_sleep(
                                cred_sleep.as_mut(),
                                &mut cred_armed_at,
                                Some(cred_lease.expires_at),
                            );
                        } else {
                            let target_dl = if in_flight_redeem.is_some() {
                                cred_lease.expires_at
                            } else {
                                cred_lease
                                    .renew_at
                                    .min(cred_lease.expires_at)
                                    .max(now + LEASE_EXPIRY_JITTER_GUARD)
                            };
                            next_cred_check = target_dl;
                            sync_sleep(
                                cred_sleep.as_mut(),
                                &mut cred_armed_at,
                                Some(next_cred_check),
                            );
                        }
                    }
                    step_res = &mut step_fut => {
                        break InnerStepAction::Stepped(step_res);
                    }
                }
            }
        };

        match action {
            InnerStepAction::Close(outcome) => {
                sub.close(publisher);
                let unconfirmed =
                    sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);
                if unconfirmed > 0 {
                    emit_lifecycle_ocsf(
                        ocsf,
                        nats,
                        &config.pool_id,
                        &config.replica_id,
                        &desired.device_uid,
                        Some(&desired.endpoint),
                        2,
                        3,
                        2,
                        "gNMI session closed with unconfirmed batches",
                        "unconfirmed_batches_on_close",
                        unconfirmed,
                    )
                    .await;
                }
                return outcome;
            }
            InnerStepAction::Stepped(step_res) => {
                let newly_dropped =
                    sync_counters_and_drop_delta(&sub, counters, &mut prev_dropped, &mut prev_gaps);

                match step_res {
                    Ok(Event::Synchronized) => {
                        emit_lifecycle_ocsf(
                            ocsf,
                            nats,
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
                        )
                        .await;
                    }
                    Ok(Event::Stored { .. }) => {}
                    Ok(Event::Gap {
                        dropped_points,
                        reason,
                    }) => {
                        emit_lifecycle_ocsf(
                            ocsf,
                            nats,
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
                        )
                        .await;
                    }
                    Ok(Event::NotificationEvent {
                        kind,
                        timestamp_ns,
                        value,
                        attrs,
                        attr_len,
                    }) => {
                        emit_notification_ocsf(
                            ocsf,
                            nats,
                            &config.pool_id,
                            &config.replica_id,
                            &desired.device_uid,
                            Some(&desired.endpoint),
                            kind,
                            timestamp_ns,
                            value.as_str(),
                            &attrs,
                            usize::from(attr_len),
                        )
                        .await;
                    }
                    Err(err) => {
                        sub.close(publisher);
                        let extra_dropped = sync_counters_and_drop_delta(
                            &sub,
                            counters,
                            &mut prev_dropped,
                            &mut prev_gaps,
                        );
                        let total_unconfirmed = newly_dropped.saturating_add(extra_dropped);
                        if total_unconfirmed == 0 {
                            counters.borrow_mut().gap_events += 1;
                        }
                        if !lease_mask.holds(block_id) {
                            warn!(device_uid = %desired.device_uid, error = %format!("{err:#}"), "gNMI session stopped on block lease expiry");
                            return SessionLoopOutcome::LeaseExpired;
                        }
                        warn!(device_uid = %desired.device_uid, unconfirmed_points = total_unconfirmed, error = %format!("{err:#}"), "gNMI session error; marking gap and reconnecting");
                        emit_lifecycle_ocsf(
                            ocsf,
                            nats,
                            &config.pool_id,
                            &config.replica_id,
                            &desired.device_uid,
                            Some(&desired.endpoint),
                            2,
                            3,
                            2,
                            "gNMI stream disconnected",
                            "stream_error",
                            total_unconfirmed,
                        )
                        .await;
                        return SessionLoopOutcome::ReconnectRequested;
                    }
                }
            }
        }
    }
}

async fn flush_self_telemetry_batch(
    route: &Route,
    builder: &mut BatchBuilder,
    publisher: &Publisher,
    stream: &str,
    now_ns: u64,
    id_gen: &mut IngressIdGenerator,
    out_buf: &mut BytesMut,
) {
    if builder.is_empty() {
        return;
    }
    let mut id_buf = [0u8; 32];
    let msg_id = id_gen.next_into(&mut id_buf);
    if out_buf.capacity() < builder.max_bytes() {
        out_buf.reserve(builder.max_bytes() - out_buf.capacity());
    }
    match builder.finish(route, msg_id, now_ns, out_buf) {
        Ok(_) => {
            if let Err(err) = publisher
                .publish_slice(
                    route.subject_bytes(),
                    stream.as_bytes(),
                    None,
                    msg_id.as_bytes(),
                    out_buf,
                )
                .await
            {
                warn!(error = %err, "failed to publish collector self-telemetry batch");
            }
            out_buf.clear();
        }
        Err(err) => {
            warn!(
                error = err,
                "failed to encode collector self-telemetry batch"
            );
            builder.clear();
            out_buf.clear();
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
        match builder.push_mapped(&sample, now_ns) {
            Ok(()) => {}
            Err(BatchPushError::Full) => {
                flush_self_telemetry_batch(
                    route, builder, publisher, stream, now_ns, id_gen, out_buf,
                )
                .await;
                if let Err(err) = builder.push_mapped(&sample, now_ns) {
                    warn!(metric = metric.def().name, error = ?err, "failed to push collector self-telemetry sample after flush");
                }
            }
            Err(err) => {
                warn!(metric = metric.def().name, error = ?err, "failed to push collector self-telemetry sample");
            }
        }
    }

    flush_self_telemetry_batch(route, builder, publisher, stream, now_ns, id_gen, out_buf).await;
}

fn load_system_ca_pem() -> Result<Vec<u8>> {
    SYSTEM_CA_PATHS
        .into_iter()
        .find_map(|p| std::fs::read(p).ok().filter(|b| !b.is_empty()))
        .ok_or_else(|| anyhow::anyhow!("no readable system CA bundle found"))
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
        load_system_ca_pem().ok()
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
    nats_cfg: &ValidatedNatsEndpoint,
    role: &str,
    stop: &mut watch::Receiver<bool>,
) -> Option<async_nats::Client> {
    tokio::select! {
        biased;
        _ = stop.wait_for(|&s| s) => None,
        client = async {
            let mut backoff = Duration::from_millis(250);
            loop {
                match connect_nats_validated(&config.replica_id, nats_cfg, role).await {
                    Ok(c) => break c,
                    Err(err) => warn!(role, error = %format!("{err:#}"), "NATS connect failed; retrying"),
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(10));
            }
        } => Some(client),
    }
}

pub async fn connect_nats(config: &DaemonConfig, role: &str) -> Result<async_nats::Client> {
    let nats_cfg = ValidatedNatsEndpoint::parse(config)?;
    connect_nats_validated(&config.replica_id, &nats_cfg, role).await
}

async fn connect_nats_validated(
    replica_id: &str,
    nats_cfg: &ValidatedNatsEndpoint,
    role: &str,
) -> Result<async_nats::Client> {
    let mut opts = async_nats::ConnectOptions::new().name(format!("gnmi-{replica_id}-{role}"));
    if nats_cfg.use_tls {
        opts = opts.require_tls(true);
        if let Some(ca) = &nats_cfg.ca_file {
            opts = opts.add_root_certificates(ca.into());
        }
        if let (Some(cert), Some(key)) = (&nats_cfg.cert_file, &nats_cfg.key_file) {
            opts = opts.add_client_certificate(cert.into(), key.into());
        }
        if nats_cfg.tls_first {
            opts = opts.tls_first();
        }
    }
    if let Some(prefix) = &nats_cfg.inbox_prefix {
        opts = opts.custom_inbox_prefix(prefix);
    }
    if let Some(creds) = &nats_cfg.creds_file {
        opts = opts
            .credentials_file(creds)
            .await
            .with_context(|| format!("load NATS creds '{creds}'"))?;
    }
    opts.connect(&nats_cfg.sanitized_url)
        .await
        .with_context(|| format!("connect NATS at {}", nats_cfg.sanitized_url))
}

async fn connect_push_publisher(
    nats_cfg: &ValidatedNatsEndpoint,
    stop: &mut watch::Receiver<bool>,
) -> Option<Publisher> {
    tokio::select! {
        biased;
        _ = stop.wait_for(|&s| s) => None,
        pub_res = async {
            let mut backoff = Duration::from_millis(250);
            loop {
                match try_connect_publisher(nats_cfg).await {
                    Ok(p) => break p,
                    Err(err) => warn!(error = %format!("{err:#}"), "jetstream-push Publisher connect failed; retrying"),
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(10));
            }
        } => Some(pub_res),
    }
}

async fn try_connect_publisher(nats_cfg: &ValidatedNatsEndpoint) -> Result<Publisher> {
    let addr = tokio::net::lookup_host(&nats_cfg.host_port)
        .await
        .with_context(|| format!("resolve NATS host '{}'", nats_cfg.host_port))?
        .next()
        .with_context(|| format!("no IP resolved for '{}'", nats_cfg.host_port))?;

    let mut cfg = PublisherConfig::plain(addr);
    cfg.server_name = nats_cfg.server_host.clone();
    if nats_cfg.use_tls {
        let ca_pem = nats_cfg
            .ca_pem
            .clone()
            .ok_or_else(|| anyhow::anyhow!("missing NATS TLS trust roots"))?;
        cfg.tls = Some(PushTlsConfig {
            ca_pem,
            client_cert_pem: nats_cfg.client_cert_pem.clone(),
            client_key_pem: nats_cfg.client_key_pem.clone(),
            tls_first: nats_cfg.tls_first,
            client_config: None,
        });
    }
    cfg.auth = nats_cfg.push_auth.clone();
    cfg.inbox_prefix = nats_cfg.inbox_prefix.clone();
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nats_endpoint_validation_rejects_userinfo_mismatched_mtls_and_enforces_tls() {
        let bad_userinfo = DaemonConfig {
            nats_url: "tls://user:supersecret@127.0.0.1:4222".into(),
            ..DaemonConfig::default()
        };
        let err = ValidatedNatsEndpoint::parse(&bad_userinfo)
            .err()
            .expect("userinfo URL must fail");
        let msg = format!("{err:#}");
        assert!(!msg.contains("supersecret"));

        let bad_mtls = DaemonConfig {
            nats_url: "nats://127.0.0.1:4222".into(),
            nats_cert_file: Some("/nonexistent/cert.pem".into()),
            nats_key_file: None,
            ..DaemonConfig::default()
        };
        assert!(ValidatedNatsEndpoint::parse(&bad_mtls).is_err());

        let bad_scheme = DaemonConfig {
            nats_url: "http://127.0.0.1:4222".into(),
            ..DaemonConfig::default()
        };
        assert!(ValidatedNatsEndpoint::parse(&bad_scheme).is_err());

        let plain = DaemonConfig {
            nats_url: "nats://127.0.0.1:4222".into(),
            ..DaemonConfig::default()
        };
        let parsed = ValidatedNatsEndpoint::parse(&plain).unwrap();
        assert!(!parsed.use_tls);
        assert_eq!(parsed.sanitized_url, "nats://127.0.0.1:4222");
    }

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
