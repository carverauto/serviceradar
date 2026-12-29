// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! `gnmidialout` (`openconfig/grpctunnel` + mTLS) listener.
//!
//! Switches connect outbound over verified mTLS, register via `Tunnel/Register`,
//! and open multiplexed `Tunnel/Tunnel` byte streams. Before opening a reverse
//! `Subscribe`, the listener verifies `block_for_key(device_uid)` is locally
//! owned by this replica in `gnmi_block_leases`.

use std::{
    collections::HashMap,
    net::SocketAddr,
    pin::Pin,
    sync::{
        Arc, RwLock,
        atomic::{AtomicI32, Ordering},
    },
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use futures::Stream;
use hyper_util::rt::TokioIo;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, DuplexStream},
    net::TcpListener,
    sync::{Mutex, mpsc},
};
use tokio_stream::wrappers::{ReceiverStream, TcpListenerStream};
use tonic::{
    Request, Response, Status, Streaming,
    transport::{Certificate, Channel, Endpoint, Identity, Server, ServerTlsConfig},
};
use tower::service_fn;
use tracing::info;

use crate::{
    desired::{DesiredTarget, TargetConnectMode},
    grpctunnel::{
        self, Data, RegisterOp, Session, Target,
        register_op::Registration,
        target::TargetOp,
        tunnel_server::{Tunnel, TunnelServer},
    },
    leases::{LeaseOwnershipMask, block_for_device},
    projection::valid_attr_value,
};

const TUNNEL_DUPLEX_BYTES: usize = 256 * 1024;
const TUNNEL_READ_CHUNK: usize = 16 * 1024;

#[derive(Debug)]
pub struct DialOutArrival {
    pub device_uid: String,
    pub tunnel_target_id: String,
    pub desired: DesiredTarget,
    pub target_type: String,
    pub channel: Channel,
    pub cancel_tx: tokio::sync::watch::Sender<bool>,
}

/// Thread-safe desired-state lookup table mapping `tunnel_target_id` -> `DesiredTarget`.
#[derive(Default)]
pub struct DialOutTargetIndex {
    by_tunnel_id: RwLock<HashMap<String, DesiredTarget>>,
    by_key: RwLock<HashMap<String, String>>,
}

impl DialOutTargetIndex {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn upsert(&self, key: &str, target: &DesiredTarget) {
        let mut by_key = self
            .by_key
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut by_tunnel = self
            .by_tunnel_id
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(old_id) = by_key.remove(key) {
            by_tunnel.remove(&old_id);
        }
        if target.connection_mode == TargetConnectMode::DialOutGrpctunnel && target.enabled {
            let tunnel_id = target.dialout_lookup_key().to_owned();
            by_tunnel.insert(tunnel_id.clone(), target.clone());
            by_key.insert(key.to_owned(), tunnel_id);
        }
    }

    pub fn remove_by_key(&self, key: &str) {
        let mut by_key = self
            .by_key
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut by_tunnel = self
            .by_tunnel_id
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(old_id) = by_key.remove(key) {
            by_tunnel.remove(&old_id);
        }
    }

    pub fn resolve(&self, tunnel_target_id: &str) -> Option<DesiredTarget> {
        let by_tunnel = self
            .by_tunnel_id
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        by_tunnel.get(tunnel_target_id).cloned()
    }
}

#[derive(Clone)]
pub struct DialOutTlsConfig {
    pub client_ca_pem: Vec<u8>,
    pub server_cert_pem: Vec<u8>,
    pub server_key_pem: Vec<u8>,
}

impl DialOutTlsConfig {
    pub fn from_files(ca_path: &str, cert_path: &str, key_path: &str) -> Result<Self> {
        let client_ca_pem =
            std::fs::read(ca_path).with_context(|| format!("read dialout CA {ca_path}"))?;
        let server_cert_pem =
            std::fs::read(cert_path).with_context(|| format!("read dialout cert {cert_path}"))?;
        let server_key_pem =
            std::fs::read(key_path).with_context(|| format!("read dialout key {key_path}"))?;
        ensure!(!client_ca_pem.is_empty(), "empty dialout CA");
        ensure!(!server_cert_pem.is_empty(), "empty dialout server cert");
        ensure!(!server_key_pem.is_empty(), "empty dialout server key");
        Ok(Self {
            client_ca_pem,
            server_cert_pem,
            server_key_pem,
        })
    }
}

struct PendingSession {
    tunnel_target_id: String,
    desired: DesiredTarget,
    target_type: String,
    cancel_tx: tokio::sync::watch::Sender<bool>,
}

struct TunnelState {
    lease_mask: Arc<LeaseOwnershipMask>,
    target_index: Arc<DialOutTargetIndex>,
    worker_txs: Vec<mpsc::Sender<DialOutArrival>>,
    next_tag: AtomicI32,
    pending_sessions: Mutex<HashMap<i32, PendingSession>>,
}

#[derive(Clone)]
pub struct GnmiDialOutService {
    state: Arc<TunnelState>,
}

impl GnmiDialOutService {
    pub fn new(
        lease_mask: Arc<LeaseOwnershipMask>,
        target_index: Arc<DialOutTargetIndex>,
        worker_txs: Vec<mpsc::Sender<DialOutArrival>>,
    ) -> Self {
        Self {
            state: Arc::new(TunnelState {
                lease_mask,
                target_index,
                worker_txs,
                next_tag: AtomicI32::new(1),
                pending_sessions: Mutex::new(HashMap::new()),
            }),
        }
    }

    pub async fn pending_session_count(&self) -> usize {
        self.state.pending_sessions.lock().await.len()
    }

    fn worker_for(&self, device_uid: &str) -> Option<&mpsc::Sender<DialOutArrival>> {
        if self.state.worker_txs.is_empty() {
            return None;
        }
        let block = usize::from(block_for_device(device_uid));
        Some(&self.state.worker_txs[block % self.state.worker_txs.len()])
    }
}

#[tonic::async_trait]
impl Tunnel for GnmiDialOutService {
    type RegisterStream = Pin<Box<dyn Stream<Item = Result<RegisterOp, Status>> + Send>>;

    async fn register(
        &self,
        request: Request<Streaming<RegisterOp>>,
    ) -> Result<Response<Self::RegisterStream>, Status> {
        let mut inbound = request.into_inner();
        let (tx, rx) = mpsc::channel::<Result<RegisterOp, Status>>(64);
        let service = self.clone();

        tokio::spawn(async move {
            let mut active_targets: HashMap<String, Vec<(i32, tokio::sync::watch::Sender<bool>)>> =
                HashMap::new();
            while let Ok(Some(op)) = inbound.message().await {
                match op.registration {
                    Some(Registration::Target(target)) => {
                        let op_kind = TargetOp::try_from(target.op).unwrap_or(TargetOp::Unknown);
                        match op_kind {
                            TargetOp::Add => {
                                let tunnel_target_id = target.target.clone();
                                let target_type = target.target_type.clone();
                                if !valid_attr_value(&tunnel_target_id) {
                                    let _ = tx
                                        .send(Ok(RegisterOp {
                                            registration: Some(Registration::Target(Target {
                                                op: TargetOp::Add as i32,
                                                accept: false,
                                                target: tunnel_target_id,
                                                target_type,
                                                error: "invalid tunnel_target_id".into(),
                                            })),
                                        }))
                                        .await;
                                    continue;
                                }
                                let Some(desired) =
                                    service.state.target_index.resolve(&tunnel_target_id)
                                else {
                                    let _ = tx
                                        .send(Ok(RegisterOp {
                                            registration: Some(Registration::Target(Target {
                                                op: TargetOp::Add as i32,
                                                accept: false,
                                                target: tunnel_target_id,
                                                target_type,
                                                error: "unknown or disabled dial-out target".into(),
                                            })),
                                        }))
                                        .await;
                                    continue;
                                };
                                let device_uid = desired.device_uid.clone();
                                if !service.state.lease_mask.holds_device(&device_uid) {
                                    let _ = tx
                                        .send(Ok(RegisterOp {
                                            registration: Some(Registration::Target(Target {
                                                op: TargetOp::Add as i32,
                                                accept: false,
                                                target: tunnel_target_id,
                                                target_type,
                                                error: "block lease not held locally".into(),
                                            })),
                                        }))
                                        .await;
                                    continue;
                                }

                                let _ = tx
                                    .send(Ok(RegisterOp {
                                        registration: Some(Registration::Target(Target {
                                            op: TargetOp::Add as i32,
                                            accept: true,
                                            target: tunnel_target_id.clone(),
                                            target_type: target_type.clone(),
                                            error: String::new(),
                                        })),
                                    }))
                                    .await;

                                let tag = service.state.next_tag.fetch_add(2, Ordering::Relaxed);
                                let (cancel_tx, _) = tokio::sync::watch::channel(false);
                                active_targets
                                    .entry(tunnel_target_id.clone())
                                    .or_default()
                                    .push((tag, cancel_tx.clone()));
                                {
                                    let mut guard = service.state.pending_sessions.lock().await;
                                    guard.insert(
                                        tag,
                                        PendingSession {
                                            tunnel_target_id: tunnel_target_id.clone(),
                                            desired,
                                            target_type: target_type.clone(),
                                            cancel_tx,
                                        },
                                    );
                                }
                                if tx
                                    .send(Ok(RegisterOp {
                                        registration: Some(Registration::Session(Session {
                                            tag,
                                            accept: false,
                                            target: tunnel_target_id,
                                            target_type,
                                            error: String::new(),
                                        })),
                                    }))
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                            }
                            TargetOp::Remove => {
                                if let Some(entries) = active_targets.remove(&target.target) {
                                    let mut guard = service.state.pending_sessions.lock().await;
                                    for (tag, cancel_tx) in entries {
                                        guard.remove(&tag);
                                        let _ = cancel_tx.send(true);
                                    }
                                }
                            }
                            TargetOp::Unknown => {}
                        }
                    }
                    Some(Registration::Session(session)) if !session.error.is_empty() => {
                        let mut guard = service.state.pending_sessions.lock().await;
                        if let Some(pending) = guard.remove(&session.tag) {
                            let _ = pending.cancel_tx.send(true);
                        }
                    }
                    _ => {}
                }
            }
            let mut guard = service.state.pending_sessions.lock().await;
            for (_, entries) in active_targets {
                for (tag, cancel_tx) in entries {
                    guard.remove(&tag);
                    let _ = cancel_tx.send(true);
                }
            }
        });

        Ok(Response::new(Box::pin(ReceiverStream::new(rx))))
    }

    type TunnelStream = Pin<Box<dyn Stream<Item = Result<Data, Status>> + Send>>;

    async fn tunnel(
        &self,
        request: Request<Streaming<Data>>,
    ) -> Result<Response<Self::TunnelStream>, Status> {
        let mut inbound = request.into_inner();
        let first = inbound
            .message()
            .await?
            .ok_or_else(|| Status::invalid_argument("empty tunnel stream"))?;
        let tag = first.tag;

        let pending = {
            let mut guard = self.state.pending_sessions.lock().await;
            guard.remove(&tag)
        }
        .ok_or_else(|| Status::not_found(format!("unknown tunnel session tag {tag}")))?;

        // Re-verify target existence and local lease ownership before opening reverse Subscribe.
        let latest_desired = self
            .state
            .target_index
            .resolve(&pending.tunnel_target_id)
            .unwrap_or(pending.desired);
        if !latest_desired.enabled
            || !self
                .state
                .lease_mask
                .holds_device(&latest_desired.device_uid)
        {
            return Err(Status::failed_precondition(
                "block lease not held locally or target disabled for dial-out target",
            ));
        }

        let Some(worker_tx) = self.worker_for(&latest_desired.device_uid).cloned() else {
            return Err(Status::unavailable("no collector workers available"));
        };

        let (client_io, bridge_io) = tokio::io::duplex(TUNNEL_DUPLEX_BYTES);
        let (out_tx, out_rx) = mpsc::channel::<Result<Data, Status>>(64);
        let mut cancel_rx = pending.cancel_tx.subscribe();

        tokio::spawn(async move {
            bridge_tunnel_io(tag, first, inbound, out_tx, bridge_io, &mut cancel_rx).await;
        });

        let io_slot = Arc::new(Mutex::new(Some(client_io)));
        let connector = service_fn(move |_: http::Uri| {
            let slot = Arc::clone(&io_slot);
            async move {
                let stream = slot
                    .lock()
                    .await
                    .take()
                    .ok_or_else(|| std::io::Error::other("tunnel duplex already attached"))?;
                Ok::<_, std::io::Error>(TokioIo::new(stream))
            }
        });
        let channel = Endpoint::from_shared("http://127.0.0.1")
            .map_err(|e| Status::internal(e.to_string()))?
            .connect_timeout(Duration::from_secs(5))
            .connect_with_connector(connector)
            .await
            .map_err(|e| Status::unavailable(format!("tunnel HTTP/2 attach failed: {e}")))?;

        let arrival = DialOutArrival {
            device_uid: latest_desired.device_uid.clone(),
            tunnel_target_id: pending.tunnel_target_id,
            desired: latest_desired,
            target_type: pending.target_type,
            channel,
            cancel_tx: pending.cancel_tx,
        };
        if worker_tx.try_send(arrival).is_err() {
            return Err(Status::resource_exhausted("worker dial-out queue full"));
        }

        Ok(Response::new(Box::pin(ReceiverStream::new(out_rx))))
    }
}

async fn wait_cancel(cancel_rx: &mut tokio::sync::watch::Receiver<bool>) {
    let _ = cancel_rx.wait_for(|&c| c).await;
}

async fn bridge_tunnel_io(
    tag: i32,
    first: Data,
    mut inbound: Streaming<Data>,
    out_tx: mpsc::Sender<Result<Data, Status>>,
    bridge_io: DuplexStream,
    cancel_rx: &mut tokio::sync::watch::Receiver<bool>,
) {
    let (mut reader, mut writer) = tokio::io::split(bridge_io);
    if !first.data.is_empty() && writer.write_all(&first.data).await.is_err() {
        return;
    }
    if first.close {
        let _ = writer.shutdown().await;
        return;
    }

    let mut read_buf = vec![0u8; TUNNEL_READ_CHUNK];
    loop {
        tokio::select! {
            biased;
            () = wait_cancel(cancel_rx) => {
                let _ = out_tx.send(Ok(Data { tag, data: Vec::new(), close: true })).await;
                break;
            }
            msg = inbound.message() => {
                match msg {
                    Ok(Some(d)) => {
                        if !d.data.is_empty() && writer.write_all(&d.data).await.is_err() {
                            break;
                        }
                        if d.close {
                            let _ = writer.shutdown().await;
                            break;
                        }
                    }
                    _ => {
                        let _ = writer.shutdown().await;
                        break;
                    }
                }
            }
            n = reader.read(&mut read_buf) => {
                match n {
                    Ok(0) => {
                        let _ = out_tx.send(Ok(Data { tag, data: Vec::new(), close: true })).await;
                        break;
                    }
                    Ok(n) => {
                        if out_tx.send(Ok(Data { tag, data: read_buf[..n].to_vec(), close: false })).await.is_err() {
                            break;
                        }
                    }
                    Err(_) => {
                        let _ = out_tx.send(Ok(Data { tag, data: Vec::new(), close: true })).await;
                        break;
                    }
                }
            }
        }
    }
}

pub async fn run_dialout_listener(
    addr: SocketAddr,
    tls_cfg: DialOutTlsConfig,
    lease_mask: Arc<LeaseOwnershipMask>,
    target_index: Arc<DialOutTargetIndex>,
    worker_txs: Vec<mpsc::Sender<DialOutArrival>>,
    mut shutdown: tokio::sync::watch::Receiver<bool>,
) -> Result<()> {
    let listener = TcpListener::bind(addr)
        .await
        .with_context(|| format!("bind dial-out mTLS listener on {addr}"))?;
    let tls = ServerTlsConfig::new()
        .identity(Identity::from_pem(
            tls_cfg.server_cert_pem,
            tls_cfg.server_key_pem,
        ))
        .client_ca_root(Certificate::from_pem(tls_cfg.client_ca_pem));
    let svc = GnmiDialOutService::new(lease_mask, target_index, worker_txs);

    info!(%addr, "starting gnmidialout grpctunnel mTLS listener");
    Server::builder()
        .tls_config(tls)
        .context("configure dial-out mTLS")?
        .add_service(TunnelServer::new(svc))
        .serve_with_incoming_shutdown(TcpListenerStream::new(listener), async move {
            let _ = shutdown.wait_for(|&s| s).await;
        })
        .await
        .context("dial-out grpctunnel server error")?;
    Ok(())
}

pub fn build_grpctunnel_server(
    lease_mask: Arc<LeaseOwnershipMask>,
    target_index: Arc<DialOutTargetIndex>,
    worker_txs: Vec<mpsc::Sender<DialOutArrival>>,
) -> TunnelServer<GnmiDialOutService> {
    TunnelServer::new(GnmiDialOutService::new(
        lease_mask,
        target_index,
        worker_txs,
    ))
}

pub fn grpctunnel_package_name() -> &'static str {
    let _ = grpctunnel::TargetType::GnmiGnoi;
    "grpctunnel"
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desired::{DESIRED_SCHEMA_V1, DesiredProfile};
    use crate::grpctunnel::tunnel_client::TunnelClient;

    #[tokio::test]
    async fn pending_sessions_purged_on_remove_and_register_stream_drop() -> Result<()> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let addr = listener.local_addr()?;
        let lease_mask = Arc::new(LeaseOwnershipMask::new());
        let target_index = Arc::new(DialOutTargetIndex::new());
        let (worker_tx, _worker_rx) = mpsc::channel(8);

        let dev_uid = "sr:synthetic-purge-01";
        let tunnel_id = "purge-leaf.tunnel";
        lease_mask.set(block_for_device(dev_uid));
        target_index.upsert(
            "pool.p.target.purge",
            &DesiredTarget {
                schema: DESIRED_SCHEMA_V1.into(),
                revision: 1,
                pool_id: "p".into(),
                partition_id: "default".into(),
                device_uid: dev_uid.into(),
                connection_mode: TargetConnectMode::DialOutGrpctunnel,
                endpoint: String::new(),
                server_name: None,
                tunnel_target_id: Some(tunnel_id.into()),
                tls: None,
                ca_pem: None,
                profile: DesiredProfile::default(),
                block_id: None,
                enabled: true,
                credential_grant: None,
            },
        );

        let svc = GnmiDialOutService::new(lease_mask, target_index, vec![worker_tx]);
        let svc_probe = svc.clone();
        let srv = tokio::spawn(async move {
            let _ = Server::builder()
                .add_service(TunnelServer::new(svc))
                .serve_with_incoming(TcpListenerStream::new(listener))
                .await;
        });

        let ch = Endpoint::from_shared(format!("http://{addr}"))?
            .connect()
            .await?;
        let mut client = TunnelClient::new(ch);

        // 1. Add then Remove purges unconsumed PendingSession.
        let (tx, rx) = mpsc::channel::<RegisterOp>(8);
        let mut stream = client.register(ReceiverStream::new(rx)).await?.into_inner();
        tx.send(RegisterOp {
            registration: Some(Registration::Target(Target {
                op: TargetOp::Add as i32,
                accept: false,
                target: tunnel_id.into(),
                target_type: "GNMI_GNOI".into(),
                error: String::new(),
            })),
        })
        .await?;
        let _ = stream.message().await?;
        let _ = stream.message().await?;
        assert_eq!(svc_probe.pending_session_count().await, 1);

        tx.send(RegisterOp {
            registration: Some(Registration::Target(Target {
                op: TargetOp::Remove as i32,
                accept: false,
                target: tunnel_id.into(),
                target_type: "GNMI_GNOI".into(),
                error: String::new(),
            })),
        })
        .await?;
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert_eq!(svc_probe.pending_session_count().await, 0);

        // 2. Add then drop Register stream without Tunnel purges unconsumed PendingSession.
        tx.send(RegisterOp {
            registration: Some(Registration::Target(Target {
                op: TargetOp::Add as i32,
                accept: false,
                target: tunnel_id.into(),
                target_type: "GNMI_GNOI".into(),
                error: String::new(),
            })),
        })
        .await?;
        let _ = stream.message().await?;
        let _ = stream.message().await?;
        assert_eq!(svc_probe.pending_session_count().await, 1);

        drop(tx);
        drop(stream);
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert_eq!(svc_probe.pending_session_count().await, 0);

        srv.abort();
        Ok(())
    }
}
