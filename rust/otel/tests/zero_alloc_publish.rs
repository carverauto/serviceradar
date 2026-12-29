// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Steady-state zero-allocation proof and header/stream contract test for
//! `otel::nats::NATSOutput` against a real `nats-server`.

#[path = "support/allocations.rs"]
mod allocations;

use otel::{metrics, opentelemetry, output, rum_proto};

#[allow(dead_code, unused_imports)]
#[path = "../src/nats/mod.rs"]
mod nats;

use std::{
    net::{SocketAddr, TcpListener},
    process::{Child, Command, Stdio},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::{
    Subscriber,
    jetstream::{self, stream},
};
use bytes::Bytes;
use futures::StreamExt;
use nats::{NATSConfig, NATSOutput};
use opentelemetry::proto::collector::logs::v1::ExportLogsServiceRequest;
use opentelemetry::proto::common::v1::{AnyValue, KeyValue, any_value};
use opentelemetry::proto::logs::v1::{LogRecord, ResourceLogs, ScopeLogs};
use output::{IngestContext, TelemetryOutput};
use prost::Message;
use rum_proto::RumBeaconV1;
use serviceradar_metric_proto::pb::MetricBatch;
use tokio::time::{sleep, timeout};

struct Broker {
    child: Child,
    addr: SocketAddr,
    _dir: tempfile::TempDir,
}

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Broker {
    async fn start() -> Result<(
        Self,
        async_nats::Client,
        stream::Stream,
        Subscriber,
        Subscriber,
        Subscriber,
    )> {
        let dir = tempfile::tempdir()?;
        let addr = TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
        let bin = std::env::var_os("NATS_SERVER_BIN").unwrap_or_else(|| "nats-server".into());
        let child = Command::new(bin)
            .args([
                "-js",
                "-a",
                "127.0.0.1",
                "-p",
                &addr.port().to_string(),
                "-sd",
            ])
            .arg(dir.path())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .context("start disposable nats-server")?;
        let mut broker = Self {
            child,
            addr,
            _dir: dir,
        };
        let client = timeout(Duration::from_secs(5), async {
            loop {
                ensure!(
                    broker.child.try_wait()?.is_none(),
                    "nats-server exited during startup"
                );
                if let Ok(c) = async_nats::connect(addr.to_string()).await {
                    return Ok::<_, anyhow::Error>(c);
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await??;
        let js = jetstream::new(client.clone());
        let metrics_stream = js
            .create_stream(stream::Config {
                name: "metrics".into(),
                subjects: vec!["metrics.>".into()],
                duplicate_window: Duration::from_secs(60),
                ..Default::default()
            })
            .await?;
        let sub = client.subscribe("otel.>").await?;
        let rum_sub = client.subscribe("rum.beacons.>").await?;
        let rum_metrics_sub = client.subscribe("metrics.rum.>").await?;
        client.flush().await?;
        Ok((
            broker,
            client,
            metrics_stream,
            sub,
            rum_sub,
            rum_metrics_sub,
        ))
    }
}

fn synthetic_logs_request(entry: &str) -> ExportLogsServiceRequest {
    ExportLogsServiceRequest {
        resource_logs: vec![ResourceLogs {
            scope_logs: vec![ScopeLogs {
                log_records: vec![LogRecord {
                    body: Some(AnyValue {
                        value: Some(any_value::Value::StringValue(entry.to_string())),
                    }),
                    attributes: vec![
                        KeyValue {
                            key: "serviceradar.device_id".to_string(),
                            value: Some(AnyValue {
                                value: Some(any_value::Value::StringValue(
                                    "sr:synthetic-dev-01".to_string(),
                                )),
                            }),
                        },
                        KeyValue {
                            key: "serviceradar.device_id".to_string(),
                            value: Some(AnyValue {
                                value: Some(any_value::Value::StringValue(
                                    "sr:synthetic-dev-02".to_string(),
                                )),
                            }),
                        },
                    ],
                    ..Default::default()
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
    }
}

#[tokio::test]
async fn otel_nats_output_emits_headers_and_zero_allocs_steady_state() -> Result<()> {
    let (_broker, client, mut metrics_stream, mut sub, mut rum_sub, mut rum_metrics_sub) =
        Broker::start().await?;
    let config = NATSConfig {
        url: format!("nats://{}", _broker.addr),
        subject: "otel".to_string(),
        stream: "events".to_string(),
        logs_subject: Some("otel.logs".to_string()),
        timeout: Duration::from_secs(5),
        ..Default::default()
    };
    let output = NATSOutput::new(config).await?;

    // 1. OTLP logs publish preserves Content-Type, Sr-Otlp-Signal,
    //    Sr-Ingest-Identity, multi-value Sr-Device-Id, and Nats-Msg-Id.
    let ctx = IngestContext {
        identity: Some("sr:synthetic-ingestor".to_string()),
    };
    let outcome = output
        .publish_logs(&synthetic_logs_request("synthetic-log-entry"), &ctx)
        .await?;
    assert_eq!(outcome.published, 1);

    let msg = timeout(Duration::from_secs(5), sub.next())
        .await?
        .context("expected OTLP logs message")?;
    assert_eq!(msg.subject.as_str(), "otel.logs");
    let headers = msg.headers.as_ref().context("expected OTLP headers")?;
    assert_eq!(
        headers.get("Content-Type").map(|v| v.as_str()),
        Some("application/x-protobuf")
    );
    assert_eq!(
        headers.get("Sr-Otlp-Signal").map(|v| v.as_str()),
        Some("logs")
    );
    assert_eq!(
        headers.get("Sr-Ingest-Identity").map(|v| v.as_str()),
        Some("sr:synthetic-ingestor")
    );
    let device_ids: Vec<&str> = headers
        .get_all("Sr-Device-Id")
        .map(|v| v.as_str())
        .collect();
    assert_eq!(
        device_ids,
        vec!["sr:synthetic-dev-01", "sr:synthetic-dev-02"]
    );
    assert!(headers.get("Nats-Msg-Id").is_some());

    // 2. RUM beacon publishes to the configured `events` stream with headers.
    output
        .publish_rum_beacon("prop-synthetic-01", &RumBeaconV1::default())
        .await?;
    let rum_msg = timeout(Duration::from_secs(5), rum_sub.next())
        .await?
        .context("expected RUM beacon message")?;
    let rum_headers = rum_msg.headers.as_ref().context("expected RUM headers")?;
    assert_eq!(
        rum_headers.get("Sr-Web-Property-Id").map(|v| v.as_str()),
        Some("prop-synthetic-01")
    );
    assert!(rum_headers.get("Nats-Msg-Id").is_some());

    // 3. Derived RUM metrics publish to the `metrics` stream (not `events`)
    //    and preserve Sr-Web-Property-Id and Nats-Msg-Id.
    let rum_batch = MetricBatch {
        schema_version: "serviceradar.metric.v1".to_string(),
        ..Default::default()
    };
    output
        .publish_rum_metrics("prop-synthetic-01", &rum_batch)
        .await?;
    let rum_metric_msg = timeout(Duration::from_secs(5), rum_metrics_sub.next())
        .await?
        .context("expected RUM metrics message")?;
    assert_eq!(
        rum_metric_msg.subject.as_str(),
        "metrics.rum.prop-synthetic-01"
    );
    let rum_metric_headers = rum_metric_msg
        .headers
        .as_ref()
        .context("expected RUM metric headers")?;
    assert_eq!(
        rum_metric_headers
            .get("Sr-Web-Property-Id")
            .map(|v| v.as_str()),
        Some("prop-synthetic-01")
    );
    assert!(rum_metric_headers.get("Nats-Msg-Id").is_some());
    assert_eq!(metrics_stream.info().await?.state.messages, 1);

    // Drop subscribers and test client so background reader tasks do not
    // allocate while sampling the steady-state hot path.
    drop(sub);
    drop(rum_sub);
    drop(rum_metrics_sub);
    drop(metrics_stream);
    drop(client);
    tokio::task::yield_now().await;

    // 4. Steady-state zero-alloc proof over the real internal pre-encoded
    //    submission path (`publish_chunk_with_otlp_headers`) with representative
    //    owned Bytes payloads and production header + msg-id construction.
    let sanity = allocations::count();
    let _probe = std::hint::black_box(vec![1u8; 64]);
    assert!(allocations::count() > sanity);

    let device_ids = vec![
        "sr:synthetic-dev-01".to_string(),
        "sr:synthetic-dev-02".to_string(),
    ];
    let mut payloads: Vec<Bytes> = (0..96u32)
        .map(|i| {
            let req = synthetic_logs_request(&format!("synthetic-log-{i:04}"));
            let mut buf = Vec::with_capacity(req.encoded_len());
            req.encode(&mut buf).expect("encode log request");
            Bytes::from(buf)
        })
        .collect();

    for (idx, payload) in payloads.drain(..32).enumerate() {
        output
            .publish_chunk_with_otlp_headers(
                "otel.logs",
                payload,
                "logs",
                "logs",
                Some("sr:synthetic-ingestor"),
                &device_ids,
                idx,
            )
            .await?;
    }

    let before = allocations::count();
    for (idx, payload) in payloads.drain(..).enumerate() {
        output
            .publish_chunk_with_otlp_headers(
                "otel.logs",
                payload,
                "logs",
                "logs",
                Some("sr:synthetic-ingestor"),
                &device_ids,
                idx + 32,
            )
            .await?;
    }
    let after = allocations::count();

    assert_eq!(
        after - before,
        0,
        "steady-state OTLP publish performed {} heap allocations across 64 iterations",
        after - before
    );

    Ok(())
}
