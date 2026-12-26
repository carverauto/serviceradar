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

//! OTLP `ExportLogsServiceRequest` and Zstd-compressed SNMP trap transforms.

use crate::arena::{ArenaError, ScratchArena, TableRowSink};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::helpers::source_kind;
use super::otlp_record::{LogEnv, LogSinks, ScopeCtx, process_otlp_log_record};
use super::{NORMALIZED_LOG_SCHEMA, wire};

pub(super) fn transform_snmp_traps(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if msg.log_schema != Some(NORMALIZED_LOG_SCHEMA) {
        return Ok(TransformOutcome::DeadLetter {
            reason: "unsupported_log_schema".to_owned(),
            detail: format!("expected {NORMALIZED_LOG_SCHEMA}, got {:?}", msg.log_schema),
        });
    }
    let Some(partition) = snmp_trap_partition(msg.subject) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_snmp_trap_partition".to_owned(),
            detail: format!("subject {} missing 4th dot-token partition", msg.subject),
        });
    };
    if let Err(err) = arena.decompress_zstd(msg.payload) {
        return match err {
            ArenaError::DecompressLimitExceeded { limit } => Ok(TransformOutcome::DeadLetter {
                reason: "snmp_trap_decompress_limit".to_owned(),
                detail: format!("exceeds {limit} bytes"),
            }),
            ArenaError::Zstd(detail) => Ok(TransformOutcome::DeadLetter {
                reason: "invalid_snmp_trap_zstd".to_owned(),
                detail,
            }),
            other => Err(TransformError::Arena(other)),
        };
    }
    let ScratchArena {
        decompress_buf,
        scratch_str,
        ..
    } = arena;
    transform_otlp_logs(
        decompress_buf.as_slice(),
        msg,
        ctx,
        scratch_str,
        sinks,
        outputs,
        true,
        Some(partition),
    )
}

#[inline]
fn snmp_trap_partition(subject: &str) -> Option<&str> {
    let part = subject.split('.').nth(3)?;
    if part.is_empty() { None } else { Some(part) }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn transform_otlp_logs(
    data: &[u8],
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    scratch_str: &mut String,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
    normalized: bool,
    snmp_partition: Option<&str>,
) -> Result<TransformOutcome, TransformError> {
    let mut id_buf = wire::StackStr::<256>::new();
    let msg_identity = wire::format_msg_identity(msg, &mut id_buf);
    let rule_snap = ctx.snapshots.rule_set.load();
    let attr_snap = if snmp_partition.is_some() {
        ctx.snapshots.device_attribution.load()
    } else {
        None
    };
    let env = LogEnv {
        msg,
        ctx,
        normalized,
        snmp_partition,
        msg_identity,
        subject_source: source_kind(msg.subject),
        rule_snap: rule_snap.as_ref().map(|s| &s.value),
        attr_snap: attr_snap.as_ref().map(|s| &s.value),
    };
    let mut out = LogSinks {
        scratch_str,
        sinks,
        outputs,
        emitted: 0,
    };
    match walk_request(data, &env, &mut out) {
        Ok(()) if out.emitted == 0 => Ok(TransformOutcome::AckUnstored),
        Ok(()) => Ok(TransformOutcome::Stored),
        Err(e) => Ok(e.into_dead_letter("invalid_otlp_logs_protobuf")),
    }
}

fn walk_request(
    data: &[u8],
    env: &LogEnv<'_>,
    out: &mut LogSinks<'_>,
) -> Result<(), wire::WireError> {
    let mut req = wire::WireReader::new(data);
    while let Some((tag, wt)) = req.next_tag()? {
        if tag == 1 && wt == wire::WIRE_LEN_DELIM {
            walk_resource_logs(req.read_len_delimited()?, env, out)?;
        } else {
            req.skip(wt)?;
        }
    }
    Ok(())
}

/// Resolves `resource` (field 1) before visiting `scope_logs` (field 2) so the
/// resource context applies regardless of wire field order.
fn walk_resource_logs(
    rl_bytes: &[u8],
    env: &LogEnv<'_>,
    out: &mut LogSinks<'_>,
) -> Result<(), wire::WireError> {
    let mut resource_bytes: &[u8] = &[];
    let mut rl = wire::WireReader::new(rl_bytes);
    while let Some((tag, wt)) = rl.next_tag()? {
        if tag == 1 && wt == wire::WIRE_LEN_DELIM {
            resource_bytes = rl.read_len_delimited()?;
        } else {
            rl.skip(wt)?;
        }
    }
    let res_fields = wire::scan_resource_fields(resource_bytes)?;
    out.scratch_str.clear();
    wire::write_kv_fields_json(resource_bytes, 1, None, None, out.scratch_str)?;
    let resource_end = out.scratch_str.len();
    let mut rl = wire::WireReader::new(rl_bytes);
    while let Some((tag, wt)) = rl.next_tag()? {
        if tag == 2 && wt == wire::WIRE_LEN_DELIM {
            walk_scope_logs(
                rl.read_len_delimited()?,
                resource_end,
                res_fields,
                env,
                out,
            )?;
        } else {
            rl.skip(wt)?;
        }
    }
    Ok(())
}

/// Resolves `scope` (field 1) before visiting `log_records` (field 2).
fn walk_scope_logs(
    sl_bytes: &[u8],
    resource_end: usize,
    res_fields: wire::ResourceFields<'_>,
    env: &LogEnv<'_>,
    out: &mut LogSinks<'_>,
) -> Result<(), wire::WireError> {
    let mut scope_bytes: &[u8] = &[];
    let mut sl = wire::WireReader::new(sl_bytes);
    while let Some((tag, wt)) = sl.next_tag()? {
        if tag == 1 && wt == wire::WIRE_LEN_DELIM {
            scope_bytes = sl.read_len_delimited()?;
        } else {
            sl.skip(wt)?;
        }
    }
    let (scope_name, scope_version, scope_has_attrs) = wire::scan_scope_header(scope_bytes)?;
    out.scratch_str.truncate(resource_end);
    if scope_has_attrs {
        wire::write_kv_fields_json(scope_bytes, 3, None, None, out.scratch_str)?;
    } else {
        out.scratch_str.push_str("{}");
    }
    let scope = ScopeCtx {
        resource_end,
        res_fields,
        scope_end: out.scratch_str.len(),
        scope_name,
        scope_version,
    };
    let mut sl = wire::WireReader::new(sl_bytes);
    while let Some((tag, wt)) = sl.next_tag()? {
        if tag == 2 && wt == wire::WIRE_LEN_DELIM {
            process_otlp_log_record(sl.read_len_delimited()?, env, &scope, out)?;
            out.emitted += 1;
        } else {
            sl.skip(wt)?;
        }
    }
    Ok(())
}
