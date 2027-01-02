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

//! Single-pass zero-copy transform for `telemetry.edge-record.*` (`EdgeRecordV1`).
//!
//! - Decodes `EdgeRecordV1` directly from `&[u8]` with the shared `WireReader`,
//!   verifies `payload_sha256`, and refuses unknown compression codecs.
//! - Verifies publication mode (`PRIMARY` vs `AUDIT`) and `EdgeGrantsSnapshot`
//!   revocations.
//! - Refuses recovery messages with `DeferRetry` (no DLQ on recovery route!)
//!   and bulk/audit refusals with `EdgeDeadLetter` (never `+TERM`).
//! - Stores bulk contracts (`metrics.batch`, `telemetry.batch` telemetry parts,
//!   `otlp.relay`, `netprobe.flow_attribution`, `mtr.scheduled_trace`) directly
//!   in one pass with NO republish hop; republishes `addon.record` to
//!   `addons.records.<addon>.v1`.
//! - Emits `EdgeRecordLedgerInput` for Core's batched `EdgeLedgerOwner` (with
//!   empty `decoded_payload` for bulk-only contracts, and full decoded bytes
//!   for all 13 state-bearing contracts).

mod bulk_contracts;
mod envelope;
mod flow_attribution;
mod provenance;
mod scheduled_mtr;
mod semantic_digest;
mod semantic_digest_claims;

use bytes::Bytes;
use serviceradar_telemetry_proto::partition::block_for_key;
use sha2::{Digest, Sha256};

use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::events::sha256_hex;
use crate::transforms::{
    MessageView, RepublishRequest, TransformContext, TransformError, TransformOutcome,
    TransformOutputs,
};

use bulk_contracts::{
    TelemetryRecord, decode_otlp_relay_frame, decode_telemetry_batch, store_records,
};
use envelope::{
    LedgerRecord, decode_addon_record, decode_edge_record, emit_ledger, format_bytes_uuid_or_hex,
    is_subject_token, refuse,
};
use flow_attribution::{decode_flow_attribution_batch, store_flow_attribution};
use scheduled_mtr::{decode_scheduled_mtr_batch, store_scheduled_mtr};

pub(crate) fn dead_letter_identity(payload: &[u8]) -> Option<(String, u32, String, String)> {
    let record = decode_edge_record(payload).ok()?;
    Some((
        record.contract_id.to_owned(),
        record.contract_version,
        format_bytes_uuid_or_hex(record.event_id),
        std::str::from_utf8(record.origin_principal_id)
            .unwrap_or_default()
            .to_owned(),
    ))
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct QuarantineSummary {
    pub(crate) event_id: Option<String>,
    pub(crate) origin_principal_id: Option<String>,
    pub(crate) record_sha256: String,
    pub(crate) production_issuer_key_id: Option<String>,
    pub(crate) reason: Option<String>,
}

/// Extracts operator-visible provenance fields from a quarantined edge record
/// (protobuf `EdgeRecordV1` or JSON quarantine envelope) without failing.
pub(crate) fn quarantine_summary(payload: &[u8]) -> QuarantineSummary {
    let digest = sha256_hex(payload);
    let record_sha256 = std::str::from_utf8(&digest).unwrap_or_default().to_owned();
    let err_reason = match decode_edge_record(payload) {
        Ok(record) => {
            let event_id =
                (!record.event_id.is_empty()).then(|| format_bytes_uuid_or_hex(record.event_id));
            let origin_principal_id = (!record.origin_principal_id.is_empty())
                .then(|| String::from_utf8_lossy(record.origin_principal_id).into_owned());
            let production_issuer_key_id = (!record.production_issuer_key_id.is_empty())
                .then(|| hex::encode(record.production_issuer_key_id));
            return QuarantineSummary {
                event_id,
                origin_principal_id,
                record_sha256,
                production_issuer_key_id,
                reason: None,
            };
        }
        Err(err) => Some(err.to_owned()),
    };
    if payload
        .iter()
        .find(|b| !b.is_ascii_whitespace())
        .is_some_and(|&b| b == b'{')
        && let Ok(serde_json::Value::Object(map)) = serde_json::from_slice(payload)
    {
        let get_str = |key: &str| {
            map.get(key)
                .and_then(serde_json::Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
        };
        return QuarantineSummary {
            event_id: get_str("event_id"),
            origin_principal_id: get_str("origin_principal_id"),
            record_sha256: get_str("record_sha256").unwrap_or(record_sha256),
            production_issuer_key_id: get_str("production_issuer_key_id"),
            reason: get_str("reason").or(err_reason),
        };
    }
    QuarantineSummary {
        record_sha256,
        reason: err_reason,
        ..Default::default()
    }
}

pub(super) const RECOVERY_SUBJECT: &str = "telemetry.edge-record-recovery.v1";
pub(super) const AUDIT_SUBJECT_PREFIX: &str = "telemetry.edge-record-audit.";
const COMPRESSION_NONE: u64 = 1;
const COMPRESSION_ZSTD: u64 = 2;

/// All 15 state-bearing contracts whose decoded payload bytes travel to Core's
/// `EdgeLedgerOwner`.
const STATE_BEARING_CONTRACTS: &[&str] = &[
    "serviceradar.edge.recovery_control",
    "serviceradar.sweep.observation",
    "serviceradar.sweep.unleased_results",
    "serviceradar.plugin_results.batch",
    "serviceradar.mapper.devices.batch",
    "serviceradar.mapper.interfaces.batch",
    "serviceradar.mapper.topology.batch",
    "serviceradar.mapper.l2_inventory.snapshot",
    "serviceradar.mapper.routing.snapshot",
    "serviceradar.netprobe.discovery.batch",
    "serviceradar.sync.page.batch",
    "serviceradar.workload_identity.snapshot",
    "serviceradar.k8s.public_endpoints.snapshot",
    "serviceradar.endpoint_inventory.scan",
    "serviceradar.bumblebee.scan",
];

/// Transforms `telemetry.edge-record.*` (`EdgeRecordV1`) messages in a single pass.
pub fn transform(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let is_audit_route = msg.subject.starts_with(AUDIT_SUBJECT_PREFIX);

    let rec = match decode_edge_record(msg.payload) {
        Ok(rec) => rec,
        Err(detail) => return Ok(refuse(msg, "invalid_edge_record", detail)),
    };

    if rec.encoded_size != 0 && rec.encoded_size as usize != rec.payload.len() {
        return Ok(refuse(
            msg,
            "encoded_size_mismatch",
            format!(
                "declared={}, actual={}",
                rec.encoded_size,
                rec.payload.len()
            ),
        ));
    }
    if rec.payload_sha256.len() != 32
        || Sha256::digest(rec.payload).as_slice() != rec.payload_sha256
    {
        return Ok(refuse(
            msg,
            "payload_digest",
            "payload_sha256 does not match the SHA-256 of payload",
        ));
    }
    if rec.compression != COMPRESSION_NONE && rec.compression != COMPRESSION_ZSTD {
        return Ok(refuse(
            msg,
            "compression",
            format!("unsupported compression codec {}", rec.compression),
        ));
    }

    let agent_id = std::str::from_utf8(rec.origin_principal_id).unwrap_or("");
    let scope_str = format_bytes_uuid_or_hex(rec.network_scope_id);
    let event_id_str = format_bytes_uuid_or_hex(rec.event_id);

    let slot = match msg.edge_transport_provenance.filter(|h| !h.is_empty()) {
        Some(header) => match provenance::decode_edge_slot(header, agent_id) {
            Ok(slot) => slot,
            Err(detail) => return Ok(refuse(msg, "transport_provenance", detail)),
        },
        None => {
            return Ok(refuse(
                msg,
                "missing_transport_provenance",
                "Sr-Edge-Transport-Provenance header is required",
            ));
        }
    };
    if slot.network_scope_id.as_slice() != rec.network_scope_id {
        return Ok(refuse(
            msg,
            "slot_scope_mismatch",
            "provenance network scope does not match the record",
        ));
    }
    let spool_str = format_bytes_uuid_or_hex(&slot.spool_id);

    let has_grant = msg.late_admission_grant.is_some_and(|g| !g.is_empty());
    if (slot.delivery_mode == 5) != has_grant {
        return Ok(refuse(
            msg,
            "late_admission_denied",
            "delivery mode and grant disagree",
        ));
    }
    if is_audit_route && !has_grant && rec.authority_epoch.is_none() {
        return Ok(refuse(
            msg,
            "audit_delivery_mode",
            "audit route requires late-fenced or late-admission delivery",
        ));
    }
    let grants = ctx.snapshots.edge_grants.load();
    let Some(grants) = grants else {
        return Ok(TransformOutcome::DeferRetry);
    };
    let Some(partition) = grants.value.partition(&scope_str) else {
        return Ok(TransformOutcome::DeferRetry);
    };
    let identity = format!("agent:{agent_id}");
    let msg = &MessageView {
        ingest_identity: &identity,
        ingest_agent_id: agent_id,
        ingest_partition: partition,
        ..*msg
    };
    let now_ns = msg.received_at_us.saturating_mul(1_000);
    if !is_audit_route
        && grants
            .value
            .is_interval_revoked(agent_id, partition, Some(&scope_str), now_ns)
    {
        return Ok(refuse(
            msg,
            "certificate_revoked_interval",
            "authority interval has been revoked",
        ));
    }

    let decompressed;
    let body_bytes: &[u8] = if rec.compression == COMPRESSION_ZSTD {
        match arena.decompress_zstd(rec.payload) {
            Ok(decoded) => {
                if rec.uncompressed_size != 0 && rec.uncompressed_size as usize != decoded.len() {
                    return Ok(refuse(
                        msg,
                        "uncompressed_size_mismatch",
                        format!(
                            "declared={}, actual={}",
                            rec.uncompressed_size,
                            decoded.len()
                        ),
                    ));
                }
                decompressed = decoded.to_vec();
                &decompressed
            }
            Err(err) => {
                return Ok(refuse(msg, "zstd_decompress_failed", err.to_string()));
            }
        }
    } else {
        rec.payload
    };

    let computed_sem = match semantic_digest::compute_semantic_envelope_sha256(msg.payload) {
        Ok(d) => d,
        Err(detail) => return Ok(refuse(msg, "semantic_digest", detail)),
    };
    if !rec.semantic_envelope_sha256.is_empty()
        && rec.semantic_envelope_sha256 != computed_sem.as_slice()
    {
        return Ok(refuse(
            msg,
            "semantic_digest",
            "semantic_envelope_sha256 does not match the canonical envelope digest",
        ));
    }
    let sem_hex = semantic_digest::digest_hex(&computed_sem);
    let sem_str = std::str::from_utf8(&sem_hex).unwrap_or("");
    let digest_hex = sha256_hex(msg.payload);
    let digest_str = std::str::from_utf8(&digest_hex).unwrap_or("");
    let contract_full = format!("{}/v{}", rec.contract_id, rec.contract_version);
    let ledger = LedgerRecord {
        block: u32::from(block_for_key(&event_id_str)),
        scope: &scope_str,
        agent_id,
        spool_id: &spool_str,
        sequence: slot.sequence,
        event_id: &event_id_str,
        digest: digest_str,
        semantic_envelope_sha256: sem_str,
        contract: &contract_full,
    };

    if has_grant {
        emit_ledger(msg, &ledger, "late_admission", outputs);
        return Ok(TransformOutcome::Stored);
    }
    if is_audit_route {
        emit_ledger(msg, &ledger, "audit", outputs);
        return Ok(TransformOutcome::Stored);
    }

    let projected = MessageView {
        nats_msg_id: Some(&event_id_str),
        ..*msg
    };
    let mut outcome = TransformOutcome::Stored;
    match rec.contract_id {
        "serviceradar.metrics.batch" => {
            let record = TelemetryRecord {
                event_id: "",
                kind: 7,
                payload: body_bytes,
                payload_codec: None,
            };
            outcome = match store_records(&[record], None, &projected, ctx, arena, sinks, outputs) {
                Ok(result) => result,
                Err(reason) => return Ok(refuse(msg, "invalid_metric_batch", reason)),
            };
            emit_ledger(msg, &ledger, "", outputs);
        }
        "serviceradar.telemetry.batch" => {
            let batch = match decode_telemetry_batch(body_bytes) {
                Ok(batch) => batch,
                Err(detail) => return Ok(refuse(msg, "invalid_telemetry_batch", detail)),
            };
            outcome = match store_records(
                &batch.records,
                Some(batch.producer),
                &projected,
                ctx,
                arena,
                sinks,
                outputs,
            ) {
                Ok(result) => result,
                Err(reason) => return Ok(refuse(msg, "invalid_telemetry_batch", reason)),
            };
            if batch.needs_core_state {
                emit_ledger(msg, &ledger, "serviceradar.telemetry.batch", outputs);
            } else {
                emit_ledger(msg, &ledger, "", outputs);
            }
        }
        "serviceradar.otlp.relay" => {
            let records = match decode_otlp_relay_frame(body_bytes) {
                Ok(records) => records,
                Err(detail) => return Ok(refuse(msg, "invalid_otlp_relay_frame", detail)),
            };
            outcome = match store_records(&records, None, &projected, ctx, arena, sinks, outputs) {
                Ok(result) => result,
                Err(reason) => return Ok(refuse(msg, "invalid_otlp_relay_frame", reason)),
            };
            emit_ledger(msg, &ledger, "", outputs);
        }
        "serviceradar.netprobe.flow_attribution" => {
            let rows = match decode_flow_attribution_batch(body_bytes, agent_id, msg.received_at_us)
            {
                Ok(rows) => rows,
                Err(detail) => return Ok(refuse(msg, "invalid_flow_attribution", detail)),
            };
            if !ctx.starrocks_enabled {
                outputs.unstored_records += rows.len() as u64;
            } else if let Err(err) =
                store_flow_attribution(&rows, agent_id, partition, ctx.msg_idx, sinks)
            {
                return Ok(refuse(msg, "row_rejected", err.to_string()));
            }
            emit_ledger(msg, &ledger, "", outputs);
        }
        "serviceradar.mtr.scheduled_trace" => {
            let results = match decode_scheduled_mtr_batch(body_bytes) {
                Ok(results) => results,
                Err(detail) => return Ok(refuse(msg, "invalid_scheduled_mtr", detail)),
            };
            if let Err(err) =
                store_scheduled_mtr(&results, msg, ctx, agent_id, partition, sinks, outputs)?
            {
                return Ok(refuse(msg, "row_rejected", err.to_string()));
            }
            emit_ledger(msg, &ledger, "", outputs);
        }
        "serviceradar.addon.record" => {
            let addon = match decode_addon_record(body_bytes) {
                Ok(addon) => addon,
                Err(detail) => return Ok(refuse(msg, "invalid_addon_record", detail)),
            };
            if !is_subject_token(addon.addon_id) {
                return Ok(refuse(
                    msg,
                    "invalid_addon_record",
                    "addon_id must be a non-empty NATS subject token",
                ));
            }
            let nats_msg_id = format!(
                "{}:{agent_id}:{}:{}",
                addon.addon_id, addon.instance, addon.seq
            );
            outputs.republishes.push(RepublishRequest {
                horizon_expires_us: None,
                subject: format!("addons.records.{}.v1", addon.addon_id),
                payload: Bytes::copy_from_slice(addon.payload),
                headers: vec![
                    ("Nats-Msg-Id".to_owned(), nats_msg_id),
                    ("Sr-Agent-Id".to_owned(), agent_id.to_owned()),
                    ("Sr-Ingest-Identity".to_owned(), identity.clone()),
                    ("Sr-Partition".to_owned(), partition.to_owned()),
                    ("Sr-Addon-Id".to_owned(), addon.addon_id.to_owned()),
                    (
                        "Sr-Addon-Version".to_owned(),
                        addon.addon_version.to_owned(),
                    ),
                    ("Sr-Addon-Instance".to_owned(), addon.instance.to_owned()),
                    ("Sr-Addon-Seq".to_owned(), addon.seq.to_string()),
                ],
            });
            emit_ledger(msg, &ledger, "", outputs);
        }
        other if STATE_BEARING_CONTRACTS.contains(&other) => {
            emit_ledger(msg, &ledger, other, outputs);
        }
        unknown => {
            return Ok(refuse(
                msg,
                "unsupported_payload_family",
                format!("unknown edge output contract: {unknown}"),
            ));
        }
    }
    Ok(outcome)
}

#[cfg(test)]
mod tests;
