mod bmp;
mod config;
mod encoding;

#[allow(dead_code)]
mod update_capnp {
    include!("../../../elixir/serviceradar_srql/native/srql_nif/schemas/update_capnp.rs");
}
mod metrics;
mod model;
mod publisher;

use crate::bmp::{BmpMessageOutcome, NormalizedMemoryStore, PeerScopedState};
use crate::config::Config;
use crate::publisher::{BmpEventSender, Publisher};
use anyhow::{Context, Result};
use arancini_lib::sender::UpdateSender;
use bytes::Bytes;
use chrono::Utc;
use clap::Parser;
use log::{debug, error, info, warn};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Mutex, Semaphore};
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

#[derive(Parser, Debug)]
#[command(name = "serviceradar-bmp-collector")]
#[command(about = "ServiceRadar BMP collector backed by arancini-lib")]
struct Cli {
    /// Path to BMP collector JSON config.
    #[arg(long)]
    config: PathBuf,
}

#[tokio::main]
async fn main() -> Result<()> {
    env_logger::init();

    let cli = Cli::parse();
    let cfg = Arc::new(Config::from_file(path_to_string(&cli.config)?)?);

    info!(
        "starting bmp collector listen={} stream={} prefix={}",
        cfg.listen_addr, cfg.stream_name, cfg.subject_prefix
    );

    metrics::start(&cfg.metrics_addr).await?;
    let publisher = Publisher::connect(cfg.clone()).await?;
    run_listener(cfg, publisher).await
}

async fn run_listener(cfg: Arc<Config>, publisher: Publisher) -> Result<()> {
    let listener = TcpListener::bind(cfg.listen_addr_parsed()?)
        .await
        .with_context(|| format!("failed to bind BMP listener on {}", cfg.listen_addr))?;

    let sessions = Arc::new(Semaphore::new(cfg.max_connections));
    loop {
        let (stream, socket, permit) = accept_session(&listener, &sessions).await;
        debug!("accepted BMP router session from {}", socket);
        let conn_cfg = cfg.clone();
        let conn_publisher = publisher.clone();
        tokio::spawn(async move {
            let _permit = permit;
            if let Err(err) = handle_connection(stream, socket, conn_cfg, conn_publisher).await {
                error!("BMP session {} failed: {err:#}", socket);
            }
        });
    }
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
    S: UpdateSender + BmpEventSender + Clone + 'static,
{
    let connection_id = Arc::new(uuid::Uuid::new_v4().to_string());
    let state = PeerScopedState::<NormalizedMemoryStore>::new();
    let initiated = Arc::new(AtomicBool::new(false));
    let terminated = Arc::new(AtomicBool::new(false));
    let heartbeat_task: Arc<Mutex<Option<tokio::task::JoinHandle<()>>>> =
        Arc::new(Mutex::new(None));

    let session_result = read_session(
        reader,
        socket,
        max_frame_size,
        frame_timeout,
        idle_timeout,
        |mut bytes| {
            let sender = sender.clone();
            let state = state.clone();
            let connection_id = Arc::clone(&connection_id);
            let initiated = Arc::clone(&initiated);
            let terminated = Arc::clone(&terminated);
            let heartbeat_task = Arc::clone(&heartbeat_task);
            async move {
                let outcome = bmp::process_bmp_message::<NormalizedMemoryStore, S>(
                    Some(state),
                    sender.clone(),
                    socket,
                    &connection_id,
                    &mut bytes,
                )
                .await
                .with_context(|| format!("{socket}: failed processing BMP message"))?;

                match outcome {
                    BmpMessageOutcome::Initiated => {
                        if !initiated.swap(true, Ordering::AcqRel) {
                            let handle = spawn_router_heartbeat(
                                sender,
                                socket,
                                Arc::clone(&connection_id),
                                heartbeat_interval,
                            );
                            *heartbeat_task.lock().await = Some(handle);
                        }
                    }
                    BmpMessageOutcome::Terminated => {
                        terminated.store(true, Ordering::Release);
                        if let Some(handle) = heartbeat_task.lock().await.take() {
                            handle.abort();
                            let _ = handle.await;
                        }
                    }
                    BmpMessageOutcome::Continue => {}
                }

                Ok(())
            }
        },
    )
    .await;

    if let Some(handle) = heartbeat_task.lock().await.take() {
        handle.abort();
        let _ = handle.await;
    }

    if initiated.load(Ordering::Acquire) && !terminated.load(Ordering::Acquire) {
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
async fn read_session<R, F, Fut>(
    reader: &mut R,
    socket: std::net::SocketAddr,
    max_frame_size: usize,
    frame_timeout: Duration,
    idle_timeout: Option<Duration>,
    mut on_frame: F,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    F: FnMut(Bytes) -> Fut,
    Fut: Future<Output = Result<()>>,
{
    let mut next = match timeout(
        frame_timeout,
        read_frame(reader, max_frame_size, frame_timeout, None),
    )
    .await
    {
        Ok(next) => next?,
        Err(_) => {
            metrics::READ_TIMEOUTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            anyhow::bail!("no complete BMP message within {frame_timeout:?} of connecting");
        }
    };
    if let NextFrame::Frame(bytes) = &next
        && bytes[5] != BMP_INITIATION_MESSAGE_TYPE
    {
        warn!(
            "BMP session {socket} sent message type {} before Initiation; closing session",
            bytes[5]
        );
        return Ok(());
    }
    loop {
        match next {
            NextFrame::Frame(bytes) => on_frame(bytes).await?,
            NextFrame::Closed => return Ok(()),
            NextFrame::Idle(idle) => {
                info!("BMP session {socket} sent nothing for {idle:?}; closing idle session");
                return Ok(());
            }
        }
        next = read_frame(reader, max_frame_size, frame_timeout, idle_timeout).await?;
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

fn path_to_string(path: &Path) -> Result<&str> {
    path.to_str()
        .ok_or_else(|| anyhow::anyhow!("config path contains non-UTF-8 characters"))
}

#[cfg(test)]
mod tests;
