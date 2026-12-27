use super::*;

#[tokio::test]
async fn test_collector_publishes_through_output_trait() {
    let output = Arc::new(MockOutput::default());
    let collector = ServiceRadarCollector::with_output(output.clone());

    let response = collector
        .handle_traces(create_test_trace_request(), &IngestContext::anonymous())
        .await
        .unwrap();
    assert!(response.partial_success.is_none());
    assert_eq!(
        output.trace_calls.load(std::sync::atomic::Ordering::SeqCst),
        1
    );

    let response = collector
        .handle_logs(create_test_logs_request(), &IngestContext::anonymous())
        .await
        .unwrap();
    assert!(response.partial_success.is_none());
    assert_eq!(
        output.log_calls.load(std::sync::atomic::Ordering::SeqCst),
        1
    );
}

#[tokio::test]
async fn test_collector_reports_partial_success_from_output_rejections() {
    let output = Arc::new(MockOutput {
        rejected: 1,
        ..MockOutput::default()
    });
    let collector = ServiceRadarCollector::with_output(output);

    let response = collector
        .handle_traces(create_test_trace_request(), &IngestContext::anonymous())
        .await
        .unwrap();
    let partial = response.partial_success.expect("partial_success expected");
    assert_eq!(partial.rejected_spans, 1);
    assert!(partial.error_message.contains("max encoded size"));
}

#[tokio::test]
async fn test_collector_maps_output_failure_to_export_error_after_retry() {
    let output = Arc::new(MockOutput {
        fail: true,
        ..MockOutput::default()
    });
    let collector = ServiceRadarCollector::with_output(output.clone());

    let result = collector
        .handle_traces(create_test_trace_request(), &IngestContext::anonymous())
        .await;
    assert!(result.is_err());
    // publish_with_retry retries exactly once before failing the export.
    assert_eq!(
        output.trace_calls.load(std::sync::atomic::Ordering::SeqCst),
        2
    );
}

#[tokio::test]
async fn test_authenticated_identity_threads_into_output_context() {
    let output = Arc::new(MockOutput::default());
    let collector = ServiceRadarCollector::with_output(output.clone());
    let ctx = IngestContext {
        identity: Some("tenant-a".to_string()),
    };

    collector
        .handle_traces(create_test_trace_request(), &ctx)
        .await
        .unwrap();
    assert_eq!(output.last_identity(), Some("tenant-a".to_string()));

    collector
        .handle_logs(create_test_logs_request(), &ctx)
        .await
        .unwrap();
    assert_eq!(output.last_identity(), Some("tenant-a".to_string()));

    collector
        .handle_metrics(
            ExportMetricsServiceRequest {
                resource_metrics: vec![],
            },
            &ctx,
        )
        .await
        .unwrap();
    assert_eq!(output.last_identity(), Some("tenant-a".to_string()));
}

#[tokio::test]
async fn test_anonymous_requests_publish_without_identity() {
    let output = Arc::new(MockOutput::default());
    let collector = ServiceRadarCollector::with_output(output.clone());

    collector
        .handle_traces(create_test_trace_request(), &IngestContext::anonymous())
        .await
        .unwrap();
    assert_eq!(output.last_identity(), None);
    assert!(output.last_ctx.lock().unwrap().is_some());
}

#[tokio::test]
async fn test_grpc_export_reads_identity_from_interceptor_extensions() {
    let output = Arc::new(MockOutput::default());
    let collector = ServiceRadarCollector::with_output(output.clone());

    let mut request = tonic::Request::new(create_test_trace_request());
    request
        .extensions_mut()
        .insert(crate::auth::AuthenticatedIdentity(Some(
            "tenant-grpc".to_string(),
        )));

    let response = TraceService::export(&collector, request).await.unwrap();
    assert!(response.into_inner().partial_success.is_none());
    assert_eq!(output.last_identity(), Some("tenant-grpc".to_string()));
}

/// A zstd-compressed OTLP/gRPC export is decoded by the listener that
/// `start_server` builds. tonic answers UNIMPLEMENTED for an encoding the
/// service does not accept, and a frame that fails to decompress or decode
/// never reaches the output backend.
#[tokio::test]
async fn test_grpc_listener_decodes_zstd_compressed_export() {
    use opentelemetry::proto::collector::trace::v1::trace_service_client::TraceServiceClient;
    use tonic::codec::CompressionEncoding;

    // start_server binds by address, so reserve a free loopback port first.
    let addr = std::net::TcpListener::bind("127.0.0.1:0")
        .and_then(|listener| listener.local_addr())
        .unwrap();
    let output = Arc::new(MockOutput::default());
    let server = crate::server::start_server(
        addr,
        None,
        ServiceRadarCollector::with_output(output.clone()),
        4 * 1024 * 1024,
        Arc::new(crate::auth::IngestAuth::disabled()),
    );

    let export = async {
        let endpoint =
            tonic::transport::Endpoint::from_shared(format!("http://{addr}")).unwrap();
        let mut attempts = 0;
        let channel = loop {
            match endpoint.connect().await {
                Ok(channel) => break channel,
                Err(_) if attempts < 100 => {
                    attempts += 1;
                    tokio::time::sleep(std::time::Duration::from_millis(20)).await;
                }
                Err(err) => panic!("collector never accepted a connection: {err}"),
            }
        };
        TraceServiceClient::new(channel)
            .send_compressed(CompressionEncoding::Zstd)
            .export(create_test_trace_request())
            .await
    };

    let response = tokio::select! {
        result = server => panic!("gRPC server exited before the export finished: {result:?}"),
        response = export => response,
    };
    let response = response.expect("zstd-compressed export must be accepted");
    assert!(response.into_inner().partial_success.is_none());
    assert_eq!(
        output.trace_calls.load(std::sync::atomic::Ordering::SeqCst),
        1
    );
}
