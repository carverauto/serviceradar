use super::*;
use snmp_trap::Batcher;
use std::net::{IpAddr, Ipv4Addr};
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;

struct RecordedPublish {
    msg_id: String,
}

struct FakeTransport {
    fail: AtomicBool,
    published: Mutex<Vec<RecordedPublish>>,
}

impl FakeTransport {
    fn new(fail: bool) -> Self {
        Self {
            fail: AtomicBool::new(fail),
            published: Mutex::new(Vec::new()),
        }
    }
}

impl BatchTransport for FakeTransport {
    fn publish(
        &self,
        _subject: String,
        msg_id: String,
        _payload: Bytes,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + '_>> {
        let should_fail = self.fail.load(Ordering::Relaxed);
        Box::pin(async move {
            if should_fail {
                anyhow::bail!("broker unreachable");
            }
            self.published
                .lock()
                .unwrap()
                .push(RecordedPublish { msg_id });
            Ok(())
        })
    }
}

fn make_batch_id(batcher: &mut Batcher, ip: Ipv4Addr, payload: &[u8]) -> (BatchId, Block) {
    let addr = IpAddr::V4(ip);
    let id = batcher.push(addr, payload, Duration::ZERO);
    batcher.seal_all();
    (id, Block::of(addr))
}

#[tokio::test]
async fn spools_on_broker_outage_and_replays_oldest_first_before_newer() {
    let mut batcher = Batcher::new();
    let dir = tempfile::tempdir().unwrap();
    let spool = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
    let transport = Arc::new(FakeTransport::new(true));
    let metrics = Arc::new(Metrics::default());
    let (tx, rx) = mpsc::channel(16);
    let (out_tx, mut out_rx) = mpsc::unbounded_channel();

    let handle = tokio::spawn(run_publisher(
        transport.clone(),
        spool,
        metrics.clone(),
        rx,
        out_tx,
        true,
    ));

    let ip = Ipv4Addr::new(192, 0, 2, 10);
    let (id1, block) = make_batch_id(&mut batcher, ip, b"one");
    let (id2, _) = make_batch_id(&mut batcher, ip, b"two");
    let subject = snmp_trap::trap_subject("site01", block);

    tx.send(PendingBatch {
        inform_deadline: None,
        batch_id: id1,
        block,
        subject: subject.clone(),
        msg_id: "msg-1".into(),
        records: 1,
        payload: Bytes::from_static(b"first"),
    })
    .await
    .unwrap();
    tx.send(PendingBatch {
        inform_deadline: None,
        batch_id: id2,
        block,
        subject: subject.clone(),
        msg_id: "msg-2".into(),
        records: 1,
        payload: Bytes::from_static(b"second"),
    })
    .await
    .unwrap();

    // Both must be marked Stored only after spooling succeeds.
    let o1 = out_rx.recv().await.unwrap();
    let o2 = out_rx.recv().await.unwrap();
    assert_ne!(id1, id2);
    for id in [id1, id2] {
        assert!([o1, o2].contains(&BatchOutcome::Stored(id)));
    }
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 2);

    // Broker comes back: spooled batches replay FIFO before newer batches.
    transport.fail.store(false, Ordering::Relaxed);
    let (id3, _) = make_batch_id(&mut batcher, ip, b"three");
    tx.send(PendingBatch {
        inform_deadline: None,
        batch_id: id3,
        block,
        subject,
        msg_id: "msg-3".into(),
        records: 1,
        payload: Bytes::from_static(b"third"),
    })
    .await
    .unwrap();
    drop(tx);
    handle.await.unwrap();

    let published = transport.published.lock().unwrap();
    let ids: Vec<&str> = published.iter().map(|p| p.msg_id.as_str()).collect();
    assert_eq!(ids, vec!["msg-1", "msg-2", "msg-3"]);
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 0);
    assert_eq!(metrics.replayed.load(Ordering::Relaxed), 3);
}

#[tokio::test]
async fn corrupt_spooled_head_is_quarantined_and_live_delivery_continues() {
    let mut batcher = Batcher::new();
    let dir = tempfile::tempdir().unwrap();
    let ip = Ipv4Addr::new(192, 0, 2, 12);
    let (id1, block) = make_batch_id(&mut batcher, ip, b"live-after-corrupt");
    let idx = block.as_u8();
    let subject = snmp_trap::trap_subject("site01", block);

    let mut spool = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
    spool
        .enqueue(
            idx,
            &SpooledBatch {
                block,
                subject: subject.clone(),
                msg_id: "corrupt-head".into(),
                records: 1,
                payload: Bytes::from_static(b"payload"),
            },
        )
        .unwrap();
    let block_dir = dir.path().join("spool").join(format!("b{idx:03}"));
    let head = std::fs::read_dir(&block_dir)
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    let mut raw = std::fs::read(&head).unwrap();
    raw[5] = 0;
    std::fs::write(&head, &raw).unwrap();

    let transport = Arc::new(FakeTransport::new(false));
    let metrics = Arc::new(Metrics::default());
    let (tx, rx) = mpsc::channel(4);
    let (out_tx, mut out_rx) = mpsc::unbounded_channel();

    let handle = tokio::spawn(run_publisher(
        transport.clone(),
        spool,
        metrics.clone(),
        rx,
        out_tx,
        true,
    ));

    tx.send(PendingBatch {
        inform_deadline: None,
        batch_id: id1,
        block,
        subject,
        msg_id: "live-msg".into(),
        records: 1,
        payload: Bytes::from_static(b"valid-otlp"),
    })
    .await
    .unwrap();
    drop(tx);
    handle.await.unwrap();

    assert_eq!(out_rx.recv().await, Some(BatchOutcome::Stored(id1)));
    let published = transport.published.lock().unwrap();
    let ids: Vec<&str> = published.iter().map(|p| p.msg_id.as_str()).collect();
    assert_eq!(ids, vec!["live-msg"]);
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 0);
    let quarantined = dir
        .path()
        .join("spool")
        .join("quarantine")
        .join(format!("b{idx:03}"))
        .join(head.file_name().unwrap());
    assert!(quarantined.exists());
}

#[tokio::test]
async fn full_spool_during_outage_reports_lost_for_inform() {
    let mut batcher = Batcher::new();
    let dir = tempfile::tempdir().unwrap();
    // Tiny spool so fallback write fails.
    let spool = DiskSpool::open(dir.path(), 8).unwrap();
    let transport = Arc::new(FakeTransport::new(true));
    let metrics = Arc::new(Metrics::default());
    let (tx, rx) = mpsc::channel(4);
    let (out_tx, mut out_rx) = mpsc::unbounded_channel();

    let handle = tokio::spawn(run_publisher(
        transport,
        spool,
        metrics.clone(),
        rx,
        out_tx,
        true,
    ));

    let (id, block) = make_batch_id(&mut batcher, Ipv4Addr::new(192, 0, 2, 11), b"x");
    tx.send(PendingBatch {
        inform_deadline: None,
        batch_id: id,
        block,
        subject: snmp_trap::trap_subject("default", block),
        msg_id: "msg-lost".into(),
        records: 1,
        payload: Bytes::from_static(b"too-big-for-spool"),
    })
    .await
    .unwrap();
    drop(tx);
    handle.await.unwrap();

    assert_eq!(out_rx.recv().await, Some(BatchOutcome::Lost(id)));
    assert_eq!(metrics.failed.load(Ordering::Relaxed), 1);
}

mod stalled;

#[tokio::test]
async fn pending_cmd_expires_promptly_when_active_drains_after_queue_full() {
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;

    let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind");
    let addr = listener.local_addr().expect("addr");
    let (_stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
    std::thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let _ = stream.write_all(
                b"INFO {\"server_id\":\"MOCK\",\"version\":\"2.10.0\",\"max_payload\":1048576,\"headers\":true}\r\n",
            );
            let _ = stream.flush();
            let mut reader = BufReader::new(stream.try_clone().expect("clone"));
            let mut line = String::new();
            while reader.read_line(&mut line).unwrap_or(0) > 0 {
                if line.trim().starts_with("PING") {
                    let _ = stream.write_all(b"PONG\r\n");
                    let _ = stream.flush();
                    break;
                }
                line.clear();
            }
            let _ = stop_rx.recv();
        }
    });

    let mut cfg = jetstream_push::PublisherConfig::plain(addr);
    cfg.max_in_flight = 64;
    cfg.write_buf_capacity = 512;
    cfg.ack_timeout = Duration::from_secs(10);

    let push = jetstream_push::PushClient::connect(
        jetstream_push::PushClientOptions::from_publisher_configs("trapd-test-stalled", vec![cfg])
            .unwrap(),
    )
    .await
    .expect("connect stalled server");

    let large = Bytes::from(vec![b'x'; 256 * 1024]);
    let mut handles = Vec::new();
    for i in 0..32u32 {
        let p = push.clone();
        let payload = large.clone();
        handles.push(tokio::spawn(async move {
            let id = format!("msg-{i:04}");
            p.publish(
                b"traps.snmp.v1.default.b000",
                b"SNMP_TRAPS",
                None,
                id.as_bytes(),
                &[],
                payload,
                Duration::from_millis(80 + u64::from(i) * 5),
            )
            .await
        }));
    }

    let results = tokio::time::timeout(Duration::from_secs(3), async {
        let mut out = Vec::with_capacity(handles.len());
        for h in handles {
            out.push(h.await.expect("join"));
        }
        out
    })
    .await
    .expect("pending_cmd stalled past 3s instead of timing out promptly");

    assert!(
        results
            .iter()
            .all(|r| matches!(r, Err(err) if err.kind == jetstream_push::PushErrorKind::Timeout)),
        "expected all stalled publishes to fail with Timeout, got {results:?}"
    );
}
