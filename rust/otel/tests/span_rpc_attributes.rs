//! gRPC attributes of an exported span, as seen in the derived performance metric.

use std::sync::{Arc, Mutex};

use otel::ServiceRadarCollector;
use otel::opentelemetry::proto::collector::logs::v1::ExportLogsServiceRequest;
use otel::opentelemetry::proto::collector::metrics::v1::ExportMetricsServiceRequest;
use otel::opentelemetry::proto::collector::trace::v1::ExportTraceServiceRequest;
use otel::opentelemetry::proto::common::v1::any_value::Value;
use otel::opentelemetry::proto::common::v1::{AnyValue, KeyValue};
use otel::opentelemetry::proto::trace::v1::{ResourceSpans, ScopeSpans, Span};
use otel::output::{IngestContext, PerformanceMetric, PublishOutcome, TelemetryOutput};
use otel::rum_proto::RumBeaconV1;
use serviceradar_metric_proto::pb::MetricBatch;

#[derive(Default)]
struct RecordingOutput(Mutex<Vec<PerformanceMetric>>);

#[tonic::async_trait]
impl TelemetryOutput for RecordingOutput {
    async fn publish_traces(
        &self,
        _traces: &ExportTraceServiceRequest,
        _ctx: &IngestContext,
    ) -> anyhow::Result<PublishOutcome> {
        Ok(PublishOutcome::default())
    }

    async fn publish_logs(
        &self,
        _logs: &ExportLogsServiceRequest,
        _ctx: &IngestContext,
    ) -> anyhow::Result<PublishOutcome> {
        Ok(PublishOutcome::default())
    }

    async fn publish_raw_metrics(
        &self,
        _metrics: &ExportMetricsServiceRequest,
        _ctx: &IngestContext,
    ) -> anyhow::Result<PublishOutcome> {
        Ok(PublishOutcome::default())
    }

    async fn publish_derived_metrics(
        &self,
        metrics: &[PerformanceMetric],
        _ctx: &IngestContext,
    ) -> anyhow::Result<PublishOutcome> {
        self.0.lock().unwrap().extend_from_slice(metrics);
        Ok(PublishOutcome::default())
    }

    async fn publish_rum_beacon(
        &self,
        _web_property_id: &str,
        _beacon: &RumBeaconV1,
    ) -> anyhow::Result<PublishOutcome> {
        Ok(PublishOutcome::default())
    }

    async fn publish_rum_metrics(
        &self,
        _web_property_id: &str,
        _metrics: &MetricBatch,
    ) -> anyhow::Result<PublishOutcome> {
        Ok(PublishOutcome::default())
    }
}

fn text(value: &str) -> Value {
    Value::StringValue(value.to_owned())
}

/// Exports one slow span and returns the (service, method, status) of its gRPC metric.
async fn grpc_metric(attributes: Vec<(&str, Value)>) -> (String, String, Option<String>) {
    exported_grpc_metric(attributes)
        .await
        .expect("a slow gRPC span with rpc.method must produce a gRPC metric")
}

/// Exports one slow span and returns its gRPC metric, if any.
async fn exported_grpc_metric(
    attributes: Vec<(&str, Value)>,
) -> Option<(String, String, Option<String>)> {
    let output = Arc::new(RecordingOutput::default());
    let collector = ServiceRadarCollector::with_output(output.clone());
    let request = ExportTraceServiceRequest {
        resource_spans: vec![ResourceSpans {
            scope_spans: vec![ScopeSpans {
                spans: vec![Span {
                    name: "rpc".to_owned(),
                    end_time_unix_nano: 250_000_000,
                    attributes: attributes
                        .into_iter()
                        .map(|(key, value)| KeyValue {
                            key: key.to_owned(),
                            value: Some(AnyValue { value: Some(value) }),
                        })
                        .collect(),
                    ..Default::default()
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
    };
    collector
        .handle_traces(request, &IngestContext::anonymous())
        .await
        .unwrap();
    let metrics = output.0.lock().unwrap();
    metrics
        .iter()
        .find(|metric| metric.metric_type == "grpc")
        .map(|grpc| {
            (
                grpc.grpc_service.clone().unwrap(),
                grpc.grpc_method.clone().unwrap(),
                grpc.grpc_status_code.clone(),
            )
        })
}

/// OpenTelemetry RPC conventions since semconv 1.45, which otelgrpc 0.73 emits: the method
/// holds the service, and the status is a canonical code name.
#[tokio::test]
async fn current_conventions_keep_service_method_and_status() {
    assert_eq!(
        grpc_metric(vec![
            ("rpc.system.name", text("grpc")),
            ("rpc.method", text("example.v1.Inventory/List")),
            ("rpc.status_code", text("UNAVAILABLE")),
        ])
        .await,
        (
            "example.v1.Inventory".to_owned(),
            "List".to_owned(),
            Some("UNAVAILABLE".to_owned())
        )
    );
}

/// Earlier conventions send the status as an integer; code 14 is UNAVAILABLE in the gRPC
/// status code registry. Both forms must land on one value so a filter finds every call.
#[tokio::test]
async fn earlier_conventions_report_the_same_status_name() {
    assert_eq!(
        grpc_metric(vec![
            ("rpc.system", text("grpc")),
            ("rpc.service", text("example.v1.Inventory")),
            ("rpc.method", text("List")),
            ("rpc.grpc.status_code", Value::IntValue(14)),
        ])
        .await,
        (
            "example.v1.Inventory".to_owned(),
            "List".to_owned(),
            Some("UNAVAILABLE".to_owned())
        )
    );
}

/// A status outside the registry is reported as sent, and a missing one stays missing.
#[tokio::test]
async fn unknown_and_missing_statuses_are_not_invented() {
    let call = |status: Option<Value>| {
        let mut attributes = vec![("rpc.method", text("example.v1.Inventory/List"))];
        attributes.extend(status.map(|value| ("rpc.grpc.status_code", value)));
        attributes
    };
    assert_eq!(
        grpc_metric(call(Some(Value::IntValue(99)))).await.2,
        Some("99".to_owned())
    );
    assert_eq!(grpc_metric(call(None)).await.2, None);
}

/// `rpc.status_code` is shared by every RPC system, so a JSON-RPC status 1 is not the gRPC
/// code CANCELLED, and such a span is not a gRPC call at all.
#[tokio::test]
async fn other_rpc_systems_are_not_grpc_calls() {
    assert_eq!(
        exported_grpc_metric(vec![
            ("rpc.system.name", text("jsonrpc")),
            ("rpc.method", text("subtract")),
            ("rpc.status_code", text("1")),
        ])
        .await,
        None
    );
}
