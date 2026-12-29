// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! One assigned gNMI target, its JetStream subject, precomputed protobuf
//! prefixes, and reusable multi-leaf batch assembly.

use std::time::{Duration, Instant};

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::{BufMut, BytesMut};
use prost::Message;
use serviceradar_metric_proto::{IngestIdentity, MetricBatch, MetricKind, MetricResource};
use serviceradar_telemetry_proto::partition::block_for_key;

use crate::{
    batch_wire::{
        MAX_POINT_WIRE_BYTES, TAG_REPEATED_20, format_u64, leaf_index, metric_prefix, point_sizes,
        put_varint, ts_field_len, varint_len, write_batch_header, write_point,
    },
    projection::{Leaf, Sample, valid_interface},
};

const SCHEMA: &str = "serviceradar.metric.v1";
const MAX_ID_BYTES: usize = 128;
/// Reserved margin when clamping `BatchConfig.max_bytes` to JetStream `max_msg_size`.
pub const HEADER_OVERHEAD: usize = 256;

pub struct Route {
    subject: String,
    batch: Vec<u8>,
    prefixes: [Vec<u8>; 3],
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
            prefixes: [
                metric_prefix("gnmi.interface.in_octets", MetricKind::Sum),
                metric_prefix("gnmi.interface.out_octets", MetricKind::Sum),
                metric_prefix("gnmi.interface.mtu", MetricKind::Gauge),
            ],
        })
    }

    #[inline]
    pub fn subject(&self) -> &str {
        &self.subject
    }

    #[inline]
    pub fn subject_bytes(&self) -> &[u8] {
        self.subject.as_bytes()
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
        validate_ingress_id(ingress_id)?;
        validate_sample(sample)?;
        self.encode_validated(sample, ingress_id, received_ns, emitted_ns, out)
    }

    /// Encode a sample already validated by `projection::parse` or `projection::visit`.
    #[inline]
    pub(crate) fn encode_validated(
        &self,
        sample: Sample<'_>,
        ingress_id: &str,
        received_ns: u64,
        emitted_ns: u64,
        out: &mut BytesMut,
    ) -> Result<(), &'static str> {
        out.clear();
        let mut decimal = [0u8; 20];
        let digits = format_u64(sample.value, &mut decimal);
        let prefix = &self.prefixes[leaf_index(sample.leaf)];
        let (point_len, attr_len) = point_sizes(sample, digits.len());
        let metric_len = prefix.len() + 2 + varint_len(point_len as u64) + point_len;
        let batch_len = self.batch.len()
            + 1
            + varint_len(ingress_id.len() as u64)
            + ingress_id.len()
            + ts_field_len(received_ns)
            + ts_field_len(emitted_ns)
            + 2
            + varint_len(metric_len as u64)
            + metric_len;
        if batch_len > out.capacity() {
            return Err("gNMI batch exceeds output capacity");
        }
        write_batch_header(out, &self.batch, ingress_id, received_ns, emitted_ns);
        out.put_slice(&TAG_REPEATED_20);
        put_varint(out, metric_len as u64);
        out.put_slice(prefix);
        write_point(out, sample, digits, point_len, attr_len);
        debug_assert_eq!(out.len(), batch_len);
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BatchConfig {
    pub max_points: usize,
    pub max_bytes: usize,
    pub max_age: Duration,
}

impl Default for BatchConfig {
    fn default() -> Self {
        Self {
            max_points: 256,
            max_bytes: 256 * 1024,
            max_age: Duration::from_millis(100),
        }
    }
}

impl BatchConfig {
    /// Clamp `max_bytes` so encoded payloads fit under JetStream's message limit.
    #[inline]
    pub fn clamped_to_payload(mut self, max_payload: usize) -> Self {
        self.max_bytes = self
            .max_bytes
            .min(max_payload.saturating_sub(HEADER_OVERHEAD));
        self
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BatchPushError {
    /// Current non-empty batch cannot fit this sample; flush and retry.
    Full,
    /// Even an empty batch cannot fit this sample.
    Oversized,
    /// Sample failed validation.
    Invalid(&'static str),
}

#[derive(Clone, Copy, Debug)]
pub struct BatchCheckpoint {
    slab_lens: [usize; 3],
    points: usize,
    first_received_ns: Option<u64>,
    first_instant: Option<Instant>,
}

/// Reusable multi-leaf point slab accumulator with atomic rollback and zero
/// steady-state heap allocations.
pub struct BatchBuilder {
    slabs: [BytesMut; 3],
    active: [bool; 3],
    prefix_lens: [usize; 3],
    batch_prefix_len: usize,
    points: usize,
    first_received_ns: Option<u64>,
    first_instant: Option<Instant>,
    max_points: usize,
    max_bytes: usize,
    max_age: Duration,
}

impl BatchBuilder {
    pub fn new(route: &Route, config: BatchConfig) -> Self {
        Self::with_leaves(route, config, [true, true, true])
    }

    pub fn with_leaves(route: &Route, config: BatchConfig, active: [bool; 3]) -> Self {
        let slab_cap = config
            .max_points
            .saturating_mul(MAX_POINT_WIRE_BYTES)
            .min(config.max_bytes);
        let slabs = std::array::from_fn(|i| {
            if active[i] {
                BytesMut::with_capacity(slab_cap)
            } else {
                BytesMut::new()
            }
        });
        Self {
            slabs,
            active,
            prefix_lens: [
                route.prefixes[0].len(),
                route.prefixes[1].len(),
                route.prefixes[2].len(),
            ],
            batch_prefix_len: route.batch.len(),
            points: 0,
            first_received_ns: None,
            first_instant: None,
            max_points: config.max_points,
            max_bytes: config.max_bytes,
            max_age: config.max_age,
        }
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.points
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.points == 0
    }

    #[inline]
    pub fn first_instant(&self) -> Option<Instant> {
        self.first_instant
    }

    #[inline]
    pub fn first_received_ns(&self) -> Option<u64> {
        self.first_received_ns
    }

    #[inline]
    pub fn max_points(&self) -> usize {
        self.max_points
    }

    #[inline]
    pub fn max_bytes(&self) -> usize {
        self.max_bytes
    }

    #[inline]
    pub fn max_age(&self) -> Duration {
        self.max_age
    }

    #[inline]
    pub fn begin_group(&self) -> BatchCheckpoint {
        BatchCheckpoint {
            slab_lens: [
                self.slabs[0].len(),
                self.slabs[1].len(),
                self.slabs[2].len(),
            ],
            points: self.points,
            first_received_ns: self.first_received_ns,
            first_instant: self.first_instant,
        }
    }

    #[inline]
    pub fn rollback_group(&mut self, cp: BatchCheckpoint) {
        self.slabs[0].truncate(cp.slab_lens[0]);
        self.slabs[1].truncate(cp.slab_lens[1]);
        self.slabs[2].truncate(cp.slab_lens[2]);
        self.points = cp.points;
        self.first_received_ns = cp.first_received_ns;
        self.first_instant = cp.first_instant;
    }

    /// Validate and append a single sample into the appropriate leaf slab.
    pub fn push(&mut self, sample: Sample<'_>, received_ns: u64) -> Result<(), BatchPushError> {
        validate_sample(sample).map_err(BatchPushError::Invalid)?;
        self.push_inner(sample, received_ns, None)
    }

    /// Append a sample already validated by `projection::visit` or `projection::parse`.
    #[inline]
    pub(crate) fn push_validated_at(
        &mut self,
        sample: Sample<'_>,
        received_ns: u64,
        received_inst: Instant,
    ) -> Result<(), BatchPushError> {
        self.push_inner(sample, received_ns, Some(received_inst))
    }

    #[inline]
    fn push_inner(
        &mut self,
        sample: Sample<'_>,
        received_ns: u64,
        received_inst: Option<Instant>,
    ) -> Result<(), BatchPushError> {
        if self.max_points == 0 {
            return Err(BatchPushError::Oversized);
        }
        let idx = leaf_index(sample.leaf);
        if !self.active[idx] {
            return Err(BatchPushError::Invalid("unconfigured leaf"));
        }
        if self.points >= self.max_points {
            return Err(BatchPushError::Full);
        }
        let mut decimal = [0u8; 20];
        let digits = format_u64(sample.value, &mut decimal);
        let (point_len, attr_len) = point_sizes(sample, digits.len());
        let entry_len = 2 + varint_len(point_len as u64) + point_len;
        let overflow_err = if self.points == 0 {
            BatchPushError::Oversized
        } else {
            BatchPushError::Full
        };
        if self.slabs[idx].len() + entry_len > self.slabs[idx].capacity()
            || self.projected_max_bytes(idx, entry_len) > self.max_bytes
        {
            return Err(overflow_err);
        }
        write_point(&mut self.slabs[idx], sample, digits, point_len, attr_len);
        if self.points == 0 {
            self.first_received_ns = Some(received_ns);
            self.first_instant = Some(received_inst.unwrap_or_else(Instant::now));
        }
        self.points += 1;
        Ok(())
    }

    /// Encode all accumulated leaf slabs directly into `out`, clear slabs, and return point count.
    /// On error, `out` is cleared and accumulated points are preserved.
    pub fn finish(
        &mut self,
        route: &Route,
        ingress_id: &str,
        emitted_ns: u64,
        out: &mut BytesMut,
    ) -> Result<usize, &'static str> {
        out.clear();
        validate_ingress_id(ingress_id)?;
        self.finish_validated(route, ingress_id, emitted_ns, out)
    }

    /// Encode accumulated slabs assuming `ingress_id` was generated by `IngressIdGenerator`.
    #[inline]
    pub(crate) fn finish_validated(
        &mut self,
        route: &Route,
        ingress_id: &str,
        emitted_ns: u64,
        out: &mut BytesMut,
    ) -> Result<usize, &'static str> {
        out.clear();
        let count = self.points;
        if count == 0 {
            return Err("empty gNMI batch");
        }
        let received_ns = self.first_received_ns.unwrap_or(0);
        let mut metrics_len = 0usize;
        for (idx, slab) in self.slabs.iter().enumerate() {
            if !slab.is_empty() {
                let metric_len = route.prefixes[idx].len() + slab.len();
                metrics_len += 2 + varint_len(metric_len as u64) + metric_len;
            }
        }
        let batch_len = route.batch.len()
            + 1
            + varint_len(ingress_id.len() as u64)
            + ingress_id.len()
            + ts_field_len(received_ns)
            + ts_field_len(emitted_ns)
            + metrics_len;
        if batch_len > out.capacity() {
            return Err("gNMI batch exceeds output capacity");
        }
        write_batch_header(out, &route.batch, ingress_id, received_ns, emitted_ns);
        for (idx, slab) in self.slabs.iter().enumerate() {
            if !slab.is_empty() {
                let prefix = &route.prefixes[idx];
                let metric_len = prefix.len() + slab.len();
                out.put_slice(&TAG_REPEATED_20);
                put_varint(out, metric_len as u64);
                out.put_slice(prefix);
                out.put_slice(slab);
            }
        }
        debug_assert_eq!(out.len(), batch_len);
        self.clear();
        Ok(count)
    }

    #[inline]
    pub fn clear(&mut self) {
        self.slabs[0].clear();
        self.slabs[1].clear();
        self.slabs[2].clear();
        self.points = 0;
        self.first_received_ns = None;
        self.first_instant = None;
    }

    #[inline]
    fn projected_max_bytes(&self, target_idx: usize, add_len: usize) -> usize {
        // Reserve worst-case ingress_id (128B + varint len) and two 64-bit varint timestamps (2 * 11B).
        let mut total =
            self.batch_prefix_len + 1 + varint_len(MAX_ID_BYTES as u64) + MAX_ID_BYTES + 22;
        for (idx, slab) in self.slabs.iter().enumerate() {
            let slab_len = slab.len() + if idx == target_idx { add_len } else { 0 };
            if slab_len > 0 {
                let metric_len = self.prefix_lens[idx] + slab_len;
                total += 2 + varint_len(metric_len as u64) + metric_len;
            }
        }
        total
    }
}

#[inline]
fn validate_ingress_id(ingress_id: &str) -> Result<(), &'static str> {
    if ingress_id.is_empty()
        || ingress_id.len() > MAX_ID_BYTES
        || !ingress_id.bytes().all(|b| b.is_ascii_graphic())
    {
        return Err("invalid gNMI message ID");
    }
    Ok(())
}

#[inline]
fn validate_sample(sample: Sample<'_>) -> Result<(), &'static str> {
    if !valid_interface(sample.interface) || !(1..=i64::MAX as u64).contains(&sample.timestamp_ns) {
        return Err("invalid gNMI sample");
    }
    if sample.leaf == Leaf::Mtu && sample.value > u64::from(u16::MAX) {
        return Err("invalid gNMI MTU");
    }
    Ok(())
}
