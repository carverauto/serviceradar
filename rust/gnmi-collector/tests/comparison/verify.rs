// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Decode each format independently. A matching message count alone can hide
//! duplicate points, switched targets, early syncs and rounded 64-bit counters.
use super::{Load, Window};
use anyhow::{Context, Result, bail, ensure};
use async_nats::jetstream::{consumer::pull::OrderedConfig, stream::Stream};
use prost::Message;
use serviceradar_gnmi_collector::gnmi::{
    SubscribeResponse, subscribe_response::Response, typed_value::Value,
};
use serviceradar_metric_proto::{MetricBatch, MetricKind, MetricTemporality, MetricValueType};
use std::{
    collections::HashMap,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio_stream::StreamExt;

const NATIVE_SUBJECTS: [&str; 4] = [
    "metrics.v1.b041.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTA",
    "metrics.v1.b026.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTE",
    "metrics.v1.b000.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTI",
    "metrics.v1.b026.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTM",
];

fn unix_nanos(time: SystemTime) -> Result<u64> {
    time.duration_since(UNIX_EPOCH)?
        .as_nanos()
        .try_into()
        .context("timestamp overflows u64")
}

#[derive(Clone, Copy)]
struct WindowNanos {
    started: u64,
    snapshot_done: u64,
    finished: u64,
}

struct Counter {
    device: String,
    first: u64,
    seen: usize,
    synced: bool,
    ports: usize,
    last_emitted_ns: u64,
}

impl Counter {
    fn expected_value(&self) -> u64 {
        self.first + self.seen as u64
    }

    fn observe(&mut self, time: u64, interface: &str) -> Result<usize> {
        let second = self.seen.div_ceil(self.ports);
        let port = 1 + self.seen.saturating_sub(1) % self.ports;
        ensure!(
            interface == format!("port/{port}")
                && time == 1_700_000_000_000_000_000 + second as u64 * 1_000_000_000,
            "{}: wrong interface or timestamp at {}",
            self.device,
            self.seen
        );
        self.seen += 1;
        Ok(second)
    }

    fn native(
        &mut self,
        batch: MetricBatch,
        header: Option<&str>,
        load: Load,
        window: WindowNanos,
        published_ns: u64,
    ) -> Result<usize> {
        ensure!(
            !batch.ingress_id.is_empty() && header == Some(batch.ingress_id.as_str()),
            "missing or mismatched message ID"
        );
        let (min_window_ns, max_window_ns) = if self.seen == 0 {
            (window.started, window.snapshot_done)
        } else {
            (window.snapshot_done, window.finished)
        };
        let min_ingress_ns = min_window_ns.max(self.last_emitted_ns);
        ensure!(
            min_ingress_ns <= batch.ingress_timestamp_unix_nano
                && batch.ingress_timestamp_unix_nano <= batch.emitted_at_unix_nano
                && batch.emitted_at_unix_nano <= published_ns
                && published_ns <= max_window_ns,
            "{}: ingest timestamps out of window or order (ingress={}, emitted={}, published={}, window={}..={})",
            self.device,
            batch.ingress_timestamp_unix_nano,
            batch.emitted_at_unix_nano,
            published_ns,
            min_ingress_ns,
            max_window_ns
        );
        self.last_emitted_ns = batch.emitted_at_unix_nano;
        let resource = batch.resource.context("missing resource")?;
        let identity = batch.ingest_identity.context("missing ingest identity")?;
        ensure!(
            batch.schema_version == "serviceradar.metric.v1"
                && resource.device_id == self.device
                && resource.partition == "test"
                && identity.source == "gnmi"
                && identity.payload_kind == "serviceradar.metric.v1"
                && identity.producer_id == "reader"
                && identity.producer_kind == "collector"
                && identity.attested_by.is_empty(),
            "incorrect attribution"
        );
        let [metric] = batch.metrics.as_slice() else {
            bail!("expected one metric")
        };
        ensure!(
            metric.name == "gnmi.interface.in_octets"
                && metric.metric_type == "gnmi"
                && metric.kind() == MetricKind::Sum
                && metric.temporality() == MetricTemporality::Cumulative
                && metric.is_monotonic
                && metric.unit == "By"
                && metric.counter_width == 64
                && metric.scale == 0.0,
            "unexpected in-octets metric profile"
        );
        let expected_points = if self.seen == 0 { 1 } else { load.points };
        ensure!(
            metric.points.len() == expected_points,
            "{}: expected {expected_points}-point batch, got {}",
            self.device,
            metric.points.len()
        );
        let mut second = 0;
        for point in &metric.points {
            let [attr] = point.attributes.as_slice() else {
                bail!("missing interface dimension")
            };
            ensure!(
                attr.key == "interface" && point.raw_value_type() == MetricValueType::Uint64,
                "wrong dimension or type"
            );
            let expected = self.expected_value();
            ensure!(
                point.raw_value == expected.to_string() && point.value == expected as f64,
                "{}: expected counter {expected}, got raw {:?} and double {:?}",
                self.device,
                point.raw_value,
                point.value
            );
            second = self.observe(point.observed_at_unix_nano, &attr.value)?;
        }
        Ok(second)
    }

    fn reference(&mut self, response: SubscribeResponse, load: Load) -> Result<usize> {
        let notification = match response.response {
            Some(Response::SyncResponse(true)) => {
                ensure!(self.seen == 1 && !self.synced, "out-of-order sync");
                self.synced = true;
                return Ok(0);
            }
            Some(Response::Update(n)) => n,
            _ => bail!("invalid response"),
        };
        let expected_updates = if self.seen == 0 {
            1
        } else {
            load.updates_per_notif
        };
        ensure!(
            notification.prefix.is_none()
                && notification.delete.is_empty()
                && notification.update.len() == expected_updates,
            "unexpected notification shape"
        );
        let mut second = 0;
        for update in notification.update {
            ensure!(self.seen == 0 || self.synced, "missing sync before burst");
            let path = update.path.context("missing path")?;
            ensure!(
                path.origin == "openconfig"
                    && path.target.is_empty()
                    && path.elem.iter().map(|e| e.name.as_str()).eq([
                        "interfaces",
                        "interface",
                        "state",
                        "counters",
                        "in-octets"
                    ]),
                "unexpected counter path"
            );
            let interface = path.elem[1].key.get("name").context("missing interface")?;
            let Some(Value::UintVal(value)) = update.val.and_then(|v| v.value) else {
                bail!("expected unsigned counter")
            };
            ensure!(
                value == self.expected_value(),
                "{}: wrong counter at sample {}: {value}",
                self.device,
                self.seen
            );
            second = self.observe(notification.timestamp.try_into()?, interface)?;
        }
        Ok(second)
    }
}

pub async fn stored(
    stream: &mut Stream,
    load: Load,
    window: Window,
    reference: bool,
) -> Result<()> {
    let window_ns = WindowNanos {
        started: unix_nanos(window.started)?,
        snapshot_done: unix_nanos(window.snapshot_done)?,
        finished: unix_nanos(window.finished)?,
    };
    ensure!(
        window_ns.started <= window_ns.snapshot_done
            && window_ns.snapshot_done <= window_ns.finished,
        "invalid collection window"
    );
    let before = stream.info().await?.state.clone();
    ensure!(
        before.first_sequence == 1 && before.last_sequence == before.messages,
        "stream has gaps"
    );
    if reference {
        let expected_messages =
            (load.devices * (2 + load.rounds * (load.ports / load.updates_per_notif))) as u64;
        ensure!(
            before.messages == expected_messages,
            "expected {expected_messages} reference messages, stored {}",
            before.messages
        );
    } else {
        let expected_messages =
            (load.devices * (1 + load.rounds * (load.ports / load.points))) as u64;
        ensure!(
            before.messages == expected_messages,
            "expected {expected_messages} native messages, stored {}",
            before.messages
        );
    }
    let mut targets = HashMap::new();
    for id in 0..load.devices {
        let device = format!("device-{id}");
        let name = if reference {
            format!("telemetry.{device}.octets")
        } else {
            NATIVE_SUBJECTS
                .get(id)
                .copied()
                .context("missing native subject fixture")?
                .to_owned()
        };
        targets.insert(
            name,
            Counter {
                device,
                first: 9_007_199_254_740_993 + id as u64 * 1_000_000,
                seen: 0,
                synced: false,
                ports: load.ports,
                last_emitted_ns: 0,
            },
        );
    }
    let mut latencies = vec![0; load.rounds];
    let mut messages = stream
        .create_consumer(OrderedConfig {
            max_batch: 512,
            ..Default::default()
        })
        .await?
        .messages()
        .await?;
    for seq in 1..=before.messages {
        let msg = messages.next().await.context("stream ended early")??;
        let info = msg.info().map_err(|e| anyhow::anyhow!("delivery: {e}"))?;
        ensure!(info.stream_sequence == seq, "out-of-order stream at {seq}");
        let counter = targets
            .get_mut(msg.subject.as_str())
            .context("unexpected subject")?;
        let first_round = counter.seen.saturating_sub(1) / load.ports;
        let published = SystemTime::from(info.published);
        let published_ns = unix_nanos(published)?;
        let last = if reference {
            let last = counter.reference(SubscribeResponse::decode(msg.payload.clone())?, load)?;
            let (min_ns, max_ns) = if last == 0 {
                (window_ns.started, window_ns.snapshot_done)
            } else {
                (window_ns.snapshot_done, window_ns.finished)
            };
            ensure!(
                (min_ns..=max_ns).contains(&published_ns),
                "{}: reference publish timestamp {published_ns} outside {min_ns}..={max_ns}",
                counter.device
            );
            last
        } else {
            let header = msg
                .headers
                .as_ref()
                .and_then(|h| h.get("Nats-Msg-Id"))
                .map(|h| h.as_str());
            counter.native(
                MetricBatch::decode(msg.payload.clone())?,
                header,
                load,
                window_ns,
                published_ns,
            )?
        };
        ensure!(last <= load.rounds, "extra point");
        for (r, lag) in latencies
            .iter_mut()
            .enumerate()
            .take(last)
            .skip(first_round)
        {
            let elapsed = published.duration_since(window.epoch + Duration::from_secs(r as u64))?;
            *lag = (*lag).max(elapsed.as_micros());
        }
    }
    let per_target = 1 + load.ports * load.rounds;
    for (subject, counter) in targets {
        ensure!(
            counter.seen == per_target && (!reference || counter.synced),
            "incomplete stream for {subject}"
        );
    }
    let after = &stream.info().await?.state;
    ensure!(
        after.messages == before.messages
            && after.last_sequence == before.last_sequence
            && after.bytes == before.bytes,
        "stream changed during verification"
    );
    println!(
        "{} points={} stored_messages={} stored_bytes={} burst_completion_us={latencies:?}",
        if reference { "gNMIc" } else { "native" },
        per_target * load.devices,
        before.messages,
        before.bytes
    );
    Ok(())
}
