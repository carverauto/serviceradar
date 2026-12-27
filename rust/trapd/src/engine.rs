//! Sans-I/O trap engine worker driving `snmp-trap` -> publisher -> inform acks.

use crate::config::{Config, OutputFormat};
use crate::metrics::Metrics;
use crate::msg_id::next_msg_id;
use crate::publisher::{BatchOutcome, PendingBatch};
use crate::udp::UdpBatchReceiver;
use snmp_trap::{
    Answer, Arrival, Batch, Batcher, Block, CollectorInfo, InformTracker, LayeredCatalog, Pdu,
    TranslatedTrap, Trap, compress_otlp_batch, encode_log_record_entry, translate_trap_with_limit,
    trap_subject, wrap_scope_logs_request,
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
                &publisher_tx,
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
                batch,
                &cfg,
                &collector,
                &mut request_buf,
                &publisher_tx,
                &mut informs,
                &metrics,
            );
        }
    }

    // Graceful shutdown: seal open batches and hand them to the publisher.
    batcher.seal_all();
    while let Some(batch) = batcher.next_sealed(start.elapsed()) {
        forward_otlp_batch(
            batch,
            &cfg,
            &collector,
            &mut request_buf,
            &publisher_tx,
            &mut informs,
            &metrics,
        );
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
    publisher_tx: &mpsc::Sender<PendingBatch>,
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

    match cfg.output_format {
        OutputFormat::OtlpV1 => {
            record_buf.clear();
            encode_log_record_entry(&translated, observed_ns, observed_ns, collector, record_buf);
            let batch_id = batcher.push(source.ip(), record_buf, now);
            if let Pdu::Inform(ref inform) = trap.pdu
                && !informs.wait_for(batch_id, source, inform)
            {
                metrics
                    .inform_dropped_unanswered
                    .fetch_add(1, Ordering::Relaxed);
            }
        }
        OutputFormat::LegacyJson => {
            let payload = match encode_legacy_json(&translated) {
                Ok(p) => p,
                Err(err) => {
                    log::warn!("failed to encode legacy trap JSON: {err}");
                    metrics.failed.fetch_add(1, Ordering::Relaxed);
                    return;
                }
            };
            // Each legacy JSON message on `logs.snmp` carries one trap object.
            let batch_id = batcher.push(source.ip(), &[], now);
            batcher.seal_all();
            let _ = batcher.next_sealed(now);
            let pending = PendingBatch {
                batch_id,
                block: Block::of(source.ip()),
                subject: cfg.subject.clone(),
                msg_id: next_msg_id(),
                is_otlp: false,
                records: 1,
                payload,
            };
            if let Pdu::Inform(ref inform) = trap.pdu
                && !informs.wait_for(batch_id, source, inform)
            {
                metrics
                    .inform_dropped_unanswered
                    .fetch_add(1, Ordering::Relaxed);
            }
            if let Err(err) = publisher_tx.blocking_send(pending) {
                log::error!("publisher channel closed; dropping legacy trap: {err}");
                metrics.failed.fetch_add(1, Ordering::Relaxed);
                informs.batch_lost(batch_id);
            }
        }
    }
}

pub(crate) fn encode_legacy_json(translated: &TranslatedTrap) -> serde_json::Result<Vec<u8>> {
    let mut snmp = serde_json::Map::new();
    snmp.insert("pdu_type".into(), translated.pdu_type.into());
    let mut trap_meta = serde_json::Map::new();
    if let Some(oid) = &translated.trap.oid {
        trap_meta.insert("oid".into(), oid.clone().into());
    }
    if let Some(name) = &translated.trap.name {
        trap_meta.insert("name".into(), name.clone().into());
    }
    if let Some(module) = &translated.trap.module {
        trap_meta.insert("module".into(), module.clone().into());
    }
    trap_meta.insert("resolved".into(), translated.trap.resolved.into());
    trap_meta.insert("severity".into(), translated.trap.severity.name().into());
    snmp.insert("trap".into(), serde_json::Value::Object(trap_meta));

    if let Some(uptime) = translated.uptime {
        snmp.insert("uptime".into(), uptime.into());
    }
    if let Some(v1) = &translated.v1 {
        snmp.insert("enterprise".into(), v1.enterprise.clone().into());
        snmp.insert("agent_address".into(), v1.agent_address.to_string().into());
        snmp.insert("generic_trap".into(), v1.generic_trap.into());
        snmp.insert("specific_trap".into(), v1.specific_trap.into());
    }
    if let Some(undecoded) = translated.undecoded {
        snmp.insert("partial".into(), true.into());
        snmp.insert("undecoded_varbind".into(), undecoded.position.into());
        snmp.insert("undecoded_bytes".into(), undecoded.bytes_left.into());
    }
    if translated.oversized {
        snmp.insert("oversized".into(), true.into());
    }
    if !translated.vars.is_empty() {
        let vars: serde_json::Map<String, serde_json::Value> = translated
            .vars
            .iter()
            .map(|(k, v)| (k.clone(), v.clone().into()))
            .collect();
        snmp.insert("vars".into(), serde_json::Value::Object(vars));
    }
    let mut catalog = serde_json::Map::new();
    if let Some(d) = &translated.shipped_digest {
        catalog.insert("shipped_digest".into(), d.clone().into());
    }
    if let Some(d) = &translated.operator_digest {
        catalog.insert("operator_digest".into(), d.clone().into());
    }
    if !catalog.is_empty() {
        snmp.insert("catalog".into(), serde_json::Value::Object(catalog));
    }

    let varbinds: Vec<serde_json::Value> = translated
        .varbinds
        .iter()
        .map(|vb| {
            let mut m = serde_json::Map::new();
            m.insert("oid".into(), vb.oid.clone().into());
            m.insert("value".into(), vb.value.clone().into());
            m.insert("type".into(), vb.value_type.into());
            if let Some(n) = &vb.name {
                m.insert("name".into(), n.clone().into());
            }
            if let Some(i) = &vb.instance {
                m.insert("instance".into(), i.clone().into());
            }
            if let Some(d) = &vb.display_value {
                m.insert("display_value".into(), d.clone().into());
            }
            if let Some(r) = &vb.raw {
                m.insert("raw".into(), r.clone().into());
            }
            serde_json::Value::Object(m)
        })
        .collect();

    serde_json::to_vec(&serde_json::json!({
        "source": translated.source,
        "source_ip": translated.source_ip,
        "version": translated.version,
        "event_name": translated.event_name,
        "severity_text": translated.severity_text,
        "severity_number": translated.severity_number,
        "body": translated.body,
        "varbinds": varbinds,
        "attributes": { "snmp": snmp },
    }))
}

fn forward_otlp_batch(
    batch: Batch,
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
    let pending = PendingBatch {
        batch_id: batch.id,
        block: batch.block,
        subject: trap_subject(&cfg.partition, batch.block),
        msg_id: next_msg_id(),
        is_otlp: true,
        records: batch.records,
        payload: compressed,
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
