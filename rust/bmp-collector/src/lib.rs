// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! ServiceRadar BMP collector library entrypoint.
//!
//! Used by both the standalone `serviceradar-bmp-collector` CLI binary and the
//! `serviceradar-bmp-collector-addon` native agent sidecar. Logging uses the
//! `log` facade only so embedded callers never initialize stdout/stderr sinks
//! unexpectedly (go-plugin reserves stdout for its handshake line).

mod bmp;
pub mod config;
mod encoding;

#[allow(dead_code)]
mod update_capnp {
    include!("../../telemetry-proto/schemas/update_capnp.rs");
}
mod metrics;
mod model;
mod publisher;

pub use crate::config::Config;

use crate::bmp::{BmpMessageOutcome, Session};
use crate::publisher::{BmpEventSender, Publisher};
use anyhow::{Context, Result};
use bytes::Bytes;
use chrono::Utc;
use log::{debug, error, info, warn};
#[cfg(test)]
use std::future::Future;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Semaphore, watch};
use tokio::task::JoinSet;
use tokio::time::{Duration, Instant, MissedTickBehavior, interval_at, timeout, timeout_at};

const BMP_COMMON_HEADER_LEN: usize = 6;
const BMP_MAX_MESSAGE_TYPE: u8 = 6;
const BMP_INITIATION_MESSAGE_TYPE: u8 = 4;
// Bound decoded TLV/stat collections as well as raw bytes before invoking the parser.
const BMP_DECODE_FRAME_LIMIT: usize = 256 * 1024;
// BMP has no keepalive message and a router may stay silent indefinitely between route
// changes (statistics reports are optional and often 10+ minutes apart), so a dead peer is
// detected by TCP keepalive rather than by a read deadline: after 60 s without traffic
// the kernel probes every 15 s and fails the read after 4 unanswered probes (~2 min).
// Keepalive probes the immediate TCP peer, which is Envoy rather than the router when
// routers connect through the Gateway API TCPRoute.
const TCP_KEEPALIVE_IDLE: Duration = Duration::from_secs(60);
const TCP_KEEPALIVE_INTERVAL: Duration = Duration::from_secs(15);
const TCP_KEEPALIVE_PROBES: u32 = 4;
const SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(2);

/// Runs the BMP collector until an error occurs.
pub async fn run(cfg: Config) -> Result<()> {
    let (_shutdown_tx, shutdown_rx) = watch::channel(false);
    run_with_shutdown(cfg, shutdown_rx).await
}

/// Validates `cfg`, starts the metrics listener, connects the JetStream
/// publisher, and serves BMP router sessions until `shutdown_rx` signals `true`
/// (or its sender is dropped).
pub async fn run_with_shutdown(cfg: Config, mut shutdown_rx: watch::Receiver<bool>) -> Result<()> {
    cfg.validate()?;
    let cfg = Arc::new(cfg);

    info!(
        "starting bmp collector listen={} stream={} prefix={}",
        cfg.listen_addr, cfg.stream_name, cfg.subject_prefix
    );

    let mut metrics_task =
        metrics::start_with_shutdown(&cfg.metrics_addr, shutdown_rx.clone()).await?;

    let publisher = tokio::select! {
        res = Publisher::connect(cfg.clone()) => match res {
            Ok(publisher) => publisher,
            Err(err) => {
                metrics_task.abort();
                let _ = metrics_task.await;
                return Err(err);
            }
        },
        _ = wait_for_shutdown(Some(&mut shutdown_rx)) => {
            finish_metrics_task(&mut metrics_task).await;
            return Ok(());
        }
    };

    let listener_result = run_listener_with_shutdown(cfg, publisher, shutdown_rx).await;
    finish_metrics_task(&mut metrics_task).await;
    listener_result
}

pub(crate) async fn wait_for_shutdown(shutdown: Option<&mut watch::Receiver<bool>>) {
    let Some(rx) = shutdown else {
        std::future::pending::<()>().await;
        return;
    };
    if *rx.borrow() {
        return;
    }
    while rx.changed().await.is_ok() {
        if *rx.borrow() {
            return;
        }
    }
}

async fn finish_metrics_task(metrics_task: &mut tokio::task::JoinHandle<()>) {
    if timeout(SHUTDOWN_DRAIN_TIMEOUT, &mut *metrics_task)
        .await
        .is_err()
    {
        metrics_task.abort();
        let _ = metrics_task.await;
    }
}

async fn run_listener_with_shutdown(
    cfg: Arc<Config>,
    publisher: Publisher,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    let listener = TcpListener::bind(cfg.listen_addr_parsed()?)
        .await
        .with_context(|| format!("failed to bind BMP listener on {}", cfg.listen_addr))?;

    let sessions = Arc::new(Semaphore::new(cfg.max_connections));
    let mut active_sessions = JoinSet::new();

    loop {
        while active_sessions.try_join_next().is_some() {}

        let (stream, socket, permit) = tokio::select! {
            _ = wait_for_shutdown(Some(&mut shutdown_rx)) => {
                info!("shutting down bmp collector listener on {}", cfg.listen_addr);
                break;
            }
            accepted = accept_session(&listener, &sessions) => accepted,
        };
        debug!("accepted BMP router session from {}", socket);
        let conn_cfg = cfg.clone();
        let conn_publisher = publisher.clone();
        let mut session_shutdown = shutdown_rx.clone();
        active_sessions.spawn(async move {
            let _permit = permit;
            tokio::select! {
                res = handle_connection(stream, socket, conn_cfg, conn_publisher) => {
                    if let Err(err) = res {
                        error!("BMP session {} failed: {err:#}", socket);
                    }
                }
                _ = wait_for_shutdown(Some(&mut session_shutdown)) => {
                    debug!("closing BMP session {} for shutdown", socket);
                }
            }
        });
    }

    drop(listener);

    let drain = timeout(SHUTDOWN_DRAIN_TIMEOUT, async {
        while active_sessions.join_next().await.is_some() {}
    })
    .await;
    if drain.is_err() {
        active_sessions.abort_all();
        while active_sessions.join_next().await.is_some() {}
    }

    Ok(())
}

/// Admission occurs before the caller spawns a task or reads a frame.
async fn accept_session(
    listener: &TcpListener,
    sessions: &Arc<Semaphore>,
) -> (
    TcpStream,
    std::net::SocketAddr,
    tokio::sync::OwnedSemaphorePermit,
) {
    let mut backoff = Duration::from_millis(250);
    loop {
        let (stream, socket) = match listener.accept().await {
            Ok(pair) => {
                backoff = Duration::from_millis(250);
                pair
            }
            Err(err) => {
                metrics::ACCEPT_ERRORS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                error!("BMP accept failed; retrying after {backoff:?}: {err}");
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(5));
                continue;
            }
        };
        let Ok(permit) = Arc::clone(sessions).try_acquire_owned() else {
            metrics::REJECTED_SESSIONS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            drop(stream);
            continue;
        };
        // Without keepalive a vanished peer would hold its session slot forever,
        // because an idle session has no read deadline.
        if let Err(err) = enable_tcp_keepalive(&stream) {
            metrics::ACCEPT_ERRORS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            error!("BMP session {socket}: enabling TCP keepalive failed; dropping session: {err}");
            continue;
        }
        return (stream, socket, permit);
    }
}

async fn handle_connection(
    mut stream: TcpStream,
    socket: std::net::SocketAddr,
    cfg: Arc<Config>,
    publisher: Publisher,
) -> Result<()> {
    run_connection_session(
        &mut stream,
        socket,
        cfg.max_frame_size_bytes,
        Duration::from_secs(cfg.read_timeout_secs),
        cfg.idle_timeout(),
        cfg.router_heartbeat_interval(),
        publisher,
    )
    .await
}

async fn run_connection_session<R, S>(
    reader: &mut R,
    socket: std::net::SocketAddr,
    max_frame_size: usize,
    frame_timeout: Duration,
    idle_timeout: Option<Duration>,
    heartbeat_interval: Duration,
    sender: S,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    S: BmpEventSender + Clone + 'static,
{
    let connection_id = Arc::new(uuid::Uuid::new_v4().to_string());
    let mut session = Session::new();
    let mut initiated = false;
    let mut terminated = false;
    let mut heartbeat_task = None;
    let mut frames =
        SessionFrames::new(reader, socket, max_frame_size, frame_timeout, idle_timeout);
    let session_result: Result<()> = async {
        while let Some(mut bytes) = frames.next().await? {
            let outcome = session
                .process(sender.clone(), socket, &connection_id, &mut bytes)
                .await
                .with_context(|| format!("{socket}: failed processing BMP message"))?;
            match outcome {
                BmpMessageOutcome::Initiated if !initiated => {
                    initiated = true;
                    heartbeat_task = Some(spawn_router_heartbeat(
                        sender.clone(),
                        socket,
                        Arc::clone(&connection_id),
                        heartbeat_interval,
                    ));
                }
                BmpMessageOutcome::Terminated => {
                    terminated = true;
                    break;
                }
                _ => {}
            }
        }
        Ok(())
    }
    .await;
    if let Some(handle) = heartbeat_task {
        handle.abort();
        let _ = handle.await;
    }
    if initiated && !terminated {
        let disconnected =
            model::router_disconnected_payload(socket.ip(), &connection_id, Utc::now());
        if let Err(err) = sender.send_router_event(socket.ip(), disconnected).await {
            warn!("BMP session {socket}: failed publishing disconnected event: {err:#}");
        }
    }

    session_result
}

fn spawn_router_heartbeat<S>(
    sender: S,
    socket: std::net::SocketAddr,
    connection_id: Arc<String>,
    heartbeat_interval: Duration,
) -> tokio::task::JoinHandle<()>
where
    S: BmpEventSender + 'static,
{
    tokio::spawn(async move {
        let mut ticker = interval_at(Instant::now() + heartbeat_interval, heartbeat_interval);
        ticker.set_missed_tick_behavior(MissedTickBehavior::Delay);
        loop {
            ticker.tick().await;
            let event = model::router_heartbeat_payload(socket.ip(), &connection_id, Utc::now());
            if let Err(err) = sender.send_router_event(socket.ip(), event).await {
                warn!("BMP session {socket}: failed publishing liveness heartbeat: {err:#}");
            }
        }
    })
}

/// RFC 7854 requires a router to send its Initiation message first, so the session's
/// first complete message must be an Initiation that arrives within `frame_timeout` of
/// connecting; a connection that never speaks BMP cannot hold a session slot. Later
/// waits are idle waits.
struct SessionFrames<'a, R> {
    reader: &'a mut R,
    socket: std::net::SocketAddr,
    max_frame_size: usize,
    frame_timeout: Duration,
    idle_timeout: Option<Duration>,
    first: bool,
}
impl<'a, R: AsyncRead + Unpin> SessionFrames<'a, R> {
    fn new(
        reader: &'a mut R,
        socket: std::net::SocketAddr,
        max_frame_size: usize,
        frame_timeout: Duration,
        idle_timeout: Option<Duration>,
    ) -> Self {
        Self {
            reader,
            socket,
            max_frame_size,
            frame_timeout,
            idle_timeout,
            first: true,
        }
    }

    async fn next(&mut self) -> Result<Option<Bytes>> {
        let first = std::mem::take(&mut self.first);
        let next = if first {
            match timeout(
                self.frame_timeout,
                read_frame(self.reader, self.max_frame_size, self.frame_timeout, None),
            )
            .await
            {
                Ok(next) => next?,
                Err(_) => {
                    metrics::READ_TIMEOUTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    anyhow::bail!(
                        "no complete BMP message within {:?} of connecting",
                        self.frame_timeout
                    );
                }
            }
        } else {
            read_frame(
                self.reader,
                self.max_frame_size,
                self.frame_timeout,
                self.idle_timeout,
            )
            .await?
        };
        match next {
            NextFrame::Frame(bytes) if first && bytes[5] != BMP_INITIATION_MESSAGE_TYPE => {
                warn!(
                    "BMP session {} sent message type {} before Initiation; closing session",
                    self.socket, bytes[5]
                );
                Ok(None)
            }
            NextFrame::Frame(bytes) => Ok(Some(bytes)),
            NextFrame::Closed => Ok(None),
            NextFrame::Idle(idle) => {
                info!(
                    "BMP session {} sent nothing for {idle:?}; closing idle session",
                    self.socket
                );
                Ok(None)
            }
        }
    }
}

#[derive(Debug)]
enum NextFrame {
    Frame(Bytes),
    /// The peer closed the connection between frames.
    Closed,
    /// No frame started within the configured idle timeout.
    Idle(Duration),
}

/// Waiting for a frame to start is unbounded unless `idle_timeout` is set: BMP has no
/// keepalive, so a healthy router is silent between route changes. Once the first byte
/// arrives, one absolute `frame_timeout` deadline spans the rest of the header and the
/// body, so a trickle cannot renew it. Silent sessions allocate only a stack header;
/// validated frames allocate exactly once.
async fn read_frame<R: AsyncRead + Unpin>(
    reader: &mut R,
    max_frame_size: usize,
    frame_timeout: Duration,
    idle_timeout: Option<Duration>,
) -> Result<NextFrame> {
    let mut header = [0u8; BMP_COMMON_HEADER_LEN];
    let first = reader.read(&mut header[..1]);
    let started = match idle_timeout {
        Some(idle) => match timeout(idle, first).await {
            Ok(read) => read?,
            Err(_) => return Ok(NextFrame::Idle(idle)),
        },
        None => first.await?,
    };
    if started == 0 {
        return Ok(NextFrame::Closed);
    }
    let deadline = Instant::now() + frame_timeout;
    let result = timeout_at(deadline, async {
        reader.read_exact(&mut header[1..]).await?;
        let length = packet_length(&header, max_frame_size)?;
        let mut frame = vec![0u8; length];
        frame[..BMP_COMMON_HEADER_LEN].copy_from_slice(&header);
        reader
            .read_exact(&mut frame[BMP_COMMON_HEADER_LEN..])
            .await?;
        Ok(NextFrame::Frame(Bytes::from(frame)))
    })
    .await;
    match result {
        Ok(result) => result,
        Err(_) => {
            metrics::READ_TIMEOUTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            anyhow::bail!("BMP frame read deadline exceeded");
        }
    }
}

fn packet_length(header: &[u8; BMP_COMMON_HEADER_LEN], max_frame_size: usize) -> Result<usize> {
    if header[0] != 3 {
        anyhow::bail!("unsupported BMP version {}", header[0]);
    }
    let length = u32::from_be_bytes(header[1..5].try_into().expect("four length bytes")) as usize;
    let max_frame_size = max_frame_size.min(BMP_DECODE_FRAME_LIMIT);
    if length < BMP_COMMON_HEADER_LEN || length > max_frame_size {
        metrics::REJECTED_FRAMES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        anyhow::bail!("BMP frame length {length} outside 6..={max_frame_size}");
    }
    if header[5] > BMP_MAX_MESSAGE_TYPE {
        anyhow::bail!("unsupported BMP message type {}", header[5]);
    }
    Ok(length)
}

fn enable_tcp_keepalive(stream: &TcpStream) -> std::io::Result<()> {
    let keepalive = socket2::TcpKeepalive::new()
        .with_time(TCP_KEEPALIVE_IDLE)
        .with_interval(TCP_KEEPALIVE_INTERVAL)
        .with_retries(TCP_KEEPALIVE_PROBES);
    socket2::SockRef::from(stream).set_tcp_keepalive(&keepalive)
}

#[cfg(test)]
mod tests;
