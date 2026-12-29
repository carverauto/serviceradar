// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Steady-state zero-allocation proof and header contract test for
//! `otel::nats::NATSOutput` against a real `nats-server`.

#[path = "support/allocations.rs"]
mod allocations;

use std::{
    net::{SocketAddr, TcpListener},
    process::{Child, Command, Stdio},
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use async_nats::Subscriber;
use bytes::Bytes;
use futures::StreamExt;
use otel::nats::{NATSConfig, NATSOutput};
use otel::opentelemetry::proto::collector::logs::v1::ExportLogsServiceRequest;
use otel::opentelemetry::proto::common::v1::{AnyValue, KeyValue, any_value};
use otel::opentelemetry::proto::logs::v1::{LogRecord, ResourceLogs, ScopeLogs};
use otel::output::{IngestContext, TelemetryOutput};
use otel::rum_proto::RumBeaconV1;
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
    async fn start() -> Result<(Self, async_nats::Client, Subscriber, Subscriber)> {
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
        let sub = client.subscribe("otel.>").await?;
        let rum_sub = client.subscribe("rum.beacons.>").await?;
        client.flush().await?;
        Ok((broker, client, sub, rum_sub))
    }
}

fn synthetic_logs_request() -> ExportLogsServiceRequest {
    ExportLogsServiceRequest {
        resource_logs: vec![ResourceLogs {
            scope_logs: vec![ScopeLogs {
                log_records: vec![LogRecord {
                    body: Some(AnyValue {
                        value: Some(any_value::Value::StringValue(
                            "synthetic-log-entry".to_string(),
                        )),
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
    let (_broker, client, mut sub, mut rum_sub) = Broker::start().await?;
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
    let outcome = output.publish_logs(&synthetic_logs_request(), &ctx).await?;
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

    // 2. RUM beacon publish preserves Sr-Web-Property-Id and Nats-Msg-Id.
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

    // Drop the async_nats subscriber and client so no background reader
    // tasks allocate while sampling the steady-state hot path.
    drop(sub);
    drop(rum_sub);
    drop(client);
    tokio::task::yield_now().await;

    // 3. Steady-state raw publish with pre-sliced headers allocates zero bytes.
    let extra_headers: [(&[u8], &[u8]); 5] = [
        (b"Content-Type", b"application/x-protobuf"),
        (b"Sr-Otlp-Signal", b"logs"),
        (b"Sr-Ingest-Identity", b"sr:synthetic-ingestor"),
        (b"Sr-Device-Id", b"sr:synthetic-dev-01"),
        (b"Sr-Device-Id", b"sr:synthetic-dev-02"),
    ];
    let payload = Bytes::from_static(b"synthetic-otlp-protobuf-payload");

    for i in 0..32u32 {
        let mut id_buf = [0u8; 32];
        let id = format_msg_id(&mut id_buf, i);
        output
            .publish_raw_with_headers("otel.logs", id, &extra_headers, payload.clone())
            .await?;
    }

    let before = allocations::count();
    for i in 32..96u32 {
        let mut id_buf = [0u8; 32];
        let id = format_msg_id(&mut id_buf, i);
        output
            .publish_raw_with_headers("otel.logs", id, &extra_headers, payload.clone())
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

fn format_msg_id(buf: &mut [u8; 32], seq: u32) -> &[u8] {
    use std::io::Write;
    let mut cur = std::io::Cursor::new(&mut buf[..]);
    let _ = write!(cur, "otlp-steady-{seq:04}");
    let len = cur.position() as usize;
    &buf[..len]
}
