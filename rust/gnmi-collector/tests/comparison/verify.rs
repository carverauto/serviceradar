// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Decode each format independently. A matching message count alone can hide
//! duplicate points, switched targets, early syncs and rounded 64-bit counters.
use super::Load;
use anyhow::{Context, Result, bail, ensure};
use async_nats::jetstream::{consumer::pull::OrderedConfig, stream::Stream};
use prost::Message;
use serviceradar_gnmi_collector::gnmi::{
    SubscribeResponse, subscribe_response::Response, typed_value::Value,
};
use serviceradar_metric_proto::{MetricBatch, MetricValueType};
use std::{
    collections::HashMap,
    time::{Duration, SystemTime},
};
use tokio_stream::StreamExt;

const NATIVE_SUBJECTS: [&str; 4] = [
    "metrics.v1.b041.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTA",
    "metrics.v1.b026.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTE",
    "metrics.v1.b000.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTI",
    "metrics.v1.b026.gnmi.dGVzdA.cmVhZGVy.ZGV2aWNlLTM",
];

struct Counter {
    device: String,
    first: u64,
    seen: usize,
    synced: bool,
    ports: usize,
}

impl Counter {
    fn observe(&mut self, value: u64, time: u64, interface: &str) -> Result<usize> {
        let second = self.seen.div_ceil(self.ports);
        let port = 1 + self.seen.saturating_sub(1) % self.ports;
        ensure!(
            value == self.first + self.seen as u64,
            "{}: wrong counter at sample {}: {value}",
            self.device,
            self.seen
        );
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

    fn native(&mut self, batch: MetricBatch, header: Option<&str>, load: Load) -> Result<usize> {
        ensure!(
            !batch.ingress_id.is_empty() && header == Some(batch.ingress_id.as_str()),
            "missing or mismatched message ID"
        );
        let resource = batch.resource.context("missing resource")?;
        let identity = batch.ingest_identity.context("missing ingest identity")?;
        ensure!(
            resource.device_id == self.device
                && resource.partition == "test"
                && identity.source == "gnmi"
                && identity.producer_id == "reader",
            "incorrect attribution"
        );
        let [metric] = batch.metrics.as_slice() else {
            bail!("expected one metric")
        };
        ensure!(
            metric.name == "gnmi.interface.in_octets",
            "unexpected metric name"
        );
        let count = metric.points.len();
        if self.seen == 0 {
            ensure!(
                count == 1,
                "{}: expected 1-point snapshot batch, got {count}",
                self.device
            );
        } else {
            ensure!(
                (1..=load.points).contains(&count),
                "{}: batch size {count} outside 1..={}",
                self.device,
                load.points
            );
            if load.updates_per_notif == load.points {
                ensure!(
                    count == load.points,
                    "{}: expected {}-point batch, got {count}",
                    self.device,
                    load.points
                );
            }
        }
        let mut second = 0;
        for point in &metric.points {
            let [attr] = point.attributes.as_slice() else {
                bail!("missing interface dimension")
            };
            ensure!(
                attr.key == "interface" && point.raw_value_type() == MetricValueType::Uint64,
                "wrong dimension or type"
            );
            second = self.observe(
                point.raw_value.parse()?,
                point.observed_at_unix_nano,
                &attr.value,
            )?;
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
            second = self.observe(value, notification.timestamp.try_into()?, interface)?;
        }
        Ok(second)
    }
}

pub async fn stored(
    stream: &mut Stream,
    load: Load,
    epoch: SystemTime,
    reference: bool,
) -> Result<()> {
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
    } else if load.updates_per_notif == load.points {
        let expected_messages =
            (load.devices * (1 + load.rounds * (load.ports / load.points))) as u64;
        ensure!(
            before.messages == expected_messages,
            "expected {expected_messages} native messages, stored {}",
            before.messages
        );
    } else {
        let min_messages =
            (load.devices * (1 + (load.rounds * load.ports).div_ceil(load.points))) as u64;
        let max_messages = (load.devices * (1 + load.rounds * load.ports)) as u64;
        ensure!(
            (min_messages..=max_messages).contains(&before.messages),
            "stored {} native messages outside {min_messages}..={max_messages}",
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
        let last = if reference {
            counter.reference(SubscribeResponse::decode(msg.payload.clone())?, load)?
        } else {
            let header = msg
                .headers
                .as_ref()
                .and_then(|h| h.get("Nats-Msg-Id"))
                .map(|h| h.as_str());
            counter.native(MetricBatch::decode(msg.payload.clone())?, header, load)?
        };
        ensure!(last <= load.rounds, "extra point");
        for (r, lag) in latencies
            .iter_mut()
            .enumerate()
            .take(last)
            .skip(first_round)
        {
            let elapsed = SystemTime::from(info.published)
                .duration_since(epoch + Duration::from_secs(r as u64))?;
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
