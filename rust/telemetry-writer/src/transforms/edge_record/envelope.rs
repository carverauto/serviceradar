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

//! EdgeRecordV1 envelope decoding, ledger emission, and addon record decoding.

use serviceradar_telemetry_proto::{EdgeRecordLedgerInput, HeaderEntry, StateFamily, state_input};

use crate::transforms::events::make_state_input;
use crate::transforms::ids::format_uuid_bytes_lower;
use crate::transforms::logs::wire::{WIRE_LEN_DELIM, WIRE_VARINT, WireError, WireReader};
use crate::transforms::{MessageView, TransformOutcome, TransformOutputs};

use super::RECOVERY_SUBJECT;

pub(super) type DecodeResult<T> = Result<T, &'static str>;

#[inline]
pub(super) fn wire_err(e: WireError) -> &'static str {
    e.msg()
}

#[inline]
pub(super) fn read_u32(r: &mut WireReader<'_>) -> DecodeResult<u32> {
    let v = r.read_varint().map_err(wire_err)?;
    u32::try_from(v).map_err(|_| "uint32 varint out of range")
}

#[inline]
pub(super) fn read_i64(r: &mut WireReader<'_>) -> DecodeResult<i64> {
    Ok(r.read_varint().map_err(wire_err)? as i64)
}

#[derive(Default)]
pub(super) struct EdgeRecordView<'a> {
    pub(super) event_id: &'a [u8],
    pub(super) compression: u64,
    pub(super) encoded_size: u32,
    pub(super) uncompressed_size: u32,
    pub(super) payload_sha256: &'a [u8],
    pub(super) contract_id: &'a str,
    pub(super) contract_version: u32,
    pub(super) origin_principal_id: &'a [u8],
    pub(super) authority_epoch: Option<u64>,
    pub(super) network_scope_id: &'a [u8],
    pub(super) production_issuer_key_id: &'a [u8],
    pub(super) semantic_envelope_sha256: &'a [u8],
    pub(super) payload: &'a [u8],
}

pub(super) fn decode_edge_record(bytes: &[u8]) -> DecodeResult<EdgeRecordView<'_>> {
    let mut rec = EdgeRecordView::default();
    let mut r = WireReader::new(bytes);
    let mut saw_field = false;
    while let Some((field, wt)) = r.next_tag().map_err(wire_err)? {
        saw_field = true;
        match (field, wt) {
            (1, WIRE_LEN_DELIM) => rec.event_id = r.read_len_delimited().map_err(wire_err)?,
            (3, WIRE_VARINT) => rec.compression = r.read_varint().map_err(wire_err)?,
            (4, WIRE_VARINT) => rec.encoded_size = read_u32(&mut r)?,
            (5, WIRE_VARINT) => rec.uncompressed_size = read_u32(&mut r)?,
            (6, WIRE_LEN_DELIM) => rec.payload_sha256 = r.read_len_delimited().map_err(wire_err)?,
            (7, WIRE_LEN_DELIM) => {
                let mut sub = WireReader::new(r.read_len_delimited().map_err(wire_err)?);
                while let Some((sf, sw)) = sub.next_tag().map_err(wire_err)? {
                    match (sf, sw) {
                        (1, WIRE_LEN_DELIM) => {
                            rec.contract_id = sub.read_str().map_err(wire_err)?
                        }
                        (2, WIRE_VARINT) => rec.contract_version = read_u32(&mut sub)?,
                        _ => sub.skip(sw).map_err(wire_err)?,
                    }
                }
            }
            (8, WIRE_LEN_DELIM) => {
                let mut sub = WireReader::new(r.read_len_delimited().map_err(wire_err)?);
                while let Some((sf, sw)) = sub.next_tag().map_err(wire_err)? {
                    match (sf, sw) {
                        (2, WIRE_LEN_DELIM) => {
                            rec.origin_principal_id = sub.read_len_delimited().map_err(wire_err)?
                        }
                        (7, WIRE_VARINT) => {
                            rec.authority_epoch = Some(sub.read_varint().map_err(wire_err)?)
                        }
                        _ => sub.skip(sw).map_err(wire_err)?,
                    }
                }
            }
            (11, WIRE_LEN_DELIM) => {
                rec.network_scope_id = r.read_len_delimited().map_err(wire_err)?
            }
            (12, WIRE_LEN_DELIM) => {
                let mut sub = WireReader::new(r.read_len_delimited().map_err(wire_err)?);
                while let Some((sf, sw)) = sub.next_tag().map_err(wire_err)? {
                    match (sf, sw) {
                        (3, WIRE_LEN_DELIM) => {
                            rec.production_issuer_key_id =
                                sub.read_len_delimited().map_err(wire_err)?
                        }
                        _ => sub.skip(sw).map_err(wire_err)?,
                    }
                }
            }
            (17, WIRE_LEN_DELIM) => {
                rec.semantic_envelope_sha256 = r.read_len_delimited().map_err(wire_err)?
            }
            (18, WIRE_LEN_DELIM) => rec.payload = r.read_len_delimited().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    if !saw_field {
        return Err("empty EdgeRecordV1");
    }
    if rec.contract_id.is_empty() || rec.contract_version == 0 {
        return Err("output_contract requires contract_id and contract_version >= 1");
    }
    Ok(rec)
}

#[inline]
pub(super) fn refuse(
    msg: &MessageView<'_>,
    reason: &'static str,
    detail: impl Into<String>,
) -> TransformOutcome {
    if msg.subject == RECOVERY_SUBJECT {
        TransformOutcome::DeferRetry
    } else {
        TransformOutcome::EdgeDeadLetter {
            reason: reason.to_owned(),
            detail: detail.into(),
        }
    }
}

pub(super) fn format_bytes_uuid_or_hex(bytes: &[u8]) -> String {
    if let Ok(arr) = <[u8; 16]>::try_from(bytes) {
        let mut buf = [0u8; 36];
        format_uuid_bytes_lower(&arr, &mut buf);
        std::str::from_utf8(&buf).unwrap_or("").to_owned()
    } else {
        hex::encode(bytes)
    }
}

/// Identity of the record whose ledger row is being emitted.
pub(super) struct LedgerRecord<'a> {
    pub(super) block: u32,
    pub(super) scope: &'a str,
    pub(super) agent_id: &'a str,
    pub(super) spool_id: &'a str,
    pub(super) sequence: u64,
    pub(super) event_id: &'a str,
    pub(super) digest: &'a str,
    pub(super) semantic_envelope_sha256: &'a str,
    pub(super) contract: &'a str,
}

pub(super) fn emit_ledger(
    msg: &MessageView<'_>,
    rec: &LedgerRecord<'_>,
    decoded_contract_type: &str,
    outputs: &mut TransformOutputs,
) {
    let mut headers = Vec::new();
    if let Some(grant) = msg.late_admission_grant {
        headers.push(HeaderEntry {
            key: "Sr-Edge-Late-Admission-Grant".to_owned(),
            value: grant.to_owned(),
        });
    }
    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::EdgeRecordLedger,
        format!("edge:{}:{}", msg.stream, msg.stream_seq),
        rec.block,
        state_input::Payload::EdgeRecordLedgerInput(EdgeRecordLedgerInput {
            scope: rec.scope.to_owned(),
            agent_id: rec.agent_id.to_owned(),
            spool_id: rec.spool_id.to_owned(),
            sequence: rec.sequence,
            event_id: rec.event_id.to_owned(),
            digest: rec.digest.to_owned(),
            semantic_envelope_sha256: rec.semantic_envelope_sha256.to_owned(),
            contract: rec.contract.to_owned(),
            decoded_payload: Some(msg.payload.to_vec()),
            decoded_contract_type: decoded_contract_type.to_owned(),
            headers,
        }),
    ));
}

/// Decoded `AddonRecordV1`.
pub(super) struct AddonRecord<'a> {
    pub(super) addon_id: &'a str,
    pub(super) addon_version: &'a str,
    pub(super) instance: &'a str,
    pub(super) seq: u64,
    pub(super) payload: &'a [u8],
}

pub(super) fn decode_addon_record(bytes: &[u8]) -> DecodeResult<AddonRecord<'_>> {
    let mut rec = AddonRecord {
        addon_id: "",
        addon_version: "",
        instance: "",
        seq: 0,
        payload: &[],
    };
    let mut r = WireReader::new(bytes);
    while let Some((field, wt)) = r.next_tag().map_err(wire_err)? {
        match (field, wt) {
            (1, WIRE_LEN_DELIM) => rec.addon_id = r.read_str().map_err(wire_err)?,
            (2, WIRE_LEN_DELIM) => rec.addon_version = r.read_str().map_err(wire_err)?,
            (3, WIRE_LEN_DELIM) => rec.instance = r.read_str().map_err(wire_err)?,
            (4, WIRE_VARINT) => rec.seq = r.read_varint().map_err(wire_err)?,
            (5, WIRE_LEN_DELIM) => rec.payload = r.read_len_delimited().map_err(wire_err)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    Ok(rec)
}

/// Returns `true` when `token` is usable as a single NATS subject token.
pub(super) fn is_subject_token(token: &str) -> bool {
    !token.is_empty()
        && token
            .bytes()
            .all(|b| b.is_ascii_graphic() && !matches!(b, b'.' | b'*' | b'>'))
}
