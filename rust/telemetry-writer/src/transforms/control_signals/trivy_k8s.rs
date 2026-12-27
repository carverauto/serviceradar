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

//! Trivy reports and Kubernetes inventory snapshot transforms.

use std::borrow::Cow;
use std::fmt::Write as _;

use serde::Deserialize;
use serviceradar_telemetry_proto::partition::block_for_key;
use serviceradar_telemetry_proto::{
    K8sNodeSnapshotInput, K8sPublicEndpointsInput, StateFamily, TrivyReportInput, state_input,
};
use sonic_rs::{JsonValueTrait, LazyValue};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::{
    LogRowFields, make_state_input, non_empty_trimmed, parse_timestamp_micros, parse_uuid_v7_bytes,
    severity_name, sha256_hex, sink_for, write_log_row,
};
use crate::transforms::ids::{
    deterministic_uuid_v7_bytes, format_uuid_bytes_lower, timestamp_ms_from_micros,
};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::trivy_severity::trivy_severity;

// ---------------------------------------------------------------------------
// 1. Trivy reports (`trivy.report.>`)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct TrivyPayload<'a> {
    #[serde(borrow, default)]
    event_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    report_kind: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    cluster_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    namespace: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    name: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    resource_kind: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    resource_name: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    device_uid: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    observed_at: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    report: Option<LazyValue<'a>>,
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
    let mut document = match serde_json::from_slice::<serde_json::Value>(msg.payload) {
        Ok(v @ serde_json::Value::Object(_)) => v,
        Ok(_) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: "trivy report payload must be a JSON object".to_owned(),
            });
        }
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    let payload: TrivyPayload<'_> = match sonic_rs::from_slice(msg.payload) {
        Ok(p) => p,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };

    let report_inner = payload.report.as_ref().and_then(|r| r.get("report"));
    let update_ts_lv = report_inner.as_ref().and_then(|r| r.get("updateTimestamp"));
    let observed_at_us = payload
        .observed_at
        .as_deref()
        .and_then(parse_timestamp_micros)
        .or_else(|| {
            update_ts_lv
                .as_ref()
                .and_then(|v| v.as_str())
                .and_then(parse_timestamp_micros)
        })
        .unwrap_or(msg.received_at_us);
    let observed_ts_ms = timestamp_ms_from_micros(observed_at_us);

    let subject = non_empty_trimmed(Some(msg.subject)).unwrap_or("trivy.report");
    arena.reset_scratch();
    let observation_bytes = if let Some(eid) = non_empty_trimmed(payload.event_id.as_deref()) {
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
    nul::replace_nul_in_value(&mut document);
    let (severity_id, finding_count) = trivy_severity(&document);
    let max_sev_text = severity_name(severity_id);
    let report_kind = nul::replace_nul_cow(
        non_empty_trimmed(payload.report_kind.as_deref()).unwrap_or("TrivyReport"),
    );
    let cluster_id =
        nul::replace_nul_cow(non_empty_trimmed(payload.cluster_id.as_deref()).unwrap_or(""));
    let namespace =
        nul::replace_nul_cow(non_empty_trimmed(payload.namespace.as_deref()).unwrap_or(""));
    let correlated = |key: &str| non_empty_trimmed(document.get("correlation")?.get(key)?.as_str());
    let resource_name = nul::replace_nul_cow(
        correlated("resource_name")
            .or_else(|| non_empty_trimmed(payload.resource_name.as_deref()))
            .or_else(|| non_empty_trimmed(payload.name.as_deref()))
            .unwrap_or(""),
    );
    let resource_kind = nul::replace_nul_cow(
        correlated("resource_kind")
            .or_else(|| non_empty_trimmed(payload.resource_kind.as_deref()))
            .unwrap_or(""),
    );
    let device_uid = nul::replace_nul_cow(
        correlated("device_uid")
            .or_else(|| non_empty_trimmed(payload.device_uid.as_deref()))
            .unwrap_or(""),
    );

    let object = correlated("container_name")
        .or_else(|| non_empty_trimmed(payload.name.as_deref()))
        .or_else(|| document.get("report_id").and_then(|v| v.as_str()))
        .unwrap_or_default();
    let report_key = if object.is_empty() && resource_name.is_empty() {
        observation_id.to_owned()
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
        let mut buf = [0; 36];
        format_uuid_bytes_lower(&key, &mut buf);
        std::str::from_utf8(&buf).unwrap().to_owned()
    };

    let content_digest = if severity_id >= 4 {
        format!("s{severity_id}:n{finding_count}")
    } else {
        String::new()
    };

    let otel_sev = match severity_id {
        6 => 24,
        5 => 20,
        4 => 17,
        3 => 13,
        2 => 9,
        1 => 5,
        _ => 1,
    };
    let report_json = document.to_string();
    let scope_attrs = serde_json::json!({"subject": subject}).to_string();
    let res_attrs = serde_json::json!({
        "k8s.namespace.name": namespace,
        "k8s.resource.kind": resource_kind,
        "k8s.resource.name": resource_name,
    })
    .to_string();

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
                scope_attributes_json: &scope_attrs,
                attributes_json: &report_json,
                resource_attributes_json: &res_attrs,
                created_at_us: msg.received_at_us,
            },
        )
    {
        return Ok(TransformOutcome::DeadLetter {
            reason: "row_rejected".to_owned(),
            detail: err.to_string(),
        });
    }

    outputs.emit_catalog(
        msg,
        &format!("svc:logs:trivy-operator:{observation_id}:{observed_at_us}"),
        "logs",
        "trivy-operator",
        Some(0),
    );

    let block = u32::from(block_for_key(&report_key));
    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::TrivyReport,
        format!("trivy:{observation_id}:{observed_at_us}"),
        block,
        state_input::Payload::TrivyReportInput(TrivyReportInput {
            report_key,
            observation_id: observation_id.to_owned(),
            report_kind: report_kind.into_owned(),
            cluster_id: cluster_id.into_owned(),
            namespace: namespace.into_owned(),
            resource_name: resource_name.into_owned(),
            resource_kind: resource_kind.into_owned(),
            device_uid: device_uid.into_owned(),
            content_digest,
            max_severity: max_sev_text.to_owned(),
            severity_id,
            finding_count,
            observed_at_ns: observed_at_us.saturating_mul(1_000),
            report_json,
        }),
    ));

    Ok(TransformOutcome::Stored)
}

// ---------------------------------------------------------------------------
// 2. Kubernetes node snapshots (`inventory.k8s.nodes`)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct K8sNodesPayload<'a> {
    #[serde(borrow, default)]
    cluster_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    generated_at: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    nodes: Option<LazyValue<'a>>,
}

/// Transforms `inventory.k8s.nodes` into `K8sNodeSnapshotInput`.
pub fn transform_k8s_nodes(
    msg: &MessageView<'_>,
    _ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    _sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let payload: K8sNodesPayload<'_> = match sonic_rs::from_slice(msg.payload) {
        Ok(p) => p,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    let Some(cluster_id) = non_empty_trimmed(payload.cluster_id.as_deref()) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_cluster_id".to_owned(),
            detail: "inventory.k8s.nodes requires cluster_id".to_owned(),
        });
    };
    let Some(snapshot_at_us) = payload
        .generated_at
        .as_deref()
        .and_then(parse_timestamp_micros)
    else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_generated_at".to_owned(),
            detail: "generated_at ISO-8601 timestamp required".to_owned(),
        });
    };
    let (nodes_json, node_count) = match payload.nodes.as_ref() {
        None => ("[]".to_owned(), 0u32),
        Some(lv) if lv.is_array() => {
            let raw = lv.as_raw_str();
            let count = sonic_rs::to_array_iter(raw)
                .take_while(Result::is_ok)
                .count() as u32;
            (raw.to_owned(), count)
        }
        Some(_) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: "nodes must be an array or null".to_owned(),
            });
        }
    };
    let block = u32::from(block_for_key(cluster_id));

    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::K8sNodeSnapshot,
        format!("k8s:nodes:{cluster_id}:{snapshot_at_us}"),
        block,
        state_input::Payload::K8sNodeSnapshotInput(K8sNodeSnapshotInput {
            cluster_id: cluster_id.to_owned(),
            snapshot_at_ns: snapshot_at_us.saturating_mul(1_000),
            node_count,
            nodes_json,
        }),
    ));
    Ok(TransformOutcome::Stored)
}

// ---------------------------------------------------------------------------
// 3. Kubernetes public endpoints (`inventory.k8s.public_endpoints`)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct K8sPublicEndpointsPayload<'a> {
    #[serde(borrow, default)]
    cluster_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    generated_at: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    snapshot_at: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    endpoints: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    correlation_hints: Option<LazyValue<'a>>,
}

/// Transforms `inventory.k8s.public_endpoints` into `K8sPublicEndpointsInput`.
pub fn transform_k8s_public_endpoints(
    msg: &MessageView<'_>,
    _ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    _sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let payload: K8sPublicEndpointsPayload<'_> = match sonic_rs::from_slice(msg.payload) {
        Ok(p) => p,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    let Some(cluster_id) = non_empty_trimmed(payload.cluster_id.as_deref()) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_cluster_id".to_owned(),
            detail: "inventory.k8s.public_endpoints requires cluster_id".to_owned(),
        });
    };
    let snapshot_at_us = payload
        .generated_at
        .as_deref()
        .or(payload.snapshot_at.as_deref())
        .and_then(parse_timestamp_micros)
        .unwrap_or(msg.received_at_us);
    let (endpoints_json, endpoint_count) = match payload.endpoints.as_ref() {
        None => ("[]".to_owned(), 0u32),
        Some(lv) if lv.is_array() => {
            let raw = lv.as_raw_str();
            let count = sonic_rs::to_array_iter(raw)
                .take_while(Result::is_ok)
                .count() as u32;
            (raw.to_owned(), count)
        }
        Some(_) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: "endpoints must be an array or null".to_owned(),
            });
        }
    };
    let hints_json = match payload.correlation_hints.as_ref() {
        None => "[]".to_owned(),
        Some(lv) if lv.is_array() => lv.as_raw_str().to_owned(),
        Some(_) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: "correlation_hints must be an array or null".to_owned(),
            });
        }
    };
    let source = if msg.ingest_agent_id.is_empty() {
        "direct".to_owned()
    } else {
        format!("agent:{}", msg.ingest_agent_id)
    };
    let block = u32::from(block_for_key(cluster_id));

    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::K8sPublicEndpoints,
        format!("k8s:ep:{cluster_id}:{snapshot_at_us}"),
        block,
        state_input::Payload::K8sPublicEndpointsInput(K8sPublicEndpointsInput {
            cluster_id: cluster_id.to_owned(),
            source,
            snapshot_at_ns: snapshot_at_us.saturating_mul(1_000),
            endpoint_count,
            endpoints_json,
            correlation_hints_json: hints_json,
        }),
    ));
    Ok(TransformOutcome::Stored)
}
