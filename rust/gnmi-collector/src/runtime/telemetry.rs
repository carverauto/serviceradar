// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use super::*;

pub(super) fn effective_batch_max_bytes(
    base_max_bytes: usize,
    publisher: &Publisher,
    metrics_stream: &str,
) -> Result<usize> {
    let ceil = publisher.max_payload_for(metrics_stream.len(), 32);
    ensure!(ceil > 0, "NATS broker max_payload ceiling is zero");
    let effective = base_max_bytes.min(ceil);
    ensure!(effective > 0, "effective batch max_bytes is zero");
    Ok(effective)
}

pub(super) fn build_self_telemetry_builder(route: &Route, max_bytes_cap: usize) -> BatchBuilder {
    let mut mask = [false; MetricId::COUNT];
    mask[MetricId::CollectorActiveSessions.index()] = true;
    mask[MetricId::CollectorPublishQueueDepth.index()] = true;
    mask[MetricId::CollectorReconnects.index()] = true;
    mask[MetricId::CollectorDroppedPoints.index()] = true;
    mask[MetricId::CollectorGapEvents.index()] = true;
    mask[MetricId::CollectorPubackLatencyNs.index()] = true;
    let batch = BatchConfig {
        max_bytes: SELF_TELEMETRY_BATCH_CONFIG.max_bytes.min(max_bytes_cap),
        ..SELF_TELEMETRY_BATCH_CONFIG
    };
    BatchBuilder::for_compiled_profile(route, batch, mask)
}

async fn flush_self_telemetry_batch(
    route: &Route,
    builder: &mut BatchBuilder,
    publisher: &Publisher,
    stream: &str,
    now_ns: u64,
    id_gen: &mut IngressIdGenerator,
    out_buf: &mut BytesMut,
) {
    if builder.is_empty() {
        return;
    }
    let mut id_buf = [0u8; 32];
    let msg_id = id_gen.next_into(&mut id_buf);
    if out_buf.capacity() < builder.max_bytes() {
        out_buf.reserve(builder.max_bytes() - out_buf.capacity());
    }
    match builder.finish(route, msg_id, now_ns, out_buf) {
        Ok(_) => {
            if let Err(err) = publisher
                .publish_slice(
                    route.subject_bytes(),
                    stream.as_bytes(),
                    None,
                    msg_id.as_bytes(),
                    out_buf,
                )
                .await
            {
                warn!(error = %err, "failed to publish collector self-telemetry batch");
            }
            out_buf.clear();
        }
        Err(err) => {
            warn!(
                error = err,
                "failed to encode collector self-telemetry batch"
            );
            builder.clear();
            out_buf.clear();
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn emit_self_telemetry(
    route: &Route,
    builder: &mut BatchBuilder,
    publisher: &Publisher,
    stream: &str,
    worker_label: &str,
    counters: &WorkerCounters,
    id_gen: &mut IngressIdGenerator,
    out_buf: &mut BytesMut,
) {
    let now_ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
        .min(i64::MAX as u128) as u64;
    if now_ns == 0 {
        return;
    }
    let mut attrs = [("", ""); crate::projection::MAX_POINT_ATTRS];
    attrs[0] = ("worker", worker_label);
    let queue_depth = publisher.in_flight() as u64;

    builder.clear();
    for (metric, val) in [
        (MetricId::CollectorActiveSessions, counters.active_sessions),
        (MetricId::CollectorPublishQueueDepth, queue_depth),
        (MetricId::CollectorReconnects, counters.reconnects),
        (MetricId::CollectorDroppedPoints, counters.dropped_points),
        (MetricId::CollectorGapEvents, counters.gap_events),
        (
            MetricId::CollectorPubackLatencyNs,
            counters.last_puback_latency_ns,
        ),
    ] {
        let sample = MappedSample {
            metric,
            value: SampleValue::Uint64(val),
            timestamp_ns: now_ns,
            attrs,
            attr_len: 1,
        };
        match builder.push_mapped(&sample, now_ns) {
            Ok(()) => {}
            Err(BatchPushError::Full) => {
                flush_self_telemetry_batch(
                    route, builder, publisher, stream, now_ns, id_gen, out_buf,
                )
                .await;
                if let Err(err) = builder.push_mapped(&sample, now_ns) {
                    warn!(metric = metric.def().name, error = ?err, "failed to push collector self-telemetry sample after flush");
                }
            }
            Err(err) => {
                warn!(metric = metric.def().name, error = ?err, "failed to push collector self-telemetry sample");
            }
        }
    }

    flush_self_telemetry_batch(route, builder, publisher, stream, now_ns, id_gen, out_buf).await;
}
