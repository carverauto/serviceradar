use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::{Arc, Condvar, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use async_nats::jetstream;
use async_nats::jetstream::consumer::{self, AckPolicy};
use async_nats::jetstream::stream;

use super::*;

fn publish_status_frame(
    port: u16,
    subject: &str,
    status_line: &str,
    extra_headers: &[(&str, &str)],
) {
    let mut header = format!("NATS/1.0 {status_line}\r\n");
    for (k, v) in extra_headers {
        header.push_str(k);
        header.push_str(": ");
        header.push_str(v);
        header.push_str("\r\n");
    }
    header.push_str("\r\n");
    let hdr_len = header.len();
    let frame = format!("HPUB {subject} {hdr_len} {hdr_len}\r\n{header}\r\n");

    let mut conn = TcpStream::connect(("127.0.0.1", port)).expect("connect raw nats");
    conn.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
    conn.set_write_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    conn.write_all(b"CONNECT {\"verbose\":false,\"pedantic\":false,\"headers\":true}\r\n")
        .unwrap();
    conn.write_all(frame.as_bytes()).unwrap();
    conn.write_all(b"PING\r\n").unwrap();
    conn.flush().unwrap();

    let mut reader = BufReader::new(conn);
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader.read_line(&mut line).expect("read PONG");
        assert!(n > 0, "connection closed before PONG");
        if line == "PONG\r\n" {
            break;
        }
    }
}

struct HoldState {
    prefix: Option<String>,
    remaining: usize,
    held: VecDeque<Vec<u8>>,
}

/// Transparent TCP relay between `async_nats::Client` and the real `nats-server`.
/// Preserves real stream subjects and real `$JS.ACK.*` reply subjects while
/// allowing tests to delay exact `MSG <subject>` frames until after a
/// `409 Batch Completed` control frame has been delivered and settled.
struct HoldStreamRelay {
    url: String,
    state: Arc<(Mutex<HoldState>, Condvar)>,
    pull_inboxes: mpsc::Receiver<String>,
    client_write: Arc<Mutex<Option<TcpStream>>>,
    upstream_shutdown: Arc<Mutex<Option<TcpStream>>>,
}

impl HoldStreamRelay {
    fn start(upstream_port: u16) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind relay");
        let port = listener.local_addr().unwrap().port();
        let state = Arc::new((
            Mutex::new(HoldState {
                prefix: None,
                remaining: 0,
                held: VecDeque::new(),
            }),
            Condvar::new(),
        ));
        let (inbox_tx, inbox_rx) = mpsc::channel();
        let client_write: Arc<Mutex<Option<TcpStream>>> = Arc::new(Mutex::new(None));
        let upstream_shutdown: Arc<Mutex<Option<TcpStream>>> = Arc::new(Mutex::new(None));

        let accept_state = Arc::clone(&state);
        let accept_client_write = Arc::clone(&client_write);
        let accept_upstream = Arc::clone(&upstream_shutdown);
        thread::spawn(move || {
            let Ok((client, _)) = listener.accept() else {
                return;
            };
            let _ = client.set_nodelay(true);
            let upstream =
                TcpStream::connect(("127.0.0.1", upstream_port)).expect("connect upstream");
            let _ = upstream.set_nodelay(true);

            let c_read = client.try_clone().unwrap();
            let c_write = client.try_clone().unwrap();
            let u_read = upstream.try_clone().unwrap();
            let u_write = upstream.try_clone().unwrap();
            *accept_client_write.lock().unwrap() = Some(c_write);
            *accept_upstream.lock().unwrap() = Some(upstream);

            // client -> upstream: observe pull request reply inboxes verbatim.
            thread::spawn(move || {
                let mut reader = BufReader::new(c_read);
                let mut writer = u_write;
                let mut line = String::new();
                loop {
                    line.clear();
                    let Ok(n) = reader.read_line(&mut line) else {
                        break;
                    };
                    if n == 0 {
                        break;
                    }
                    let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
                    let parts: Vec<&str> = trimmed.split(' ').collect();
                    if writer.write_all(line.as_bytes()).is_err() {
                        break;
                    }
                    let payload_len = match parts.as_slice() {
                        ["PUB", subject, reply, len] => {
                            if subject.starts_with("$JS.API.CONSUMER.MSG.NEXT.") {
                                let _ = inbox_tx.send((*reply).to_string());
                            }
                            len.parse::<usize>().ok()
                        }
                        ["PUB", _, len] => len.parse::<usize>().ok(),
                        ["HPUB", subject, reply, _, total_len] => {
                            if subject.starts_with("$JS.API.CONSUMER.MSG.NEXT.") {
                                let _ = inbox_tx.send((*reply).to_string());
                            }
                            total_len.parse::<usize>().ok()
                        }
                        ["HPUB", _, _, total_len] => total_len.parse::<usize>().ok(),
                        _ => None,
                    };
                    if let Some(len) = payload_len {
                        let mut buf = vec![0u8; len + 2];
                        if reader.read_exact(&mut buf).is_err() || writer.write_all(&buf).is_err() {
                            break;
                        }
                    }
                    let _ = writer.flush();
                }
            });

            // upstream -> client: optionally hold matching real MSG frames.
            thread::spawn(move || {
                let mut reader = BufReader::new(u_read);
                let mut line = String::new();
                loop {
                    line.clear();
                    let Ok(n) = reader.read_line(&mut line) else {
                        break;
                    };
                    if n == 0 {
                        break;
                    }
                    let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
                    let parts: Vec<&str> = trimmed.split(' ').collect();
                    let frame_len = match parts.as_slice() {
                        ["MSG", _, _, _, len] | ["MSG", _, _, len] => len.parse::<usize>().ok(),
                        ["HMSG", _, _, _, _, total_len] | ["HMSG", _, _, _, total_len] => {
                            total_len.parse::<usize>().ok()
                        }
                        _ => None,
                    };
                    let mut raw = line.as_bytes().to_vec();
                    if let Some(len) = frame_len {
                        let mut body = vec![0u8; len + 2];
                        if reader.read_exact(&mut body).is_err() {
                            break;
                        }
                        raw.extend_from_slice(&body);
                    }

                    let pass_through = {
                        let (lock, cvar) = &*accept_state;
                        let mut st = lock.lock().unwrap();
                        if st.remaining > 0
                            && st
                                .prefix
                                .as_deref()
                                .is_some_and(|prefix| line.starts_with(prefix))
                        {
                            st.remaining -= 1;
                            st.held.push_back(raw);
                            cvar.notify_all();
                            None
                        } else {
                            Some(raw)
                        }
                    };
                    let Some(raw) = pass_through else {
                        continue;
                    };
                    let mut guard = accept_client_write.lock().unwrap();
                    let Some(writer) = guard.as_mut() else {
                        break;
                    };
                    if writer.write_all(&raw).is_err() || writer.flush().is_err() {
                        break;
                    }
                }
            });
        });

        Self {
            url: format!("nats://127.0.0.1:{port}"),
            state,
            pull_inboxes: inbox_rx,
            client_write,
            upstream_shutdown,
        }
    }

    fn arm_hold(&self, prefix: &str, count: usize) {
        let (lock, _) = &*self.state;
        let mut st = lock.lock().unwrap();
        st.prefix = Some(prefix.to_string());
        st.remaining = count;
    }

    fn wait_held(&self, expected: usize, timeout: Duration) {
        let (lock, cvar) = &*self.state;
        let deadline = Instant::now() + timeout;
        let mut st = lock.lock().unwrap();
        while st.held.len() < expected {
            let wait = deadline.saturating_duration_since(Instant::now());
            assert!(
                !wait.is_zero(),
                "timed out waiting for {expected} held MSG frame(s), have {}",
                st.held.len()
            );
            let (guard, _) = cvar.wait_timeout(st, wait).unwrap();
            st = guard;
        }
    }

    fn release_one(&self) {
        let raw = {
            let (lock, _) = &*self.state;
            lock.lock()
                .unwrap()
                .held
                .pop_front()
                .expect("held frame available")
        };
        let mut guard = self.client_write.lock().unwrap();
        let writer = guard.as_mut().expect("relay client writer open");
        writer.write_all(&raw).unwrap();
        writer.flush().unwrap();
    }

    fn next_pull_inbox(&self) -> String {
        self.pull_inboxes
            .recv_timeout(Duration::from_secs(2))
            .expect("timed out waiting for pull request inbox")
    }
}

impl Drop for HoldStreamRelay {
    fn drop(&mut self) {
        if let Some(stream) = self.client_write.lock().unwrap().take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
        if let Some(stream) = self.upstream_shutdown.lock().unwrap().take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }
}

async fn recv_late_ok(session: &mut jetstream_pull::PullSession) -> jetstream_pull::PulledMessage {
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if let Some(msg) = session
            .next_message_timeout(Duration::from_millis(50))
            .await
            .unwrap()
        {
            return msg;
        }
        assert!(
            Instant::now() < deadline,
            "late OK message after settlement was dropped (has_active_pull={}, last_settlement={:?})",
            session.capacity().has_active_pull(),
            session.last_settlement()
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn batch_completed_settles_without_server_terminated_and_delivers_late_ok() {
    let Some(nats) = start_nats().await else {
        return;
    };
    let s = create_stream_and_durable(
        &nats.js,
        "BATCH409",
        "batch409.>",
        "writer-batch409",
        Duration::from_secs(30),
    )
    .await;
    for payload in ["late-0", "late-1"] {
        nats.js
            .publish("batch409.a", payload.into())
            .await
            .unwrap()
            .await
            .unwrap();
    }

    let relay = HoldStreamRelay::start(nats.port);
    let client = async_nats::connect(&relay.url).await.unwrap();
    let js = jetstream::new(client.clone());
    let cfg = PullConfig {
        max_messages: 8,
        max_bytes: 1024 * 1024,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let binder = BindOnlyConsumer::new(js, "BATCH409", "writer-batch409", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    // Case 1: 409 Batch Completed with Nats-Pending-Messages: 0 -> BatchComplete.
    relay.arm_hold("MSG batch409.", 1);
    session.pull(1, 65_536).await.unwrap().unwrap();
    let inbox_1 = relay.next_pull_inbox();
    relay.wait_held(1, Duration::from_secs(2));
    publish_status_frame(
        nats.port,
        &inbox_1,
        "409 Batch Completed",
        &[("Nats-Pending-Messages", "0"), ("Nats-Pending-Bytes", "0")],
    );

    assert!(
        session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .is_none()
    );
    assert!(!session.capacity().has_active_pull());
    assert_eq!(
        session.last_settlement().unwrap().reason,
        PullSettlementReason::BatchComplete
    );

    // Late real JetStream OK arrives after pull settlement on the persistent subscriber.
    tokio::time::sleep(Duration::from_millis(50)).await;
    relay.release_one();
    let got_0 = recv_late_ok(&mut session).await;
    assert_eq!(got_0.message.subject.as_str(), "batch409.a");
    assert_eq!(got_0.message.payload.as_ref(), b"late-0");

    // Case 2: 409 Batch Completed with pending messages and 0 pending bytes -> ByteBudgetExhausted.
    relay.arm_hold("MSG batch409.", 1);
    session.pull(2, 65_536).await.unwrap().unwrap();
    let inbox_2 = relay.next_pull_inbox();
    relay.wait_held(1, Duration::from_secs(2));
    publish_status_frame(
        nats.port,
        &inbox_2,
        "409 Batch Completed",
        &[("Nats-Pending-Messages", "1"), ("Nats-Pending-Bytes", "0")],
    );

    assert!(
        session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .is_none()
    );
    assert!(!session.capacity().has_active_pull());
    assert_eq!(
        session.last_settlement().unwrap().reason,
        PullSettlementReason::ByteBudgetExhausted
    );

    tokio::time::sleep(Duration::from_millis(50)).await;
    relay.release_one();
    let deadline = Instant::now() + Duration::from_secs(2);
    while session.buffered_usage().0 == 0 {
        session.drain_ready();
        if session.buffered_usage().0 > 0 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "drain_ready did not buffer late OK after ByteBudgetExhausted"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(
        session.last_settlement().unwrap().reason,
        PullSettlementReason::ByteBudgetExhausted
    );
    let got_1 = session
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("buffered late OK must be returned");
    assert_eq!(got_1.message.subject.as_str(), "batch409.a");
    assert_eq!(got_1.message.payload.as_ref(), b"late-1");

    let mut batcher = session.create_ack_batcher();
    session.mark_settled(&got_0.handle);
    session.mark_settled(&got_1.handle);
    batcher.queue_ack(got_0.handle);
    batcher.queue_ack(got_1.handle);
    batcher.flush().await.unwrap();
    client.flush().await.unwrap();

    let mut cinfo = s
        .get_consumer::<consumer::pull::Config>("writer-batch409")
        .await
        .unwrap();
    let info = cinfo.info().await.unwrap();
    assert_eq!(info.num_ack_pending, 0);
    assert_eq!(info.num_pending, 0);
    assert_eq!(info.num_redelivered, 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stale_control_frames_for_previous_inbox_do_not_settle_active_pull() {
    let Some(nats) = start_nats().await else {
        return;
    };
    let s = create_stream_and_durable(
        &nats.js,
        "STALE_CTRL",
        "stale_ctrl.>",
        "writer-stale-ctrl",
        Duration::from_secs(30),
    )
    .await;

    let relay = HoldStreamRelay::start(nats.port);
    let client = async_nats::connect(&relay.url).await.unwrap();
    let js = jetstream::new(client.clone());
    let cfg = PullConfig {
        max_messages: 8,
        max_bytes: 1024 * 1024,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let binder = BindOnlyConsumer::new(js, "STALE_CTRL", "writer-stale-ctrl", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    // Pull #1 settles via 409 Batch Completed.
    session.pull(1, 65_536).await.unwrap().unwrap();
    let inbox_1 = relay.next_pull_inbox();
    publish_status_frame(
        nats.port,
        &inbox_1,
        "409 Batch Completed",
        &[("Nats-Pending-Messages", "0"), ("Nats-Pending-Bytes", "0")],
    );
    assert!(
        session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .is_none()
    );

    // Pull #2 must reuse the same persistent wildcard prefix with a new inbox suffix.
    session.pull(1, 65_536).await.unwrap().unwrap();
    let inbox_2 = relay.next_pull_inbox();
    assert_ne!(inbox_1, inbox_2);
    let (p1, seq1) = inbox_1
        .rsplit_once('.')
        .expect("inbox_1 must carry sequence suffix");
    let (p2, seq2) = inbox_2
        .rsplit_once('.')
        .expect("inbox_2 must carry sequence suffix");
    assert_eq!(
        p1, p2,
        "expected sequential pulls to share one persistent inbox prefix: {inbox_1} vs {inbox_2}"
    );
    assert!(
        p1.contains('.'),
        "persistent inbox prefix must include session token: {p1}"
    );
    assert_ne!(seq1, seq2);
    let initial_activity = session.capacity().active_pull().unwrap().last_activity;

    tokio::time::sleep(Duration::from_millis(50)).await;
    for status in [
        "100 Idle Heartbeat",
        "408 Request Timeout",
        "404 No Messages",
        "409 Batch Completed",
        "409 Consumer Deleted",
    ] {
        publish_status_frame(nats.port, &inbox_1, status, &[]);
    }

    assert!(
        session
            .next_message_timeout(Duration::from_millis(150))
            .await
            .unwrap()
            .is_none()
    );
    let active = session
        .capacity()
        .active_pull()
        .expect("stale control frames must not settle active pull");
    assert_eq!(
        active.last_activity, initial_activity,
        "stale 100 Idle Heartbeat must not refresh active pull"
    );

    // Pull #2 still receives its own real JetStream message cleanly.
    nats.js
        .publish("stale_ctrl.a", "fresh-2".into())
        .await
        .unwrap()
        .await
        .unwrap();
    let got = session
        .next_message_timeout(Duration::from_secs(2))
        .await
        .unwrap()
        .expect("active pull must deliver its message");
    assert_eq!(got.message.payload.as_ref(), b"fresh-2");

    let mut batcher = session.create_ack_batcher();
    session.mark_settled(&got.handle);
    batcher.queue_ack(got.handle);
    batcher.flush().await.unwrap();
    client.flush().await.unwrap();

    let mut cinfo = s
        .get_consumer::<consumer::pull::Config>("writer-stale-ctrl")
        .await
        .unwrap();
    let info = cinfo.info().await.unwrap();
    assert_eq!(info.num_ack_pending, 0);
    assert_eq!(info.num_redelivered, 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn late_ok_after_early_settlement_and_overlapping_pull_are_both_delivered() {
    let Some(nats) = start_nats().await else {
        return;
    };
    let s = create_stream_and_durable(
        &nats.js,
        "LATE_OVERLAP",
        "late_overlap.>",
        "writer-late-overlap",
        Duration::from_secs(30),
    )
    .await;
    for payload in ["m1", "m2"] {
        nats.js
            .publish("late_overlap.a", payload.into())
            .await
            .unwrap()
            .await
            .unwrap();
    }

    let relay = HoldStreamRelay::start(nats.port);
    let client = async_nats::connect(&relay.url).await.unwrap();
    let js = jetstream::new(client.clone());
    let cfg = PullConfig {
        max_messages: 8,
        max_bytes: 1024 * 1024,
        expires: Duration::from_secs(5),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let binder = BindOnlyConsumer::new(js, "LATE_OVERLAP", "writer-late-overlap", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    // Pull #1 settles early via 409 Batch Completed while real m1 is held in transit.
    relay.arm_hold("MSG late_overlap.", 2);
    session.pull(1, 65_536).await.unwrap().unwrap();
    let inbox_1 = relay.next_pull_inbox();
    relay.wait_held(1, Duration::from_secs(2));
    publish_status_frame(
        nats.port,
        &inbox_1,
        "409 Batch Completed",
        &[("Nats-Pending-Messages", "0"), ("Nats-Pending-Bytes", "0")],
    );
    assert!(
        session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .is_none()
    );

    // Pull #2 starts before m1 arrives; m2 is also held in transit.
    session.pull(1, 65_536).await.unwrap().unwrap();
    let _inbox_2 = relay.next_pull_inbox();
    relay.wait_held(2, Duration::from_secs(2));

    // Delayed m1 arrives while pull #2 is active (or right after the broker's
    // own 409 Batch Completed for pull #2 arrives first): neither m1 nor m2 is
    // dropped, and pull #2 settles as BatchComplete rather than ServerTerminated.
    relay.release_one();
    let got_1 = recv_late_ok(&mut session).await;
    assert_eq!(got_1.message.payload.as_ref(), b"m1");
    assert!(!session.capacity().has_active_pull());
    assert_eq!(
        session.last_settlement().unwrap().reason,
        PullSettlementReason::BatchComplete
    );

    // m2 arrives after pull #2 settled locally and is still delivered.
    relay.release_one();
    let got_2 = recv_late_ok(&mut session).await;
    assert_eq!(got_2.message.payload.as_ref(), b"m2");

    let mut batcher = session.create_ack_batcher();
    session.mark_settled(&got_1.handle);
    session.mark_settled(&got_2.handle);
    batcher.queue_ack(got_1.handle);
    batcher.queue_ack(got_2.handle);
    batcher.flush().await.unwrap();
    client.flush().await.unwrap();

    let mut cinfo = s
        .get_consumer::<consumer::pull::Config>("writer-late-overlap")
        .await
        .unwrap();
    let info = cinfo.info().await.unwrap();
    assert_eq!(info.num_ack_pending, 0);
    assert_eq!(info.num_pending, 0);
    assert_eq!(info.num_redelivered, 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn persistent_inbox_delivers_all_messages_across_sequential_pulls() {
    let Some(nats) = start_nats().await else {
        return;
    };

    let s = nats
        .js
        .create_stream(stream::Config {
            name: "SEQ_PULLS".to_string(),
            subjects: vec!["seq_pulls.>".to_string()],
            ..Default::default()
        })
        .await
        .unwrap();
    s.create_consumer(consumer::pull::Config {
        durable_name: Some("writer-seq-pulls".to_string()),
        ack_policy: AckPolicy::Explicit,
        ack_wait: Duration::from_secs(1),
        backoff: vec![Duration::from_secs(1), Duration::from_secs(2)],
        max_deliver: -1,
        ..Default::default()
    })
    .await
    .unwrap();

    let expected: Vec<String> = (0..40).map(|i| format!("msg-{i:02}")).collect();
    for payload in &expected {
        nats.js
            .publish("seq_pulls.a", payload.clone().into())
            .await
            .unwrap()
            .await
            .unwrap();
    }

    let cfg = PullConfig {
        max_messages: 256,
        max_bytes: 1024 * 1024,
        expires: Duration::from_secs(3),
        idle_heartbeat: Duration::from_secs(1),
        ..Default::default()
    };
    let binder =
        BindOnlyConsumer::new(nats.js.clone(), "SEQ_PULLS", "writer-seq-pulls", cfg).unwrap();
    let mut session = binder.into_session_with_retry(false).await.unwrap();

    let mut received = Vec::new();
    // 10 single-message pulls with max_bytes=65536 (the idle probe shape).
    for _ in 0..10 {
        session.pull(1, 65_536).await.unwrap().unwrap();
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("single-message pull must deliver");
        received.push(String::from_utf8(msg.message.payload.to_vec()).unwrap());
        let mut batcher = session.create_ack_batcher();
        session.mark_settled(&msg.handle);
        batcher.queue_ack(msg.handle);
        batcher.flush().await.unwrap();
    }

    // Drain remaining 30 messages with batch=256.
    session.pull(256, 1024 * 1024).await.unwrap().unwrap();
    let mut batcher = session.create_ack_batcher();
    for _ in 0..30 {
        let msg = session
            .next_message_timeout(Duration::from_secs(2))
            .await
            .unwrap()
            .expect("batch pull must deliver all remaining messages");
        received.push(String::from_utf8(msg.message.payload.to_vec()).unwrap());
        session.mark_settled(&msg.handle);
        batcher.queue_ack(msg.handle);
    }
    batcher.flush().await.unwrap();
    nats.client.flush().await.unwrap();

    received.sort();
    assert_eq!(received, expected);

    let mut cinfo = s
        .get_consumer::<consumer::pull::Config>("writer-seq-pulls")
        .await
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let info = cinfo.info().await.unwrap();
        if info.num_ack_pending == 0 && info.num_pending == 0 {
            assert_eq!(info.num_redelivered, 0);
            break;
        }
        assert!(
            Instant::now() < deadline,
            "leftover pending messages: ack_pending={} pending={} redelivered={}",
            info.num_ack_pending,
            info.num_pending,
            info.num_redelivered
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}
