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
        let result = SessionFrames::new(&mut rx, peer, 256, FRAME_TIMEOUT, None)
            .next()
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
        let mut reader = SessionFrames::new(&mut rx, peer, 1024, FRAME_TIMEOUT, None);
        while let Some(bytes) = reader.next().await? {
            frames_tx.send(bytes).unwrap();
        }
        Ok::<(), anyhow::Error>(())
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
    let result = within(
        FRAME_TIMEOUT * 2,
        "closing a session that did not start with Initiation",
        SessionFrames::new(&mut rx, peer, 1024, FRAME_TIMEOUT, None).next(),
    )
    .await;
    assert!(result.is_ok(), "{result:?}");
    assert!(result.unwrap().is_none());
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
    let result = within(idle * 2, "closing an idle established session", async {
        let mut reader = SessionFrames::new(&mut rx, peer, 1024, FRAME_TIMEOUT, Some(idle));
        assert!(reader.next().await?.is_some());
        reader.next().await
    })
    .await;
    assert!(result.is_ok(), "{result:?}");
    assert!(result.unwrap().is_none());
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

#[tokio::test]
async fn run_with_shutdown_stops_metrics_and_returns_while_connecting() {
    let probe = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let metrics_addr = probe.local_addr().unwrap();
    drop(probe);

    let mut cfg = Config::new("nats://192.0.2.10:4222");
    cfg.nats_tls_required = false;
    cfg.metrics_addr = metrics_addr.to_string();
    cfg.listen_addr = "127.0.0.1:0".to_owned();

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let task = tokio::spawn(run_with_shutdown(cfg, shutdown_rx));

    // Wait until the metrics listener is actually bound before signalling shutdown.
    within(Duration::from_secs(2), "metrics listener bind", async {
        loop {
            if TcpStream::connect(metrics_addr).await.is_ok() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;

    let _ = shutdown_tx.send(true);
    let res = within(Duration::from_secs(5), "run_with_shutdown exit", task)
        .await
        .unwrap();
    assert!(res.is_ok(), "expected clean shutdown, got: {res:?}");

    // The metrics port must be released once shutdown completes.
    let rebind = std::net::TcpListener::bind(metrics_addr);
    assert!(
        rebind.is_ok(),
        "metrics_addr {metrics_addr} still bound after shutdown"
    );
}

mod heartbeat;
