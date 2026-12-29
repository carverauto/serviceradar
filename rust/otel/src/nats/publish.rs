//! Chunk publishing: semaphore-bounded in-flight publishes, JetStream ack
//! handling, and the per-signal [`TelemetryOutput`] implementation.

use anyhow::{Result, anyhow};
use bytes::Bytes;
use log::{debug, error, info};
use prost::Message;

use crate::opentelemetry::proto::collector::logs::v1::ExportLogsServiceRequest;
use crate::opentelemetry::proto::collector::metrics::v1::ExportMetricsServiceRequest;
use crate::opentelemetry::proto::collector::trace::v1::ExportTraceServiceRequest;
use crate::opentelemetry::proto::common::v1::any_value;
use crate::output::{
    DEVICE_ID_ATTRIBUTE, INGEST_IDENTITY_HEADER, IngestContext, PerformanceMetric, PublishOutcome,
    SR_DEVICE_ID_HEADER, SR_WEB_PROPERTY_ID_HEADER, TelemetryOutput, encode_derived_metric_batch,
};
use serviceradar_metric_proto::pb::MetricBatch;

use super::NATSOutput;
use super::chunker::{
    MAX_PROTO_PUBLISH_BYTES, metric_request_data_points, split_logs_request, split_metrics_request,
    split_traces_request,
};
#[cfg(test)]
use super::msg_id::ensure_msg_id_header;
use super::msg_id::{chunk_msg_id, chunk_msg_id_into};
use super::push::MAX_INLINE_HEADERS;

#[cfg(test)]
fn build_headers(
    signal: &'static str,
    identity: Option<&str>,
    device_ids: &[String],
) -> async_nats::HeaderMap {
    let mut headers = async_nats::HeaderMap::new();
    headers.insert("Content-Type", "application/x-protobuf");
    headers.insert("Sr-Otlp-Signal", signal);
    if let Some(id) = identity {
        headers.insert(INGEST_IDENTITY_HEADER, id);
    }
    for device_id in device_ids {
        headers.append(SR_DEVICE_ID_HEADER, device_id.as_str());
    }
    headers
}

/// Extracts the unique `serviceradar.device_id` string values from every log
/// record attribute in `chunk`. Deduplicates in insertion order; skips blank
/// values. Returns an empty `Vec` when no records carry the attribute.
fn log_chunk_device_ids(chunk: &ExportLogsServiceRequest) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    for rl in &chunk.resource_logs {
        for sl in &rl.scope_logs {
            for record in &sl.log_records {
                for attr in &record.attributes {
                    if attr.key != DEVICE_ID_ATTRIBUTE {
                        continue;
                    }
                    if let Some(av) = &attr.value
                        && let Some(any_value::Value::StringValue(id)) = &av.value
                        && !id.is_empty()
                        && !ids.contains(id)
                    {
                        ids.push(id.clone());
                    }
                }
            }
        }
    }
    ids
}

impl NATSOutput {
    /// Zero-allocation raw publish helper using `jetstream-push` over the
    /// `LocalSet` publisher worker. Used directly by the telemetry handlers and
    /// steady-state zero-allocation integration tests.
    #[doc(hidden)]
    pub async fn publish_raw_with_headers(
        &self,
        subject: &str,
        msg_id: &[u8],
        extra_headers: &[(&[u8], &[u8])],
        payload: Bytes,
    ) -> Result<()> {
        let _permit = self
            .publish_permits
            .acquire()
            .await
            .map_err(|_| anyhow!("NATS publish semaphore closed"))?;

        let (push, generation, cert_policy) = self.current_push().await?;
        if let Some(guard) = &cert_policy {
            guard
                .ensure_authorized()
                .map_err(anyhow::Error::from_boxed)?;
        }

        let ack_result = push
            .publish(
                subject.as_bytes(),
                self.config.stream.as_bytes(),
                self.config.domain.as_deref().map(str::as_bytes),
                msg_id,
                extra_headers,
                payload,
                self.config.timeout,
            )
            .await;

        match ack_result {
            Ok(ack) => {
                debug!(
                    "NATS publish acknowledged: stream={}, sequence={}",
                    self.config.stream, ack.sequence
                );
                Ok(())
            }
            Err(err) => {
                error!("Failed to publish to NATS ({subject}): {err}");
                if err.is_stream_missing() {
                    self.try_recover_after_error(generation, subject).await;
                }
                Err(err.into())
            }
        }
    }

    async fn publish_chunk_with_otlp_headers(
        &self,
        subject: &str,
        payload: Vec<u8>,
        signal: &str,
        otlp_signal: &'static str,
        identity: Option<&str>,
        device_ids: &[String],
        index: usize,
    ) -> Result<()> {
        let mut msg_id_buf = [0u8; 96];
        let fallback_id;
        let msg_id_bytes: &[u8] = if let Some(len) =
            chunk_msg_id_into(signal, subject, identity, &payload, index, &mut msg_id_buf)
        {
            &msg_id_buf[..len]
        } else {
            fallback_id = chunk_msg_id(signal, subject, identity, &payload, index);
            fallback_id.as_bytes()
        };

        let fixed_count = 2 + usize::from(identity.is_some());
        if fixed_count + device_ids.len() <= MAX_INLINE_HEADERS {
            let mut hdrs = [(&[][..], &[][..]); MAX_INLINE_HEADERS];
            hdrs[0] = (b"Content-Type", b"application/x-protobuf");
            hdrs[1] = (b"Sr-Otlp-Signal", otlp_signal.as_bytes());
            let mut pos = 2;
            if let Some(id) = identity {
                hdrs[pos] = (INGEST_IDENTITY_HEADER.as_bytes(), id.as_bytes());
                pos += 1;
            }
            for device_id in device_ids {
                hdrs[pos] = (SR_DEVICE_ID_HEADER.as_bytes(), device_id.as_bytes());
                pos += 1;
            }
            self.publish_raw_with_headers(subject, msg_id_bytes, &hdrs[..pos], Bytes::from(payload))
                .await
        } else {
            let mut hdrs = Vec::with_capacity(fixed_count + device_ids.len());
            hdrs.push((
                b"Content-Type".as_slice(),
                b"application/x-protobuf".as_slice(),
            ));
            hdrs.push((b"Sr-Otlp-Signal".as_slice(), otlp_signal.as_bytes()));
            if let Some(id) = identity {
                hdrs.push((INGEST_IDENTITY_HEADER.as_bytes(), id.as_bytes()));
            }
            for device_id in device_ids {
                hdrs.push((SR_DEVICE_ID_HEADER.as_bytes(), device_id.as_bytes()));
            }
            self.publish_raw_with_headers(subject, msg_id_bytes, &hdrs, Bytes::from(payload))
                .await
        }
    }

    async fn publish_chunk_with_rum_headers(
        &self,
        subject: &str,
        payload: Vec<u8>,
        signal: &str,
        web_property_id: &str,
    ) -> Result<()> {
        let mut msg_id_buf = [0u8; 96];
        let fallback_id;
        let msg_id_bytes: &[u8] = if let Some(len) =
            chunk_msg_id_into(signal, subject, None, &payload, 0, &mut msg_id_buf)
        {
            &msg_id_buf[..len]
        } else {
            fallback_id = chunk_msg_id(signal, subject, None, &payload, 0);
            fallback_id.as_bytes()
        };
        let hdrs: [(&[u8], &[u8]); 1] = [(
            SR_WEB_PROPERTY_ID_HEADER.as_bytes(),
            web_property_id.as_bytes(),
        )];
        self.publish_raw_with_headers(subject, msg_id_bytes, &hdrs, Bytes::from(payload))
            .await
    }
}

#[tonic::async_trait]
impl TelemetryOutput for NATSOutput {
    /// Publishes traces to NATS. `rejected` counts individual spans dropped
    /// because a single span's encoded size exceeds the publish budget;
    /// callers report these via OTLP partial_success.
    async fn publish_traces(
        &self,
        traces: &ExportTraceServiceRequest,
        ctx: &IngestContext,
    ) -> Result<PublishOutcome> {
        let span_count = traces
            .resource_spans
            .iter()
            .map(|rs| {
                rs.scope_spans
                    .iter()
                    .map(|ss| ss.spans.len())
                    .sum::<usize>()
            })
            .sum::<usize>();

        debug!(
            "Publishing {} resource spans with {} total spans to NATS",
            traces.resource_spans.len(),
            span_count
        );

        let traces_subject = format!("{}.traces.raw", self.config.subject);
        if self.disabled {
            debug!("NATS output disabled; dropping traces");
            return Ok(PublishOutcome {
                published: span_count,
                rejected: 0,
            });
        }

        let (trace_chunks, rejected) = split_traces_request(traces, MAX_PROTO_PUBLISH_BYTES);
        if rejected > 0 {
            crate::metrics::record_rejected("traces", "oversize", rejected);
        }
        debug!(
            "Publishing {} trace chunk(s) to subject: {}",
            trace_chunks.len(),
            traces_subject
        );

        for (index, chunk) in trace_chunks.iter().enumerate() {
            let mut payload = Vec::with_capacity(chunk.encoded_len());
            chunk.encode(&mut payload)?;
            debug!(
                "Encoded trace chunk {}/{}: {} bytes",
                index + 1,
                trace_chunks.len(),
                payload.len()
            );
            self.publish_chunk_with_otlp_headers(
                &traces_subject,
                payload,
                "traces",
                "traces",
                ctx.identity.as_deref(),
                &[],
                index,
            )
            .await?;
        }

        info!(
            "Successfully published {} spans to NATS in {} message(s)",
            span_count.saturating_sub(rejected),
            trace_chunks.len()
        );
        Ok(PublishOutcome {
            published: span_count.saturating_sub(rejected),
            rejected,
        })
    }

    /// Publishes logs to NATS. `rejected` counts individual log records
    /// dropped because a single record's encoded size exceeds the publish
    /// budget; callers report these via OTLP partial_success.
    async fn publish_logs(
        &self,
        logs: &ExportLogsServiceRequest,
        ctx: &IngestContext,
    ) -> Result<PublishOutcome> {
        let logs_count = logs
            .resource_logs
            .iter()
            .map(|rl| {
                rl.scope_logs
                    .iter()
                    .map(|sl| sl.log_records.len())
                    .sum::<usize>()
            })
            .sum::<usize>();

        debug!(
            "Publishing {} resource logs with {} total log records to NATS",
            logs.resource_logs.len(),
            logs_count
        );

        let logs_subject = self.config.effective_logs_subject();
        if self.disabled {
            debug!("NATS output disabled; dropping logs");
            return Ok(PublishOutcome {
                published: logs_count,
                rejected: 0,
            });
        }

        let (log_chunks, rejected) = split_logs_request(logs, MAX_PROTO_PUBLISH_BYTES);
        if rejected > 0 {
            crate::metrics::record_rejected("logs", "oversize", rejected);
        }
        debug!(
            "Publishing {} log chunk(s) to subject: {}",
            log_chunks.len(),
            logs_subject
        );

        for (index, chunk) in log_chunks.iter().enumerate() {
            let device_ids = log_chunk_device_ids(chunk);
            let mut payload = Vec::with_capacity(chunk.encoded_len());
            chunk.encode(&mut payload)?;
            debug!(
                "Encoded log chunk {}/{}: {} bytes, {} device(s)",
                index + 1,
                log_chunks.len(),
                payload.len(),
                device_ids.len(),
            );
            self.publish_chunk_with_otlp_headers(
                logs_subject.as_ref(),
                payload,
                "logs",
                "logs",
                ctx.identity.as_deref(),
                &device_ids,
                index,
            )
            .await?;
        }

        info!(
            "Successfully published {} log records to NATS in {} message(s)",
            logs_count.saturating_sub(rejected),
            log_chunks.len()
        );
        Ok(PublishOutcome {
            published: logs_count.saturating_sub(rejected),
            rejected,
        })
    }

    async fn publish_derived_metrics(
        &self,
        metrics: &[PerformanceMetric],
        ctx: &IngestContext,
    ) -> Result<PublishOutcome> {
        if metrics.is_empty() {
            return Ok(PublishOutcome::default());
        }

        debug!("Publishing {} performance metrics to NATS", metrics.len());

        let payload = encode_derived_metric_batch(metrics);
        debug!(
            "Encoded derived metrics protobuf data: {} bytes",
            payload.len()
        );

        // Publish derived metrics beneath the wildcarded OTEL metrics stream prefix.
        let otel_metrics_subject = format!("{}.metrics.derived", self.config.subject);
        debug!("Publishing performance metrics to subject: {otel_metrics_subject}");

        if self.disabled {
            debug!("NATS output disabled; dropping metrics");
            return Ok(PublishOutcome {
                published: metrics.len(),
                rejected: 0,
            });
        }

        self.publish_chunk_with_otlp_headers(
            &otel_metrics_subject,
            payload,
            "derived_metrics",
            "metrics_derived",
            ctx.identity.as_deref(),
            &[],
            0,
        )
        .await?;

        info!(
            "Successfully published {} performance metrics to NATS",
            metrics.len()
        );
        Ok(PublishOutcome {
            published: metrics.len(),
            rejected: 0,
        })
    }

    /// Publishes raw OTLP metrics to NATS. `rejected` counts individual
    /// metric data points dropped because a single metric's encoded size
    /// exceeds the publish budget; callers report these via partial_success.
    async fn publish_raw_metrics(
        &self,
        metrics_request: &ExportMetricsServiceRequest,
        ctx: &IngestContext,
    ) -> Result<PublishOutcome> {
        debug!("Publishing raw OTLP metrics request to NATS");

        let data_point_count = metric_request_data_points(metrics_request);

        if self.disabled {
            debug!("NATS output disabled; dropping raw metrics payload");
            return Ok(PublishOutcome {
                published: data_point_count,
                rejected: 0,
            });
        }

        let raw_subject = format!("{}.metrics.raw", self.config.subject);

        let (metric_chunks, rejected) =
            split_metrics_request(metrics_request, MAX_PROTO_PUBLISH_BYTES);
        if rejected > 0 {
            crate::metrics::record_rejected("metrics", "oversize", rejected);
        }
        debug!(
            "Publishing {} raw metrics chunk(s) to subject: {}",
            metric_chunks.len(),
            raw_subject
        );

        for (index, chunk) in metric_chunks.iter().enumerate() {
            let mut payload = Vec::with_capacity(chunk.encoded_len());
            chunk.encode(&mut payload)?;
            debug!(
                "Encoded raw metrics chunk {}/{}: {} bytes",
                index + 1,
                metric_chunks.len(),
                payload.len()
            );
            self.publish_chunk_with_otlp_headers(
                &raw_subject,
                payload,
                "raw_metrics",
                "metrics_raw",
                ctx.identity.as_deref(),
                &[],
                index,
            )
            .await?;
        }

        info!(
            "Successfully published raw OTLP metrics request to NATS in {} message(s)",
            metric_chunks.len()
        );
        Ok(PublishOutcome {
            published: data_point_count.saturating_sub(rejected),
            rejected,
        })
    }

    async fn publish_rum_beacon(
        &self,
        web_property_id: &str,
        beacon: &crate::rum_proto::RumBeaconV1,
    ) -> Result<PublishOutcome> {
        if self.disabled {
            debug!("NATS output disabled; dropping RUM beacon");
            return Ok(PublishOutcome {
                published: 1,
                rejected: 0,
            });
        }

        let mut payload = Vec::with_capacity(beacon.encoded_len());
        beacon.encode(&mut payload)?;
        let subject = format!("rum.beacons.{web_property_id}");

        self.publish_chunk_with_rum_headers(&subject, payload, "rum_beacon", web_property_id)
            .await?;

        Ok(PublishOutcome {
            published: 1,
            rejected: 0,
        })
    }

    async fn publish_rum_metrics(
        &self,
        web_property_id: &str,
        metrics: &MetricBatch,
    ) -> Result<PublishOutcome> {
        if self.disabled {
            debug!("NATS output disabled; dropping RUM metrics");
            return Ok(PublishOutcome {
                published: 1,
                rejected: 0,
            });
        }

        let mut payload = Vec::with_capacity(metrics.encoded_len());
        metrics.encode(&mut payload)?;
        let subject = format!("metrics.rum.{web_property_id}");

        self.publish_chunk_with_rum_headers(&subject, payload, "rum_metrics", web_property_id)
            .await?;

        Ok(PublishOutcome {
            published: 1,
            rejected: 0,
        })
    }
}

#[cfg(test)]
#[path = "publish_tests.rs"]
mod tests;
