use std::fmt::Write;

use serde_json::Value;
use serviceradar_rule_index::{GroupValue, Node, ReadFields, RecordView, Signal};

use serviceradar_telemetry_proto::{
    Candidate, block_for_pair, candidate_id_v1, virtual_partition_for_pair,
};

use super::{TransformOutputs, logs::wire::push_json_str};

fn field_key(dst: &mut String, key: &str) {
    if !dst.ends_with('{') {
        dst.push(',');
    }
    push_json_str(dst, key);
    dst.push(':');
}

pub(super) fn node_field(dst: &mut String, key: &str, value: Node<'_>) {
    field_key(dst, key);
    value.write_json(dst);
}

pub(super) fn string_field(dst: &mut String, key: &str, value: &str) {
    field_key(dst, key);
    push_json_str(dst, value);
}

fn acquire(outputs: &mut TransformOutputs, rule: &str, revision: u64, recovery: bool, id: &str) -> Candidate {
    let mut c = outputs.candidate_pool.pop().unwrap_or_default();
    outputs.candidate_pool_bytes -= TransformOutputs::candidate_bytes(&c);
    prost::Message::clear(&mut c);
    for field in [
        &mut c.group_key, &mut c.group_values_json, &mut c.record_id,
        &mut c.signal_type,
    ] {
        field.reserve(96);
    }
    c.stored_record_ref.reserve(256);
    c.rule_read_fields_json.reserve(256);
    c.stored_table.reserve(24);
    c.recovery_match = recovery;
    let kind = super::logs::candidate_kind(recovery);
    c.candidate_id.extend_from_slice(&candidate_id_v1(rule, id, kind));
    c.rule_id.push_str(rule);
    c.rule_revision = revision;
    c.kind = kind as i32;
    c
}

pub(crate) fn seasonal_target(event: &Value) -> Option<(&'static str, &str)> {
    let unmapped = &event["unmapped"];
    let nonempty = |v: &&Value| v.as_object().is_some_and(|m| !m.is_empty());
    let attrs = unmapped.get("log_attributes").filter(nonempty).unwrap_or(unmapped);
    let resource = unmapped.get("log_resource_attributes").filter(nonempty).unwrap_or(&event["metadata"]);
    let anomaly = &attrs["anomaly"];
    let event_type = attrs.get("event_type").or_else(|| resource.get("event_type"))?.as_str()?;
    let state = anomaly.get("state").or_else(|| attrs.get("anomaly.state"))?.as_str()?;
    let verdict = [
        &attrs["verdict_source"], &anomaly["verdict_source"],
        &resource["service_radar.verdict_source"], &resource["service_radar"]["verdict_source"],
        &resource["serviceradar.verdict_source"], &resource["serviceradar"]["verdict_source"],
    ].into_iter().find(|v| !v.is_null() && v.as_bool() != Some(false))?;
    let matches = |value: &str, options: &[&str]| options.iter().any(|s| value.eq_ignore_ascii_case(s));
    if verdict != "edge-spike" || !matches(event_type, &["anomaly", "anomaly_detection"])
        || !matches(state, &["open", "anomaly_open", "anomalous"]) {
        return None;
    }
    let class = anomaly.get("metric_class").or_else(|| attrs.get("anomaly.metric_class"))?.as_str()?;
    let source = if matches(class, &["cpu", "sysmon.cpu"]) {
        "cpu_seasonal"
    } else if matches(class, &["memory", "mem", "sysmon.memory", "sysmon.mem"]) {
        "memory_seasonal"
    } else {
        return None;
    };
    let series = anomaly.get("series_key").or_else(|| attrs.get("anomaly.series_key"))?.as_str()?;
    (!series.is_empty()).then_some((source, series))
}

pub(crate) fn emit_json(
    outputs: &mut TransformOutputs,
    limit: usize,
    matches: Vec<serviceradar_rule_index::CandidateMatch>,
    signal: &str,
    id: &str,
    timestamp_us: i64,
    record: &Value,
) {
    if matches.is_empty() {
        return;
    }
    for m in matches {
        let mut c = acquire(outputs, &m.rule_id, m.rule_revision, m.recovery_match, id);
        c.group_key.push_str(&m.group_key);
        c.group_values_json.push('{');
        for (key, value) in &m.group_values {
            string_field(&mut c.group_values_json, key, value);
        }
        c.group_values_json.push('}');
        let seasonal = signal == "event" && m.requires_seasonal_disposition;
        let target = seasonal.then(|| seasonal_target(record)).flatten();
        if seasonal {
            c.seasonal_disposition.push_str(if target.is_some() { "escalate" } else { "pass" });
        }
        let candidate = finish(outputs, c, limit, &m.rule_read_fields, signal, id, timestamp_us, record.into());
        if let Some((source, series)) = target {
            candidate.seasonal_disposition.clear();
            write!(candidate.seasonal_disposition, "{source}:{series}").unwrap();
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn emit<'k, 'v>(
    outputs: &mut TransformOutputs,
    limit: usize,
    rule: &str,
    revision: u64,
    fields: &ReadFields,
    violated: bool,
    recovery: bool,
    signal: &str,
    group: &mut dyn Iterator<Item = (&'k str, GroupValue<'v>)>,
    id: &str,
    timestamp_us: i64,
    record: Node<'_>,
) {
    let mut c = acquire(outputs, rule, revision, recovery, id);
    c.group_values_json.push('{');
    for (key, value) in group {
        if !c.group_key.is_empty() { c.group_key.push('|'); }
        c.group_key.push_str(key);
        c.group_key.push('=');
        let start = c.group_key.len();
        write!(c.group_key, "{value}").unwrap();
        string_field(&mut c.group_values_json, key, &c.group_key[start..]);
    }
    if c.group_key.is_empty() {
        c.group_key.push_str("global");
    }
    c.group_values_json.push('}');
    c.metric_violation_increment = i64::from(violated);
    finish(outputs, c, limit, fields, signal, id, timestamp_us, record);
}

#[allow(clippy::too_many_arguments)]
fn finish<'a>(
    outputs: &'a mut TransformOutputs, mut c: Candidate, limit: usize, fields: &ReadFields,
    signal: &str, id: &str, timestamp_us: i64, record: Node<'_>,
) -> &'a mut Candidate {
    serviceradar_rule_index::canonicalize_group_key(&mut c.group_key);
    c.virtual_partition = u32::from(virtual_partition_for_pair(&c.rule_id, &c.group_key));
    c.block = u32::from(block_for_pair(&c.rule_id, &c.group_key));
    c.signal_type.push_str(signal);
    c.record_id.push_str(id);
    if signal == "metric" {
        metric_reference(&mut c.stored_record_ref, record, timestamp_us);
    } else {
        c.stored_record_ref.push_str(id);
    }
    c.record_timestamp_ns = timestamp_us.saturating_mul(1_000);
    c.stored_table.push_str(match signal {
        "metric" => "timeseries_metrics",
        "event" => "events",
        _ => "logs",
    });
    c.rule_read_fields_json.push('[');
    for (index, field) in fields.iter().enumerate() {
        if index != 0 {
            c.rule_read_fields_json.push(',');
        }
        push_json_str(&mut c.rule_read_fields_json, field);
    }
    c.rule_read_fields_json.push(']');
    use prost::Message;
    let (kind, view) = match signal {
        "metric" => (Signal::Metric, RecordView::from_metric(record)),
        "event" => (Signal::Event, RecordView::from_event(record)),
        _ => (Signal::Log, RecordView::from_log(record)),
    };
    let limit = limit.min(super::MAX_PENDING_BYTES.saturating_sub(outputs.projected_bytes));
    let scratch = &mut outputs.projection;
    if scratch.len() < limit {
        scratch.reserve_exact(limit - scratch.len());
        scratch.resize(limit, 0);
    }
    c.inline_payload_json.reserve_exact(2048.min(limit));
    let budget = limit.saturating_sub(c.encoded_len());
    if let Some(payload) = inline(&mut scratch[..budget], &view, kind, &c.group_values_json, fields) {
        c.inline_payload_json.reserve_exact(payload.len());
        c.inline_payload_json.push_str(payload);
    } else {
        c.truncated_to_reference = true;
        bound_reference(&mut c, limit, scratch, &view, kind, fields);
    }
    outputs.projected_bytes += c.inline_payload_json.len() + c.rule_read_fields_json.len()
        + c.group_values_json.len();
    let queue = if c.truncated_to_reference || !outputs.deferred_candidates.is_empty() {
        &mut outputs.deferred_candidates
    } else {
        &mut outputs.candidates
    };
    queue.push(c);
    queue.last_mut().unwrap()
}

fn metric_reference(dst: &mut String, record: Node<'_>, timestamp_us: i64) {
    write!(dst, "{{\"timestamp_us\":{timestamp_us}").unwrap();
    for key in ["gateway_id", "series_key", "partition", "metric_name", "device_id"] {
        if let Some(text) = record.get(key).and_then(Node::as_str) {
            string_field(dst, key, text);
        } else {
            write!(dst, ",\"{key}\":null").unwrap();
        }
    }
    dst.push('}');
}

struct Projection<'a> {
    bytes: &'a mut [u8],
    len: usize,
}

impl std::io::Write for Projection<'_> {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        let end = self.len.saturating_add(bytes.len());
        if let Some(slot) = self.bytes.get_mut(self.len..end) {
            slot.copy_from_slice(bytes);
        }
        self.len = end;
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
}

fn project(
    bytes: &mut [u8], view: &RecordView<'_>, signal: Signal, groups: &str, key: &str, template: bool,
) -> Option<usize> {
    use std::io::Write;
    let mut dst = Projection { bytes, len: 0 };
    serde_json::to_writer(&mut dst, key).ok()?;
    dst.write_all(b":").ok()?;
    if template && let Some(value) = view.borrowed_group_value(key) {
        match value {
            GroupValue::Text(text) => serde_json::to_writer(&mut dst, text).ok()?,
            other => write!(dst, "{other}").ok()?,
        }
        return Some(dst.len);
    }
    if let Some(name) = key.strip_prefix("group.") {
        match view.borrowed_group_value(name) {
            Some(GroupValue::Text(text)) => serde_json::to_writer(&mut dst, text).ok()?,
            Some(value) => write!(dst, "\"{value}\"").ok()?,
            None => {
                let raw = sonic_rs::get_from_str(groups, &[name]).ok()?;
                dst.write_all(raw.as_raw_str().as_bytes()).ok()?;
            }
        }
        return Some(dst.len);
    }
    let raw = view.raw;
    let text = match key {
        "subject_prefix" | "subject" => view.subject,
        "body" => view.body,
        "service_name" => view.service_name,
        "severity_text" => view.severity_text,
        "event_type" => view.event_type,
        "device_uid" => view.device_uid,
        _ => None,
    };
    if let Some(value) = text {
        if value.len() > dst.bytes.len() { return Some(value.len()); }
        serde_json::to_writer(&mut dst, value).ok()?;
        return Some(dst.len);
    }
    let value = if key == "severity_number" && signal == Signal::Event {
        raw.get("severity_id")
    } else {
        view.projected_field(signal, key)
    };
    serde_json::to_writer(&mut dst, &value?).ok()?;
    Some(dst.len)
}

fn inline<'a>(
    bytes: &'a mut [u8], view: &RecordView<'_>, signal: Signal, groups: &str, fields: &ReadFields,
) -> Option<&'a str> {
    *bytes.first_mut()? = b'{';
    let mut end = 1;
    for (field, template) in fields.projections() {
        let start = end + usize::from(end > 1);
        let Some(n) = project(bytes.get_mut(start..)?, view, signal, groups, field, template) else { continue };
        if start + n >= bytes.len() { return None; }
        if end > 1 { bytes[end] = b','; }
        end = start + n;
    }
    let len = end + 1;
    if len + prost::encoding::key_len(14) + prost::length_delimiter_len(len) > bytes.len() {
        return None;
    }
    bytes[end] = b'}';
    std::str::from_utf8(&bytes[..len]).ok()
}

fn bound_reference(
    c: &mut Candidate, limit: usize, scratch: &mut [u8],
    view: &RecordView<'_>, signal: Signal, fields: &ReadFields,
) {
    use prost::Message;
    c.rule_read_fields_json.clear();
    c.rule_read_fields_json.push_str("{}");
    if c.encoded_len() > limit {
        c.group_values_json.clear();
        c.group_values_json.push_str("{}");
    }
    for (key, template) in fields.projections() {
        let old = c.rule_read_fields_json.len();
        let comma = usize::from(old > 2);
        let remaining = limit.saturating_sub(c.encoded_len() + comma);
        if remaining == 0 { break; }
        let Some(len) = project(&mut scratch[..remaining], view, signal, &c.group_values_json, key, template)
            else { continue };
        let new = old + comma + len;
        if len + prost::length_delimiter_len(new) - prost::length_delimiter_len(old) > remaining {
            continue;
        }
        let dst = &mut c.rule_read_fields_json;
        dst.reserve_exact(new - old);
        dst.pop();
        if comma != 0 { dst.push(','); }
        dst.push_str(std::str::from_utf8(&scratch[..len]).unwrap());
        dst.push('}');
    }
}

#[test]
fn encoded_envelope_and_large_group_force_reference() {
    use prost::Message;
    let mut out = TransformOutputs::default();
    for size in [12, 200, 1_100_000] {
        out.clear();
        for limit in [524_288, 100] {
            let c = Candidate {
                group_key: "x".repeat(size), rule_id: "rule".into(),
                recovery_match: limit == 100, ..Default::default()
            };
            let row = serde_json::json!({"body":"a".repeat(95)});
            finish(&mut out, c, limit, &vec!["body".into()].into(), "log", "row", 42, (&row).into());
        }
        let open = &out.candidates[0];
        let recovery = &out.deferred_candidates[0];
        assert!(recovery.truncated_to_reference && recovery.encoded_len() <= 524_288);
        assert_eq!(recovery.stored_record_ref, "row");
        if size <= 200 { assert_eq!(recovery.group_key, "x".repeat(size)); }
        assert_eq!(open.group_key, recovery.group_key);
        assert_eq!((open.block, open.virtual_partition), (recovery.block, recovery.virtual_partition));
    }
}

#[test]
fn large_log_fanout_never_buffers_inline_payloads() {
    let mut out = TransformOutputs::default();
    let log = serde_json::json!({"body": "x".repeat(600 * 1024), "service_name": "example"});
    let matches = (0..128).map(|i| serviceradar_rule_index::CandidateMatch {
        rule_id: format!("rule-{i}"), rule_revision: 1, group_key: "global".into(),
        group_values: Default::default(), metric_violation_increment: None,
        metric_condition_details: None, recovery_match: false,
        requires_seasonal_disposition: false, rule_read_fields: vec!["body".into()].into(),
    }).collect();
    emit_json(&mut out, 524_288, matches, "log", "row", 42, &log);
    assert_eq!(out.deferred_candidates.len(), 128);
    for c in &out.deferred_candidates {
        assert!(c.truncated_to_reference);
        assert!(c.inline_payload_json.is_empty() && c.inline_payload_json.capacity() <= 4096);
        assert_eq!(c.rule_read_fields_json, "{}");
    }
    out.clear();
    assert_eq!(out.candidate_pool.len(), 128);
    let retained: usize = out.candidate_pool.iter().map(|c| c.inline_payload_json.capacity()).sum();
    assert!(retained <= 128 * 4096);
}

#[test]
fn oversized_projections_leave_room_for_later_fields_in_both_record_forms() {
    let quotes = "\"".repeat(300 * 1024);
    let log = serde_json::json!({
        "body": quotes, "attributes": {"nested": [quotes]}, "service_name": "example"
    });
    let payload = log.to_string();
    let mut arena = serviceradar_rule_index::RecordArena::default();
    assert!(arena.decode(&payload));
    let fields: Vec<String> = vec!["body".into(), "attributes.nested".into(), "group.body".into(), "service_name".into()];
    let mut out = TransformOutputs::default();
    let rule = serviceradar_rule_index::CandidateMatch {
        rule_id: "example".into(), rule_revision: 1, group_key: "global".into(),
        group_values: Default::default(), metric_violation_increment: None,
        metric_condition_details: None, recovery_match: false,
        requires_seasonal_disposition: false, rule_read_fields: fields.clone().into(),
    };
    emit_json(&mut out, 524_288, vec![rule; 8], "log", "row", 42, &log);
    emit(&mut out, 524_288, "example", 1, &fields.into(), false, false, "log",
        &mut std::iter::empty(), "row", 42, arena.root());
    assert_eq!(out.deferred_candidates.len(), 9);
    for c in &out.deferred_candidates {
        assert_eq!(c.rule_read_fields_json, r#"{"service_name":"example"}"#);
        assert!(c.rule_read_fields_json.capacity() <= 256);
        assert!(c.inline_payload_json.is_empty() && c.inline_payload_json.capacity() <= 4096);
    }
    assert!(out.projection.capacity() <= 524_288);
}

#[test]
fn unrelated_attributes_do_not_count_toward_the_inline_budget() {
    let row = serde_json::json!({"service_name":"example", "attributes":{"unused":"x".repeat(400 * 1024)}});
    let mut out = TransformOutputs::default();
    emit(&mut out, 512, "example", 1, &vec!["service_name".into()].into(), false, false,
        "log", &mut std::iter::empty(), "row", 42, (&row).into());
    assert_eq!(out.candidates[0].inline_payload_json, r#"{"service_name":"example"}"#);
}

#[test]
fn core_template_aliases_and_match_values_survive_both_envelopes() {
    use serviceradar_rule_index::{CompiledRuleIndex, RecordArena};
    let index = CompiledRuleIndex::compile(serde_json::from_value(serde_json::json!({
        "metric_rules":[{"rule_id":"example","signal":"metric","match":{"metric_name":"altitude"},
            "alert":{"title":"{serviceradar.metric} {serviceradar.metric_name} {serviceradar.metric_type} {serviceradar.gateway_id} {serviceradar.agent_id} {serviceradar.device_id} {serviceradar.device_uid} {metric_name} {unit} {tags.extra}"}}]
    })).unwrap()).unwrap();
    let row = serde_json::json!({
        "metric_name":"altitude","metric_type":"gauge","gateway_id":"gateway-a","agent_id":"agent-a",
        "device_id":"dev-a","device_uid":"uid-a","unit":"m",
        "tags":{"metric_name":"label","unit":"tag-unit","extra":"x".repeat(4096)}
    });
    let mut arena = RecordArena::default();
    assert!(arena.decode(&row.to_string()));
    for limit in [1024, 8192] {
        let mut out = TransformOutputs::default();
        emit_json(&mut out, limit, index.match_metric(&RecordView::from_metric(&row)), "metric", "id", 42, &row);
        assert!(index.visit_matches(Signal::Metric, &RecordView::from_metric(arena.root()), &mut Vec::new(),
            |id, rev, fields, group, violated, recovery| {
                emit(&mut out, limit, id, rev, fields, violated, recovery, "metric", group, "id", 42, arena.root());
            }));
        let candidates = if limit == 1024 { &out.deferred_candidates } else { &out.candidates };
        assert_eq!(candidates.len(), 2);
        for c in candidates {
            assert_eq!(c.truncated_to_reference, limit == 1024);
            let fields: Value = serde_json::from_str(if c.truncated_to_reference {
                &c.rule_read_fields_json
            } else { &c.inline_payload_json }).unwrap();
            for (key, expected) in [
                ("serviceradar.metric", "altitude"), ("serviceradar.metric_name", "altitude"),
                ("serviceradar.metric_type", "gauge"), ("serviceradar.gateway_id", "gateway-a"),
                ("serviceradar.agent_id", "agent-a"), ("serviceradar.device_id", "dev-a"),
                ("serviceradar.device_uid", "uid-a"), ("metric_name", "altitude"),
                ("group.metric_name", "label"), ("unit", "tag-unit"),
            ] {
                assert_eq!(fields[key], expected, "{key}");
            }
        }
    }
}

#[test]
fn recycling_large_inline_fanout_respects_pool_budget() {
    let mut out = TransformOutputs::default();
    let row = serde_json::json!({"body":"x".repeat(300 * 1024)});
    let fields = vec!["body".into()].into();
    for _ in 0..64 {
        emit(&mut out, 524_288, "example", 1, &fields, false, false, "log",
            &mut std::iter::empty(), "row", 42, (&row).into());
    }
    assert_eq!(out.candidates.len() + out.deferred_candidates.len(), 64);
    assert!(!out.candidates.is_empty() && !out.deferred_candidates.is_empty());
    assert!(out.candidates.iter().all(|c| c.inline_payload_json.len() > 300 * 1024));
    assert!(out.deferred_candidates.iter().all(|c| c.truncated_to_reference
        && c.inline_payload_json.is_empty() && c.stored_record_ref == "row"));
    assert!(out.projected_bytes <= 16 * 1024 * 1024);
    out.clear();
    let retained: usize = out.candidate_pool.iter().map(|c| {
        c.candidate_id.capacity() + [
            &c.rule_id, &c.group_key, &c.group_values_json, &c.signal_type, &c.record_id,
            &c.stored_table, &c.stored_record_ref, &c.seasonal_disposition,
            &c.rule_read_fields_json, &c.inline_payload_json,
        ].iter().map(|s| s.capacity()).sum::<usize>()
    }).sum();
    assert!((300 * 1024..=16 * 1024 * 1024).contains(&retained));
    assert_eq!(out.candidate_pool_bytes, retained);
}
