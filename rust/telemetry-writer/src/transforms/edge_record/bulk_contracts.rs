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

use super::envelope::{DecodeResult, wire_err};
use crate::arena::TableRowSink;
use crate::transforms::logs::wire::{WIRE_LEN_DELIM, WIRE_VARINT, WireReader};
use crate::transforms::{MessageView, TransformOutputs};

/// One `TelemetryRecord` of a batch.
pub(super) struct TelemetryRecord<'a> {
    pub(super) event_id: &'a str,
    pub(super) kind: u64,
    pub(super) payload: &'a [u8],
    pub(super) payload_codec: Option<&'a str>,
}

fn decode_telemetry_record(bytes: &[u8]) -> DecodeResult<TelemetryRecord<'_>> {
    let mut rec = TelemetryRecord {
        event_id: "",
        kind: 0,
        payload: &[],
        payload_codec: None,
    };
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_LEN_DELIM) => rec.event_id = r.read_str().map_err(wire_err)?,
            (4, WIRE_VARINT) => rec.kind = r.read_varint().map_err(wire_err)?,
            (5, WIRE_LEN_DELIM) => rec.payload = r.read_len_delimited().map_err(wire_err)?,
            (6, WIRE_LEN_DELIM) => {
                let entry = r.read_len_delimited().map_err(wire_err)?;
                let (key, value) = crate::transforms::logs::wire::read_string_map_entry(entry)
                    .map_err(wire_err)?;
                if key == "serviceradar.payload_codec" {
                    let trimmed = value.trim();
                    rec.payload_codec = (!trimmed.is_empty()).then_some(trimmed);
                }
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    Ok(rec)
}

/// Decoded `serviceradar.telemetry.batch`, ready to store.
pub(super) struct TelemetryBatch<'a> {
    pub(super) producer: (&'a str, &'a str),
    pub(super) records: Vec<TelemetryRecord<'a>>,
    pub(super) needs_core_state: bool,
}

pub(super) fn decode_telemetry_batch(bytes: &[u8]) -> DecodeResult<TelemetryBatch<'_>> {
    let mut batch = TelemetryBatch {
        producer: ("", ""),
        records: Vec::new(),
        needs_core_state: false,
    };
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        if (f, wt) == (1, WIRE_LEN_DELIM) {
            let mut source = WireReader::new(r.read_len_delimited().map_err(wire_err)?);
            while let Some((tag, typ)) = source.next_tag().map_err(wire_err)? {
                if (tag, typ) == (3, WIRE_LEN_DELIM) {
                    let entry = source.read_len_delimited().map_err(wire_err)?;
                    let (key, value) = crate::transforms::logs::wire::read_string_map_entry(entry)
                        .map_err(wire_err)?;
                    match key {
                        "serviceradar.producer_type" => batch.producer.0 = value.trim(),
                        "serviceradar.producer_id" => batch.producer.1 = value.trim(),
                        _ => {}
                    }
                } else {
                    source.skip(typ).map_err(wire_err)?;
                }
            }
            continue;
        }
        if (f, wt) != (2, WIRE_LEN_DELIM) {
            r.skip(wt).map_err(wire_err)?;
            continue;
        }
        let rec = decode_telemetry_record(r.read_len_delimited().map_err(wire_err)?)?;
        match rec.kind {
            1..=7 => batch.records.push(rec),
            8 | 9 => {
                batch.needs_core_state = true;
                batch.records.push(rec);
            }
            _ => return Err("telemetry_batch_unknown_payload_kind"),
        }
    }
    Ok(batch)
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
            if rec.payload.is_empty() || !matches!(rec.kind, 3..=6) {
                return Err("invalid_otlp_relay_record");
            }
            records.push(rec);
        }
    }
    Ok(records)
}

pub(super) fn store_records(
    records: &[TelemetryRecord<'_>],
    producer: Option<(&str, &str)>,
    msg: &MessageView<'_>,
    ctx: &crate::transforms::TransformContext<'_>,
    arena: &mut crate::arena::ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<crate::transforms::TransformOutcome, &'static str> {
    use crate::tables::DatasetId;
    use crate::transforms::{TransformOutcome, dispatch_dataset};
    let mut stored = false;
    let mut projected_json = String::new();
    let before = outputs.unstored_records;
    for (index, record) in records.iter().enumerate() {
        let (dataset, subject, payload) = match record.kind {
            1 => {
                let subject = match record.payload_codec {
                    Some("otlp.kvlist.v1") => "events.ocsf.collector.v1",
                    None if !crate::transforms::events::lazy_json::is_json_object(
                        record.payload,
                    ) && record.payload.first() == Some(&0x0a) =>
                    {
                        "events.ocsf.collector.v1"
                    }
                    None => "events.edge",
                    Some(_) => return Err("unsupported_payload_codec"),
                };
                (DatasetId::Events, subject, record.payload)
            }
            2 => match record.payload_codec {
                Some("otlp.kvlist.v1") => {
                    let Some(json) = crate::transforms::events::collector::project(
                        record.payload,
                        &mut projected_json,
                    ) else {
                        return Err("invalid_nested_telemetry");
                    };
                    (DatasetId::Logs, "logs.edge", json.as_bytes())
                }
                None if crate::transforms::logs::wire::looks_like_json(record.payload) => {
                    (DatasetId::Logs, "logs.edge", record.payload)
                }
                None => (DatasetId::Logs, "logs.otel", record.payload),
                Some(_) => return Err("unsupported_payload_codec"),
            },
            3 => (DatasetId::OtelTraces, "otel.traces.raw", record.payload),
            4 => (DatasetId::Logs, "logs.otel", record.payload),
            5 => (DatasetId::OtelMetrics, "otel.metrics.raw", record.payload),
            6 => (
                DatasetId::OtelMetrics,
                "otel.metrics.derived",
                record.payload,
            ),
            7 => (DatasetId::Metrics, "metrics.edge", record.payload),
            8 | 9 => continue,
            _ => return Err("unknown_payload_kind"),
        };
        let mut id = [0; 36];
        let identity = if !record.event_id.is_empty() {
            record.event_id
        } else if dataset == DatasetId::Metrics && producer.is_none() {
            msg.nats_msg_id.unwrap_or_default()
        } else {
            use crate::transforms::ids::{format_uuid_bytes_lower, timestamp_ms_from_micros};
            use crate::transforms::logs::wire::{StackStr, format_msg_identity};
            use sha2::{Digest, Sha256};

            let mut fallback = StackStr::<256>::new();
            let event = msg
                .nats_msg_id_nonempty()
                .or_else(|| format_msg_identity(msg, &mut fallback))
                .ok_or("missing_batch_identity")?;
            let mut ordinal = [0; 20];
            let mut hash = Sha256::new_with_prefix(b"serviceradar.telemetry.batch:");
            hash.update(event.as_bytes());
            hash.update(b":");
            hash.update(crate::arena::decimal_bytes(index as u64, &mut ordinal));
            let uuid = serviceradar_telemetry_proto::partition::finish_deterministic_uuidv7(
                timestamp_ms_from_micros(msg.received_at_us),
                hash,
            );
            format_uuid_bytes_lower(uuid.as_bytes(), &mut id);
            std::str::from_utf8(&id).unwrap()
        };
        let nested = MessageView {
            subject,
            otlp_signal: None,
            payload,
            nats_msg_id: Some(identity),
            ..*msg
        };
        let previous = outputs.unstored_records;
        let result = if dataset == DatasetId::Metrics {
            if let Some((kind, id)) = producer
                && (!matches!(kind, "plugin" | "addon") || id.is_empty())
            {
                return Err("invalid_telemetry_producer");
            }
            crate::transforms::metrics::transform_projected(
                &nested,
                ctx,
                arena,
                sinks,
                outputs,
                Some(producer.unwrap_or(("agent", ""))),
            )
        } else {
            dispatch_dataset(dataset, &nested, ctx, arena, sinks, outputs)
        };
        match result {
            Ok(TransformOutcome::Stored) => stored = true,
            Ok(TransformOutcome::AckUnstored) => {
                if outputs.unstored_records == previous {
                    outputs.unstored_records += 1;
                }
            }
            _ => return Err("invalid_nested_telemetry"),
        }
    }
    Ok(if stored || outputs.unstored_records == before {
        TransformOutcome::Stored
    } else {
        TransformOutcome::AckUnstored
    })
}
