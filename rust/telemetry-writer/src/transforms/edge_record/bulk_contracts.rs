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

//! Bulk edge-record contract decoders: `metrics.batch`, `telemetry.batch`,
//! and `otlp.relay`. Every decoder validates the whole payload before the
//! caller writes a row or queues a republish.

use std::rc::Rc;

use bytes::Bytes;

use crate::arena::{RowError, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::sink_for;
use crate::transforms::logs::wire::{
    WIRE_FIXED64, WIRE_LEN_DELIM, WIRE_VARINT, WireReader, read_string_map_entry,
};
use crate::transforms::{MessageView, RepublishRequest, TransformOutputs};

use super::envelope::{DecodeResult, read_u32, wire_err};

const KIND_OCSF_EVENT: u64 = 1;
const KIND_OTEL_LOG: u64 = 2;
const KIND_SERVICERADAR_METRICS: u64 = 7;

/// One validated `TimeseriesMetrics` row.
pub(super) struct MetricRow<'a> {
    ts_us: i64,
    gateway_id: &'a str,
    series_key: &'a str,
    agent_id: &'a str,
    metric_name: &'a str,
    metric_type: &'a str,
    device_id: Option<&'a str>,
    value: f64,
    unit: Option<&'a str>,
    if_index: Option<i32>,
    partition: &'a str,
    scale: Option<f64>,
    is_delta: bool,
    counter_width: Option<i32>,
    target_device_ip: Option<&'a str>,
    tags_json: Rc<String>,
}

fn opt(s: &str) -> Option<&str> {
    (!s.is_empty()).then_some(s)
}

pub(super) fn decode_metric_batch<'a>(
    bytes: &'a [u8],
    received_at_us: i64,
    default_partition: &'a str,
) -> DecodeResult<Vec<MetricRow<'a>>> {
    let (mut agent_id, mut gateway_id, mut partition) = ("", "", default_partition);
    let (mut device_id, mut target_device_ip) = (None, None);
    let mut emitted_at_ns = 0u64;
    let mut metrics: Vec<&'a [u8]> = Vec::new();
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (2, WIRE_LEN_DELIM) => {
                let mut res = WireReader::new(r.read_len_delimited().map_err(wire_err)?);
                while let Some((rf, rw)) = res.next_tag().map_err(wire_err)? {
                    match (rf, rw) {
                        (1, WIRE_LEN_DELIM) => agent_id = res.read_str().map_err(wire_err)?,
                        (2, WIRE_LEN_DELIM) => gateway_id = res.read_str().map_err(wire_err)?,
                        (3, WIRE_LEN_DELIM) => {
                            if let Some(p) = opt(res.read_str().map_err(wire_err)?) {
                                partition = p;
                            }
                        }
                        (8, WIRE_LEN_DELIM) => {
                            target_device_ip = opt(res.read_str().map_err(wire_err)?)
                        }
                        (9, WIRE_LEN_DELIM) => device_id = opt(res.read_str().map_err(wire_err)?),
                        _ => res.skip(rw).map_err(wire_err)?,
                    }
                }
            }
            (6, WIRE_VARINT) => emitted_at_ns = r.read_varint().map_err(wire_err)?,
            (20, WIRE_LEN_DELIM) => metrics.push(r.read_len_delimited().map_err(wire_err)?),
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }

    let mut rows = Vec::new();
    for metric_bytes in metrics {
        let mut mc = WireReader::new(metric_bytes);
        let (mut metric_name, mut metric_type, mut temporality) = ("", "", 0u64);
        let (mut unit, mut scale, mut counter_width) = (None, None, None);
        let mut tags = serde_json::Map::new();
        let mut points: Vec<&'a [u8]> = Vec::new();
        while let Some((mf, mw)) = mc.next_tag().map_err(wire_err)? {
            match (mf, mw) {
                (1, WIRE_LEN_DELIM) => metric_name = mc.read_str().map_err(wire_err)?,
                (2, WIRE_LEN_DELIM) => metric_type = mc.read_str().map_err(wire_err)?,
                (4, WIRE_VARINT) => temporality = mc.read_varint().map_err(wire_err)?,
                (6, WIRE_LEN_DELIM) => unit = opt(mc.read_str().map_err(wire_err)?),
                (7, WIRE_FIXED64) => scale = Some(mc.read_f64().map_err(wire_err)?),
                (8, WIRE_VARINT) => {
                    counter_width = Some(
                        i32::try_from(read_u32(&mut mc)?).map_err(|_| "counter_width overflow")?,
                    )
                }
                (20, WIRE_LEN_DELIM) => points.push(mc.read_len_delimited().map_err(wire_err)?),
                (30, WIRE_LEN_DELIM) => {
                    let (k, v) = read_string_map_entry(mc.read_len_delimited().map_err(wire_err)?)
                        .map_err(wire_err)?;
                    tags.insert(k.to_owned(), serde_json::Value::String(v.to_owned()));
                }
                _ => mc.skip(mw).map_err(wire_err)?,
            }
        }
        let tags_json = Rc::new(
            serde_json::to_string(&serde_json::Value::Object(tags))
                .map_err(|_| "tags encode failed")?,
        );
        for pb in points {
            let mut pc = WireReader::new(pb);
            let (mut value, mut observed_ns, mut if_index, mut hint) =
                (0.0f64, emitted_at_ns, None, None);
            while let Some((pf, pw)) = pc.next_tag().map_err(wire_err)? {
                match (pf, pw) {
                    (1, WIRE_FIXED64) => value = pc.read_f64().map_err(wire_err)?,
                    (4, WIRE_VARINT) => observed_ns = pc.read_varint().map_err(wire_err)?,
                    (7, WIRE_VARINT) => {
                        if_index = Some(pc.read_varint().map_err(wire_err)? as i64 as i32)
                    }
                    (9, WIRE_LEN_DELIM) => hint = opt(pc.read_str().map_err(wire_err)?),
                    _ => pc.skip(pw).map_err(wire_err)?,
                }
            }
            rows.push(MetricRow {
                ts_us: if observed_ns > 0 {
                    (observed_ns / 1_000) as i64
                } else {
                    received_at_us
                },
                gateway_id,
                series_key: hint.unwrap_or(metric_name),
                agent_id,
                metric_name,
                metric_type,
                device_id,
                value,
                unit,
                if_index,
                partition,
                scale,
                is_delta: temporality == 1,
                counter_width,
                target_device_ip,
                tags_json: Rc::clone(&tags_json),
            });
        }
    }
    Ok(rows)
}

pub(super) fn store_metric_rows(
    rows: &[MetricRow<'_>],
    msg_idx: u32,
    sinks: &mut [TableRowSink],
) -> Result<(), RowError> {
    let Some(sink) = sink_for(sinks, TableId::TimeseriesMetrics) else {
        return Ok(());
    };
    for m in rows {
        sink.begin_row(msg_idx);
        sink.push_timestamp_micros(m.ts_us);
        sink.push_str(m.gateway_id);
        sink.push_str(m.series_key);
        sink.push_str(m.agent_id);
        sink.push_str(m.metric_name);
        sink.push_str(m.metric_type);
        sink.push_opt_str(m.device_id);
        sink.push_f64(m.value);
        sink.push_opt_str(m.unit);
        sink.push_opt_i32(m.if_index);
        sink.push_str(m.partition);
        sink.push_opt_f64(m.scale);
        sink.push_bool(m.is_delta);
        sink.push_opt_i32(m.counter_width);
        sink.push_opt_str(m.target_device_ip);
        sink.push_json_raw(&m.tags_json);
        sink.end_row()?;
    }
    Ok(())
}

/// One `TelemetryRecord` of a batch.
pub(super) struct TelemetryRecord<'a> {
    pub(super) event_id: &'a str,
    pub(super) kind: u64,
    pub(super) payload: &'a [u8],
}

fn decode_telemetry_record(bytes: &[u8]) -> DecodeResult<TelemetryRecord<'_>> {
    let mut rec = TelemetryRecord {
        event_id: "",
        kind: 0,
        payload: &[],
    };
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_LEN_DELIM) => rec.event_id = r.read_str().map_err(wire_err)?,
            (4, WIRE_VARINT) => rec.kind = r.read_varint().map_err(wire_err)?,
            (5, WIRE_LEN_DELIM) => rec.payload = r.read_len_delimited().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    Ok(rec)
}

/// Decoded `serviceradar.telemetry.batch`, ready to store.
pub(super) struct TelemetryBatch<'a> {
    pub(super) metric_rows: Vec<MetricRow<'a>>,
    pub(super) relays: Vec<TelemetryRecord<'a>>,
    pub(super) needs_core_state: bool,
}

/// Decodes a `TelemetryBatch`. OCSF event and OTel log records need the
/// producer enrichment Core's status ingestor applies, which this writer does
/// not implement, so a batch carrying them is refused rather than acked with
/// those records missing.
pub(super) fn decode_telemetry_batch<'a>(
    bytes: &'a [u8],
    received_at_us: i64,
    partition: &'a str,
) -> DecodeResult<TelemetryBatch<'a>> {
    let mut batch = TelemetryBatch {
        metric_rows: Vec::new(),
        relays: Vec::new(),
        needs_core_state: false,
    };
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        if (f, wt) != (2, WIRE_LEN_DELIM) {
            r.skip(wt).map_err(wire_err)?;
            continue;
        }
        let rec = decode_telemetry_record(r.read_len_delimited().map_err(wire_err)?)?;
        match rec.kind {
            KIND_SERVICERADAR_METRICS => batch.metric_rows.extend(decode_metric_batch(
                rec.payload,
                received_at_us,
                partition,
            )?),
            3..=6 => batch.relays.push(rec),
            8 | 9 => batch.needs_core_state = true,
            KIND_OCSF_EVENT | KIND_OTEL_LOG => {
                return Err("telemetry_batch_kind_requires_status_ingestor");
            }
            _ => return Err("telemetry_batch_unknown_payload_kind"),
        }
    }
    Ok(batch)
}

#[inline]
pub(super) fn otlp_relay_subject(kind: u64) -> Option<&'static str> {
    match kind {
        3 => Some("otel.traces.raw"),
        4 => Some("logs.otel"),
        5 => Some("otel.metrics.raw"),
        6 => Some("otel.metrics.derived"),
        _ => None,
    }
}

pub(super) fn push_telemetry_relays(
    relays: &[TelemetryRecord<'_>],
    agent_id: &str,
    partition: &str,
    outputs: &mut TransformOutputs,
) {
    for rec in relays {
        let Some(subject) = otlp_relay_subject(rec.kind) else {
            continue;
        };
        outputs.republishes.push(RepublishRequest {
            subject: subject.to_owned(),
            payload: Bytes::copy_from_slice(rec.payload),
            headers: vec![
                ("Nats-Msg-Id".to_owned(), rec.event_id.to_owned()),
                ("Sr-Agent-Id".to_owned(), agent_id.to_owned()),
                ("Sr-Partition".to_owned(), partition.to_owned()),
            ],
        });
    }
}

/// Decodes an `OtlpRelayFrame` into its relayable records.
pub(super) fn decode_otlp_relay_frame(bytes: &[u8]) -> DecodeResult<Vec<TelemetryRecord<'_>>> {
    let mut records = Vec::new();
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        if (f, wt) != (2, WIRE_LEN_DELIM) {
            r.skip(wt).map_err(wire_err)?;
            continue;
        }
        let mut bc = WireReader::new(r.read_len_delimited().map_err(wire_err)?);
        while let Some((bf, bw)) = bc.next_tag().map_err(wire_err)? {
            if (bf, bw) != (2, WIRE_LEN_DELIM) {
                bc.skip(bw).map_err(wire_err)?;
                continue;
            }
            let rec = decode_telemetry_record(bc.read_len_delimited().map_err(wire_err)?)?;
            if !rec.payload.is_empty() && otlp_relay_subject(rec.kind).is_some() {
                records.push(rec);
            }
        }
    }
    Ok(records)
}

pub(super) fn push_otlp_relays(
    records: &[TelemetryRecord<'_>],
    msg: &MessageView<'_>,
    agent_id: &str,
    partition: &str,
    outputs: &mut TransformOutputs,
) {
    for rec in records {
        let Some(subject) = otlp_relay_subject(rec.kind) else {
            continue;
        };
        outputs.republishes.push(RepublishRequest {
            subject: subject.to_owned(),
            payload: Bytes::copy_from_slice(rec.payload),
            headers: vec![
                ("Nats-Msg-Id".to_owned(), rec.event_id.to_owned()),
                ("Sr-Agent-Id".to_owned(), agent_id.to_owned()),
                ("Sr-Partition".to_owned(), partition.to_owned()),
                ("Sr-Ingest-Identity".to_owned(), format!("agent:{agent_id}")),
                (
                    "Sr-Ingress-Time-Unix-Nano".to_owned(),
                    msg.received_at_us.saturating_mul(1_000).to_string(),
                ),
            ],
        });
    }
}
