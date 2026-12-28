use super::*;

// A publish only completes when the test supplies a broker acknowledgement.
// The first publish can be cancelled at the deadline without consuming one.
struct StalledBroker {
    attempts: mpsc::UnboundedSender<(String, Bytes)>,
    ack: tokio::sync::Notify,
}

impl BatchTransport for StalledBroker {
    fn publish(
        &self,
        _: String,
        msg_id: String,
        payload: Bytes,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + '_>> {
        Box::pin(async move {
            self.attempts.send((msg_id, payload)).unwrap();
            self.ack.notified().await;
            Ok(())
        })
    }
}

fn inform(
    batcher: &mut Batcher,
    msg_id: &'static str,
    deadline: tokio::time::Instant,
) -> PendingBatch {
    let (batch_id, block) = make_batch_id(batcher, Ipv4Addr::new(192, 0, 2, 13), msg_id.as_bytes());
    PendingBatch {
        batch_id,
        block,
        inform_deadline: Some(deadline),
        subject: snmp_trap::trap_subject("default", block),
        msg_id: msg_id.into(),
        records: 1,
        payload: Bytes::from_static(msg_id.as_bytes()),
    }
}

#[tokio::test(start_paused = true)]
async fn stalled_inform_obeys_arrival_deadline_and_ephemeral_replay_waits_for_ack() {
    let dir = tempfile::tempdir().unwrap();
    let spool = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
    let (attempt_tx, mut attempts) = mpsc::unbounded_channel();
    let transport = Arc::new(StalledBroker {
        attempts: attempt_tx,
        ack: Default::default(),
    });
    let metrics = Arc::new(Metrics::default());
    let (tx, rx) = mpsc::channel(2);
    let (out_tx, mut outcomes) = mpsc::unbounded_channel();
    let task = tokio::spawn(run_publisher(
        transport.clone(),
        spool,
        metrics.clone(),
        rx,
        out_tx,
        false,
    ));
    let mut batcher = Batcher::new();
    let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
    tokio::time::advance(Duration::from_millis(375)).await;
    let first = inform(&mut batcher, "first", deadline);
    let next = inform(&mut batcher, "next", deadline);
    let (first_id, next_id) = (first.batch_id, next.batch_id);
    assert_ne!(first_id, next_id);
    tx.send(first).await.unwrap();
    let attempt = attempts.recv().await.unwrap();
    tx.send(next).await.unwrap();
    tokio::task::yield_now().await;
    // The second batch is already queued on disk behind a stalled request.
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 1);
    assert!(outcomes.try_recv().is_err());
    let replay = tokio::time::timeout(Duration::from_millis(130), attempts.recv())
        .await
        .unwrap()
        .unwrap();
    assert!(tokio::time::Instant::now() >= deadline);
    assert_eq!(attempt, replay);
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 2);
    assert!(outcomes.try_recv().is_err());
    transport.ack.notify_one();
    assert_eq!(outcomes.recv().await, Some(BatchOutcome::Stored(first_id)));
    assert_eq!(attempts.recv().await.unwrap().0, "next");
    assert!(outcomes.try_recv().is_err());
    transport.ack.notify_one();
    assert_eq!(outcomes.recv().await, Some(BatchOutcome::Stored(next_id)));
    drop(tx);
    task.await.unwrap();
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 0);
    assert_eq!(outcomes.recv().await, None);
}

#[tokio::test(start_paused = true)]
async fn expired_inform_is_recoverable_from_persistent_disk_before_broker_ack() {
    let dir = tempfile::tempdir().unwrap();
    let spool = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
    let transport = Arc::new(FakeTransport::new(true));
    let metrics = Arc::new(Metrics::default());
    let (tx, rx) = mpsc::channel(1);
    let (out_tx, mut outcomes) = mpsc::unbounded_channel();
    let task = tokio::spawn(run_publisher(
        transport,
        spool,
        metrics.clone(),
        rx,
        out_tx,
        true,
    ));
    let now = tokio::time::Instant::now();
    let batch = inform(&mut Batcher::new(), "timed-out", now);
    let (id, idx) = (batch.batch_id, batch.block.as_u8());
    tx.send(batch).await.unwrap();
    assert_eq!(outcomes.recv().await, Some(BatchOutcome::Stored(id)));
    assert_eq!(tokio::time::Instant::now(), now);
    let reopened = DiskSpool::open(dir.path(), 1024 * 1024).unwrap();
    let (_, batch) = reopened.peek_oldest(idx).unwrap().unwrap();
    assert_eq!(&batch.payload[..], b"timed-out");
    assert_eq!(batch.msg_id, "timed-out");
    assert_eq!(metrics.published.load(Ordering::Relaxed), 0);
    drop(tx);
    tokio::time::timeout(Duration::from_secs(1), task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(outcomes.recv().await, None);
}

fn inform_on_ip(
    batcher: &mut Batcher,
    ip: Ipv4Addr,
    msg_id: &'static str,
    payload: &'static [u8],
    deadline: tokio::time::Instant,
) -> PendingBatch {
    let (batch_id, block) = make_batch_id(batcher, ip, payload);
    PendingBatch {
        batch_id,
        block,
        inform_deadline: Some(deadline),
        subject: snmp_trap::trap_subject("default", block),
        msg_id: msg_id.into(),
        records: 1,
        payload: Bytes::from_static(payload),
    }
}

fn encoded_pending_size(batch: &PendingBatch) -> u64 {
    DiskSpool::encoded_size(&SpooledBatch {
        block: batch.block,
        subject: batch.subject.clone(),
        msg_id: batch.msg_id.clone(),
        records: batch.records,
        payload: batch.payload.clone(),
    })
    .unwrap()
}

#[tokio::test(start_paused = true)]
async fn spool_capacity_preserves_oldest_live_batch_over_same_block_successor() {
    let mut batcher = Batcher::new();
    let now = tokio::time::Instant::now();
    let ip = Ipv4Addr::new(192, 0, 2, 14);
    let first = inform_on_ip(
        &mut batcher,
        ip,
        "batch-a",
        b"oldest-payload",
        now + Duration::from_millis(500),
    );
    let second = inform_on_ip(
        &mut batcher,
        ip,
        "batch-b",
        b"newer--payload",
        now + Duration::from_millis(500),
    );
    let first_size = encoded_pending_size(&first);
    let second_size = encoded_pending_size(&second);
    assert_eq!(first_size, second_size);
    let max_bytes = first_size + first_size / 2;

    let dir = tempfile::tempdir().unwrap();
    let spool = DiskSpool::open(dir.path(), max_bytes).unwrap();
    let (attempt_tx, mut attempts) = mpsc::unbounded_channel();
    let transport = Arc::new(StalledBroker {
        attempts: attempt_tx,
        ack: Default::default(),
    });
    let metrics = Arc::new(Metrics::default());
    let (tx, rx) = mpsc::channel(4);
    let (out_tx, mut outcomes) = mpsc::unbounded_channel();
    let task = tokio::spawn(run_publisher(
        transport.clone(),
        spool,
        metrics.clone(),
        rx,
        out_tx,
        true,
    ));

    let (first_id, second_id) = (first.batch_id, second.batch_id);
    tx.send(first).await.unwrap();
    assert_eq!(attempts.recv().await.unwrap().0, "batch-a");

    tx.send(second).await.unwrap();
    assert_eq!(outcomes.recv().await, Some(BatchOutcome::Lost(second_id)));
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 0);

    tokio::time::advance(Duration::from_millis(500)).await;
    assert_eq!(outcomes.recv().await, Some(BatchOutcome::Stored(first_id)));
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 1);

    let (replayed_id, replayed_payload) = attempts.recv().await.unwrap();
    assert_eq!(replayed_id, "batch-a");
    assert_eq!(&replayed_payload[..], b"oldest-payload");
    transport.ack.notify_one();

    drop(tx);
    task.await.unwrap();
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 0);
    assert_eq!(metrics.failed.load(Ordering::Relaxed), 1);
    assert_eq!(metrics.replayed.load(Ordering::Relaxed), 1);
}

#[tokio::test(start_paused = true)]
async fn spool_capacity_preserves_oldest_live_batch_across_blocks() {
    let mut batcher = Batcher::new();
    let now = tokio::time::Instant::now();
    let ip_a = Ipv4Addr::new(192, 0, 2, 20);
    let block_a = Block::of(IpAddr::V4(ip_a));
    let ip_b = (21u8..=254)
        .map(|octet| Ipv4Addr::new(192, 0, 2, octet))
        .find(|&ip| Block::of(IpAddr::V4(ip)) != block_a)
        .unwrap();

    let first = inform_on_ip(
        &mut batcher,
        ip_a,
        "block-a",
        b"oldest-payload",
        now + Duration::from_millis(500),
    );
    let second = inform_on_ip(
        &mut batcher,
        ip_b,
        "block-b",
        b"newer--payload",
        now + Duration::from_millis(100),
    );
    let size = encoded_pending_size(&first);
    assert_eq!(size, encoded_pending_size(&second));
    let max_bytes = size + size / 2;

    let dir = tempfile::tempdir().unwrap();
    let spool = DiskSpool::open(dir.path(), max_bytes).unwrap();
    let (attempt_tx, mut attempts) = mpsc::unbounded_channel();
    let transport = Arc::new(StalledBroker {
        attempts: attempt_tx,
        ack: Default::default(),
    });
    let metrics = Arc::new(Metrics::default());
    let (tx, rx) = mpsc::channel(4);
    let (out_tx, mut outcomes) = mpsc::unbounded_channel();
    let task = tokio::spawn(run_publisher(
        transport.clone(),
        spool,
        metrics.clone(),
        rx,
        out_tx,
        true,
    ));

    let (first_id, second_id) = (first.batch_id, second.batch_id);
    tx.send(first).await.unwrap();
    assert_eq!(attempts.recv().await.unwrap().0, "block-a");
    tx.send(second).await.unwrap();
    assert_eq!(attempts.recv().await.unwrap().0, "block-b");

    tokio::time::advance(Duration::from_millis(100)).await;
    assert_eq!(outcomes.recv().await, Some(BatchOutcome::Lost(second_id)));
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 0);

    tokio::time::advance(Duration::from_millis(400)).await;
    assert_eq!(outcomes.recv().await, Some(BatchOutcome::Stored(first_id)));
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 1);

    let (replayed_id, _) = attempts.recv().await.unwrap();
    assert_eq!(replayed_id, "block-a");
    transport.ack.notify_one();

    drop(tx);
    task.await.unwrap();
    assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 0);
    assert_eq!(metrics.failed.load(Ordering::Relaxed), 1);
    assert_eq!(metrics.replayed.load(Ordering::Relaxed), 1);
}
