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

//! Trivy reports arrive as OTLP field lists.

use std::fmt::Write as _;

use crate::transforms::logs::wire;
use serviceradar_telemetry_proto::{StateFamily, state_input};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::{
    LogRowFields, non_empty_trimmed, parse_timestamp_micros, parse_uuid_v7_bytes, severity_name,
    sha256_hex, sink_for, write_log_row,
};
use crate::transforms::ids::{
    deterministic_uuid_v7_bytes, format_uuid_bytes_lower, timestamp_ms_from_micros,
};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::trivy_severity::{Fields, trivy_severity};

// ---------------------------------------------------------------------------
// 1. Trivy reports (`trivy.report.>`)
// ---------------------------------------------------------------------------

fn invalid_report() -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "invalid_report_fields".into(),
        detail: "expected compact Trivy OTLP field list".into(),
    }
}

/// Transforms `trivy.report.>`: writes raw report to `TableId::Logs` and emits
/// `ServiceCatalogObservation` + `TrivyReportInput`.
/// Core owns the digest gate, finding transitions, and Critical alert creation.
pub fn transform_trivy(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let payload = Fields(msg.payload);
    if msg.payload.first() != Some(&10) || !payload.valid_report() {
        return Ok(invalid_report());
    }
    let observed_at_us = payload
        .text("observed_at")
        .and_then(parse_timestamp_micros)
        .or_else(|| {
            payload
                .fields("report")
                .fields("report")
                .text("updateTimestamp")
                .and_then(parse_timestamp_micros)
        })
        .unwrap_or(msg.received_at_us);
    let observed_ts_ms = timestamp_ms_from_micros(observed_at_us);

    let subject = non_empty_trimmed(Some(msg.subject)).unwrap_or("trivy.report");
    arena.reset_scratch();
    let observation_bytes = if let Some(eid) = non_empty_trimmed(payload.text("event_id")) {
        parse_uuid_v7_bytes(eid).unwrap_or_else(|| {
            let _ = write!(
                arena.scratch_str,
                "{subject}:event_id:{}",
                eid.to_ascii_lowercase()
            );
            deterministic_uuid_v7_bytes(observed_ts_ms, arena.scratch_str.as_bytes())
        })
    } else {
        let hash = sha256_hex(msg.payload);
        let hash_str = std::str::from_utf8(&hash).unwrap_or("");
        let _ = write!(arena.scratch_str, "{subject}:sha256:{hash_str}");
        deterministic_uuid_v7_bytes(observed_ts_ms, arena.scratch_str.as_bytes())
    };
    let mut observation_buf = [0u8; 36];
    format_uuid_bytes_lower(&observation_bytes, &mut observation_buf);
    let observation_id = std::str::from_utf8(&observation_buf).unwrap_or("");

    arena.reset_scratch();
    let _ = write!(arena.scratch_str, "{observation_id}:log");
    let log_uuid_bytes = deterministic_uuid_v7_bytes(observed_ts_ms, arena.scratch_str.as_bytes());

    use crate::transforms::logs::nul;

    let report_kind = nul::replace_nul_cow(
        non_empty_trimmed(payload.text("report_kind")).unwrap_or("TrivyReport"),
    );
    let cluster_id =
        nul::replace_nul_cow(non_empty_trimmed(payload.text("cluster_id")).unwrap_or(""));
    let namespace =
        nul::replace_nul_cow(non_empty_trimmed(payload.text("namespace")).unwrap_or(""));
    let correlated = |key: &str| non_empty_trimmed(payload.fields("correlation").text(key));
    let resource_name = nul::replace_nul_cow(
        correlated("resource_name")
            .or_else(|| non_empty_trimmed(payload.text("resource_name")))
            .or_else(|| non_empty_trimmed(payload.text("name")))
            .unwrap_or(""),
    );
    let resource_kind = nul::replace_nul_cow(
        correlated("resource_kind")
            .or_else(|| non_empty_trimmed(payload.text("resource_kind")))
            .unwrap_or(""),
    );
    let device_uid = nul::replace_nul_cow(
        correlated("device_uid")
            .or_else(|| non_empty_trimmed(payload.text("device_uid")))
            .unwrap_or(""),
    );

    let object = correlated("container_name")
        .or_else(|| non_empty_trimmed(payload.text("name")))
        .or_else(|| payload.text("report_id"))
        .unwrap_or_default();
    let mut key_buf = [0; 36];
    let report_key = if object.is_empty() && resource_name.is_empty() {
        observation_id
    } else {
        arena.reset_scratch();
        for field in [
            cluster_id.as_ref(),
            namespace.as_ref(),
            report_kind.as_ref(),
            resource_kind.as_ref(),
            resource_name.as_ref(),
            object,
        ] {
            write!(arena.scratch_str, "{}:{field}", field.len()).unwrap();
        }
        let key = deterministic_uuid_v7_bytes(0, arena.scratch_str.as_bytes());
        format_uuid_bytes_lower(&key, &mut key_buf);
        std::str::from_utf8(&key_buf).unwrap()
    };

    // The database stores attributes as JSON. Write that projection once,
    // without a DOM or a second serialization in the state handoff.
    arena.reset_scratch();
    if !matches!(
        wire::write_collector_fields_json(msg.payload, &mut arena.scratch_str),
        Ok(1..)
    ) {
        return Ok(invalid_report());
    }
    let report_end = arena.scratch_str.len();
    let (severity_id, finding_count) = trivy_severity(payload);
    let max_sev_text = severity_name(severity_id);
    let otel_sev = match severity_id {
        6 => 24,
        5 => 20,
        4 => 17,
        3 => 13,
        2 => 9,
        1 => 5,
        _ => 1,
    };

    let attrs = &mut arena.scratch_str;
    attrs.push_str(r#"{"subject":"#);
    wire::push_json_str(attrs, subject);
    attrs.push('}');
    let scope_end = attrs.len();
    attrs.push_str(r#"{"k8s.namespace.name":"#);
    wire::push_json_str(attrs, namespace.as_ref());
    attrs.push_str(r#","k8s.resource.kind":"#);
    wire::push_json_str(attrs, resource_kind.as_ref());
    attrs.push_str(r#","k8s.resource.name":"#);
    wire::push_json_str(attrs, resource_name.as_ref());
    attrs.push('}');
    let report_json = nul::replace_json_nul_cow(&attrs[..report_end]);
    let scope_attrs = nul::replace_json_nul_cow(&attrs[report_end..scope_end]);
    let res_attrs = nul::replace_json_nul_cow(&attrs[scope_end..]);

    if let Some(sink) = sink_for(sinks, TableId::Logs)
        && let Err(err) = write_log_row(
            sink,
            ctx.msg_idx,
            &LogRowFields {
                id: log_uuid_bytes,
                timestamp_us: observed_at_us,
                ingest_identity: msg.ingest_identity,
                severity_text: Some(max_sev_text),
                severity_number: Some(otel_sev),
                body: Some(report_kind.as_ref()),
                service_name: Some("trivy-operator"),
                source: Some("trivy"),
                ingest_agent_id: msg.ingest_agent_id,
                ingest_partition: msg.ingest_partition,
                trace_id: None,
                span_id: None,
                event_name: Some(report_kind.as_ref()),
                source_ip: None,
                service_version: None,
                observed_timestamp_us: Some(msg.received_at_us),
                trace_flags: None,
                service_instance: (!cluster_id.is_empty()).then_some(cluster_id.as_ref()),
                scope_name: Some("trivy-sidecar"),
                scope_version: None,
                scope_attributes_json: scope_attrs.as_ref(),
                attributes_json: report_json.as_ref(),
                resource_attributes_json: res_attrs.as_ref(),
                created_at_us: msg.received_at_us,
            },
        )
    {
        return Ok(TransformOutcome::DeadLetter {
            reason: "row_rejected".to_owned(),
            detail: err.to_string(),
        });
    }

    arena.reset_scratch();
    write!(
        arena.scratch_str,
        "svc:logs:trivy-operator:{observation_id}:{observed_at_us}"
    )
    .unwrap();
    outputs.emit_catalog(msg, &arena.scratch_str, "logs", "trivy-operator", Some(0));

    let mut input = TransformOutputs::state_envelope(
        &mut outputs.inventory.reports,
        msg,
        report_key,
        StateFamily::TrivyReport,
        || state_input::Payload::TrivyReportInput(Default::default()),
    );
    write!(
        input.idempotency_key,
        "trivy:{observation_id}:{observed_at_us}"
    )
    .unwrap();
    let Some(state_input::Payload::TrivyReportInput(report)) = input.payload.as_mut() else {
        unreachable!("report pool payload")
    };
    report_key.clone_into(&mut report.report_key);
    observation_id.clone_into(&mut report.observation_id);
    report_kind.as_ref().clone_into(&mut report.report_kind);
    cluster_id.as_ref().clone_into(&mut report.cluster_id);
    namespace.as_ref().clone_into(&mut report.namespace);
    resource_name.as_ref().clone_into(&mut report.resource_name);
    resource_kind.as_ref().clone_into(&mut report.resource_kind);
    device_uid.as_ref().clone_into(&mut report.device_uid);
    report.content_digest.clear();
    if severity_id >= 4 {
        write!(report.content_digest, "s{severity_id}:n{finding_count}").unwrap();
    }
    max_sev_text.clone_into(&mut report.max_severity);
    report.severity_id = severity_id;
    report.finding_count = finding_count;
    report.observed_at_ns = observed_at_us.saturating_mul(1_000);
    msg.payload.clone_into(&mut report.report_fields);
    outputs.state_inputs.push(input);
    Ok(TransformOutcome::Stored)
}
