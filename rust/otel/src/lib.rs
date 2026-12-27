use log::{debug, error, info, warn};
use tonic::{Request, Response, Status};

pub mod agent_forward;
pub mod auth;
pub mod cli;
pub mod config;
pub mod http_server;
pub mod metrics;
pub mod nats;
pub mod output;
pub mod rum;
pub mod server;
pub mod setup;
mod span_rpc;
pub mod tls;
pub(crate) mod uuid_v7;

pub mod rum_proto {
    #![allow(
        dead_code,
        clippy::doc_overindented_list_items,
        clippy::doc_lazy_continuation
    )]
    tonic::include_proto!("serviceradar.rum.v1");
}

pub mod opentelemetry {
    #![allow(
        dead_code,
        clippy::doc_overindented_list_items,
        clippy::doc_lazy_continuation
    )]
    pub mod proto {
        pub mod collector {
            pub mod metrics {
                pub mod v1 {
                    tonic::include_proto!("opentelemetry.proto.collector.metrics.v1");
                }
            }
            pub mod trace {
                pub mod v1 {
                    tonic::include_proto!("opentelemetry.proto.collector.trace.v1");
                }
            }
            pub mod logs {
                pub mod v1 {
                    tonic::include_proto!("opentelemetry.proto.collector.logs.v1");
                }
            }
        }
        pub mod trace {
            pub mod v1 {
                tonic::include_proto!("opentelemetry.proto.trace.v1");
            }
        }
        pub mod logs {
            pub mod v1 {
                tonic::include_proto!("opentelemetry.proto.logs.v1");
            }
        }
        pub mod metrics {
            pub mod v1 {
                tonic::include_proto!("opentelemetry.proto.metrics.v1");
            }
        }
        pub mod resource {
            pub mod v1 {
                tonic::include_proto!("opentelemetry.proto.resource.v1");
            }
        }
        pub mod common {
            pub mod v1 {
                tonic::include_proto!("opentelemetry.proto.common.v1");
            }
        }
    }
}

use crate::output::{IngestContext, PerformanceMetric, TelemetryOutput};
use opentelemetry::proto::collector::logs::v1::logs_service_server::LogsService;
use opentelemetry::proto::collector::logs::v1::{
    ExportLogsPartialSuccess, ExportLogsServiceRequest, ExportLogsServiceResponse,
};
use opentelemetry::proto::collector::metrics::v1::metrics_service_server::MetricsService;
use opentelemetry::proto::collector::metrics::v1::{
    ExportMetricsPartialSuccess, ExportMetricsServiceRequest, ExportMetricsServiceResponse,
};
use opentelemetry::proto::collector::trace::v1::trace_service_server::TraceService;
use opentelemetry::proto::collector::trace::v1::{
    ExportTracePartialSuccess, ExportTraceServiceRequest, ExportTraceServiceResponse,
};
use opentelemetry::proto::metrics::v1::Metric;
use opentelemetry::proto::metrics::v1::metric::Data as MetricData;
use std::sync::{Arc, RwLock};

/// Backoff before the single NATS publish retry attempt.
const NATS_PUBLISH_RETRY_DELAY: std::time::Duration = std::time::Duration::from_millis(250);

/// Attempt a NATS publish, retrying once after a brief backoff on failure.
///
/// Returns the result of the retry if the first attempt fails. Callers decide
/// whether a final failure is fatal for the OTLP export (primary signals NACK
/// the request so SDK clients retransmit; derived data stays best-effort).
async fn publish_with_retry<T, F, Fut>(signal: &str, mut attempt: F) -> anyhow::Result<T>
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = anyhow::Result<T>>,
{
    match attempt().await {
        Ok(value) => Ok(value),
        Err(first_err) => {
            warn!(
                "Failed to publish {signal} to NATS (retrying once after {}ms): {first_err}",
                NATS_PUBLISH_RETRY_DELAY.as_millis()
            );
            tokio::time::sleep(NATS_PUBLISH_RETRY_DELAY).await;
            attempt().await
        }
    }
}

/// Error returned when an export could not be durably accepted (the NATS
/// publish failed even after a retry). The OTLP/gRPC surface maps this to
/// UNAVAILABLE and the OTLP/HTTP surface maps it to 503 so stock SDK
/// exporters retransmit the batch.
#[derive(Debug)]
pub struct ExportError {
    pub message: String,
}

impl std::fmt::Display for ExportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for ExportError {}

/// Builds the partial_success error message for records rejected because a
/// single record exceeded the maximum encoded size.
fn oversize_partial_message(rejected: usize) -> String {
    format!("{rejected} records exceeded max encoded size")
}

/// Extracts the `service.name` resource attribute from an OTLP resource,
/// returning `"unknown_service"` when it is absent or not a string value.
fn resource_service_name(resource: Option<&opentelemetry::proto::resource::v1::Resource>) -> &str {
    resource
        .and_then(|r| {
            r.attributes
                .iter()
                .find(|kv| kv.key == "service.name")
                .and_then(|kv| kv.value.as_ref())
                .and_then(|v| {
                    if let Some(opentelemetry::proto::common::v1::any_value::Value::StringValue(
                        s,
                    )) = &v.value
                    {
                        Some(s.as_str())
                    } else {
                        None
                    }
                })
        })
        .unwrap_or("unknown_service")
}

/// Hot-swappable handle to the active output backend.
///
/// The `RwLock` is only ever held long enough to clone the inner `Arc`
/// (per-export reads) or swap it (runtime reconfiguration) — never across a
/// publish await — so concurrent exports publish without any global
/// serialization (the old `Arc<Mutex<NATSOutput>>` head-of-line blocking).
type OutputSlot = RwLock<Arc<dyn TelemetryOutput>>;

#[derive(Clone)]
pub struct ServiceRadarCollector {
    output: Option<Arc<OutputSlot>>,
}

impl ServiceRadarCollector {
    pub async fn new(
        nats_config: Option<nats::NATSConfig>,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        debug!("Creating ServiceRadarCollector");

        let output: Option<Arc<OutputSlot>> = if let Some(config) = nats_config {
            debug!("Initializing NATS output for collector");
            match nats::NATSOutput::new(config).await {
                Ok(output) => {
                    debug!("NATS output created successfully");
                    let output: Arc<dyn TelemetryOutput> = Arc::new(output);
                    Some(Arc::new(RwLock::new(output)))
                }
                Err(e) => {
                    error!("Failed to initialize NATS output: {e}");
                    return Err(e.into());
                }
            }
        } else {
            debug!("No NATS configuration provided, collector will not forward traces");
            None
        };

        debug!(
            "ServiceRadarCollector created with output backend: {}",
            output.is_some()
        );
        Ok(Self { output })
    }

    /// Builds a collector around an arbitrary output backend.
    ///
    /// This is the seam the planned agent-forward and OTLP-exporter edge
    /// backends (and tests) plug into; see [`crate::output`] for the backend
    /// roadmap.
    pub fn with_output(output: Arc<dyn TelemetryOutput>) -> Self {
        Self {
            output: Some(Arc::new(RwLock::new(output))),
        }
    }

    /// Clones the current output backend handle out of the slot. The lock is
    /// released before any publish await.
    fn output_handle(&self) -> Option<Arc<dyn TelemetryOutput>> {
        self.output.as_ref().map(|slot| match slot.read() {
            Ok(guard) => Arc::clone(&guard),
            Err(poisoned) => Arc::clone(&poisoned.into_inner()),
        })
    }

    fn swap_output(slot: &OutputSlot, new_output: Arc<dyn TelemetryOutput>) {
        match slot.write() {
            Ok(mut guard) => *guard = new_output,
            Err(poisoned) => *poisoned.into_inner() = new_output,
        }
    }

    /// Reconfigure NATS output at runtime. If None, disables output. If Some, rebuilds the output.
    pub async fn reconfigure_nats(&self, nats_config: Option<nats::NATSConfig>) {
        debug!("Reconfiguring NATS output for collector");
        match nats_config {
            Some(cfg) => match nats::NATSOutput::new(cfg).await {
                Ok(new_output) => {
                    if let Some(slot) = &self.output {
                        Self::swap_output(slot, Arc::new(new_output));
                        info!("NATS output reconfigured successfully");
                    } else {
                        warn!("NATS output not initialized; restart required to enable output");
                    }
                }
                Err(e) => {
                    error!("Failed to reconfigure NATS output: {e}");
                }
            },
            None => {
                if let Some(slot) = &self.output {
                    // Replace with a disabled output that drops
                    Self::swap_output(slot, Arc::new(nats::NATSOutput::disabled()));
                    info!("NATS output disabled via reconfiguration");
                } else {
                    debug!("NATS output already disabled");
                }
            }
        }
    }
}

impl std::fmt::Debug for ServiceRadarCollector {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ServiceRadarCollector")
            .field("output", &self.output.is_some())
            .finish()
    }
}

mod exports;

impl ServiceRadarCollector {
    /// Shared OTLP logs export handler used by both the gRPC and HTTP
    /// transports.
    pub async fn handle_logs(
        &self,
        logs_data: ExportLogsServiceRequest,
        ctx: &IngestContext,
    ) -> Result<ExportLogsServiceResponse, ExportError> {
        let logs_count = logs_data
            .resource_logs
            .iter()
            .map(|rl| {
                rl.scope_logs
                    .iter()
                    .map(|sl| sl.log_records.len())
                    .sum::<usize>()
            })
            .sum::<usize>();

        info!(
            "Received OTEL logs export request: {} resource logs, {} total log records",
            logs_data.resource_logs.len(),
            logs_count
        );
        metrics::record_received("logs", logs_count);

        // Log some debug details about the logs
        if log::log_enabled!(log::Level::Debug) {
            for (i, resource_log) in logs_data.resource_logs.iter().enumerate() {
                let resource_attrs = resource_log
                    .resource
                    .as_ref()
                    .map(|r| r.attributes.len())
                    .unwrap_or(0);
                debug!(
                    "Resource log {}: {} scope logs, {} resource attributes",
                    i,
                    resource_log.scope_logs.len(),
                    resource_attrs
                );

                for (j, scope_log) in resource_log.scope_logs.iter().enumerate() {
                    let scope_name = scope_log
                        .scope
                        .as_ref()
                        .map(|s| s.name.as_str())
                        .unwrap_or("unknown");
                    debug!(
                        "  Scope log {}: '{}' with {} log records",
                        j,
                        scope_name,
                        scope_log.log_records.len()
                    );
                }
            }
        }

        // Send to NATS if configured. A publish failure (after one retry)
        // fails the export so SDK clients retransmit instead of silently
        // losing log records.
        let mut rejected_log_records = 0usize;
        if let Some(output) = self.output_handle() {
            debug!("Forwarding logs to NATS");
            let publish_result = publish_with_retry("logs", || async {
                output.publish_logs(&logs_data, ctx).await
            })
            .await;
            match publish_result {
                Ok(outcome) => {
                    rejected_log_records = outcome.rejected;
                    metrics::record_published("logs", outcome.published);
                }
                Err(e) => {
                    metrics::record_publish_failure("logs", logs_count);
                    error!("Failed to publish logs to NATS after retry: {e}");
                    return Err(ExportError {
                        message: format!("failed to publish logs to NATS after retry: {e}"),
                    });
                }
            }
        } else {
            debug!("No NATS output configured, logs received but not forwarded");
        }

        debug!("OTEL logs export request completed successfully");
        // Per the OTLP spec, partial_success MUST be unset on full success;
        // it is only populated when log records were actually rejected.
        Ok(ExportLogsServiceResponse {
            partial_success: (rejected_log_records > 0).then(|| ExportLogsPartialSuccess {
                rejected_log_records: rejected_log_records as i64,
                error_message: oversize_partial_message(rejected_log_records),
            }),
        })
    }
}

/// Reads the identity established by the ingestion-auth interceptor
/// ([`crate::auth::grpc_auth_interceptor`]) back out of the gRPC request
/// extensions; absent extension (interceptor not installed) means anonymous.
fn grpc_ingest_context(extensions: &tonic::Extensions) -> IngestContext {
    IngestContext {
        identity: extensions
            .get::<crate::auth::AuthenticatedIdentity>()
            .and_then(|identity| identity.0.clone()),
    }
}

#[tonic::async_trait]
impl TraceService for ServiceRadarCollector {
    async fn export(
        &self,
        request: Request<ExportTraceServiceRequest>,
    ) -> Result<Response<ExportTraceServiceResponse>, Status> {
        let ctx = grpc_ingest_context(request.extensions());
        self.handle_traces(request.into_inner(), &ctx)
            .await
            .map(Response::new)
            .map_err(|e| Status::unavailable(e.message))
    }
}

#[tonic::async_trait]
impl MetricsService for ServiceRadarCollector {
    async fn export(
        &self,
        request: Request<ExportMetricsServiceRequest>,
    ) -> Result<Response<ExportMetricsServiceResponse>, Status> {
        let ctx = grpc_ingest_context(request.extensions());
        self.handle_metrics(request.into_inner(), &ctx)
            .await
            .map(Response::new)
            .map_err(|e| Status::unavailable(e.message))
    }
}

#[tonic::async_trait]
impl LogsService for ServiceRadarCollector {
    async fn export(
        &self,
        request: Request<ExportLogsServiceRequest>,
    ) -> Result<Response<ExportLogsServiceResponse>, Status> {
        let ctx = grpc_ingest_context(request.extensions());
        self.handle_logs(request.into_inner(), &ctx)
            .await
            .map(Response::new)
            .map_err(|e| Status::unavailable(e.message))
    }
}

fn count_metric_data_points(metric: &Metric) -> usize {
    match metric.data {
        Some(ref data) => match data {
            MetricData::Gauge(gauge) => gauge.data_points.len(),
            MetricData::Sum(sum) => sum.data_points.len(),
            MetricData::Histogram(histogram) => histogram.data_points.len(),
            MetricData::ExponentialHistogram(histogram) => histogram.data_points.len(),
            MetricData::Summary(summary) => summary.data_points.len(),
        },
        None => 0,
    }
}

#[cfg(test)]
mod tests;
