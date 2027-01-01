// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! One assigned gNMI target, its JetStream subject, precomputed protobuf
//! prefixes, and reusable multi-leaf batch assembly.

use std::time::{Duration, Instant};

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::{BufMut, BytesMut};
use prost::Message;
use serviceradar_metric_proto::{IngestIdentity, MetricBatch, MetricResource};
use serviceradar_telemetry_proto::partition::block_for_key;

use crate::{
    batch_wire::{
        MAX_MULTI_ATTR_POINT_WIRE_BYTES, MAX_POINT_WIRE_BYTES, TAG_REPEATED_20, format_f64,
        format_u64, leaf_index, mapped_point_size, metric_prefix_for, point_sizes, put_varint,
        ts_field_len, varint_len, write_batch_header, write_mapped_point, write_point,
    },
    config::{MetricId, RequiredAttr, ValueTypeSpec},
    projection::{Leaf, MappedSample, Sample, SampleValue, valid_attr_value, valid_interface},
};

const SCHEMA: &str = "serviceradar.metric.v1";
const MAX_ID_BYTES: usize = 128;
/// Reserved margin when clamping `BatchConfig.max_bytes` to JetStream `max_msg_size`.
pub const HEADER_OVERHEAD: usize = 256;

pub struct Route {
    subject: String,
    batch: Vec<u8>,
    prefixes: [Vec<u8>; MetricId::COUNT],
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
        let prefixes = std::array::from_fn(|i| metric_prefix_for(MetricId::ALL[i]));
        Ok(Self {
            subject,
            batch,
            prefixes,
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

const NO_NODE: u32 = u32::MAX;
/// Minimum encoded wire bytes for one `MetricPoint` entry (tag + len + raw + type + ts).
const MIN_POINT_WIRE_BYTES: usize = 10;

#[derive(Clone, Copy, Debug)]
struct ArenaNode {
    offset: u32,
    len: u32,
    next: u32,
}

#[derive(Clone, Copy, Debug)]
pub struct BatchCheckpoint {
    arena_len: usize,
    nodes_len: usize,
    heads: [u32; MetricId::COUNT],
    tails: [u32; MetricId::COUNT],
    metric_bytes: [usize; MetricId::COUNT],
    points: usize,
    first_received_ns: Option<u64>,
    first_instant: Option<Instant>,
}

/// Reusable multi-leaf point arena accumulator with O(`max_bytes`) memory,
/// atomic rollback, and zero steady-state heap allocations.
pub struct BatchBuilder {
    arena: BytesMut,
    nodes: Vec<ArenaNode>,
    heads: [u32; MetricId::COUNT],
    tails: [u32; MetricId::COUNT],
    metric_bytes: [usize; MetricId::COUNT],
    active: [bool; MetricId::COUNT],
    prefix_lens: [usize; MetricId::COUNT],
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

    pub fn with_leaves(route: &Route, config: BatchConfig, active_leaves: [bool; 3]) -> Self {
        let mut active = [false; MetricId::COUNT];
        active[0] = active_leaves[0];
        active[1] = active_leaves[1];
        active[2] = active_leaves[2];
        Self::with_active_mask(route, config, active, MAX_POINT_WIRE_BYTES)
    }

    pub fn with_active_mask(
        route: &Route,
        config: BatchConfig,
        active: [bool; MetricId::COUNT],
        point_budget: usize,
    ) -> Self {
        let any_active = active.iter().any(|&a| a);
        let arena_cap = if any_active {
            config
                .max_points
                .saturating_mul(point_budget)
                .min(config.max_bytes)
        } else {
            0
        };
        let nodes_cap = if any_active {
            config.max_points.min(arena_cap / MIN_POINT_WIRE_BYTES)
        } else {
            0
        };
        let prefix_lens = std::array::from_fn(|i| route.prefixes[i].len());
        Self {
            arena: BytesMut::with_capacity(arena_cap),
            nodes: Vec::with_capacity(nodes_cap),
            heads: [NO_NODE; MetricId::COUNT],
            tails: [NO_NODE; MetricId::COUNT],
            metric_bytes: [0usize; MetricId::COUNT],
            active,
            prefix_lens,
            batch_prefix_len: route.batch.len(),
            points: 0,
            first_received_ns: None,
            first_instant: None,
            max_points: config.max_points,
            max_bytes: config.max_bytes,
            max_age: config.max_age,
        }
    }

    pub fn for_compiled_profile(
        route: &Route,
        config: BatchConfig,
        active: [bool; MetricId::COUNT],
    ) -> Self {
        Self::with_active_mask(route, config, active, MAX_MULTI_ATTR_POINT_WIRE_BYTES)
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
            arena_len: self.arena.len(),
            nodes_len: self.nodes.len(),
            heads: self.heads,
            tails: self.tails,
            metric_bytes: self.metric_bytes,
            points: self.points,
            first_received_ns: self.first_received_ns,
            first_instant: self.first_instant,
        }
    }

    #[inline]
    pub fn rollback_group(&mut self, cp: BatchCheckpoint) {
        self.arena.truncate(cp.arena_len);
        self.nodes.truncate(cp.nodes_len);
        self.heads = cp.heads;
        self.tails = cp.tails;
        self.metric_bytes = cp.metric_bytes;
        for &tail in &self.tails {
            if tail != NO_NODE {
                self.nodes[tail as usize].next = NO_NODE;
            }
        }
        self.points = cp.points;
        self.first_received_ns = cp.first_received_ns;
        self.first_instant = cp.first_instant;
    }

    /// Validate and append a single legacy sample into the appropriate leaf list.
    pub fn push(&mut self, sample: Sample<'_>, received_ns: u64) -> Result<(), BatchPushError> {
        validate_sample(sample).map_err(BatchPushError::Invalid)?;
        self.push_inner(sample, received_ns, None)
    }

    /// Validate and append a compiled profile sample into the appropriate metric list.
    pub fn push_mapped(
        &mut self,
        sample: &MappedSample<'_>,
        received_ns: u64,
    ) -> Result<(), BatchPushError> {
        validate_mapped_sample(sample).map_err(BatchPushError::Invalid)?;
        self.push_mapped_inner(sample, received_ns, None)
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

    /// Append a mapped sample already validated by `projection::visit_compiled`.
    #[inline]
    pub(crate) fn push_mapped_validated_at(
        &mut self,
        sample: &MappedSample<'_>,
        received_ns: u64,
        received_inst: Instant,
    ) -> Result<(), BatchPushError> {
        self.push_mapped_inner(sample, received_ns, Some(received_inst))
    }

    #[inline]
    fn can_fit(&self, idx: usize, entry_len: usize) -> Result<(u32, u32), BatchPushError> {
        let overflow_err = if self.points == 0 {
            BatchPushError::Oversized
        } else {
            BatchPushError::Full
        };
        let Some(new_len) = self.arena.len().checked_add(entry_len) else {
            return Err(overflow_err);
        };
        if self.nodes.len() >= self.nodes.capacity()
            || new_len > self.arena.capacity()
            || new_len > u32::MAX as usize
            || entry_len > u32::MAX as usize
            || self.projected_max_bytes(idx, entry_len) > self.max_bytes
        {
            return Err(overflow_err);
        }
        Ok((self.arena.len() as u32, entry_len as u32))
    }

    #[inline]
    fn record_node(
        &mut self,
        idx: usize,
        offset: u32,
        len: u32,
        received_ns: u64,
        received_inst: Option<Instant>,
    ) {
        let node_idx = self.nodes.len() as u32;
        self.nodes.push(ArenaNode {
            offset,
            len,
            next: NO_NODE,
        });
        let prev_tail = self.tails[idx];
        if prev_tail == NO_NODE {
            self.heads[idx] = node_idx;
        } else {
            self.nodes[prev_tail as usize].next = node_idx;
        }
        self.tails[idx] = node_idx;
        self.metric_bytes[idx] += len as usize;
        if self.points == 0 {
            self.first_received_ns = Some(received_ns);
            self.first_instant = Some(received_inst.unwrap_or_else(Instant::now));
        }
        self.points += 1;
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
        let (offset, len) = self.can_fit(idx, entry_len)?;
        write_point(&mut self.arena, sample, digits, point_len, attr_len);
        self.record_node(idx, offset, len, received_ns, received_inst);
        Ok(())
    }

    #[inline]
    fn push_mapped_inner(
        &mut self,
        sample: &MappedSample<'_>,
        received_ns: u64,
        received_inst: Option<Instant>,
    ) -> Result<(), BatchPushError> {
        if self.max_points == 0 {
            return Err(BatchPushError::Oversized);
        }
        let idx = sample.metric.index();
        if !self.active[idx] {
            return Err(BatchPushError::Invalid("unconfigured metric"));
        }
        if self.points >= self.max_points {
            return Err(BatchPushError::Full);
        }
        let mut decimal_buf = [0u8; 20];
        let mut float_buf = [0u8; 64];
        let raw_bytes = match sample.value {
            SampleValue::Uint64(v) => format_u64(v, &mut decimal_buf),
            SampleValue::Double(v) => {
                format_f64(v, &mut float_buf).map_err(BatchPushError::Invalid)?
            }
            SampleValue::Text(s) => s.as_bytes(),
        };
        let point_len = mapped_point_size(sample, raw_bytes.len());
        let entry_len = 2 + varint_len(point_len as u64) + point_len;
        let (offset, len) = self.can_fit(idx, entry_len)?;
        write_mapped_point(&mut self.arena, sample, raw_bytes, point_len);
        self.record_node(idx, offset, len, received_ns, received_inst);
        Ok(())
    }

    /// Encode all accumulated metric lists directly into `out`, clear arena, and return point count.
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

    /// Encode accumulated arena assuming `ingress_id` was generated by `IngressIdGenerator`.
    #[inline]
    pub(crate) fn finish_validated(
        &mut self,
        route: &Route,
        ingress_id: &str,
        emitted_ns: u64,
        out: &mut BytesMut,
    ) -> Result<usize, &'static str> {
        self.encode_metrics(route, ingress_id, emitted_ns, &self.metric_bytes, out)?;
        let count = self.points;
        self.clear();
        Ok(count)
    }

    /// Returns whether any transceiver series points are buffered in the arena.
    #[inline]
    pub(crate) fn has_optical_metrics(&self) -> bool {
        self.metric_bytes
            .iter()
            .enumerate()
            .any(|(idx, &size)| size != 0 && MetricId::ALL[idx].def().name.starts_with("gnmi.transceiver."))
    }

    /// A mixed OpenConfig notification must stay atomic on the writer route.
    /// Only its transceiver series belong on the DOM subscription.
    pub(crate) fn optical_batch(
        &self,
        route: &Route,
        ingress_id: &str,
        emitted_ns: u64,
        out: &mut BytesMut,
    ) -> Result<bool, &'static str> {
        let mut sizes = self.metric_bytes;
        for (idx, size) in sizes.iter_mut().enumerate() {
            if *size != 0 && !MetricId::ALL[idx].def().name.starts_with("gnmi.transceiver.") {
                *size = 0;
            }
        }
        if sizes.iter().all(|&size| size == 0) {
            out.clear();
            return Ok(false);
        }
        self.encode_metrics(route, ingress_id, emitted_ns, &sizes, out)?;
        Ok(true)
    }

    fn encode_metrics(
        &self,
        route: &Route,
        ingress_id: &str,
        emitted_ns: u64,
        sizes: &[usize; MetricId::COUNT],
        out: &mut BytesMut,
    ) -> Result<(), &'static str> {
        out.clear();
        let count = self.points;
        if count == 0 {
            return Err("empty gNMI batch");
        }
        let received_ns = self.first_received_ns.unwrap_or(0);
        let mut metrics_len = 0usize;
        for (idx, &bytes) in sizes.iter().enumerate() {
            if bytes > 0 {
                let metric_len = route.prefixes[idx].len() + bytes;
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
        for (idx, &bytes) in sizes.iter().enumerate() {
            if bytes > 0 {
                let prefix = &route.prefixes[idx];
                let metric_len = prefix.len() + bytes;
                out.put_slice(&TAG_REPEATED_20);
                put_varint(out, metric_len as u64);
                out.put_slice(prefix);
                let mut cur = self.heads[idx];
                while cur != NO_NODE {
                    let node = self.nodes[cur as usize];
                    let start = node.offset as usize;
                    let end = start + node.len as usize;
                    out.put_slice(&self.arena[start..end]);
                    cur = node.next;
                }
            }
        }
        debug_assert_eq!(out.len(), batch_len);
        Ok(())
    }

    #[inline]
    pub fn clear(&mut self) {
        self.arena.clear();
        self.nodes.clear();
        self.heads.fill(NO_NODE);
        self.tails.fill(NO_NODE);
        self.metric_bytes.fill(0);
        self.points = 0;
        self.first_received_ns = None;
        self.first_instant = None;
    }

    #[inline]
    fn projected_max_bytes(&self, target_idx: usize, add_len: usize) -> usize {
        // Reserve worst-case ingress_id (128B + varint len) and two 64-bit varint timestamps (2 * 11B).
        let mut total =
            self.batch_prefix_len + 1 + varint_len(MAX_ID_BYTES as u64) + MAX_ID_BYTES + 22;
        for (idx, &cur_bytes) in self.metric_bytes.iter().enumerate() {
            let slab_len = cur_bytes + if idx == target_idx { add_len } else { 0 };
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

#[inline]
fn validate_mapped_sample(sample: &MappedSample<'_>) -> Result<(), &'static str> {
    if !(1..=i64::MAX as u64).contains(&sample.timestamp_ns) {
        return Err("invalid gNMI timestamp");
    }
    let def = sample.metric.def();
    match (def.value_spec, sample.value) {
        (ValueTypeSpec::Uint64, SampleValue::Uint64(_)) => {}
        (ValueTypeSpec::Uint16, SampleValue::Uint64(v)) if v <= u64::from(u16::MAX) => {}
        (ValueTypeSpec::Double, SampleValue::Double(v)) if v.is_finite() => {}
        (ValueTypeSpec::NonNegDouble, SampleValue::Double(v))
            if v.is_finite() && !v.is_sign_negative() => {}
        (ValueTypeSpec::Text, SampleValue::Text(s))
            if !s.is_empty()
                && s.len() <= crate::projection::MAX_INTERFACE_BYTES
                && s.trim() == s
                && !s.chars().any(char::is_control) => {}
        _ => return Err("invalid gNMI value"),
    }
    let mut has_iface = false;
    let mut has_comp = false;
    for &(k, v) in sample.attrs() {
        if !valid_attr_value(v) {
            return Err("invalid gNMI attribute value");
        }
        if k == "interface" {
            has_iface = true;
        } else if k == "component" {
            has_comp = true;
        }
    }
    match def.required_attr {
        RequiredAttr::Interface if !has_iface => return Err("missing interface attribute"),
        RequiredAttr::ComponentOrInterface if !has_comp && !has_iface => {
            return Err("missing component or interface attribute");
        }
        _ => {}
    }
    Ok(())
}
