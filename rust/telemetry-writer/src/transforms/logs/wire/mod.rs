// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Shared zero-copy protobuf wire scanner, fixed stack string buffer, and
//! re-exported formatting / OTLP KeyValue helpers.

mod format;
mod otel_id;
mod otlp_kv;
mod otlp_maps;
mod otlp_resource;

pub(crate) use format::{
    extract_ip_address, format_ip_bytes, format_mac_u64, format_msg_identity, looks_like_json,
    push_base64_bytes, push_base64_str, push_canonical_str, push_json_str,
};
pub(crate) use otel_id::{normalize_span_id, normalize_trace_id};
pub(crate) use otlp_kv::{any_value_as_str, read_otlp_kv, write_any_value_body};
pub(crate) use otlp_maps::{
    write_kv_fields_json, write_sorted_kv_fields_canonical, write_sorted_kv_slices_json,
};
pub(crate) use otlp_resource::{
    ResourceFields, read_string_map_entry, scan_resource_fields, scan_scope_header,
};

use std::fmt;

use crate::arena::{RowError, TableRowSink};
use crate::tables::TableId;
use crate::transforms::{MessageView, TransformOutcome};

pub(crate) const WIRE_VARINT: u8 = 0;
pub(crate) const WIRE_FIXED64: u8 = 1;
pub(crate) const WIRE_LEN_DELIM: u8 = 2;
pub(crate) const WIRE_START_GROUP: u8 = 3;
pub(crate) const WIRE_END_GROUP: u8 = 4;
pub(crate) const WIRE_FIXED32: u8 = 5;

pub(crate) const MAX_STACK_KV: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct WireError(&'static str, Option<RowError>);

impl WireError {
    #[inline]
    pub(crate) const fn new(msg: &'static str) -> Self {
        Self(msg, None)
    }

    #[inline]
    pub(crate) const fn msg(self) -> &'static str {
        self.0
    }

    pub(crate) fn into_dead_letter(self, reason: &'static str) -> TransformOutcome {
        match self.1 {
            Some(row) => row_rejected(&row),
            None => TransformOutcome::DeadLetter {
                reason: reason.to_owned(),
                detail: self.0.to_owned(),
            },
        }
    }
}

impl From<RowError> for WireError {
    #[inline]
    fn from(e: RowError) -> Self {
        Self("row_rejected", Some(e))
    }
}

pub(crate) fn row_rejected(err: &RowError) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "row_rejected".to_owned(),
        detail: err.to_string(),
    }
}

/// Finds the mutable sink for `table` without allocating.
#[inline]
pub(crate) fn find_sink(sinks: &mut [TableRowSink], table: TableId) -> Option<&mut TableRowSink> {
    sinks.iter_mut().find(|s| s.table() == table)
}

/// Zero-copy, zero-allocation protobuf wire reader over `&[u8]`.
#[derive(Clone, Copy)]
pub(crate) struct WireReader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> WireReader<'a> {
    #[inline]
    pub(crate) const fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    #[inline]
    pub(crate) fn is_eof(&self) -> bool {
        self.pos >= self.buf.len()
    }

    #[inline]
    pub(crate) fn next_tag(&mut self) -> Result<Option<(u32, u8)>, WireError> {
        if self.pos >= self.buf.len() {
            return Ok(None);
        }
        let key = self.read_varint()?;
        let field_num =
            u32::try_from(key >> 3).map_err(|_| WireError::new("field tag overflow"))?;
        let wire_type = (key & 0x07) as u8;
        if field_num == 0 {
            return Err(WireError::new("zero protobuf field number"));
        }
        Ok(Some((field_num, wire_type)))
    }

    #[inline]
    pub(crate) fn read_varint(&mut self) -> Result<u64, WireError> {
        let mut result = 0u64;
        let mut shift = 0u32;
        loop {
            let Some(&byte) = self.buf.get(self.pos) else {
                return Err(WireError::new("truncated varint"));
            };
            self.pos += 1;
            if shift == 63 && byte > 1 {
                return Err(WireError::new("varint overflow"));
            }
            result |= u64::from(byte & 0x7f) << shift;
            if byte & 0x80 == 0 {
                return Ok(result);
            }
            shift += 7;
            if shift >= 70 {
                return Err(WireError::new("varint exceeds 10 bytes"));
            }
        }
    }

    #[inline]
    pub(crate) fn read_fixed64(&mut self) -> Result<u64, WireError> {
        let end = self
            .pos
            .checked_add(8)
            .ok_or(WireError::new("fixed64 overflow"))?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or(WireError::new("truncated fixed64"))?;
        self.pos = end;
        Ok(u64::from_le_bytes([
            slice[0], slice[1], slice[2], slice[3], slice[4], slice[5], slice[6], slice[7],
        ]))
    }

    #[inline]
    pub(crate) fn read_f64(&mut self) -> Result<f64, WireError> {
        Ok(f64::from_bits(self.read_fixed64()?))
    }

    #[inline]
    pub(crate) fn read_fixed32(&mut self) -> Result<u32, WireError> {
        let end = self
            .pos
            .checked_add(4)
            .ok_or(WireError::new("fixed32 overflow"))?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or(WireError::new("truncated fixed32"))?;
        self.pos = end;
        Ok(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
    }

    #[inline]
    pub(crate) fn read_len_delimited(&mut self) -> Result<&'a [u8], WireError> {
        let len = usize::try_from(self.read_varint()?)
            .map_err(|_| WireError::new("length-delimited size overflow"))?;
        let end = self
            .pos
            .checked_add(len)
            .ok_or(WireError::new("length-delimited offset overflow"))?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or(WireError::new("truncated length-delimited field"))?;
        self.pos = end;
        Ok(slice)
    }

    #[inline]
    pub(crate) fn read_str(&mut self) -> Result<&'a str, WireError> {
        let bytes = self.read_len_delimited()?;
        simdutf8::basic::from_utf8(bytes).map_err(|_| WireError::new("invalid UTF-8 string field"))
    }

    #[inline]
    pub(crate) fn skip(&mut self, wire_type: u8) -> Result<(), WireError> {
        match wire_type {
            WIRE_VARINT => {
                let _ = self.read_varint()?;
                Ok(())
            }
            WIRE_FIXED64 => {
                let _ = self.read_fixed64()?;
                Ok(())
            }
            WIRE_LEN_DELIM => {
                let _ = self.read_len_delimited()?;
                Ok(())
            }
            WIRE_FIXED32 => {
                let _ = self.read_fixed32()?;
                Ok(())
            }
            WIRE_START_GROUP => self.skip_group(0),
            WIRE_END_GROUP => Err(WireError::new("unexpected end group")),
            _ => Err(WireError::new("unknown protobuf wire type")),
        }
    }

    fn skip_group(&mut self, depth: u8) -> Result<(), WireError> {
        if depth >= 16 {
            return Err(WireError::new("group nesting limit exceeded"));
        }
        while let Some((_num, wt)) = self.next_tag()? {
            if wt == WIRE_END_GROUP {
                return Ok(());
            }
            if wt == WIRE_START_GROUP {
                self.skip_group(depth + 1)?;
            } else {
                self.skip(wt)?;
            }
        }
        Err(WireError::new("unterminated group"))
    }
}

/// Fixed-capacity stack byte buffer implementing `fmt::Write`.
pub(crate) struct StackStr<const N: usize> {
    buf: [u8; N],
    len: usize,
}

impl<const N: usize> StackStr<N> {
    #[inline]
    pub(crate) const fn new() -> Self {
        Self {
            buf: [0u8; N],
            len: 0,
        }
    }

    #[inline]
    pub(crate) fn as_bytes(&self) -> &[u8] {
        &self.buf[..self.len]
    }

    #[inline]
    pub(crate) fn clear(&mut self) {
        self.len = 0;
    }

    #[inline]
    pub(crate) fn as_str(&self) -> &str {
        // Only valid UTF-8 is pushed into `StackStr`.
        unsafe { std::str::from_utf8_unchecked(&self.buf[..self.len]) }
    }

    #[inline]
    pub(crate) fn push_str(&mut self, s: &str) -> bool {
        let b = s.as_bytes();
        if self.len + b.len() > N {
            return false;
        }
        self.buf[self.len..self.len + b.len()].copy_from_slice(b);
        self.len += b.len();
        true
    }

    #[inline]
    pub(crate) fn push_u64(&mut self, mut v: u64) -> bool {
        if v < 10 {
            return self.push_byte(b'0' + v as u8);
        }
        let mut tmp = [0u8; 20];
        let mut pos = 20;
        while v > 0 {
            pos -= 1;
            tmp[pos] = b'0' + (v % 10) as u8;
            v /= 10;
        }
        let slice = &tmp[pos..];
        if self.len + slice.len() > N {
            return false;
        }
        self.buf[self.len..self.len + slice.len()].copy_from_slice(slice);
        self.len += slice.len();
        true
    }

    #[inline]
    pub(crate) fn push_i64(&mut self, v: i64) -> bool {
        if v < 0 && !self.push_byte(b'-') {
            return false;
        }
        self.push_u64(v.unsigned_abs())
    }

    #[inline]
    pub(crate) fn push_byte(&mut self, b: u8) -> bool {
        if self.len >= N || b >= 0x80 {
            return false;
        }
        self.buf[self.len] = b;
        self.len += 1;
        true
    }
}

impl<const N: usize> fmt::Write for StackStr<N> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        if self.push_str(s) {
            Ok(())
        } else {
            Err(fmt::Error)
        }
    }
}

/// Replaces `buf` with `<prefix>sha256:<hex>` where the digest covers every
/// byte of `parts`. Used when a readable idempotency key would exceed the
/// fixed stack capacity, so keys are never truncated into collisions.
pub(crate) fn write_digest_key<const N: usize>(
    buf: &mut StackStr<N>,
    prefix: &str,
    parts: &[&[u8]],
) -> bool {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    for part in parts {
        hasher.update((part.len() as u64).to_be_bytes());
        hasher.update(part);
    }
    let mut hex = [0u8; 64];
    crate::transforms::ids::encode_hex_lower(&hasher.finalize(), &mut hex);
    buf.clear();
    buf.push_str(prefix)
        && buf.push_str("sha256:")
        && buf.push_str(unsafe { std::str::from_utf8_unchecked(&hex) })
}

/// Stages a dedupe key for the per-worker bounded [`SeenSet`] before
/// allocating a high-frequency state input (`ServiceCatalogObservation`,
/// `TraceSummaryRefreshRequest`, `NetflowInterfaceCacheEntry`). Callers commit
/// staged keys only after publication PubAck via `transforms::commit_seen_keys`.
#[inline]
pub(crate) fn mark_state_input_seen(
    key: &str,
    outputs: &mut crate::transforms::TransformOutputs,
) -> bool {
    crate::transforms::logs::mark_state_input_seen(key, outputs)
}

/// Emits a `ServiceCatalogObservation` state input when `service_name` is non-empty
/// and has not already been seen or staged by this worker thread's bounded `SeenSet`.
pub(crate) fn emit_service_catalog_observation(
    msg: &MessageView<'_>,
    signal: &str,
    service_name: &str,
    outputs: &mut crate::transforms::TransformOutputs,
) {
    if service_name.is_empty() {
        return;
    }
    let mut key_buf = StackStr::<256>::new();
    let fits = key_buf.push_str("svccat:")
        && key_buf.push_str(signal)
        && key_buf.push_byte(b':')
        && key_buf.push_str(service_name)
        && key_buf.push_byte(b':')
        && key_buf.push_i64(msg.received_at_us.div_euclid(60_000_000));
    if !fits
        && !write_digest_key(
            &mut key_buf,
            "svccat:",
            &[signal.as_bytes(), service_name.as_bytes(), &msg.received_at_us.div_euclid(60_000_000).to_be_bytes()],
        )
    {
        return;
    }
    let key_str = key_buf.as_str();
    if !mark_state_input_seen(key_str, outputs) {
        return;
    }
    let block = u32::from(crate::transforms::logs::block_for_key_u8(key_str));
    outputs
        .state_inputs
        .push(serviceradar_telemetry_proto::StateInput {
            family: serviceradar_telemetry_proto::StateFamily::ServiceCatalog as i32,
            contract_version: 1,
            idempotency_key: key_str.to_owned(),
            block,
            source_stream: msg.stream.to_owned(),
            source_sequence: msg.stream_seq,
            source_subject: msg.subject.to_owned(),
            received_at_ns: msg.received_at_us.saturating_mul(1_000),
            payload: Some(
                serviceradar_telemetry_proto::state_input::Payload::ServiceCatalogObservation(
                    serviceradar_telemetry_proto::ServiceCatalogObservation {
                        signal: signal.to_owned(),
                        service_names: vec![service_name.to_owned()],
                        seen_at_ns: msg.received_at_us.saturating_mul(1_000),
                    },
                ),
            ),
        });
}
