mod output_tests;

#[path = "../nats/publish_tests.rs"]
mod nats_publish_tests;

#[path = "../nats/stream_tests.rs"]
mod nats_stream_tests;

#[path = "../nats/stream_permission_tests.rs"]
mod nats_stream_permission_tests;

use super::*;
use opentelemetry::proto::common::v1::{AnyValue, KeyValue};
use opentelemetry::proto::resource::v1::Resource;
use opentelemetry::proto::trace::v1::{ResourceSpans, ScopeSpans, Span, Status as SpanStatus};

#[tokio::test]
async fn retried_trace_export_keeps_derived_bytes_and_message_id() {
    let output = Arc::new(MockOutput { fail_first_export: true, ..Default::default() });
    let collector = ServiceRadarCollector::with_output(output.clone());
    let mut request = create_test_trace_request();
    let span = &mut request.resource_spans[0].scope_spans[0].spans[0];
    for (key, value) in [("http.route", "/example"), ("http.status_code", "200"),
        ("rpc.method", "example.Service/Get"), ("rpc.status_code", "OK")] {
        span.attributes.push(KeyValue {
            key: key.into(),
            value: Some(AnyValue {
                value: Some(opentelemetry::proto::common::v1::any_value::Value::StringValue(value.into())),
            }),
        });
    }
    let ctx = IngestContext::anonymous();
    assert!(collector.handle_traces(request.clone(), &ctx).await.is_err());
    assert_eq!(output.derived.lock().unwrap().len(), 1);
    collector.handle_traces(request, &ctx).await.unwrap();
    let batches = output.derived.lock().unwrap();
    assert_eq!(batches.len(), 2);
    for batch in batches.iter() {
        assert_eq!(batch.len(), 1);
        let m = &batch[0];
        assert_eq!(m.timestamp, "2022-01-01T00:00:01+00:00");
        assert_eq!(m.metric_type, "grpc");
        assert_eq!(m.http_method.as_deref(), Some("GET"));
        assert_eq!(m.http_route.as_deref(), Some("/example"));
        assert_eq!(m.http_status_code.as_deref(), Some("200"));
        assert_eq!(m.grpc_service.as_deref(), Some("example.Service"));
        assert_eq!(m.grpc_method.as_deref(), Some("Get"));
        assert_eq!(m.grpc_status_code.as_deref(), Some("OK"));
        assert!(m.is_slow && m.level == "warn");
    }
    let first = crate::output::encode_derived_metric_batch(&batches[0]);
    let second = crate::output::encode_derived_metric_batch(&batches[1]);
    assert_eq!(first, second);
    let id = |bytes: &[u8]| {
        let mut buf = [0u8; crate::nats::msg_id::MSG_ID_BUF_LEN];
        crate::nats::msg_id::format_chunk_msg_id(
            "derived_metrics",
            "otel.metrics.derived",
            None,
            bytes,
            0,
            &mut buf,
        )
        .to_vec()
    };
    assert_eq!(id(&first), id(&second));
}

fn create_test_trace_request() -> ExportTraceServiceRequest {
    ExportTraceServiceRequest {
        resource_spans: vec![ResourceSpans {
            resource: Some(Resource {
                attributes: vec![
                    KeyValue {
                        key: "service.name".to_string(),
                        value: Some(AnyValue {
                            value: Some(
                                opentelemetry::proto::common::v1::any_value::Value::StringValue(
                                    "test-service".to_string(),
                                ),
                            ),
                        }),
                    },
                    KeyValue {
                        key: "service.version".to_string(),
                        value: Some(AnyValue {
                            value: Some(
                                opentelemetry::proto::common::v1::any_value::Value::StringValue(
                                    "1.0.0".to_string(),
                                ),
                            ),
                        }),
                    },
                ],
                dropped_attributes_count: 0,
                entity_refs: vec![],
            }),
            scope_spans: vec![ScopeSpans {
                scope: Some(opentelemetry::proto::common::v1::InstrumentationScope {
                    name: "test-instrumentation".to_string(),
                    version: "1.0.0".to_string(),
                    attributes: vec![],
                    dropped_attributes_count: 0,
                }),
                spans: vec![Span {
                    trace_id: vec![1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16],
                    span_id: vec![1, 2, 3, 4, 5, 6, 7, 8],
                    trace_state: "".to_string(),
                    parent_span_id: vec![],
                    flags: 1,
                    name: "test-span".to_string(),
                    kind: opentelemetry::proto::trace::v1::span::SpanKind::Server as i32,
                    start_time_unix_nano: 1640995200000000000, // 2022-01-01 00:00:00 UTC
                    end_time_unix_nano: 1640995201000000000,   // 2022-01-01 00:00:01 UTC
                    attributes: vec![KeyValue {
                        key: "http.method".to_string(),
                        value: Some(AnyValue {
                            value: Some(
                                opentelemetry::proto::common::v1::any_value::Value::StringValue(
                                    "GET".to_string(),
                                ),
                            ),
                        }),
                    }],
                    dropped_attributes_count: 0,
                    events: vec![],
                    dropped_events_count: 0,
                    links: vec![],
                    dropped_links_count: 0,
                    status: Some(SpanStatus {
                        message: "".to_string(),
                        code: opentelemetry::proto::trace::v1::status::StatusCode::Ok as i32,
                    }),
                }],
                schema_url: "".to_string(),
            }],
            schema_url: "https://opentelemetry.io/schemas/1.4.0".to_string(),
        }],
    }
}

#[tokio::test]
async fn test_export_success() {
    let collector = ServiceRadarCollector::new(None).await.unwrap();
    let request = tonic::Request::new(create_test_trace_request());

    let response = TraceService::export(&collector, request).await;

    assert!(response.is_ok());
    let response = response.unwrap();
    let inner = response.into_inner();
    assert!(inner.partial_success.is_none());
}

#[tokio::test]
async fn test_export_empty_request() {
    let collector = ServiceRadarCollector::new(None).await.unwrap();
    let request = tonic::Request::new(ExportTraceServiceRequest {
        resource_spans: vec![],
    });

    let response = TraceService::export(&collector, request).await;

    assert!(response.is_ok());
    let response = response.unwrap();
    let inner = response.into_inner();
    assert!(inner.partial_success.is_none());
}

#[tokio::test]
async fn test_export_multiple_resource_spans() {
    let collector = ServiceRadarCollector::new(None).await.unwrap();
    let mut request_data = create_test_trace_request();

    // Add another resource span
    request_data.resource_spans.push(ResourceSpans {
        resource: Some(Resource {
            attributes: vec![KeyValue {
                key: "service.name".to_string(),
                value: Some(AnyValue {
                    value: Some(
                        opentelemetry::proto::common::v1::any_value::Value::StringValue(
                            "another-service".to_string(),
                        ),
                    ),
                }),
            }],
            dropped_attributes_count: 0,
            entity_refs: vec![],
        }),
        scope_spans: vec![],
        schema_url: "".to_string(),
    });

    let request = tonic::Request::new(request_data);
    let response = TraceService::export(&collector, request).await;

    assert!(response.is_ok());
}

#[tokio::test]
async fn test_publish_with_retry_first_attempt_succeeds() {
    let attempts = std::cell::Cell::new(0u32);
    let result = publish_with_retry("test", || {
        attempts.set(attempts.get() + 1);
        async { Ok(()) }
    })
    .await;

    assert!(result.is_ok());
    assert_eq!(attempts.get(), 1);
}

#[tokio::test]
async fn test_publish_with_retry_recovers_on_second_attempt() {
    let attempts = std::cell::Cell::new(0u32);
    let result = publish_with_retry("test", || {
        let attempt = attempts.get() + 1;
        attempts.set(attempt);
        async move {
            if attempt == 1 {
                Err(anyhow::anyhow!("transient NATS failure"))
            } else {
                Ok(())
            }
        }
    })
    .await;

    assert!(result.is_ok());
    assert_eq!(attempts.get(), 2);
}

#[tokio::test]
async fn test_publish_with_retry_fails_after_two_attempts() {
    let attempts = std::cell::Cell::new(0u32);
    let result = publish_with_retry("test", || {
        attempts.set(attempts.get() + 1);
        async { Err::<(), anyhow::Error>(anyhow::anyhow!("NATS still down")) }
    })
    .await;

    assert!(result.is_err());
    assert_eq!(attempts.get(), 2);
    assert!(result.unwrap_err().to_string().contains("NATS still down"));
}

#[tokio::test]
async fn test_collector_debug_impl() {
    let collector = ServiceRadarCollector::new(None).await.unwrap();
    let debug_str = format!("{:?}", collector);
    assert!(debug_str.contains("ServiceRadarCollector"));
}

#[tokio::test]
async fn test_trace_data_validation() {
    let collector = ServiceRadarCollector::new(None).await.unwrap();

    // Test with malformed trace data
    let malformed_request = ExportTraceServiceRequest {
        resource_spans: vec![ResourceSpans {
            resource: None, // Missing resource
            scope_spans: vec![ScopeSpans {
                scope: None, // Missing scope
                spans: vec![],
                schema_url: "".to_string(),
            }],
            schema_url: "".to_string(),
        }],
    };

    let request = tonic::Request::new(malformed_request);
    let response = TraceService::export(&collector, request).await;

    // Should still succeed - collector accepts any valid protobuf
    assert!(response.is_ok());
}

#[tokio::test]
async fn test_metrics_export_success() {
    let collector = ServiceRadarCollector::new(None).await.unwrap();
    let request = tonic::Request::new(ExportMetricsServiceRequest {
        resource_metrics: vec![],
    });

    let response = MetricsService::export(&collector, request).await;
    assert!(response.is_ok());
}

#[tokio::test]
async fn test_logs_export_success() {
    let collector = ServiceRadarCollector::new(None).await.unwrap();
    let request = tonic::Request::new(create_test_logs_request());

    let response = LogsService::export(&collector, request).await;

    assert!(response.is_ok());
    let response = response.unwrap();
    let inner = response.into_inner();
    // OTLP spec: partial_success MUST be unset on full success.
    assert!(inner.partial_success.is_none());
}

fn create_test_logs_request() -> ExportLogsServiceRequest {
    ExportLogsServiceRequest {
        resource_logs: vec![opentelemetry::proto::logs::v1::ResourceLogs {
            resource: Some(opentelemetry::proto::resource::v1::Resource {
                attributes: vec![opentelemetry::proto::common::v1::KeyValue {
                    key: "service.name".to_string(),
                    value: Some(opentelemetry::proto::common::v1::AnyValue {
                        value: Some(
                            opentelemetry::proto::common::v1::any_value::Value::StringValue(
                                "test-service".to_string(),
                            ),
                        ),
                    }),
                }],
                dropped_attributes_count: 0,
                entity_refs: vec![],
            }),
            scope_logs: vec![opentelemetry::proto::logs::v1::ScopeLogs {
                scope: Some(opentelemetry::proto::common::v1::InstrumentationScope {
                    name: "test-logger".to_string(),
                    version: "1.0.0".to_string(),
                    attributes: vec![],
                    dropped_attributes_count: 0,
                }),
                log_records: vec![opentelemetry::proto::logs::v1::LogRecord {
                    time_unix_nano: 1640995200000000000, // 2022-01-01 00:00:00 UTC
                    observed_time_unix_nano: 1640995200000000000,
                    severity_number: opentelemetry::proto::logs::v1::SeverityNumber::Info
                        as i32,
                    severity_text: "INFO".to_string(),
                    body: Some(opentelemetry::proto::common::v1::AnyValue {
                        value: Some(
                            opentelemetry::proto::common::v1::any_value::Value::StringValue(
                                "Test log message".to_string(),
                            ),
                        ),
                    }),
                    attributes: vec![],
                    dropped_attributes_count: 0,
                    flags: 0,
                    trace_id: vec![],
                    span_id: vec![],
                    event_name: "".to_string(),
                }],
                schema_url: "".to_string(),
            }],
            schema_url: "https://opentelemetry.io/schemas/1.4.0".to_string(),
        }],
    }
}

/// Test double for the output seam: counts calls, optionally fails or
/// reports rejected records.
#[derive(Default)]
struct MockOutput {
    trace_calls: std::sync::atomic::AtomicUsize,
    log_calls: std::sync::atomic::AtomicUsize,
    metric_calls: std::sync::atomic::AtomicUsize,
    rejected: usize,
    fail: bool,
    fail_first_export: bool,
    derived: std::sync::Mutex<Vec<Vec<PerformanceMetric>>>,
    /// Last [`IngestContext`] seen by any publish method, for asserting
    /// identity threading from the listeners into the output backend.
    last_ctx: std::sync::Mutex<Option<IngestContext>>,
}

impl MockOutput {
    fn record_ctx(&self, ctx: &IngestContext) {
        *self.last_ctx.lock().unwrap() = Some(ctx.clone());
    }

    fn last_identity(&self) -> Option<String> {
        self.last_ctx
            .lock()
            .unwrap()
            .as_ref()
            .and_then(|ctx| ctx.identity.clone())
    }
}

impl MockOutput {
    fn outcome(&self, total: usize) -> anyhow::Result<crate::output::PublishOutcome> {
        if self.fail {
            anyhow::bail!("mock output failure");
        }
        Ok(crate::output::PublishOutcome {
            published: total.saturating_sub(self.rejected),
            rejected: self.rejected,
        })
    }
}

#[tonic::async_trait]
impl TelemetryOutput for MockOutput {
    async fn publish_traces(
        &self,
        traces: &ExportTraceServiceRequest,
        ctx: &IngestContext,
    ) -> anyhow::Result<crate::output::PublishOutcome> {
        self.record_ctx(ctx);
        let call = self.trace_calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        if self.fail_first_export && call < 2 {
            anyhow::bail!("primary trace publish failed");
        }
        let spans = traces
            .resource_spans
            .iter()
            .flat_map(|rs| rs.scope_spans.iter())
            .map(|ss| ss.spans.len())
            .sum();
        self.outcome(spans)
    }

    async fn publish_logs(
        &self,
        logs: &ExportLogsServiceRequest,
        ctx: &IngestContext,
    ) -> anyhow::Result<crate::output::PublishOutcome> {
        self.record_ctx(ctx);
        self.log_calls
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let records = logs
            .resource_logs
            .iter()
            .flat_map(|rl| rl.scope_logs.iter())
            .map(|sl| sl.log_records.len())
            .sum();
        self.outcome(records)
    }

    async fn publish_raw_metrics(
        &self,
        _metrics: &ExportMetricsServiceRequest,
        ctx: &IngestContext,
    ) -> anyhow::Result<crate::output::PublishOutcome> {
        self.record_ctx(ctx);
        self.metric_calls
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        self.outcome(0)
    }

    async fn publish_derived_metrics(
        &self,
        metrics: &[PerformanceMetric],
        ctx: &IngestContext,
    ) -> anyhow::Result<crate::output::PublishOutcome> {
        self.record_ctx(ctx);
        self.derived.lock().unwrap().push(metrics.to_vec());
        self.outcome(metrics.len())
    }

    async fn publish_rum_beacon(
        &self,
        _web_property_id: &str,
        _beacon: &crate::rum_proto::RumBeaconV1,
    ) -> anyhow::Result<crate::output::PublishOutcome> {
        self.outcome(1)
    }

    async fn publish_rum_metrics(
        &self,
        _web_property_id: &str,
        _metrics: &serviceradar_metric_proto::pb::MetricBatch,
    ) -> anyhow::Result<crate::output::PublishOutcome> {
        self.outcome(1)
    }
}
