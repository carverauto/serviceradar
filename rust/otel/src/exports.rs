use super::*;

impl ServiceRadarCollector {
    /// Shared OTLP traces export handler used by both the gRPC and HTTP
    /// transports.
    pub async fn handle_traces(
        &self,
        trace_data: ExportTraceServiceRequest,
        ctx: &IngestContext,
    ) -> Result<ExportTraceServiceResponse, ExportError> {
        let span_count = trace_data
            .resource_spans
            .iter()
            .map(|rs| {
                rs.scope_spans
                    .iter()
                    .map(|ss| ss.spans.len())
                    .sum::<usize>()
            })
            .sum::<usize>();

        info!(
            "Received OTEL export request: {} resource spans, {} total spans",
            trace_data.resource_spans.len(),
            span_count
        );
        metrics::record_received("traces", span_count);

        // Calculate durations and collect performance metrics for NATS publishing
        let mut performance_metrics = Vec::new();

        for resource_span in &trace_data.resource_spans {
            // Extract service name from resource attributes
            let service_name = resource_service_name(resource_span.resource.as_ref());

            for scope_span in &resource_span.scope_spans {
                for span in &scope_span.spans {
                    // Calculate span duration
                    let duration_ns = span
                        .end_time_unix_nano
                        .saturating_sub(span.start_time_unix_nano);
                    let duration_ms = duration_ns as f64 / 1_000_000.0;
                    let duration_seconds = duration_ns as f64 / 1_000_000_000.0;

                    // Extract trace_id as hex string for easier correlation
                    let trace_id = hex::encode(&span.trace_id);
                    let span_id = hex::encode(&span.span_id);

                    // Extract additional context from span attributes
                    // Integers matter too: earlier conventions send status codes that way.
                    let integer_attrs: Vec<(&str, String)> = span
                        .attributes
                        .iter()
                        .filter_map(|attr| match attr.value.as_ref()?.value.as_ref()? {
                            opentelemetry::proto::common::v1::any_value::Value::IntValue(value) => {
                                Some((attr.key.as_str(), value.to_string()))
                            }
                            _ => None,
                        })
                        .collect();
                    let mut span_attrs: std::collections::HashMap<&str, &str> = integer_attrs
                        .iter()
                        .map(|(key, value)| (*key, value.as_str()))
                        .collect();
                    for attr in &span.attributes {
                        let Some(value) = &attr.value else {
                            continue;
                        };
                        let Some(opentelemetry::proto::common::v1::any_value::Value::StringValue(
                            s,
                        )) = &value.value
                        else {
                            continue;
                        };
                        span_attrs.insert(attr.key.as_str(), s.as_str());
                    }

                    // Record Prometheus metrics
                    let span_kind = metrics::span_kind_to_string(span.kind);
                    metrics::record_span_metrics(
                        service_name,
                        &span.name,
                        span_kind,
                        duration_seconds,
                        &span_attrs,
                    );

                    let is_slow = duration_ms > 100.0;

                    if !is_slow {
                        continue;
                    }
                    let grpc = span_rpc::grpc_call(&span_attrs);
                    let metric_type = if grpc.is_some() {
                        "grpc"
                    } else if span_attrs.contains_key("http.method") || span_attrs.contains_key("http.route") {
                        "http"
                    } else {
                        "slow_span"
                    };
                    warn!(
                        "PERF METRIC - Service: '{}', Span: '{}', Duration: {:.3}ms, TraceID: {}, SpanID: {}",
                        service_name, span.name, duration_ms, trace_id, span_id
                    );
                    performance_metrics.push(PerformanceMetric {
                        timestamp: crate::output::observation_time(
                            span.end_time_unix_nano,
                            span.start_time_unix_nano,
                        ),
                        trace_id,
                        span_id,
                        service_name: service_name.to_string(),
                        span_name: span.name.clone(),
                        span_kind: span_kind.to_string(),
                        duration_ms,
                        duration_seconds,
                        metric_type: metric_type.into(),
                        http_method: span_attrs.get("http.method").map(|s| s.to_string()),
                        http_route: span_attrs.get("http.route").map(|s| s.to_string()),
                        http_status_code: span_attrs.get("http.status_code").map(|s| s.to_string()),
                        grpc_service: grpc.as_ref().map(|call| call.service.to_owned()),
                        grpc_method: grpc.as_ref().map(|call| call.method.to_owned()),
                        grpc_status_code: grpc.and_then(|call| call.status).map(str::to_owned),
                        is_slow,
                        component: "otel-collector".into(),
                        level: "warn".into(),
                    });
                }
            }
        }

        // Publish performance metrics to the output backend
        if performance_metrics.is_empty() {
            // Nothing to publish
        } else if let Some(output) = self.output_handle() {
            debug!(
                "Publishing {} performance metrics to NATS",
                performance_metrics.len()
            );
            metrics::record_received("span_metrics", performance_metrics.len());
            let publish_result = publish_with_retry("span_metrics", || async {
                output
                    .publish_derived_metrics(&performance_metrics, ctx)
                    .await
            })
            .await;
            match publish_result {
                Ok(outcome) => metrics::record_published("span_metrics", outcome.published),
                Err(e) => {
                    metrics::record_publish_failure("span_metrics", performance_metrics.len());
                    // Derived span metrics stay best-effort: losing them must
                    // not force SDK clients to retransmit the spans they are
                    // derived from. The primary span publish below is what
                    // decides the request outcome.
                    error!("Failed to publish performance metrics to NATS after retry: {e}");
                }
            }
        }

        // Log detailed debug information if enabled
        if log::log_enabled!(log::Level::Debug) {
            for (i, resource_span) in trace_data.resource_spans.iter().enumerate() {
                let resource_attrs = resource_span
                    .resource
                    .as_ref()
                    .map(|r| r.attributes.len())
                    .unwrap_or(0);
                debug!(
                    "Resource span {}: {} scope spans, {} resource attributes",
                    i,
                    resource_span.scope_spans.len(),
                    resource_attrs
                );

                for (j, scope_span) in resource_span.scope_spans.iter().enumerate() {
                    let scope_name = scope_span
                        .scope
                        .as_ref()
                        .map(|s| s.name.as_str())
                        .unwrap_or("unknown");
                    debug!(
                        "  Scope span {}: '{}' with {} spans",
                        j,
                        scope_name,
                        scope_span.spans.len()
                    );
                }
            }
        }

        // Send to NATS if configured. A publish failure (after one retry)
        // fails the export so SDK clients retransmit instead of silently
        // losing spans; downstream writers dedupe on primary key, so retries
        // are safe.
        let mut rejected_spans = 0usize;
        if let Some(output) = self.output_handle() {
            debug!("Forwarding traces to NATS");
            let publish_result = publish_with_retry("traces", || async {
                output.publish_traces(&trace_data, ctx).await
            })
            .await;
            match publish_result {
                Ok(outcome) => {
                    rejected_spans = outcome.rejected;
                    metrics::record_published("traces", outcome.published);
                }
                Err(e) => {
                    metrics::record_publish_failure("traces", span_count);
                    error!("Failed to publish traces to NATS after retry: {e}");
                    return Err(ExportError {
                        message: format!("failed to publish traces to NATS after retry: {e}"),
                    });
                }
            }
        } else {
            debug!("No NATS output configured, traces received but not forwarded");
        }

        debug!("OTEL export request completed successfully");
        // Per the OTLP spec, partial_success is unset on full success and
        // carries the rejected count when individual records were dropped
        // (e.g. a single span too large to ever publish).
        Ok(ExportTraceServiceResponse {
            partial_success: (rejected_spans > 0).then(|| ExportTracePartialSuccess {
                rejected_spans: rejected_spans as i64,
                error_message: oversize_partial_message(rejected_spans),
            }),
        })
    }

    /// Publishes an enriched RUM beacon and optional derived CWV metric batch.
    pub async fn handle_rum_beacon(
        &self,
        web_property_id: &str,
        beacon: crate::rum_proto::RumBeaconV1,
        metric_batch: Option<serviceradar_metric_proto::pb::MetricBatch>,
    ) -> Result<(), ExportError> {
        let Some(output) = self.output_handle() else {
            debug!("No NATS output configured, RUM beacon received but not forwarded");
            return Ok(());
        };

        let publish_result = publish_with_retry("rum_beacons", || async {
            output.publish_rum_beacon(web_property_id, &beacon).await
        })
        .await;

        match publish_result {
            Ok(outcome) => {
                metrics::record_published("rum_beacons", outcome.published);
            }
            Err(e) => {
                metrics::record_publish_failure("rum_beacons", 1);
                error!("Failed to publish RUM beacon to NATS after retry: {e}");
                return Err(ExportError {
                    message: format!("failed to publish RUM beacon to NATS after retry: {e}"),
                });
            }
        }

        if let Some(batch) = metric_batch {
            if let Err(e) = output.publish_rum_metrics(web_property_id, &batch).await {
                warn!("Failed to publish derived RUM metrics (non-fatal): {e}");
                metrics::record_publish_failure("rum_metrics", 1);
            } else {
                metrics::record_published("rum_metrics", 1);
            }
        }

        Ok(())
    }
}

impl ServiceRadarCollector {
    /// Shared OTLP metrics export handler used by both the gRPC and HTTP
    /// transports.
    pub async fn handle_metrics(
        &self,
        metrics_data: ExportMetricsServiceRequest,
        ctx: &IngestContext,
    ) -> Result<ExportMetricsServiceResponse, ExportError> {
        let resource_metric_count = metrics_data.resource_metrics.len();
        let mut scope_metric_count = 0usize;
        let mut metric_count = 0usize;
        let mut data_point_count = 0usize;

        for resource_metrics in &metrics_data.resource_metrics {
            scope_metric_count += resource_metrics.scope_metrics.len();
            for scope_metrics in &resource_metrics.scope_metrics {
                metric_count += scope_metrics.metrics.len();
                for metric in &scope_metrics.metrics {
                    data_point_count += count_metric_data_points(metric);
                }
            }
        }

        info!(
            "Received OTEL metrics export request: {} resource sets, {} scope sets, {} metrics, {} data points",
            resource_metric_count, scope_metric_count, metric_count, data_point_count
        );
        metrics::record_received("metrics", data_point_count);

        if log::log_enabled!(log::Level::Debug) {
            for (index, resource_metrics) in metrics_data.resource_metrics.iter().enumerate() {
                let service_name = resource_service_name(resource_metrics.resource.as_ref());

                debug!(
                    "Resource metrics {}: service='{}', scope_metrics={}, total_metrics={}",
                    index,
                    service_name,
                    resource_metrics.scope_metrics.len(),
                    resource_metrics
                        .scope_metrics
                        .iter()
                        .map(|sm| sm.metrics.len())
                        .sum::<usize>()
                );
            }
        }

        // Send to NATS if configured. A publish failure (after one retry)
        // fails the export so SDK clients retransmit instead of silently
        // losing metric points.
        let mut rejected_data_points = 0usize;
        if let Some(output) = self.output_handle() {
            debug!("Forwarding raw OTLP metrics to NATS");
            let publish_result = publish_with_retry("metrics", || async {
                output.publish_raw_metrics(&metrics_data, ctx).await
            })
            .await;
            match publish_result {
                Ok(outcome) => {
                    rejected_data_points = outcome.rejected;
                    metrics::record_published("metrics", outcome.published);
                }
                Err(e) => {
                    metrics::record_publish_failure("metrics", data_point_count);
                    error!("Failed to publish raw OTLP metrics to NATS after retry: {e}");
                    return Err(ExportError {
                        message: format!("failed to publish metrics to NATS after retry: {e}"),
                    });
                }
            }
        } else {
            debug!("No NATS output configured, metrics received but not forwarded");
        }

        // partial_success stays unset on full success per the OTLP spec.
        Ok(ExportMetricsServiceResponse {
            partial_success: (rejected_data_points > 0).then(|| ExportMetricsPartialSuccess {
                rejected_data_points: rejected_data_points as i64,
                error_message: oversize_partial_message(rejected_data_points),
            }),
        })
    }
}
