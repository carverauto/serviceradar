// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! `gnmidialout` (`openconfig/grpctunnel` + mTLS) listener.
//!
//! Switches connect outbound over verified mTLS, register via `Tunnel/Register`,
//! and open multiplexed `Tunnel/Tunnel` byte streams. Before opening a reverse
//! `Subscribe`, the listener verifies client certificate identity binding and
//! checks that `block_for_key(device_uid)` is locally owned by this replica in
//! `gnmi_block_leases`.

use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    pin::Pin,
    sync::{
        Arc, RwLock,
        atomic::{AtomicI32, Ordering},
    },
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use bytes::{Bytes, BytesMut};
use futures::Stream;
use hyper_util::rt::TokioIo;
use sha2::{Digest, Sha256};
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
use x509_cert::{
    der::Decode,
    ext::pkix::{SubjectAltName, name::GeneralName},
};

use crate::{
    desired::{DesiredTarget, TargetConnectMode},
    grpctunnel::{
        Data, RegisterOp, Session, Target,
        register_op::Registration,
        target::TargetOp,
        tunnel_server::{Tunnel, TunnelServer},
    },
    leases::{LeaseOwnershipMask, block_for_device},
    projection::valid_attr_value,
};

const TUNNEL_DUPLEX_BYTES: usize = 256 * 1024;
const TUNNEL_READ_CHUNK: usize = 16 * 1024;
const MAX_PENDING_SESSIONS: usize = 1024;
const TUNNEL_FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Debug)]
pub struct DialOutArrival {
    pub device_uid: String,
    pub tunnel_target_id: String,
    pub desired: DesiredTarget,
    pub target_type: String,
    pub tunnel_io: DuplexStream,
    pub cancel_tx: tokio::sync::watch::Sender<bool>,
}

/// Attach a tonic HTTP/2 client `Channel` to a dial-out duplex stream on the
/// caller's owning worker thread with explicit flow-control windows.
pub async fn attach_dialout_channel(
    tunnel_io: DuplexStream,
    stream_window_bytes: u32,
    connection_window_bytes: u32,
) -> Result<Channel> {
    let io_slot = Arc::new(Mutex::new(Some(tunnel_io)));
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
    Endpoint::from_shared("http://127.0.0.1")?
        .http2_adaptive_window(false)
        .initial_connection_window_size(connection_window_bytes)
        .initial_stream_window_size(stream_window_bytes)
        .connect_timeout(Duration::from_secs(5))
        .connect_with_connector(connector)
        .await
        .context("tunnel HTTP/2 attach failed")
}

/// Allocate the next odd positive grpctunnel session tag in `1..=i32::MAX`.
#[inline]
fn alloc_next_tag(next_tag: &AtomicI32) -> i32 {
    loop {
        let cur = next_tag.load(Ordering::Relaxed);
        let safe_cur = if cur <= 0 || cur % 2 == 0 { 1 } else { cur };
        let next = if safe_cur >= i32::MAX - 1 {
            1
        } else {
            safe_cur + 2
        };
        if next_tag
            .compare_exchange_weak(cur, next, Ordering::Relaxed, Ordering::Relaxed)
            .is_ok()
        {
            return safe_cur;
        }
    }
}

async fn receive_first_tunnel_frame(
    inbound: &mut Streaming<Data>,
    timeout_dur: Duration,
) -> std::result::Result<Data, Status> {
    tokio::time::timeout(timeout_dur, inbound.message())
        .await
        .map_err(|_| Status::deadline_exceeded("timed out waiting for first tunnel frame"))??
        .ok_or_else(|| Status::invalid_argument("empty tunnel stream"))
}

/// Authenticated mTLS client certificate identity extracted from the peer leaf cert.
#[derive(Clone, Debug)]
struct PeerIdentity {
    cert_sha256: [u8; 32],
    dns_sans: Vec<String>,
    uri_sans: Vec<String>,
    ip_sans: Vec<IpAddr>,
}

impl PeerIdentity {
    fn from_request<T>(request: &Request<T>) -> std::result::Result<Self, Status> {
        let certs = request
            .peer_certs()
            .ok_or_else(|| Status::unauthenticated("missing mTLS client certificate"))?;
        let leaf = certs
            .first()
            .ok_or_else(|| Status::unauthenticated("empty mTLS client certificate chain"))?;
        Self::from_der(leaf.as_ref())
    }

    fn from_der(der: &[u8]) -> std::result::Result<Self, Status> {
        let cert_sha256: [u8; 32] = Sha256::digest(der).into();
        let cert = x509_cert::Certificate::from_der(der)
            .map_err(|_| Status::unauthenticated("invalid mTLS client certificate DER"))?;

        let (_, san) = cert
            .tbs_certificate()
            .get_extension::<SubjectAltName>()
            .map_err(|_| {
                Status::unauthenticated("malformed SubjectAltName extension in client certificate")
            })?
            .ok_or_else(|| {
                Status::unauthenticated("client certificate missing SubjectAltName extension")
            })?;

        let mut dns_sans = Vec::new();
        let mut uri_sans = Vec::new();
        let mut ip_sans = Vec::new();
        for name in san.0 {
            match name {
                GeneralName::DnsName(dns) => dns_sans.push(dns.as_str().to_owned()),
                GeneralName::UniformResourceIdentifier(uri) => {
                    uri_sans.push(uri.as_str().to_owned())
                }
                GeneralName::IpAddress(octets) => {
                    let bytes = octets.as_bytes();
                    if bytes.len() == 4 {
                        let arr: [u8; 4] = bytes.try_into().expect("checked len 4");
                        ip_sans.push(IpAddr::V4(Ipv4Addr::from(arr)));
                    } else if bytes.len() == 16 {
                        let arr: [u8; 16] = bytes.try_into().expect("checked len 16");
                        ip_sans.push(IpAddr::V6(Ipv6Addr::from(arr)));
                    }
                }
                _ => {}
            }
        }

        Ok(Self {
            cert_sha256,
            dns_sans,
            uri_sans,
            ip_sans,
        })
    }

    fn authorizes_target(&self, desired: &DesiredTarget) -> bool {
        let expected = desired.dialout_peer_identity();
        if expected.is_empty() || expected.contains('*') {
            return false;
        }
        if let Ok(ip) = expected.parse::<IpAddr>() {
            return self.ip_sans.contains(&ip);
        }
        self.dns_sans
            .iter()
            .any(|dns| !dns.contains('*') && dns.eq_ignore_ascii_case(expected))
            || self.uri_sans.iter().any(|uri| uri == expected)
    }
}

/// Thread-safe desired-state lookup table mapping `tunnel_target_id` -> `(owner_key, DesiredTarget)`.
#[derive(Default)]
pub struct DialOutTargetIndex {
    by_tunnel_id: RwLock<HashMap<String, (String, DesiredTarget)>>,
    by_key: RwLock<HashMap<String, (u64, String)>>,
}

impl DialOutTargetIndex {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn upsert(&self, key: &str, target: &DesiredTarget) {
        self.upsert_rev(key, u64::MAX, target);
    }

    pub fn upsert_rev(&self, key: &str, kv_revision: u64, target: &DesiredTarget) {
        let mut by_key = self
            .by_key
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut by_tunnel = self
            .by_tunnel_id
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some((prev_rev, _)) = by_key.get(key)
            && kv_revision != u64::MAX
            && kv_revision <= *prev_rev
        {
            return;
        }
        if let Some((_, old_id)) = by_key.remove(key)
            && by_tunnel
                .get(&old_id)
                .is_some_and(|(owner, _)| owner == key)
        {
            by_tunnel.remove(&old_id);
        }
        if target.connection_mode == TargetConnectMode::DialOutGrpctunnel && target.enabled {
            let tunnel_id = target.dialout_lookup_key().to_owned();
            by_tunnel.insert(tunnel_id.clone(), (key.to_owned(), target.clone()));
            by_key.insert(key.to_owned(), (kv_revision, tunnel_id));
        }
    }

    pub fn remove_by_key(&self, key: &str) {
        self.remove_by_key_rev(key, u64::MAX);
    }

    pub fn remove_by_key_rev(&self, key: &str, kv_revision: u64) {
        let mut by_key = self
            .by_key
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut by_tunnel = self
            .by_tunnel_id
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some((prev_rev, _)) = by_key.get(key)
            && kv_revision != u64::MAX
            && kv_revision < *prev_rev
        {
            return;
        }
        if let Some((_, old_id)) = by_key.remove(key)
            && by_tunnel
                .get(&old_id)
                .is_some_and(|(owner, _)| owner == key)
        {
            by_tunnel.remove(&old_id);
        }
    }

    pub fn replace_all(&self, entries: &[(String, u64, DesiredTarget)]) {
        let mut by_key = self
            .by_key
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut by_tunnel = self
            .by_tunnel_id
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        by_key.clear();
        by_tunnel.clear();
        for (key, kv_rev, target) in entries {
            if target.connection_mode == TargetConnectMode::DialOutGrpctunnel && target.enabled {
                let tunnel_id = target.dialout_lookup_key().to_owned();
                by_tunnel.insert(tunnel_id.clone(), (key.clone(), target.clone()));
                by_key.insert(key.clone(), (*kv_rev, tunnel_id));
            }
        }
    }

    pub fn resolve(&self, tunnel_target_id: &str) -> Option<DesiredTarget> {
        let by_tunnel = self
            .by_tunnel_id
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        by_tunnel.get(tunnel_target_id).map(|(_, t)| t.clone())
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
    peer_cert_sha256: [u8; 32],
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
        let peer = PeerIdentity::from_request(&request)?;
        let mut inbound = request.into_inner();
        let (tx, rx) = mpsc::channel::<Result<RegisterOp, Status>>(64);
        let service = self.clone();

        tokio::spawn(async move {
            let mut active_targets: HashMap<String, (i32, tokio::sync::watch::Sender<bool>)> =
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
                                if !desired.enabled
                                    || desired.connection_mode
                                        != TargetConnectMode::DialOutGrpctunnel
                                    || desired.dialout_lookup_key() != tunnel_target_id
                                {
                                    let _ = tx
                                        .send(Ok(RegisterOp {
                                            registration: Some(Registration::Target(Target {
                                                op: TargetOp::Add as i32,
                                                accept: false,
                                                target: tunnel_target_id,
                                                target_type,
                                                error: "dial-out target disabled or mismatched"
                                                    .into(),
                                            })),
                                        }))
                                        .await;
                                    continue;
                                }
                                if !peer.authorizes_target(&desired) {
                                    let _ = tx
                                        .send(Ok(RegisterOp {
                                            registration: Some(Registration::Target(Target {
                                                op: TargetOp::Add as i32,
                                                accept: false,
                                                target: tunnel_target_id,
                                                target_type,
                                                error:
                                                    "client certificate not authorized for target"
                                                        .into(),
                                            })),
                                        }))
                                        .await;
                                    continue;
                                }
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

                                let (tag, cancel_tx) = {
                                    let mut guard = service.state.pending_sessions.lock().await;
                                    // Evict any superseded pending session for this target before checking cap.
                                    if let Some((prev_tag, prev_cancel)) =
                                        active_targets.remove(&tunnel_target_id)
                                    {
                                        guard.remove(&prev_tag);
                                        let _ = prev_cancel.send(true);
                                    }
                                    let stale_tags: Vec<i32> = guard
                                        .iter()
                                        .filter(|(_, p)| p.tunnel_target_id == tunnel_target_id)
                                        .map(|(&t, _)| t)
                                        .collect();
                                    for stale_tag in stale_tags {
                                        if let Some(stale) = guard.remove(&stale_tag) {
                                            let _ = stale.cancel_tx.send(true);
                                        }
                                    }
                                    if guard.len() >= MAX_PENDING_SESSIONS {
                                        drop(guard);
                                        let _ = tx
                                            .send(Ok(RegisterOp {
                                                registration: Some(Registration::Target(Target {
                                                    op: TargetOp::Add as i32,
                                                    accept: false,
                                                    target: tunnel_target_id,
                                                    target_type,
                                                    error: "too many pending tunnel sessions"
                                                        .into(),
                                                })),
                                            }))
                                            .await;
                                        continue;
                                    }
                                    let mut candidate = alloc_next_tag(&service.state.next_tag);
                                    while guard.contains_key(&candidate) {
                                        candidate = alloc_next_tag(&service.state.next_tag);
                                    }
                                    let (cancel_tx, _) = tokio::sync::watch::channel(false);
                                    guard.insert(
                                        candidate,
                                        PendingSession {
                                            peer_cert_sha256: peer.cert_sha256,
                                            tunnel_target_id: tunnel_target_id.clone(),
                                            desired,
                                            target_type: target_type.clone(),
                                            cancel_tx: cancel_tx.clone(),
                                        },
                                    );
                                    active_targets.insert(
                                        tunnel_target_id.clone(),
                                        (candidate, cancel_tx.clone()),
                                    );
                                    (candidate, cancel_tx)
                                };

                                if tx
                                    .send(Ok(RegisterOp {
                                        registration: Some(Registration::Target(Target {
                                            op: TargetOp::Add as i32,
                                            accept: true,
                                            target: tunnel_target_id.clone(),
                                            target_type: target_type.clone(),
                                            error: String::new(),
                                        })),
                                    }))
                                    .await
                                    .is_err()
                                {
                                    let mut guard = service.state.pending_sessions.lock().await;
                                    guard.remove(&tag);
                                    active_targets.remove(&tunnel_target_id);
                                    let _ = cancel_tx.send(true);
                                    break;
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
                                if let Some((tag, cancel_tx)) =
                                    active_targets.remove(&target.target)
                                {
                                    let mut guard = service.state.pending_sessions.lock().await;
                                    guard.remove(&tag);
                                    let _ = cancel_tx.send(true);
                                }
                            }
                            TargetOp::Unknown => {}
                        }
                    }
                    Some(Registration::Session(session)) if !session.error.is_empty() => {
                        let mut guard = service.state.pending_sessions.lock().await;
                        if guard
                            .get(&session.tag)
                            .is_some_and(|p| p.peer_cert_sha256 == peer.cert_sha256)
                            && let Some(pending) = guard.remove(&session.tag)
                        {
                            active_targets.remove(&pending.tunnel_target_id);
                            let _ = pending.cancel_tx.send(true);
                        }
                    }
                    _ => {}
                }
            }
            let mut guard = service.state.pending_sessions.lock().await;
            for (_, (tag, cancel_tx)) in active_targets {
                guard.remove(&tag);
                let _ = cancel_tx.send(true);
            }
        });

        Ok(Response::new(Box::pin(ReceiverStream::new(rx))))
    }

    type TunnelStream = Pin<Box<dyn Stream<Item = Result<Data, Status>> + Send>>;

    async fn tunnel(
        &self,
        request: Request<Streaming<Data>>,
    ) -> Result<Response<Self::TunnelStream>, Status> {
        let peer = PeerIdentity::from_request(&request)?;
        let mut inbound = request.into_inner();
        let first = receive_first_tunnel_frame(&mut inbound, TUNNEL_FIRST_FRAME_TIMEOUT).await?;
        let tag = first.tag;

        let pending = {
            let mut guard = self.state.pending_sessions.lock().await;
            let Some(existing) = guard.get(&tag) else {
                return Err(Status::not_found(format!(
                    "unknown tunnel session tag {tag}"
                )));
            };
            if existing.peer_cert_sha256 != peer.cert_sha256 {
                return Err(Status::permission_denied(
                    "tunnel peer certificate does not match registered peer",
                ));
            }
            guard.remove(&tag).expect("checked present")
        };

        let Some(latest_desired) = self.state.target_index.resolve(&pending.tunnel_target_id)
        else {
            let _ = pending.cancel_tx.send(true);
            return Err(Status::failed_precondition(
                "dial-out target no longer exists or is disabled",
            ));
        };
        if !latest_desired.enabled
            || latest_desired.connection_mode != TargetConnectMode::DialOutGrpctunnel
            || latest_desired.device_uid != pending.desired.device_uid
            || latest_desired.dialout_lookup_key() != pending.tunnel_target_id
            || !peer.authorizes_target(&latest_desired)
            || !self
                .state
                .lease_mask
                .holds_device(&latest_desired.device_uid)
        {
            let _ = pending.cancel_tx.send(true);
            return Err(Status::failed_precondition(
                "block lease expired, peer unauthorized, or target changed for dial-out target",
            ));
        }

        let Some(worker_tx) = self.worker_for(&latest_desired.device_uid).cloned() else {
            let _ = pending.cancel_tx.send(true);
            return Err(Status::unavailable("no collector workers available"));
        };

        let (client_io, bridge_io) = tokio::io::duplex(TUNNEL_DUPLEX_BYTES);
        let (out_tx, out_rx) = mpsc::channel::<Result<Data, Status>>(64);
        let mut cancel_rx = pending.cancel_tx.subscribe();

        tokio::spawn(async move {
            bridge_tunnel_io(tag, first, inbound, out_tx, bridge_io, &mut cancel_rx).await;
        });

        let arrival = DialOutArrival {
            device_uid: latest_desired.device_uid.clone(),
            tunnel_target_id: pending.tunnel_target_id,
            desired: latest_desired,
            target_type: pending.target_type,
            tunnel_io: client_io,
            cancel_tx: pending.cancel_tx,
        };
        if let Err(err) = worker_tx.try_send(arrival) {
            let _ = err.into_inner().cancel_tx.send(true);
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
    let in_fut = async move {
        if !first.data.is_empty() && writer.write_all(&first.data).await.is_err() {
            return;
        }
        if first.close {
            let _ = writer.shutdown().await;
            return;
        }
        loop {
            match inbound.message().await {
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
    };
    let out_tx_close = out_tx.clone();
    let out_fut = async move {
        let mut read_buf = BytesMut::with_capacity(TUNNEL_READ_CHUNK * 4);
        loop {
            if read_buf.capacity() - read_buf.len() < TUNNEL_READ_CHUNK {
                read_buf.reserve(TUNNEL_READ_CHUNK);
            }
            match reader.read_buf(&mut read_buf).await {
                Ok(0) | Err(_) => {
                    let _ = out_tx.try_send(Ok(Data {
                        tag,
                        data: Bytes::new(),
                        close: true,
                    }));
                    break;
                }
                Ok(_) => {
                    let data = read_buf.split().freeze();
                    if out_tx
                        .send(Ok(Data {
                            tag,
                            data,
                            close: false,
                        }))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
            }
        }
    };
    tokio::select! {
        biased;
        () = wait_cancel(cancel_rx) => {
            let _ = out_tx_close.try_send(Ok(Data { tag, data: Bytes::new(), close: true }));
        }
        () = in_fut => {
            let _ = out_tx_close.try_send(Ok(Data { tag, data: Bytes::new(), close: true }));
        }
        () = out_fut => {}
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desired::{DESIRED_SCHEMA_V1, DesiredProfile};
    use crate::grpctunnel::tunnel_client::TunnelClient;
    use rcgen::{BasicConstraints, CertificateParams, IsCa, Issuer, KeyPair};
    use tonic::transport::ClientTlsConfig;

    #[tokio::test]
    async fn pending_sessions_purged_on_remove_and_register_stream_drop() -> Result<()> {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
        let mut ca_params = CertificateParams::new(Vec::<String>::new())?;
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);

        let srv_key = KeyPair::generate()?;
        let srv_cert =
            CertificateParams::new(vec!["localhost".into()])?.signed_by(&srv_key, &issuer)?;
        let cli_key = KeyPair::generate()?;
        let cli_cert = CertificateParams::new(vec!["purge-leaf.tunnel".into()])?
            .signed_by(&cli_key, &issuer)?;
        let other_key = KeyPair::generate()?;
        let other_cert = CertificateParams::new(vec!["other-leaf.tunnel".into()])?
            .signed_by(&other_key, &issuer)?;

        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let addr = listener.local_addr()?;
        let lease_mask = Arc::new(LeaseOwnershipMask::new());
        let target_index = Arc::new(DialOutTargetIndex::new());
        let (worker_tx, _worker_rx) = mpsc::channel(8);

        let dev_uid = "sr:synthetic-purge-01";
        let tunnel_id = "purge-leaf.tunnel";
        lease_mask.set_for(block_for_device(dev_uid), Duration::from_secs(30));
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

        let tls = ServerTlsConfig::new()
            .identity(Identity::from_pem(srv_cert.pem(), srv_key.serialize_pem()))
            .client_ca_root(Certificate::from_pem(ca_cert.pem()));
        let svc = GnmiDialOutService::new(lease_mask, target_index, vec![worker_tx]);
        let svc_probe = svc.clone();
        let srv = tokio::spawn(async move {
            let _ = Server::builder()
                .tls_config(tls)
                .unwrap()
                .add_service(TunnelServer::new(svc))
                .serve_with_incoming(TcpListenerStream::new(listener))
                .await;
        });

        let client_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()))
            .identity(Identity::from_pem(cli_cert.pem(), cli_key.serialize_pem()));
        let ch = Endpoint::from_shared(format!("https://{addr}"))?
            .tls_config(client_tls)?
            .connect()
            .await?;
        let mut client = TunnelClient::new(ch);

        // Unauthorized mTLS peer signed by the same CA is rejected on Register and cannot hijack tag.
        let other_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()))
            .identity(Identity::from_pem(
                other_cert.pem(),
                other_key.serialize_pem(),
            ));
        let other_ch = Endpoint::from_shared(format!("https://{addr}"))?
            .tls_config(other_tls)?
            .connect()
            .await?;
        let mut other_client = TunnelClient::new(other_ch);

        let (otx, orx) = mpsc::channel::<RegisterOp>(4);
        let mut ostream = other_client
            .register(ReceiverStream::new(orx))
            .await?
            .into_inner();
        otx.send(RegisterOp {
            registration: Some(Registration::Target(Target {
                op: TargetOp::Add as i32,
                accept: false,
                target: tunnel_id.into(),
                target_type: "GNMI_GNOI".into(),
                error: String::new(),
            })),
        })
        .await?;
        let oresp = ostream.message().await?.expect("unauth response");
        match oresp.registration {
            Some(Registration::Target(t)) => assert!(!t.accept),
            other => panic!("unexpected registration {other:?}"),
        }
        assert_eq!(svc_probe.pending_session_count().await, 0);

        // 1. Add then hijack attempt by other client fails without consuming PendingSession,
        //    then Remove purges unconsumed PendingSession.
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
        let sess_msg = stream.message().await?.expect("session op");
        let tag = match sess_msg.registration {
            Some(Registration::Session(s)) => s.tag,
            other => panic!("expected session op, got {other:?}"),
        };
        assert_eq!(svc_probe.pending_session_count().await, 1);

        let (htx, hrx) = mpsc::channel::<Data>(4);
        htx.send(Data {
            tag,
            data: Bytes::new(),
            close: false,
        })
        .await?;
        let hijack = other_client.tunnel(ReceiverStream::new(hrx)).await;
        assert!(hijack.is_err());
        assert_eq!(svc_probe.pending_session_count().await, 1);

        // Duplicate TargetOp::Add evicts superseded pending session so count stays 1.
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
        let sess_msg2 = stream.message().await?.expect("second session op");
        let tag2 = match sess_msg2.registration {
            Some(Registration::Session(s)) => s.tag,
            other => panic!("expected session op, got {other:?}"),
        };
        assert_ne!(tag, tag2);
        assert_eq!(svc_probe.pending_session_count().await, 1);

        // Pre-fill pending_sessions to MAX_PENDING_SESSIONS and confirm new Add is rejected.
        {
            let mut guard = svc_probe.state.pending_sessions.lock().await;
            let base = guard.len();
            for i in 0..(MAX_PENDING_SESSIONS - base) {
                let (ctx, _) = tokio::sync::watch::channel(false);
                let fake_tag = 100_001 + (i as i32) * 2;
                guard.insert(
                    fake_tag,
                    PendingSession {
                        peer_cert_sha256: [0u8; 32],
                        tunnel_target_id: format!("cap-{i}.tunnel"),
                        desired: svc_probe
                            .state
                            .target_index
                            .resolve(tunnel_id)
                            .expect("present"),
                        target_type: "GNMI_GNOI".into(),
                        cancel_tx: ctx,
                    },
                );
            }
            assert_eq!(guard.len(), MAX_PENDING_SESSIONS);
        }
        // Remove our target first so duplicate-eviction doesn't free a slot.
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
        tokio::time::sleep(Duration::from_millis(20)).await;
        {
            let mut guard = svc_probe.state.pending_sessions.lock().await;
            let (ctx, _) = tokio::sync::watch::channel(false);
            guard.insert(
                900_001,
                PendingSession {
                    peer_cert_sha256: [0u8; 32],
                    tunnel_target_id: "cap-fill.tunnel".into(),
                    desired: svc_probe
                        .state
                        .target_index
                        .resolve(tunnel_id)
                        .expect("present"),
                    target_type: "GNMI_GNOI".into(),
                    cancel_tx: ctx,
                },
            );
            assert_eq!(guard.len(), MAX_PENDING_SESSIONS);
        }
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
        let cap_resp = stream.message().await?.expect("cap reject");
        match cap_resp.registration {
            Some(Registration::Target(t)) => assert!(!t.accept, "cap overflow must reject Add"),
            other => panic!("unexpected cap response {other:?}"),
        }
        svc_probe.state.pending_sessions.lock().await.clear();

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

    #[test]
    fn alloc_next_tag_wraps_within_odd_positive_i32_range() {
        let ctr = AtomicI32::new(i32::MAX - 2);
        assert_eq!(alloc_next_tag(&ctr), i32::MAX - 2);
        assert_eq!(alloc_next_tag(&ctr), i32::MAX);
        assert_eq!(alloc_next_tag(&ctr), 1);
        assert_eq!(alloc_next_tag(&ctr), 3);

        let neg = AtomicI32::new(-5);
        assert_eq!(alloc_next_tag(&neg), 1);
    }

    #[tokio::test]
    async fn tunnel_first_frame_times_out_when_peer_stalls() -> Result<()> {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
        let mut ca_params = CertificateParams::new(Vec::<String>::new())?;
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);
        let srv_key = KeyPair::generate()?;
        let srv_cert =
            CertificateParams::new(vec!["localhost".into()])?.signed_by(&srv_key, &issuer)?;

        struct StallTunnel;
        #[tonic::async_trait]
        impl Tunnel for StallTunnel {
            type RegisterStream = Pin<Box<dyn Stream<Item = Result<RegisterOp, Status>> + Send>>;
            async fn register(
                &self,
                _req: Request<Streaming<RegisterOp>>,
            ) -> Result<Response<Self::RegisterStream>, Status> {
                Err(Status::unimplemented("unused"))
            }
            type TunnelStream = Pin<Box<dyn Stream<Item = Result<Data, Status>> + Send>>;
            async fn tunnel(
                &self,
                req: Request<Streaming<Data>>,
            ) -> Result<Response<Self::TunnelStream>, Status> {
                let mut inbound = req.into_inner();
                let _ = receive_first_tunnel_frame(&mut inbound, Duration::from_millis(50)).await?;
                Ok(Response::new(Box::pin(futures::stream::empty())))
            }
        }

        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let addr = listener.local_addr()?;
        let tls = ServerTlsConfig::new()
            .identity(Identity::from_pem(srv_cert.pem(), srv_key.serialize_pem()));
        let srv = tokio::spawn(async move {
            let _ = Server::builder()
                .tls_config(tls)
                .unwrap()
                .add_service(TunnelServer::new(StallTunnel))
                .serve_with_incoming(TcpListenerStream::new(listener))
                .await;
        });

        let client_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()));
        let ch = Endpoint::from_shared(format!("https://{addr}"))?
            .tls_config(client_tls)?
            .connect()
            .await?;
        let mut client = TunnelClient::new(ch);
        let (_tx, rx) = mpsc::channel::<Data>(1);
        let status = client.tunnel(ReceiverStream::new(rx)).await.unwrap_err();
        assert_eq!(status.code(), tonic::Code::DeadlineExceeded);
        srv.abort();
        Ok(())
    }

    #[tokio::test]
    async fn bridge_tunnel_io_exits_promptly_when_cancelled_with_full_out_tx() -> Result<()> {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
        let mut ca_params = CertificateParams::new(Vec::<String>::new())?;
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let ca_key = KeyPair::generate()?;
        let ca_cert = ca_params.self_signed(&ca_key)?;
        let issuer = Issuer::from_params(&ca_params, &ca_key);
        let srv_key = KeyPair::generate()?;
        let srv_cert =
            CertificateParams::new(vec!["localhost".into()])?.signed_by(&srv_key, &issuer)?;

        let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
        let (done_tx, mut done_rx) = tokio::sync::oneshot::channel::<()>();
        let (blocked_tx, blocked_rx) = tokio::sync::oneshot::channel::<()>();
        let done_slot = Arc::new(Mutex::new(Some(done_tx)));
        let blocked_slot = Arc::new(Mutex::new(Some(blocked_tx)));
        let held_rx_slot: Arc<Mutex<Option<mpsc::Receiver<Result<Data, Status>>>>> =
            Arc::new(Mutex::new(None));

        struct FullOutTunnel {
            cancel_rx: tokio::sync::watch::Receiver<bool>,
            done_slot: Arc<Mutex<Option<tokio::sync::oneshot::Sender<()>>>>,
            blocked_slot: Arc<Mutex<Option<tokio::sync::oneshot::Sender<()>>>>,
            held_rx_slot: Arc<Mutex<Option<mpsc::Receiver<Result<Data, Status>>>>>,
        }
        #[tonic::async_trait]
        impl Tunnel for FullOutTunnel {
            type RegisterStream = Pin<Box<dyn Stream<Item = Result<RegisterOp, Status>> + Send>>;
            async fn register(
                &self,
                _req: Request<Streaming<RegisterOp>>,
            ) -> Result<Response<Self::RegisterStream>, Status> {
                Err(Status::unimplemented("unused"))
            }
            type TunnelStream = Pin<Box<dyn Stream<Item = Result<Data, Status>> + Send>>;
            async fn tunnel(
                &self,
                req: Request<Streaming<Data>>,
            ) -> Result<Response<Self::TunnelStream>, Status> {
                let mut inbound = req.into_inner();
                let first =
                    receive_first_tunnel_frame(&mut inbound, Duration::from_secs(2)).await?;
                let (mut client_io, bridge_io) = tokio::io::duplex(64);
                let (out_tx, out_rx) = mpsc::channel::<Result<Data, Status>>(1);
                out_tx
                    .try_send(Ok(Data {
                        tag: 1,
                        data: Bytes::from_static(b"fill"),
                        close: false,
                    }))
                    .expect("channel cap 1");
                *self.held_rx_slot.lock().await = Some(out_rx);

                let blocked = self.blocked_slot.lock().await.take();
                let out_tx_probe = out_tx.clone();
                tokio::spawn(async move {
                    let _ = client_io.write_all(&[0x42u8; 64]).await;
                    let _ = client_io.write_all(&[0x43u8; 64]).await;
                    let _ = client_io.flush().await;
                    assert_eq!(out_tx_probe.capacity(), 0);
                    if let Some(b) = blocked {
                        let _ = b.send(());
                    }
                    std::future::pending::<()>().await;
                });
                let mut rx = self.cancel_rx.clone();
                let done = self.done_slot.lock().await.take();
                tokio::spawn(async move {
                    bridge_tunnel_io(1, first, inbound, out_tx, bridge_io, &mut rx).await;
                    if let Some(d) = done {
                        let _ = d.send(());
                    }
                });
                Ok(Response::new(Box::pin(futures::stream::pending())))
            }
        }

        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let addr = listener.local_addr()?;
        let tls = ServerTlsConfig::new()
            .identity(Identity::from_pem(srv_cert.pem(), srv_key.serialize_pem()));
        let held_rx_for_srv = Arc::clone(&held_rx_slot);
        let srv = tokio::spawn(async move {
            let _ = Server::builder()
                .tls_config(tls)
                .unwrap()
                .add_service(TunnelServer::new(FullOutTunnel {
                    cancel_rx,
                    done_slot,
                    blocked_slot,
                    held_rx_slot: held_rx_for_srv,
                }))
                .serve_with_incoming(TcpListenerStream::new(listener))
                .await;
        });

        let client_tls = ClientTlsConfig::new()
            .domain_name("localhost")
            .ca_certificate(Certificate::from_pem(ca_cert.pem()));
        let ch = Endpoint::from_shared(format!("https://{addr}"))?
            .tls_config(client_tls)?
            .connect()
            .await?;
        let mut client = TunnelClient::new(ch);
        let (tx, rx) = mpsc::channel::<Data>(4);
        tx.send(Data {
            tag: 1,
            data: Bytes::from_static(b"init"),
            close: false,
        })
        .await?;
        let _resp_stream = client.tunnel(ReceiverStream::new(rx)).await?;
        tokio::time::timeout(Duration::from_secs(2), blocked_rx)
            .await
            .context("bridge_tunnel_io never read duplex to block on full out_tx")??;
        tokio::task::yield_now().await;
        assert!(
            done_rx.try_recv().is_err(),
            "bridge_tunnel_io must remain blocked while out_rx is unpolled"
        );
        let _ = cancel_tx.send(true);
        tokio::time::timeout(Duration::from_millis(200), &mut done_rx)
            .await
            .context("bridge_tunnel_io hung on full out_tx after cancel")??;
        let _keep_rx_alive = held_rx_slot.lock().await.take();
        srv.abort();
        Ok(())
    }

    #[test]
    fn dialout_target_index_preserves_new_owner_on_old_key_delete() {
        use crate::desired::{DESIRED_SCHEMA_V1, DesiredProfile};
        let make = |dev: &str| DesiredTarget {
            schema: DESIRED_SCHEMA_V1.into(),
            revision: 1,
            pool_id: "p".into(),
            partition_id: "default".into(),
            device_uid: dev.into(),
            connection_mode: TargetConnectMode::DialOutGrpctunnel,
            endpoint: String::new(),
            server_name: None,
            tunnel_target_id: Some("shared.tunnel".into()),
            tls: None,
            ca_pem: None,
            profile: DesiredProfile::default(),
            block_id: None,
            enabled: true,
            credential_grant: None,
        };
        let idx = DialOutTargetIndex::new();
        idx.upsert_rev("key-a", 1, &make("dev-a"));
        idx.upsert_rev("key-b", 2, &make("dev-b"));
        idx.remove_by_key_rev("key-a", 3);
        assert_eq!(
            idx.resolve("shared.tunnel").map(|t| t.device_uid),
            Some("dev-b".to_owned())
        );
        idx.remove_by_key_rev("key-b", 4);
        assert!(idx.resolve("shared.tunnel").is_none());
    }
}
