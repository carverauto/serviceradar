// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! One assigned gNMI target, its JetStream subject and its protobuf prefixes.

use std::io::Write;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::BytesMut;
use prost::{
    Message,
    encoding::{self, WireType},
};
use serviceradar_metric_proto::{
    IngestIdentity, Metric, MetricBatch, MetricKind, MetricPoint, MetricResource,
    MetricTemporality, MetricValueType,
};
use serviceradar_telemetry_proto::partition::block_for_key;

use crate::projection::{Leaf, Sample, valid_interface};

const SCHEMA: &str = "serviceradar.metric.v1";
const MAX_ID_BYTES: usize = 128;

pub struct Route {
    subject: String,
    batch: Vec<u8>,
    in_octets: Vec<u8>,
    out_octets: Vec<u8>,
    mtu: Vec<u8>,
}

impl Route {
    /// Space for the envelope, three IDs, ingress ID, one interface and one point.
    pub const MAX_BATCH_BYTES: usize = 1024;

    pub fn new(partition: &str, collector: &str, device: &str) -> Result<Self, &'static str> {
        for id in [partition, collector, device] {
            if id.is_empty()
                || id.len() > MAX_ID_BYTES
                || id.trim() != id
                || id.contains(char::is_control)
            {
                return Err("invalid gNMI route identity");
            }
        }
        let subject = format!(
            "metrics.v1.b{:03}.gnmi.{}.{}.{}",
            block_for_key(device),
            URL_SAFE_NO_PAD.encode(partition),
            URL_SAFE_NO_PAD.encode(collector),
            URL_SAFE_NO_PAD.encode(device),
        );
        // Generate cold fields once per assignment. Only the borrowed strings and
        // repeated submessage boundaries need wire tags on the per-sample path.
        let batch = MetricBatch {
            schema_version: SCHEMA.into(),
            resource: Some(MetricResource {
                partition: partition.into(),
                device_id: device.into(),
                ..Default::default()
            }),
            ingest_identity: Some(IngestIdentity {
                source: "gnmi".into(),
                payload_kind: SCHEMA.into(),
                producer_id: collector.into(),
                producer_kind: "collector".into(),
                ..Default::default()
            }),
            ..Default::default()
        }
        .encode_to_vec();
        Ok(Self {
            subject,
            batch,
            in_octets: metric_prefix("gnmi.interface.in_octets", MetricKind::Sum),
            out_octets: metric_prefix("gnmi.interface.out_octets", MetricKind::Sum),
            mtu: metric_prefix("gnmi.interface.mtu", MetricKind::Gauge),
        })
    }

    pub fn subject(&self) -> &str {
        &self.subject
    }

    /// Replace the caller's batch without growing the buffer. An error leaves it empty.
    pub fn encode(
        &self,
        sample: Sample<'_>,
        ingress_id: &str,
        received_ns: u64,
        emitted_ns: u64,
        out: &mut BytesMut,
    ) -> Result<(), &'static str> {
        out.clear();
        if ingress_id.is_empty()
            || ingress_id.len() > MAX_ID_BYTES
            || !ingress_id.bytes().all(|b| b.is_ascii_graphic())
        {
            return Err("invalid gNMI message ID");
        }
        if !valid_interface(sample.interface)
            || !(1..=i64::MAX as u64).contains(&sample.timestamp_ns)
        {
            return Err("invalid gNMI sample");
        }
        let metric = match sample.leaf {
            Leaf::InOctets => &self.in_octets,
            Leaf::OutOctets => &self.out_octets,
            Leaf::Mtu if sample.value <= u64::from(u16::MAX) => &self.mtu,
            Leaf::Mtu => return Err("invalid gNMI MTU"),
        };
        // A uint64 needs at most 20 decimal digits. Never derive the raw
        // counter from the normalized double, which loses low bits past 2^53.
        let mut decimal = [0; 20];
        let mut remaining = &mut decimal[..];
        write!(remaining, "{}", sample.value).map_err(|_| "counter overflow")?;
        let digits = 20 - remaining.len();
        let point = MetricPoint {
            value: sample.value as f64,
            raw_value_type: MetricValueType::Uint64 as i32,
            observed_at_unix_nano: sample.timestamp_ns,
            ..Default::default()
        };
        let times = MetricBatch {
            ingress_timestamp_unix_nano: received_ns,
            emitted_at_unix_nano: emitted_ns,
            ..Default::default()
        };
        let attribute_len = field_len(1, b"interface".len()) + field_len(2, sample.interface.len());
        let point_len = point.encoded_len() + field_len(2, digits) + field_len(20, attribute_len);
        let metric_len = metric.len() + field_len(20, point_len);
        let batch_len = self.batch.len()
            + field_len(4, ingress_id.len())
            + times.encoded_len()
            + field_len(20, metric_len);
        if batch_len > out.capacity() {
            return Err("gNMI batch exceeds output capacity");
        }
        out.extend_from_slice(&self.batch);
        field(out, 4, ingress_id.as_bytes());
        times.encode_raw(out);
        start_field(out, 20, metric_len); // MetricBatch.metrics
        out.extend_from_slice(metric);
        start_field(out, 20, point_len); // Metric.points
        point.encode_raw(out);
        field(out, 2, &decimal[..digits]); // MetricPoint.raw_value
        start_field(out, 20, attribute_len); // MetricPoint.attributes
        field(out, 1, b"interface");
        field(out, 2, sample.interface.as_bytes());
        debug_assert_eq!(out.len(), batch_len);
        Ok(())
    }
}

fn metric_prefix(name: &str, kind: MetricKind) -> Vec<u8> {
    let mut metric = Metric {
        name: name.into(),
        metric_type: "gnmi".into(),
        kind: kind as i32,
        unit: "By".into(),
        ..Default::default()
    };
    if kind == MetricKind::Sum {
        metric.temporality = MetricTemporality::Cumulative as i32;
        metric.is_monotonic = true;
        metric.counter_width = 64;
    }
    metric.encode_to_vec()
}

fn field_len(tag: u32, len: usize) -> usize {
    encoding::key_len(tag) + encoding::encoded_len_varint(len as u64) + len
}

fn start_field(out: &mut BytesMut, tag: u32, len: usize) {
    encoding::encode_key(tag, WireType::LengthDelimited, out);
    encoding::encode_varint(len as u64, out);
}

fn field(out: &mut BytesMut, tag: u32, value: &[u8]) {
    start_field(out, tag, value.len());
    out.extend_from_slice(value);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::projection::MAX_INTERFACE_BYTES;

    #[test]
    fn canonical_route_and_metric_batch_preserve_counter_precision_and_identity() {
        let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
        // Independent v1 vector: SHA-256("v1\0device/7") selects block 22.
        assert_eq!(
            route.subject(),
            "metrics.v1.b022.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc"
        );
        let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);
        for (leaf, name, value, kind) in [
            (
                Leaf::InOctets,
                "gnmi.interface.in_octets",
                9_007_199_254_740_993,
                MetricKind::Sum,
            ),
            (
                Leaf::OutOctets,
                "gnmi.interface.out_octets",
                u64::MAX,
                MetricKind::Sum,
            ),
            (Leaf::Mtu, "gnmi.interface.mtu", 1500, MetricKind::Gauge),
        ] {
            let sample = Sample {
                leaf,
                interface: "port/1",
                value,
                timestamp_ns: 123_456_789,
            };
            route
                .encode(sample, "event-1", 123_456_790, 123_456_791, &mut out)
                .unwrap();
            let batch = MetricBatch::decode(&out[..]).unwrap();
            assert_eq!(batch.schema_version, "serviceradar.metric.v1");
            let resource = batch.resource.unwrap();
            assert_eq!(resource.partition, "rack.a");
            assert_eq!(resource.device_id, "device/7");
            assert!(resource.agent_id.is_empty() && resource.gateway_id.is_empty());
            let identity = batch.ingest_identity.unwrap();
            assert_eq!(identity.producer_id, "reader+1");
            assert_eq!(identity.producer_kind, "collector");
            assert_eq!(identity.source, "gnmi");
            assert_eq!(identity.payload_kind, batch.schema_version);
            assert_eq!(batch.ingress_id, "event-1");
            assert_eq!(batch.ingress_timestamp_unix_nano, 123_456_790);
            assert_eq!(batch.emitted_at_unix_nano, 123_456_791);
            let [metric] = &batch.metrics[..] else {
                panic!("expected one metric")
            };
            assert_eq!(metric.name, name);
            assert_eq!(metric.kind(), kind);
            assert_eq!(metric.unit, "By");
            if kind == MetricKind::Sum {
                assert_eq!(metric.temporality(), MetricTemporality::Cumulative);
                assert!(metric.is_monotonic);
                assert_eq!(metric.counter_width, 64);
            } else {
                assert!(!metric.is_monotonic);
                assert_eq!(metric.counter_width, 0);
            }
            let [point] = &metric.points[..] else {
                panic!("expected one point")
            };
            assert_eq!(point.observed_at_unix_nano, 123_456_789);
            assert_eq!(point.value, value as f64);
            assert_eq!(point.raw_value, value.to_string());
            assert_eq!(point.raw_value_type(), MetricValueType::Uint64);
            let [attr] = &point.attributes[..] else {
                panic!("expected one dimension")
            };
            assert_eq!(attr.key, "interface");
            assert_eq!(attr.value, "port/1");
        }
    }

    #[test]
    fn maximum_envelope_fits_and_short_storage_cannot_leak_a_partial_batch() {
        let id = "x".repeat(MAX_ID_BYTES);
        let interface = "a".repeat(MAX_INTERFACE_BYTES);
        let route = Route::new(&id, &id, &id).unwrap();
        let sample = Sample {
            leaf: Leaf::OutOctets,
            interface: &interface,
            value: u64::MAX,
            timestamp_ns: i64::MAX as u64,
        };
        let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);
        route
            .encode(sample, &id, u64::MAX, u64::MAX, &mut out)
            .unwrap();
        let batch = MetricBatch::decode(&out[..]).unwrap();
        assert_eq!(batch.metrics[0].points[0].attributes[0].value, interface);
        let mut short = BytesMut::with_capacity(out.len() - 1);
        short.extend_from_slice(b"stale");
        assert!(
            route
                .encode(sample, &id, u64::MAX, u64::MAX, &mut short)
                .is_err()
        );
        assert!(short.is_empty());
    }
}
