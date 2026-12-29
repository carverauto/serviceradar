//! Per-block ordered JetStream publisher with disk-spool fallback and replay.
//!
//! Guarantees (Decision 9):
//! - At most one unacknowledged batch in flight per block.
//! - Different blocks publish in parallel.
//! - A block with spooled batches always replays those oldest-first; new
//!   batches for that block append to the spool until the block drains.
//! - Retries reuse exact payload bytes and `Nats-Msg-Id`.
//! - Workers receive [`BatchOutcome::Stored`] ONLY after durable JetStream ack
//!   or a synced persistent volume, ensuring inform responses follow durability.

pub mod push;

use crate::metrics::Metrics;
use crate::spool::{DiskSpool, SpooledBatch};
use anyhow::Result;
use futures::stream::{FuturesUnordered, StreamExt};
use prost::bytes::Bytes;
use serviceradar_cert_policy::nats::Guard as CertPolicyGuard;
use snmp_trap::{BatchId, Block};
use std::collections::{BTreeMap, HashMap, HashSet};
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
    pub inform_deadline: Option<tokio::time::Instant>,
    pub block: Block,
    pub subject: String,
    pub msg_id: String,
    pub records: usize,
    pub payload: Bytes,
}

/// Durability outcome reported back to the receive worker for inform tracking.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BatchOutcome {
    /// Durably acknowledged by JetStream or synced to persistent storage.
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

/// Production JetStream transport respecting optional mTLS certificate policy,
/// backed by `jetstream-push` on a dedicated `LocalSet` I/O worker.
pub struct JetStreamTransport {
    push: push::PushClient,
    stream: String,
    domain: Option<String>,
    timeout: Duration,
    cert_policy: Option<Arc<CertPolicyGuard>>,
}

impl JetStreamTransport {
    pub fn new(
        push: push::PushClient,
        stream: impl Into<String>,
        domain: Option<String>,
        timeout: Duration,
        cert_policy: Option<Arc<CertPolicyGuard>>,
    ) -> Self {
        Self {
            push,
            stream: stream.into(),
            domain,
            timeout,
            cert_policy,
        }
    }

    pub async fn publish_slices(
        &self,
        subject: &[u8],
        msg_id: &[u8],
        payload: Bytes,
    ) -> Result<()> {
        anyhow::ensure!(
            self.cert_policy
                .as_ref()
                .is_none_or(|guard| guard.ensure_authorized().is_ok()),
            "NATS peer certificate policy unavailable; trap delivery blocked"
        );
        let extra_headers = [(
            snmp_trap::LOG_SCHEMA_HEADER.as_bytes(),
            snmp_trap::OTLP_NORMALIZED_SCHEMA.as_bytes(),
        )];
        self.push
            .publish(
                subject,
                self.stream.as_bytes(),
                self.domain.as_deref().map(str::as_bytes),
                msg_id,
                &extra_headers,
                payload,
                self.timeout,
            )
            .await
            .map_err(anyhow::Error::from)?;
        Ok(())
    }
}

impl BatchTransport for JetStreamTransport {
    fn publish(
        &self,
        subject: String,
        msg_id: String,
        payload: Bytes,
    ) -> Pin<Box<dyn Future<Output = Result<()>> + Send + '_>> {
        Box::pin(async move {
            self.publish_slices(subject.as_bytes(), msg_id.as_bytes(), payload)
                .await
        })
    }
}

#[derive(Clone, Copy)]
struct LiveBatch {
    id: BatchId,
    seq: u64,
    inform_deadline: Option<tokio::time::Instant>,
}

#[derive(Clone, Copy)]
enum BatchOrigin {
    Live(LiveBatch),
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
    spool_persistent: bool,
) {
    let mut receipts = Receipts {
        outcome_tx,
        spool_persistent,
        waiting: HashMap::new(),
    };
    let mut paused = HashSet::new();
    metrics.set_spool_level(spool.total_bytes(), spool.total_batches());

    let mut in_flight: HashSet<u8> = HashSet::new();
    let mut live_reserved: BTreeMap<u64, u64> = BTreeMap::new();
    let mut next_live_seq: u64 = 0;
    let mut tasks: FuturesUnordered<Pin<Box<dyn Future<Output = PublishResult> + Send>>> =
        FuturesUnordered::new();
    let mut replay_ticker = tokio::time::interval(REPLAY_TICK);
    let mut rx_closed = false;

    loop {
        // Schedule replay for any idle block that has spooled batches.
        for idx in spool.blocks_with_spooled() {
            if in_flight.contains(&idx) || paused.contains(&idx) {
                continue;
            }
            match spool.peek_replayable(idx, |seq| {
                receipts.finish_replay(idx, seq, BatchOutcome::Lost)
            }) {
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
                            let live = LiveBatch {
                                id: pending.batch_id,
                                seq: 0,
                                inform_deadline: pending.inform_deadline,
                            };
                            let older_reserved = live_reserved
                                .values()
                                .copied()
                                .fold(0u64, u64::saturating_add);
                            receipts.persist(
                                &mut spool,
                                &spooled_form,
                                live,
                                false,
                                older_reserved,
                                &metrics,
                            );
                        } else {
                            let seq = next_live_seq;
                            next_live_seq += 1;
                            let reserved = DiskSpool::encoded_size(&spooled_form).unwrap_or(0);
                            live_reserved.insert(seq, reserved);
                            let live = LiveBatch {
                                id: pending.batch_id,
                                seq,
                                inform_deadline: pending.inform_deadline,
                            };
                            in_flight.insert(idx);
                            tasks.push(spawn_publish(
                                Arc::clone(&transport),
                                idx,
                                spooled_form,
                                BatchOrigin::Live(live),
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
                        receipts.finish_replay(done.block_idx, seq, BatchOutcome::Stored);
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
                    (BatchOrigin::Live(live), Ok(())) => {
                        live_reserved.remove(&live.seq);
                        metrics
                            .published
                            .fetch_add(done.batch.records as u64, Ordering::Relaxed);
                        let _ = receipts.outcome_tx.send(BatchOutcome::Stored(live.id));
                    }
                    (BatchOrigin::Spooled(_), Err(err)) => {
                        // Back off until the next tick. On shutdown leave a
                        // failed replay on disk instead of retrying forever.
                        paused.insert(done.block_idx);
                        log::warn!(
                            "spool replay failed for block b{:03}: {err:#}",
                            done.block_idx
                        );
                    }
                    (BatchOrigin::Live(live), Err(err)) => {
                        live_reserved.remove(&live.seq);
                        let older_reserved = live_reserved
                            .range(..live.seq)
                            .map(|(_, &bytes)| bytes)
                            .fold(0u64, u64::saturating_add);
                        log::warn!(
                            "publish failed for block b{:03}; spooling: {err:#}",
                            done.block_idx
                        );
                        receipts.persist(
                            &mut spool,
                            &done.batch,
                            live,
                            true,
                            older_reserved,
                            &metrics,
                        );
                    }
                }
            }
            _ = replay_ticker.tick(), if !rx_closed && spool.total_batches() > 0 => { paused.clear(); }
        }
    }
}

/// Only the publisher owns the map. A process restart discards both these
/// entries and the matching receive worker's in-memory inform tracker.
struct Receipts {
    outcome_tx: mpsc::UnboundedSender<BatchOutcome>,
    spool_persistent: bool,
    waiting: HashMap<(u8, u64), BatchId>,
}

impl Receipts {
    fn finish_replay(&mut self, block: u8, seq: u64, outcome: fn(BatchId) -> BatchOutcome) {
        if let Some(id) = self.waiting.remove(&(block, seq)) {
            let _ = self.outcome_tx.send(outcome(id));
        }
    }

    fn persist(
        &mut self,
        spool: &mut DiskSpool,
        batch: &SpooledBatch,
        live: LiveBatch,
        front: bool,
        reserved_bytes: u64,
        metrics: &Metrics,
    ) {
        let block = batch.block.as_u8();
        let outcome = match spool.enqueue_at(block, batch, front, reserved_bytes) {
            Ok(seq) => {
                metrics
                    .spooled
                    .fetch_add(batch.records as u64, Ordering::Relaxed);
                metrics.set_spool_level(spool.total_bytes(), spool.total_batches());
                if !self.spool_persistent {
                    // An emptyDir survives a container restart but not pod
                    // replacement. Only a broker ack can release these replies.
                    if live.inform_deadline.is_some() {
                        self.waiting.insert((block, seq), live.id);
                    }
                    return;
                }
                BatchOutcome::Stored(live.id)
            }
            Err(err) => {
                metrics
                    .failed
                    .fetch_add(batch.records as u64, Ordering::Relaxed);
                log::error!("failed to spool batch for block b{block:03}: {err:#}");
                BatchOutcome::Lost(live.id)
            }
        };
        let _ = self.outcome_tx.send(outcome);
    }
}

fn spawn_publish(
    transport: Arc<dyn BatchTransport>,
    block_idx: u8,
    batch: SpooledBatch,
    origin: BatchOrigin,
) -> Pin<Box<dyn Future<Output = PublishResult> + Send>> {
    Box::pin(async move {
        let result = match origin {
            BatchOrigin::Live(LiveBatch {
                inform_deadline: Some(deadline),
                ..
            }) => {
                // Charge batching, publisher queueing, retries and PubAck
                // against the same budget measured at datagram receipt.
                if deadline <= tokio::time::Instant::now() {
                    Err(anyhow::anyhow!("inform deadline elapsed in queue"))
                } else {
                    tokio::time::timeout_at(deadline, publish_with_retry(&*transport, &batch))
                        .await
                        .unwrap_or_else(|_| Err(anyhow::anyhow!("inform PubAck timeout")))
                }
            }
            _ => publish_with_retry(&*transport, &batch).await,
        };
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
mod tests;
