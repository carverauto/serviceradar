mod bmp;
mod config;
mod metrics;
mod model;
mod publisher;

use crate::bmp::{BmpMessageOutcome, NormalizedMemoryStore};
use crate::config::Config;
use crate::publisher::{BmpEventSender, Publisher};
use anyhow::{Context, Result};
use arancini_lib::sender::UpdateSender;
use arancini_lib::state::new_state;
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
    let state = new_state(NormalizedMemoryStore::new());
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
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    #[tokio::test]
    async fn listener_drops_excess_sessions_and_recovers_capacity() {
        let listener = Arc::new(TcpListener::bind("127.0.0.1:0").await.unwrap());
        let address = listener.local_addr().unwrap();
        let sessions = Arc::new(Semaphore::new(2));
        let _client1 = TcpStream::connect(address).await.unwrap();
        let first = accept_session(&listener, &sessions).await;
        let _client2 = TcpStream::connect(address).await.unwrap();
        let second = accept_session(&listener, &sessions).await;
        let accept = {
            let listener = listener.clone();
            let sessions = sessions.clone();
            tokio::spawn(async move { accept_session(&listener, &sessions).await })
        };
        let mut excess = TcpStream::connect(address).await.unwrap();
        let mut byte = [0];
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(1), excess.read(&mut byte))
                .await
                .unwrap()
                .unwrap(),
            0
        );
        drop(first);
        let _client3 = TcpStream::connect(address).await.unwrap();
        let recovered = tokio::time::timeout(Duration::from_secs(1), accept)
            .await
            .unwrap()
            .unwrap();
        drop(second);
        drop(recovered);
        assert_eq!(sessions.available_permits(), 2);
    }

    #[tokio::test]
    async fn accepted_sessions_enable_tcp_keepalive() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let sessions = Arc::new(Semaphore::new(1));
        let _client = TcpStream::connect(listener.local_addr().unwrap())
            .await
            .unwrap();
        let (stream, _, _permit) = accept_session(&listener, &sessions).await;
        let socket = socket2::SockRef::from(&stream);
        assert!(socket.keepalive().unwrap());
        assert_eq!(
            socket.tcp_keepalive_time().unwrap(),
            Duration::from_secs(60)
        );
        assert_eq!(
            socket.tcp_keepalive_interval().unwrap(),
            Duration::from_secs(15)
        );
        assert_eq!(socket.tcp_keepalive_retries().unwrap(), 4);
    }

    const FRAME_TIMEOUT: Duration = Duration::from_secs(30);
    /// Longer than both the frame deadline and a 600 s statistics interval.
    const LONG_SILENCE: Duration = Duration::from_secs(3600);

    fn bmp_frame(msg_type: u8, body: &[u8]) -> Vec<u8> {
        let mut frame = vec![3];
        let length = (BMP_COMMON_HEADER_LEN + body.len()) as u32;
        frame.extend_from_slice(&length.to_be_bytes());
        frame.push(msg_type);
        frame.extend_from_slice(body);
        frame
    }

    /// RFC 7854 section 4.3: an Initiation carries both sysDescr (type 1) and
    /// sysName (type 2) information TLVs.
    fn initiation_frame() -> Vec<u8> {
        let mut tlvs = Vec::new();
        for (tlv_type, value) in [
            (1u16, &b"Example BMP router"[..]),
            (2, b"router01.example.com"),
        ] {
            tlvs.extend_from_slice(&tlv_type.to_be_bytes());
            tlvs.extend_from_slice(&(value.len() as u16).to_be_bytes());
            tlvs.extend_from_slice(value);
        }
        bmp_frame(4, &tlvs)
    }

    /// Fails with `what` instead of hanging when an expected outcome never arrives.
    async fn within<T>(limit: Duration, what: &str, future: impl Future<Output = T>) -> T {
        tokio::time::timeout(limit, future)
            .await
            .unwrap_or_else(|_| panic!("{what} did not happen within {limit:?}"))
    }

    fn expect_frame(next: NextFrame) -> Bytes {
        match next {
            NextFrame::Frame(bytes) => bytes,
            other => panic!("expected a frame, got {other:?}"),
        }
    }

    #[tokio::test(start_paused = true)]
    async fn silent_new_connection_closes_at_the_frame_deadline_and_releases_its_slot() {
        let sessions = Arc::new(Semaphore::new(1));
        let permit = Arc::clone(&sessions).try_acquire_owned().unwrap();
        let (_tx, mut rx) = tokio::io::duplex(64);
        let peer = "192.0.2.1:179".parse().unwrap();
        let connected = Instant::now();
        let session = tokio::spawn(async move {
            let _permit = permit;
            let result = read_session(&mut rx, peer, 256, FRAME_TIMEOUT, None, |_| async {
                Ok(())
            })
            .await;
            (result, Instant::now())
        });
        let (result, closed_at) = within(
            FRAME_TIMEOUT * 2,
            "closing a silent new connection",
            session,
        )
        .await
        .unwrap();
        assert!(result.is_err(), "a silent connection held its session slot");
        assert_eq!(closed_at - connected, FRAME_TIMEOUT);
        assert_eq!(sessions.available_permits(), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn established_session_outlives_frame_deadline_and_dispatches_the_next_message() {
        let (mut tx, mut rx) = tokio::io::duplex(1024);
        let peer = "192.0.2.1:179".parse().unwrap();
        tx.write_all(&initiation_frame()).await.unwrap();
        let (frames_tx, mut frames) = tokio::sync::mpsc::unbounded_channel();
        let session = tokio::spawn(async move {
            read_session(&mut rx, peer, 1024, FRAME_TIMEOUT, None, |bytes| {
                frames_tx.send(bytes).unwrap();
                async { Ok(()) }
            })
            .await
        });
        let initiation = within(FRAME_TIMEOUT, "dispatching the Initiation", frames.recv()).await;
        assert_eq!(&initiation.unwrap()[..], &initiation_frame()[..]);
        tokio::time::sleep(LONG_SILENCE).await;
        assert!(
            !session.is_finished(),
            "an established idle session was closed"
        );
        // Statistics Report: zeroed per-peer header, no counters.
        let stats = bmp_frame(1, &[0; 46]);
        tx.write_all(&stats).await.unwrap();
        let next = within(
            FRAME_TIMEOUT,
            "dispatching the message after idling",
            frames.recv(),
        )
        .await;
        assert_eq!(&next.unwrap()[..], &stats[..]);
        drop(tx);
        within(FRAME_TIMEOUT, "closing the session", session)
            .await
            .unwrap()
            .unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn session_that_does_not_start_with_initiation_closes_before_dispatch() {
        let (mut tx, mut rx) = tokio::io::duplex(1024);
        let peer = "192.0.2.1:179".parse().unwrap();
        tx.write_all(&bmp_frame(1, &[0; 46])).await.unwrap();
        tx.write_all(&initiation_frame()).await.unwrap();
        let mut dispatched = 0;
        let result = within(
            FRAME_TIMEOUT * 2,
            "closing a session that did not start with Initiation",
            read_session(&mut rx, peer, 1024, FRAME_TIMEOUT, None, |_| {
                dispatched += 1;
                async { Ok(()) }
            }),
        )
        .await;
        assert!(result.is_ok(), "{result:?}");
        assert_eq!(dispatched, 0);
    }

    #[tokio::test(start_paused = true)]
    async fn configured_idle_timeout_closes_silent_session_without_error() {
        let (_tx, mut rx) = tokio::io::duplex(64);
        let idle = Duration::from_secs(600);
        let started = Instant::now();
        let next = within(
            idle * 2,
            "the idle timeout",
            read_frame(&mut rx, 256, FRAME_TIMEOUT, Some(idle)),
        )
        .await
        .unwrap();
        assert!(matches!(next, NextFrame::Idle(d) if d == idle), "{next:?}");
        assert_eq!(started.elapsed(), idle);
    }

    #[tokio::test(start_paused = true)]
    async fn established_session_closes_without_error_at_the_configured_idle_timeout() {
        let (mut tx, mut rx) = tokio::io::duplex(1024);
        let peer = "192.0.2.1:179".parse().unwrap();
        let idle = Duration::from_secs(600);
        tx.write_all(&initiation_frame()).await.unwrap();
        let connected = Instant::now();
        let mut dispatched = 0;
        let result = within(
            idle * 2,
            "closing an idle established session",
            read_session(&mut rx, peer, 1024, FRAME_TIMEOUT, Some(idle), |_| {
                dispatched += 1;
                async { Ok(()) }
            }),
        )
        .await;
        assert!(result.is_ok(), "{result:?}");
        assert_eq!(dispatched, 1);
        assert_eq!(connected.elapsed(), idle);
        drop(tx);
    }

    /// The frame deadline starts at the first byte, however long the session idled first.
    #[tokio::test(start_paused = true)]
    async fn stalled_frames_expire_at_the_frame_deadline_after_idling() {
        for partial in [&[3, 0, 0][..], &[3, 0, 0, 1, 0, 0, 1][..]] {
            let (mut tx, mut rx) = tokio::io::duplex(64);
            let read = tokio::spawn(async move {
                let result = read_frame(&mut rx, 256, FRAME_TIMEOUT, None).await;
                (result, Instant::now())
            });
            tokio::time::sleep(LONG_SILENCE).await;
            tx.write_all(partial).await.unwrap();
            let stalled_at = Instant::now();
            let (result, closed_at) = within(FRAME_TIMEOUT * 2, "expiring a stalled frame", read)
                .await
                .unwrap();
            assert!(
                result
                    .unwrap_err()
                    .to_string()
                    .contains("deadline exceeded"),
                "{partial:?}"
            );
            assert_eq!(closed_at - stalled_at, FRAME_TIMEOUT, "{partial:?}");
        }
    }

    #[tokio::test]
    async fn reads_exact_frames_and_rejects_lengths_before_waiting_for_body() {
        let (mut tx, mut rx) = tokio::io::duplex(64);
        tx.write_all(&[3, 0, 0, 0, 6, 4, 3, 0, 0, 0, 6, 5])
            .await
            .unwrap();
        for kind in [4, 5] {
            let frame = read_frame(&mut rx, 64, Duration::from_secs(1), None)
                .await
                .unwrap();
            assert_eq!(&expect_frame(frame)[..], &[3, 0, 0, 0, 6, kind]);
        }
        tx.write_all(&[3, 0, 0, 0, 65, 0]).await.unwrap();
        assert!(
            read_frame(&mut rx, 64, Duration::from_secs(1), None)
                .await
                .is_err()
        );
        let mut oversized = vec![3];
        oversized.extend_from_slice(&((BMP_DECODE_FRAME_LIMIT + 1) as u32).to_be_bytes());
        oversized.push(4); // Initiation TLVs are bounded before parser allocation.
        tx.write_all(&oversized).await.unwrap();
        assert!(
            read_frame(&mut rx, 16 * 1024 * 1024, Duration::from_secs(1), None)
                .await
                .is_err()
        );
        drop(tx);
        assert!(matches!(
            read_frame(&mut rx, 64, Duration::from_secs(1), None)
                .await
                .unwrap(),
            NextFrame::Closed
        ));
    }

    /// One absolute deadline runs from the first byte, however steadily bytes keep arriving.
    #[tokio::test(start_paused = true)]
    async fn trickling_frames_expire_at_the_frame_deadline_from_the_first_byte() {
        let (mut tx, mut rx) = tokio::io::duplex(64);
        let read = tokio::spawn(async move {
            let result = read_frame(&mut rx, 256, FRAME_TIMEOUT, None).await;
            (result, Instant::now())
        });
        let first_byte = Instant::now();
        // The header of a 256-byte frame completes 5 s in; body bytes follow every 10 s.
        for byte in [3, 0, 0, 1, 0, 0] {
            tx.write_all(&[byte]).await.unwrap();
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        for _ in 0..8 {
            if tx.write_all(&[0]).await.is_err() {
                break;
            }
            tokio::time::sleep(Duration::from_secs(10)).await;
        }
        let (result, closed_at) = within(FRAME_TIMEOUT * 4, "expiring a trickling frame", read)
            .await
            .unwrap();
        assert!(
            result
                .unwrap_err()
                .to_string()
                .contains("deadline exceeded")
        );
        assert_eq!(closed_at - first_byte, FRAME_TIMEOUT);
    }

    #[derive(Clone)]
    struct SessionTestSink {
        updates: tokio::sync::mpsc::UnboundedSender<arancini_lib::update::Update>,
        peers: tokio::sync::mpsc::UnboundedSender<(std::net::IpAddr, model::PeerEventPayload)>,
        routers: tokio::sync::mpsc::UnboundedSender<(std::net::IpAddr, model::RouterEventPayload)>,
    }

    impl UpdateSender for SessionTestSink {
        fn send<'a>(
            &'a self,
            update: arancini_lib::update::Update,
        ) -> std::pin::Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
            Box::pin(async move {
                self.updates
                    .send(update)
                    .map_err(|err| anyhow::anyhow!("{err}"))
            })
        }
    }

    impl BmpEventSender for SessionTestSink {
        fn send_peer_event<'a>(
            &'a self,
            router_addr: std::net::IpAddr,
            event: model::PeerEventPayload,
        ) -> std::pin::Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
            Box::pin(async move {
                self.peers
                    .send((router_addr, event))
                    .map_err(|err| anyhow::anyhow!("{err}"))
            })
        }

        fn send_router_event<'a>(
            &'a self,
            router_addr: std::net::IpAddr,
            event: model::RouterEventPayload,
        ) -> std::pin::Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
            Box::pin(async move {
                self.routers
                    .send((router_addr, event))
                    .map_err(|err| anyhow::anyhow!("{err}"))
            })
        }
    }

    struct SessionTestReceivers {
        _updates: tokio::sync::mpsc::UnboundedReceiver<arancini_lib::update::Update>,
        _peers: tokio::sync::mpsc::UnboundedReceiver<(std::net::IpAddr, model::PeerEventPayload)>,
        routers:
            tokio::sync::mpsc::UnboundedReceiver<(std::net::IpAddr, model::RouterEventPayload)>,
    }

    fn session_test_sink() -> (SessionTestSink, SessionTestReceivers) {
        let (updates_tx, updates_rx) = tokio::sync::mpsc::unbounded_channel();
        let (peers_tx, peers_rx) = tokio::sync::mpsc::unbounded_channel();
        let (routers_tx, routers_rx) = tokio::sync::mpsc::unbounded_channel();
        (
            SessionTestSink {
                updates: updates_tx,
                peers: peers_tx,
                routers: routers_tx,
            },
            SessionTestReceivers {
                _updates: updates_rx,
                _peers: peers_rx,
                routers: routers_rx,
            },
        )
    }

    #[tokio::test(start_paused = true)]
    async fn session_emits_connected_periodic_heartbeat_and_disconnected_with_same_connection_id() {
        let (mut tx, mut rx) = tokio::io::duplex(256);
        let socket: std::net::SocketAddr = "192.0.2.10:11019".parse().unwrap();
        let (sink, mut rx_all) = session_test_sink();
        let routers_rx = &mut rx_all.routers;

        let session = tokio::spawn(async move {
            run_connection_session(
                &mut rx,
                socket,
                256,
                FRAME_TIMEOUT,
                None,
                Duration::from_secs(30),
                sink,
            )
            .await
        });

        tx.write_all(&bmp_frame(BMP_INITIATION_MESSAGE_TYPE, &[]))
            .await
            .unwrap();
        let (_, connected) = within(
            Duration::from_secs(1),
            "receiving connected event",
            routers_rx.recv(),
        )
        .await
        .unwrap();
        assert_eq!(connected.router_addr, "192.0.2.10");
        assert_eq!(connected.state, "connected");
        assert_eq!(connected.event, "connected");
        assert!(!connected.connection_id.is_empty());

        // Advance time to trigger one liveness heartbeat repeating the same connection id.
        tokio::time::advance(Duration::from_secs(30)).await;
        let (_, heartbeat) = within(
            Duration::from_secs(1),
            "receiving liveness heartbeat",
            routers_rx.recv(),
        )
        .await
        .unwrap();
        assert_eq!(heartbeat.state, "connected");
        assert_eq!(heartbeat.event, "heartbeat");
        assert_eq!(heartbeat.connection_id, connected.connection_id);

        // Dropping the TCP peer emits a single disconnected event with the same connection id.
        drop(tx);
        within(Duration::from_secs(1), "closing session", session)
            .await
            .unwrap()
            .unwrap();
        let (_, disconnected) = routers_rx.try_recv().unwrap();
        assert_eq!(disconnected.state, "disconnected");
        assert_eq!(disconnected.event, "disconnected");
        assert_eq!(disconnected.connection_id, connected.connection_id);
        assert!(routers_rx.try_recv().is_err());
    }

    #[tokio::test]
    async fn termination_message_does_not_emit_duplicate_disconnected_on_eof() {
        let (mut tx, mut rx) = tokio::io::duplex(256);
        let socket: std::net::SocketAddr = "192.0.2.11:11019".parse().unwrap();
        let (sink, mut rx_all) = session_test_sink();
        let routers_rx = &mut rx_all.routers;

        tx.write_all(&bmp_frame(BMP_INITIATION_MESSAGE_TYPE, &[]))
            .await
            .unwrap();
        tx.write_all(&bmp_frame(5, &[])).await.unwrap();
        drop(tx);

        run_connection_session(
            &mut rx,
            socket,
            256,
            FRAME_TIMEOUT,
            None,
            Duration::from_secs(30),
            sink,
        )
        .await
        .unwrap();

        let (_, first) = routers_rx.try_recv().unwrap();
        let (_, second) = routers_rx.try_recv().unwrap();
        assert_eq!(first.event, "connected");
        assert_eq!(second.event, "disconnected");
        assert_eq!(first.connection_id, second.connection_id);
        assert!(routers_rx.try_recv().is_err());
    }

    #[tokio::test]
    async fn rejected_non_initiation_connection_emits_no_router_events() {
        let (mut tx, mut rx) = tokio::io::duplex(256);
        let socket: std::net::SocketAddr = "192.0.2.12:11019".parse().unwrap();
        let (sink, mut rx_all) = session_test_sink();
        let routers_rx = &mut rx_all.routers;

        tx.write_all(&bmp_frame(0, &[])).await.unwrap();
        drop(tx);

        run_connection_session(
            &mut rx,
            socket,
            256,
            FRAME_TIMEOUT,
            None,
            Duration::from_secs(30),
            sink,
        )
        .await
        .unwrap();

        assert!(routers_rx.try_recv().is_err());
    }
}
