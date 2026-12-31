// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Replay gNMI MetricBatch messages from a JetStream leaf after hub failure.
use anyhow::{Context, Result, ensure};
use async_nats::{
    Client, Subscriber,
    jetstream::{
        self,
        stream::{self, External, Source, Stream},
    },
};
use bytes::{Bytes, BytesMut};
use jetstream_push::{Publisher, PublisherConfig};
use prost::Message;
use serviceradar_gnmi_collector::{
    batch::Route,
    projection::{Leaf, Sample},
};
use serviceradar_metric_proto::{
    IngestIdentity, Metric, MetricBatch, MetricKind, MetricPoint, MetricResource,
    MetricTemporality, MetricValueType, StringMapEntry,
};
use std::{
    fs,
    net::{SocketAddr, TcpListener},
    path::Path,
    process::{Child, Command},
    time::Duration,
};
use tokio::time::{sleep, timeout};
use tokio_stream::StreamExt;

const EDGE: &str = "edge_00000000000040008000000000000001";
const HUB: &str = "hub";
const NAME: &str = "metrics";
const RAW: &str = "metrics.>";
const SUBJECT: &str = "metrics.v1.b041.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTA";
const CONTROL: &str = "serviceradar.control.probe";
const POLL: Duration = Duration::from_millis(50);

struct Broker(Child);

impl Drop for Broker {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Broker {
    async fn start(
        root: &Path,
        domain: &str,
        addr: SocketAddr,
        link: SocketAddr,
    ) -> Result<(Self, Client)> {
        let config = root.join(format!("{domain}.conf"));
        let leaf = if domain == HUB {
            format!(r#"listen: "{link}""#)
        } else {
            // The soliciting edge denies exports to the upstream hub.
            format!(r#"remotes: [{{url: "nats-leaf://{link}", deny_exports: ["{RAW}"]}}]"#)
        };
        fs::write(
            &config,
            format!(
                r#"
server_name: "{domain}"
listen: "{addr}"
jetstream {{
  domain: "{domain}"
  store_dir: "{}"
}}
leafnodes {{
  {leaf}
}}
"#,
                root.join(domain).display()
            ),
        )?;
        let bin = std::env::var_os("NATS_SERVER_BIN").unwrap_or_else(|| "nats-server".into());
        let mut server = Self(Command::new(bin).arg("-c").arg(config).spawn()?);
        let client = timeout(Duration::from_secs(8), async {
            loop {
                ensure!(
                    server.0.try_wait()?.is_none(),
                    "{domain} exited during startup"
                );
                if let Ok(client) = async_nats::connect(addr.to_string()).await {
                    return Ok::<_, anyhow::Error>(client);
                }
                sleep(POLL).await;
            }
        })
        .await
        .with_context(|| format!("timeout starting {domain}"))??;
        Ok((server, client))
    }

    fn crash(mut self) -> Result<()> {
        self.0.kill()?;
        self.0.wait()?;
        Ok(())
    }
}

fn config() -> stream::Config {
    stream::Config {
        name: NAME.into(),
        subjects: vec![RAW.into()],
        storage: stream::StorageType::File,
        max_bytes: 4 * 1024 * 1024,
        num_replicas: 1,
        ..Default::default()
    }
}

// Prove that ordinary traffic crosses the connected link before checking isolation.
async fn connected(hub: &Client, edge: &Client) -> Result<Subscriber> {
    let raw = hub.subscribe(RAW).await?;
    let mut probe = hub.subscribe(CONTROL).await?;
    hub.flush().await?;
    timeout(Duration::from_secs(20), async {
        loop {
            edge.publish(CONTROL, "up".into()).await?;
            if let Ok(Some(m)) = timeout(Duration::from_millis(150), probe.next()).await {
                ensure!(m.payload.as_ref() == b"up", "invalid control reply");
                return Ok(raw);
            }
        }
    })
    .await
    .context("no control message crossed the link")?
}

async fn no_forwarding(mut raw: Subscriber) -> Result<()> {
    ensure!(
        timeout(Duration::from_millis(350), raw.next())
            .await
            .is_err(),
        "raw metric crossed the link or hub subscription closed"
    );
    Ok(())
}

async fn publish(js: &Publisher, route: &Route, n: u64) -> Result<Bytes> {
    let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);
    let observed = 1_800_000_000_000_000_000 + n * 1_000_000_000;
    let received = observed + 25_000_000;
    let emitted = observed + 75_000_000;
    let sample = Sample {
        interface: "port/1",
        leaf: Leaf::InOctets,
        value: 9_007_199_254_740_992 + n,
        timestamp_ns: observed,
    };
    let id = format!("synthetic-{n}");
    route
        .encode(sample, &id, received, emitted, &mut out)
        .map_err(anyhow::Error::msg)?;
    let body = out.freeze();
    let ack = timeout(
        Duration::from_secs(4),
        js.publish_slice(
            route.subject_bytes(),
            NAME.as_bytes(),
            Some(EDGE.as_bytes()),
            id.as_bytes(),
            &body,
        ),
    )
    .await
    .with_context(|| format!("timeout publishing {n}"))?
    .map_err(anyhow::Error::msg)?;
    ensure!(
        !ack.duplicate && ack.sequence == n,
        "bad edge PubAck for {n}: {ack:?}"
    );
    Ok(body)
}

async fn caught_up(stream: &mut Stream, n: u64) -> Result<()> {
    timeout(Duration::from_secs(30), async {
        loop {
            let info = stream.info().await?;
            let state = &info.state;
            ensure!(
                state.messages <= n && state.last_sequence <= n,
                "duplicate at {n}: {state:?}"
            );
            if state.messages == n {
                ensure!(
                    state.first_sequence == 1 && state.last_sequence == n,
                    "gaps at {n}"
                );
                return Ok(());
            }
            sleep(POLL).await;
        }
    })
    .await
    .with_context(|| format!("waiting for {n} stored messages"))?
}

// Byte equality proves replay fidelity even if the publisher encoded bad data.
// Independently check what the writer will receive for this source sequence.
fn expected_batch(n: u64) -> MetricBatch {
    let observed = 1_800_000_000_000_000_000 + n * 1_000_000_000;
    let received = observed + 25_000_000;
    let emitted = observed + 75_000_000;
    let counter = (1_u64 << 53) + n;
    MetricBatch {
        schema_version: "serviceradar.metric.v1".into(),
        resource: Some(MetricResource {
            partition: "test".into(),
            device_id: "device-0".into(),
            ..Default::default()
        }),
        ingest_identity: Some(IngestIdentity {
            source: "gnmi".into(),
            payload_kind: "serviceradar.metric.v1".into(),
            producer_id: "reader".into(),
            producer_kind: "collector".into(),
            attested_by: String::new(),
            ..Default::default()
        }),
        ingress_id: format!("synthetic-{n}"),
        ingress_timestamp_unix_nano: received,
        emitted_at_unix_nano: emitted,
        metrics: vec![Metric {
            name: "gnmi.interface.in_octets".into(),
            metric_type: "gnmi".into(),
            kind: MetricKind::Sum as i32,
            temporality: MetricTemporality::Cumulative as i32,
            is_monotonic: true,
            unit: "By".into(),
            counter_width: 64,
            points: vec![MetricPoint {
                value: counter as f64,
                raw_value: counter.to_string(),
                raw_value_type: MetricValueType::Uint64 as i32,
                observed_at_unix_nano: observed,
                attributes: vec![StringMapEntry {
                    key: "interface".into(),
                    value: "port/1".into(),
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
    }
}

async fn verify(stream: &mut Stream, subject: &str, expected: &[Bytes]) -> Result<()> {
    for (i, payload) in expected.iter().enumerate() {
        let n = i as u64 + 1;
        let m = stream.get_raw_message(n).await?;
        ensure!(
            m.sequence == n && m.subject.as_str() == subject && m.payload == payload,
            "wrong hub subject, order or protobuf bytes at {n}"
        );
        assert_eq!(
            MetricBatch::decode(m.payload)?,
            expected_batch(n),
            "wrong hub metric at sequence {n}"
        );
        let header = m
            .headers
            .get("Nats-Stream-Source")
            .context("missing source metadata")?
            .as_str();
        let mut fields = header.split_ascii_whitespace();
        let source = fields.next().and_then(|s| s.split(':').next());
        let seq = fields.next().and_then(|s| s.parse::<u64>().ok());
        ensure!(
            source == Some(NAME) && seq == Some(n),
            "unexpected source at {n}: {header}"
        );
    }
    caught_up(stream, expected.len() as u64).await
}

async fn run() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path();
    let reserve = || TcpListener::bind(("127.0.0.1", 0));
    let (a, b, c) = (reserve()?, reserve()?, reserve()?);
    let (hub_addr, edge_addr, link) = (a.local_addr()?, b.local_addr()?, c.local_addr()?);
    drop((a, c));
    let (server, hub) = Broker::start(root, HUB, hub_addr, link).await?;
    drop(b);
    let (_edge_server, edge) = Broker::start(root, EDGE, edge_addr, link).await?;
    let mut local = jetstream::with_domain(edge.clone(), EDGE)
        .create_stream(config())
        .await?;
    let edge_js = Publisher::connect(PublisherConfig::plain(edge_addr))
        .await
        .map_err(anyhow::Error::msg)?;
    let route = Route::new("test", "reader", "device-0").map_err(anyhow::Error::msg)?;
    let mut expected = Vec::with_capacity(52);
    {
        let raw = connected(&hub, &edge).await?;
        let source = Source {
            name: NAME.into(),
            external: Some(External {
                api_prefix: format!("$JS.{EDGE}.API"),
                delivery_prefix: None,
            }),
            ..Default::default()
        };
        let mut dest = jetstream::with_domain(hub, HUB)
            .create_stream(stream::Config {
                sources: Some(vec![source]),
                ..config()
            })
            .await?;
        expected.push(publish(&edge_js, &route, 1).await?);
        caught_up(&mut dest, 1).await?;
        no_forwarding(raw).await?;
        verify(&mut dest, SUBJECT, &expected).await?;
    }
    server.crash()?;
    for n in 2..=51 {
        expected.push(publish(&edge_js, &route, n).await?);
    }
    caught_up(&mut local, 51).await?;
    let (_restarted, hub) = Broker::start(root, HUB, hub_addr, link).await?;
    let raw = connected(&hub, &edge).await?;
    let mut dest = jetstream::with_domain(hub, HUB).get_stream(NAME).await?;
    caught_up(&mut dest, 51).await?;
    expected.push(publish(&edge_js, &route, 52).await?);
    caught_up(&mut local, 52).await?;
    caught_up(&mut dest, 52).await?;
    no_forwarding(raw).await?;
    verify(&mut dest, SUBJECT, &expected).await?;
    Ok(())
}

#[tokio::test]
async fn hub_recovers_every_confirmed_leaf_batch_in_order() -> Result<()> {
    timeout(Duration::from_secs(110), run())
        .await
        .context("leaf diagnostic deadline")?
}
