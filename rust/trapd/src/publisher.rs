//! Per-block ordered JetStream publisher with disk-spool fallback and replay.
//!
//! Guarantees (Decision 9):
//! - At most one unacknowledged batch in flight per block.
//! - Different blocks publish in parallel.
//! - A block with spooled batches always replays those oldest-first; new
//!   batches for that block append to the spool until the block drains.
//! - Retries reuse exact payload bytes and `Nats-Msg-Id`.
//! - Workers receive [`BatchOutcome::Stored`] ONLY after durable JetStream ack
//!   or fsynced spool persistence, ensuring inform responses follow durability.

use crate::metrics::Metrics;
use crate::msg_id::build_trap_headers;
use crate::spool::{DiskSpool, SpooledBatch};
use anyhow::Result;
use futures::stream::{FuturesUnordered, StreamExt};
use prost::bytes::Bytes;
use serviceradar_cert_policy::nats::Guard as CertPolicyGuard;
use snmp_trap::{BatchId, Block};
use std::collections::HashSet;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::sync::mpsc;

const REPLAY_TICK: Duration = Duration::from_millis(250);
const PUBLISH_MAX_ATTEMPTS: usize = 3;
const INITIAL_BACKOFF: Duration = Duration::from_millis(50);

/// A sealed batch handed from a receive worker to the publisher task.
pub struct PendingBatch {
    pub batch_id: BatchId,
    pub block: Block,
    pub subject: String,
    pub msg_id: String,
    pub records: usize,
    pub payload: Bytes,
}

/// Durability outcome reported back to the receive worker for inform tracking.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BatchOutcome {
    /// Durably acknowledged by JetStream OR synced to the disk spool.
    Stored(BatchId),
    /// Neither acknowledged nor spooled; informs in this batch must stay unanswered.
    Lost(BatchId),
}

/// Transport abstraction so unit tests can drive retries, ordering, and outages.
pub trait BatchTransport: Send + Sync + 'static {
    fn publish(
        &self,
        subject: String,
        msg_id: String,
        payload: Bytes,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + '_>>;
}

/// Production JetStream transport respecting optional mTLS certificate policy.
pub struct JetStreamTransport {
    js: async_nats::jetstream::Context,
    cert_policy: Option<Arc<CertPolicyGuard>>,
}

impl JetStreamTransport {
    pub fn new(
        js: async_nats::jetstream::Context,
        cert_policy: Option<Arc<CertPolicyGuard>>,
    ) -> Self {
        Self { js, cert_policy }
    }
}

impl BatchTransport for JetStreamTransport {
    fn publish(
        &self,
        subject: String,
        msg_id: String,
        payload: Bytes,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + '_>> {
        let js = self.js.clone();
        let policy = self.cert_policy.clone();
        Box::pin(async move {
            anyhow::ensure!(
                policy
                    .as_ref()
                    .is_none_or(|guard| guard.ensure_authorized().is_ok()),
                "NATS peer certificate policy unavailable; trap delivery blocked"
            );
            let headers = build_trap_headers(&msg_id);
            js.publish_with_headers(subject, headers, payload)
                .await?
                .await?;
            Ok(())
        })
    }
}

enum BatchOrigin {
    Live(BatchId),
    Spooled(u64),
}

struct PublishResult {
    block_idx: u8,
    batch: SpooledBatch,
    origin: BatchOrigin,
    result: Result<()>,
}

/// Drives ordered publishing and spool replay until `rx` closes and all
/// pending batches have been published or persisted to `spool`.
pub async fn run_publisher(
    transport: Arc<dyn BatchTransport>,
    mut spool: DiskSpool,
    metrics: Arc<Metrics>,
    mut rx: mpsc::Receiver<PendingBatch>,
    outcome_tx: mpsc::UnboundedSender<BatchOutcome>,
) {
    metrics.set_spool_level(spool.total_bytes(), spool.total_batches());

    let mut in_flight: HashSet<u8> = HashSet::new();
    let mut tasks: FuturesUnordered<Pin<Box<dyn Future<Output = PublishResult> + Send>>> =
        FuturesUnordered::new();
    let mut replay_ticker = tokio::time::interval(REPLAY_TICK);
    let mut rx_closed = false;

    loop {
        // Schedule replay for any idle block that has spooled batches.
        for idx in spool.blocks_with_spooled() {
            if in_flight.contains(&idx) {
                continue;
            }
            match spool.peek_replayable(idx) {
                Ok(Some((seq, batch))) => {
                    metrics.set_spool_level(spool.total_bytes(), spool.total_batches());
                    in_flight.insert(idx);
                    tasks.push(spawn_publish(
                        Arc::clone(&transport),
                        idx,
                        batch,
                        BatchOrigin::Spooled(seq),
                    ));
                }
                Ok(None) => {
                    metrics.set_spool_level(spool.total_bytes(), spool.total_batches());
                }
                Err(err) => {
                    log::error!("failed to read oldest spooled batch for block b{idx:03}: {err:#}");
                }
            }
        }

        if rx_closed && in_flight.is_empty() {
            break;
        }

        tokio::select! {
            maybe_batch = rx.recv(), if !rx_closed => {
                match maybe_batch {
                    Some(pending) => {
                        let idx = pending.block.as_u8();
                        let spooled_form = SpooledBatch {
                            block: pending.block,
                            subject: pending.subject,
                            msg_id: pending.msg_id,
                            records: pending.records,
                            payload: pending.payload,
                        };
                        if in_flight.contains(&idx) || spool.has_block(idx) {
                            persist_and_notify(
                                &mut spool,
                                idx,
                                &spooled_form,
                                pending.batch_id,
                                false,
                                &metrics,
                                &outcome_tx,
                            );
                        } else {
                            in_flight.insert(idx);
                            tasks.push(spawn_publish(
                                Arc::clone(&transport),
                                idx,
                                spooled_form,
                                BatchOrigin::Live(pending.batch_id),
                            ));
                        }
                    }
                    None => rx_closed = true,
                }
            }
            Some(done) = tasks.next(), if !tasks.is_empty() => {
                in_flight.remove(&done.block_idx);
                match (done.origin, done.result) {
                    (BatchOrigin::Spooled(seq), Ok(())) => {
                        if let Err(err) = spool.remove(done.block_idx, seq) {
                            log::error!("failed to remove replayed batch: {err:#}");
                        }
                        metrics
                            .replayed
                            .fetch_add(done.batch.records as u64, Ordering::Relaxed);
                        metrics
                            .published
                            .fetch_add(done.batch.records as u64, Ordering::Relaxed);
                        metrics.set_spool_level(spool.total_bytes(), spool.total_batches());
                    }
                    (BatchOrigin::Live(bid), Ok(())) => {
                        metrics
                            .published
                            .fetch_add(done.batch.records as u64, Ordering::Relaxed);
                        let _ = outcome_tx.send(BatchOutcome::Stored(bid));
                    }
                    (BatchOrigin::Spooled(_), Err(err)) => {
                        log::warn!(
                            "spool replay failed for block b{:03}: {err:#}",
                            done.block_idx
                        );
                    }
                    (BatchOrigin::Live(bid), Err(err)) => {
                        log::warn!(
                            "publish failed for block b{:03}; spooling: {err:#}",
                            done.block_idx
                        );
                        persist_and_notify(
                            &mut spool,
                            done.block_idx,
                            &done.batch,
                            bid,
                            true,
                            &metrics,
                            &outcome_tx,
                        );
                    }
                }
            }
            _ = replay_ticker.tick(), if !spool.blocks_with_spooled().is_empty() => {}
        }
    }
}

fn persist_and_notify(
    spool: &mut DiskSpool,
    block_idx: u8,
    batch: &SpooledBatch,
    batch_id: BatchId,
    front: bool,
    metrics: &Metrics,
    outcome_tx: &mpsc::UnboundedSender<BatchOutcome>,
) {
    let result = if front {
        spool.enqueue_front(block_idx, batch)
    } else {
        spool.enqueue(block_idx, batch)
    };
    match result {
        Ok(()) => {
            metrics
                .spooled
                .fetch_add(batch.records as u64, Ordering::Relaxed);
            metrics.set_spool_level(spool.total_bytes(), spool.total_batches());
            let _ = outcome_tx.send(BatchOutcome::Stored(batch_id));
        }
        Err(err) => {
            metrics
                .failed
                .fetch_add(batch.records as u64, Ordering::Relaxed);
            log::error!("failed to spool batch for block b{block_idx:03}: {err:#}");
            let _ = outcome_tx.send(BatchOutcome::Lost(batch_id));
        }
    }
}

fn spawn_publish(
    transport: Arc<dyn BatchTransport>,
    block_idx: u8,
    batch: SpooledBatch,
    origin: BatchOrigin,
) -> Pin<Box<dyn Future<Output = PublishResult> + Send>> {
    Box::pin(async move {
        let result = publish_with_retry(&*transport, &batch).await;
        PublishResult {
            block_idx,
            batch,
            origin,
            result,
        }
    })
}

async fn publish_with_retry(transport: &dyn BatchTransport, batch: &SpooledBatch) -> Result<()> {
    let mut backoff = INITIAL_BACKOFF;
    let mut last_err = None;
    for attempt in 0..PUBLISH_MAX_ATTEMPTS {
        if attempt > 0 {
            tokio::time::sleep(backoff).await;
            backoff = (backoff * 2).min(Duration::from_secs(2));
        }
        match transport
            .publish(
                batch.subject.clone(),
                batch.msg_id.clone(),
                batch.payload.clone(),
            )
            .await
        {
            Ok(()) => return Ok(()),
            Err(err) => last_err = Some(err),
        }
    }
    Err(last_err.unwrap_or_else(|| anyhow::anyhow!("publish failed")))
}

#[cfg(test)]
mod tests {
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

    fn make_batch_id(ip: Ipv4Addr, payload: &[u8]) -> (BatchId, Block) {
        let mut batcher = Batcher::new();
        let addr = IpAddr::V4(ip);
        let id = batcher.push(addr, payload, Duration::ZERO);
        (id, Block::of(addr))
    }

    #[tokio::test]
    async fn spools_on_broker_outage_and_replays_oldest_first_before_newer() {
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
        ));

        let ip = Ipv4Addr::new(192, 0, 2, 10);
        let (id1, block) = make_batch_id(ip, b"one");
        let (id2, _) = make_batch_id(ip, b"two");
        let subject = snmp_trap::trap_subject("site01", block);

        tx.send(PendingBatch {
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
        assert!(matches!(o1, BatchOutcome::Stored(_)));
        assert!(matches!(o2, BatchOutcome::Stored(_)));
        assert_eq!(metrics.spool_batches.load(Ordering::Relaxed), 2);

        // Broker comes back: spooled batches replay FIFO before newer batches.
        transport.fail.store(false, Ordering::Relaxed);
        let (id3, _) = make_batch_id(ip, b"three");
        tx.send(PendingBatch {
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
        let dir = tempfile::tempdir().unwrap();
        let ip = Ipv4Addr::new(192, 0, 2, 12);
        let (id1, block) = make_batch_id(ip, b"live-after-corrupt");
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
        ));

        tx.send(PendingBatch {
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
        let dir = tempfile::tempdir().unwrap();
        // Tiny spool so fallback write fails.
        let spool = DiskSpool::open(dir.path(), 8).unwrap();
        let transport = Arc::new(FakeTransport::new(true));
        let metrics = Arc::new(Metrics::default());
        let (tx, rx) = mpsc::channel(4);
        let (out_tx, mut out_rx) = mpsc::unbounded_channel();

        let handle = tokio::spawn(run_publisher(transport, spool, metrics.clone(), rx, out_tx));

        let (id, block) = make_batch_id(Ipv4Addr::new(192, 0, 2, 11), b"x");
        tx.send(PendingBatch {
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
}
