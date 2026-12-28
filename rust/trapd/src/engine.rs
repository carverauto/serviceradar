//! Sans-I/O trap engine worker driving `snmp-trap` -> publisher -> inform acks.

use crate::config::Config;
use crate::metrics::Metrics;
use crate::msg_id::next_msg_id;
use crate::publisher::{BatchOutcome, PendingBatch};
use crate::udp::UdpBatchReceiver;
use snmp_trap::{
    Answer, Arrival, Batch, Batcher, CollectorInfo, InformTracker, LayeredCatalog, Pdu, Trap,
    compress_otlp_batch, encode_log_record_entry, translate_trap_with_limit, trap_subject,
    wrap_scope_logs_request,
};
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::{mpsc, watch};

/// Runs one blocking receive worker thread until `shutdown` becomes `true`.
#[allow(clippy::too_many_arguments)]
pub fn run_worker(
    mut receiver: UdpBatchReceiver,
    cfg: Config,
    metrics: Arc<Metrics>,
    mut catalog_rx: watch::Receiver<Arc<LayeredCatalog>>,
    publisher_tx: mpsc::Sender<PendingBatch>,
    mut outcome_rx: mpsc::UnboundedReceiver<BatchOutcome>,
    shutdown: Arc<AtomicBool>,
) {
    let start = Instant::now();
    let mut batcher = Batcher::new();
    let mut informs = InformTracker::new();
    let mut catalog = catalog_rx.borrow_and_update().clone();
    let mut record_buf = Vec::with_capacity(4096);
    let mut request_buf = Vec::with_capacity(64 * 1024);
    let mut reply_buf: Vec<Answer> = Vec::new();
    let instance_name = cfg.instance_name();
    let collector = CollectorInfo {
        service_name: "serviceradar-trapd",
        service_version: env!("CARGO_PKG_VERSION"),
        service_instance: &instance_name,
        scope_name: "serviceradar.trapd",
        scope_version: env!("CARGO_PKG_VERSION"),
    };

    while !shutdown.load(Ordering::Relaxed) {
        // Swap catalog atomically between turns.
        if catalog_rx.has_changed().unwrap_or(false) {
            catalog = catalog_rx.borrow_and_update().clone();
        }

        // Dispatch inform answers for batches that reached durable storage.
        let now = start.elapsed();
        drain_outcomes(&mut outcome_rx, &mut informs, &receiver, &metrics, now);

        reply_buf.clear();
        let _ = receiver.turn(&metrics, |source, datagram| {
            let turn_now = start.elapsed();
            process_datagram(
                source,
                datagram,
                turn_now,
                &cfg,
                &catalog,
                &collector,
                &mut batcher,
                &mut informs,
                &mut reply_buf,
                &metrics,
                &mut record_buf,
            );
        });
        for answer in reply_buf.drain(..) {
            receiver.reply(answer.to, &answer.bytes);
            metrics.inform_answered.fetch_add(1, Ordering::Relaxed);
        }

        let after_now = start.elapsed();
        while let Some(batch) = batcher.next_sealed(after_now) {
            forward_otlp_batch(
                &batch,
                start,
                &cfg,
                &collector,
                &mut request_buf,
                &publisher_tx,
                &mut informs,
                &metrics,
            );
            batcher.recycle(batch);
        }
    }

    // Graceful shutdown: seal open batches and hand them to the publisher.
    batcher.seal_all();
    while let Some(batch) = batcher.next_sealed(start.elapsed()) {
        forward_otlp_batch(
            &batch,
            start,
            &cfg,
            &collector,
            &mut request_buf,
            &publisher_tx,
            &mut informs,
            &metrics,
        );
        batcher.recycle(batch);
    }
    receiver.record_final_drops(&metrics);
}

#[allow(clippy::too_many_arguments)]
fn process_datagram(
    source: SocketAddr,
    datagram: &[u8],
    now: Duration,
    cfg: &Config,
    catalog: &LayeredCatalog,
    collector: &CollectorInfo<'_>,
    batcher: &mut Batcher,
    informs: &mut InformTracker,
    reply_buf: &mut Vec<Answer>,
    metrics: &Metrics,
    record_buf: &mut Vec<u8>,
) {
    metrics.received.fetch_add(1, Ordering::Relaxed);
    let trap = match Trap::decode(datagram) {
        Ok(trap) => trap,
        Err(err) => {
            metrics.malformed.fetch_add(1, Ordering::Relaxed);
            log::debug!("Failed to decode SNMP trap from {source}: {err}");
            return;
        }
    };

    if let Pdu::Inform(ref inform) = trap.pdu {
        match informs.arrival(source, inform, now) {
            Arrival::New => {}
            Arrival::Waiting => {
                metrics.inform_deduped.fetch_add(1, Ordering::Relaxed);
                return;
            }
            Arrival::Stored(answer) => {
                metrics.inform_deduped.fetch_add(1, Ordering::Relaxed);
                reply_buf.push(answer);
                return;
            }
        }
    }

    let translated =
        translate_trap_with_limit(&trap, source, datagram.len(), catalog, cfg.oversized_limit);
    let observed_ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos() as u64;

    record_buf.clear();
    encode_log_record_entry(&translated, observed_ns, observed_ns, collector, record_buf);
    let batch_id = batcher.push(source.ip(), record_buf, now);
    if let Pdu::Inform(ref inform) = trap.pdu
        && !informs.wait_for(batch_id, source, inform, now)
    {
        metrics
            .inform_dropped_unanswered
            .fetch_add(1, Ordering::Relaxed);
    }
}

#[allow(clippy::too_many_arguments)]
fn forward_otlp_batch(
    batch: &Batch,
    start: Instant,
    cfg: &Config,
    collector: &CollectorInfo<'_>,
    request_buf: &mut Vec<u8>,
    publisher_tx: &mpsc::Sender<PendingBatch>,
    informs: &mut InformTracker,
    metrics: &Metrics,
) {
    wrap_scope_logs_request(&batch.bytes, collector, request_buf);
    let compressed = match compress_otlp_batch(request_buf, cfg.zstd_level) {
        Ok(c) => c,
        Err(err) => {
            log::error!("failed to zstd-compress OTLP trap batch: {err}");
            metrics
                .failed
                .fetch_add(batch.records as u64, Ordering::Relaxed);
            informs.batch_lost(batch.id);
            return;
        }
    };
    let inform_deadline = informs
        .first_waiting_at(batch.id)
        .map(|arrival| (start + arrival + Duration::from_millis(500)).into());
    let pending = PendingBatch {
        inform_deadline,
        batch_id: batch.id,
        block: batch.block,
        subject: trap_subject(&cfg.partition, batch.block),
        msg_id: next_msg_id(),
        records: batch.records,
        payload: compressed.into(),
    };
    if let Err(err) = publisher_tx.blocking_send(pending) {
        log::error!("publisher channel closed; dropping batch: {err}");
        metrics
            .failed
            .fetch_add(batch.records as u64, Ordering::Relaxed);
        informs.batch_lost(batch.id);
    }
}

fn drain_outcomes(
    outcome_rx: &mut mpsc::UnboundedReceiver<BatchOutcome>,
    informs: &mut InformTracker,
    receiver: &UdpBatchReceiver,
    metrics: &Metrics,
    now: Duration,
) {
    while let Ok(outcome) = outcome_rx.try_recv() {
        match outcome {
            BatchOutcome::Stored(batch_id) => {
                for answer in informs.batch_stored(batch_id, now) {
                    receiver.reply(answer.to, &answer.bytes);
                    metrics.inform_answered.fetch_add(1, Ordering::Relaxed);
                }
            }
            BatchOutcome::Lost(batch_id) => {
                informs.batch_lost(batch_id);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wire::{self, trap_v1, trap_v2c, varbind, vendor_oid};

    #[test]
    fn batches_v1_and_v2c_datagrams_after_a_decode_error() {
        let cfg = crate::config::test_base_config();
        let source: SocketAddr = "192.0.2.11:162".parse().unwrap();
        let catalog = LayeredCatalog::empty();
        let collector = CollectorInfo {
            service_name: "trapd",
            service_version: "test",
            service_instance: "receiver",
            scope_name: "traps",
            scope_version: "1",
        };
        let metrics = Metrics::default();
        let mut batcher = Batcher::new();
        let mut informs = InformTracker::new();
        let mut replies = Vec::new();
        let mut record = Vec::new();
        let vars = [varbind(&vendor_oid(&[1]), 4, b"link changed")];
        for packet in [
            vec![0],
            trap_v1(&vendor_oid(&[2]), 6, &[3], &vars),
            trap_v2c(&vars),
        ] {
            process_datagram(
                source,
                &packet,
                Duration::ZERO,
                &cfg,
                &catalog,
                &collector,
                &mut batcher,
                &mut informs,
                &mut replies,
                &metrics,
                &mut record,
            );
        }
        assert_eq!(metrics.received.load(Ordering::Relaxed), 3);
        assert_eq!(metrics.malformed.load(Ordering::Relaxed), 1);
        assert!(replies.is_empty());
        batcher.seal_all();
        let batch = batcher.next_sealed(Duration::ZERO).unwrap();
        assert_eq!(batch.records, 2);
        assert!(batcher.next_sealed(Duration::ZERO).is_none());
        let (tx, mut rx) = mpsc::channel(1);
        let mut request = Vec::new();
        forward_otlp_batch(
            &batch,
            Instant::now(),
            &cfg,
            &collector,
            &mut request,
            &tx,
            &mut informs,
            &metrics,
        );
        let pending = rx.try_recv().unwrap();
        assert!(pending.subject.starts_with("traps.snmp.v1.default.b"));
        assert_eq!(pending.records, 2);
        assert_eq!(&pending.payload[..4], &[0x28, 0xb5, 0x2f, 0xfd]);
        assert!(
            request
                .windows(b"link changed".len())
                .any(|v| v == b"link changed")
        );
        assert!(
            !request
                .windows(wire::COMMUNITY.len())
                .any(|v| v == wire::COMMUNITY)
        );
    }
}
