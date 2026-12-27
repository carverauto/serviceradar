use super::helpers::{EventRowFields, emit_event_candidates};
use crate::transforms::{TransformContext, TransformOutputs};
use serviceradar_rule_index::RecordView;

pub(crate) fn match_row(
    ctx: &TransformContext<'_>,
    r: &EventRowFields<'_>,
    id: &str,
    outputs: &mut TransformOutputs,
) {
    use crate::transforms::candidates::{emit, string_field};
    use std::fmt::Write as _;

    let encode = |dst: &mut String| {
        dst.push('{');
        string_field(dst, "id", id);
        write!(dst, ",\"class_uid\":{},\"category_uid\":{},\"type_uid\":{},\"activity_id\":{},\"severity_id\":{}",
            r.class_uid, r.category_uid, r.type_uid, r.activity_id, r.severity_id).unwrap();
        for (key, value) in [
            ("severity", r.severity),
            ("source", r.source),
            ("source_type", r.source_type),
            ("message", r.message),
            ("log_name", r.log_name),
            ("log_provider", r.log_provider),
            ("activity_name", r.activity_name),
            ("status", r.status),
            ("status_code", r.status_code),
            ("status_detail", r.status_detail),
            ("log_version", r.log_version),
            ("log_level", r.log_level),
            ("event_type", r.event_type),
        ] {
            if let Some(text) = value {
                string_field(dst, key, text);
            }
        }
        if let Some(status) = r.status_id {
            write!(dst, ",\"status_id\":{status}").unwrap();
        }
        write!(
            dst,
            ",\"metadata\":{},\"device\":{}",
            r.metadata_json, r.device_json
        )
        .unwrap();
    };
    if outputs.event_rows.len() == outputs.event_count {
        outputs.event_rows.push(String::with_capacity(2048));
    }
    let dst = &mut outputs.event_rows[outputs.event_count];
    dst.clear();
    encode(dst);
    if dst.len() > 16384 {
        dst.clear();
        dst.push('{');
        string_field(dst, "id", id);
    }
    if let Some(time) = chrono::DateTime::from_timestamp_micros(r.time_us) {
        write!(dst, ",\"time\":\"{time:?}\"").unwrap();
    }
    dst.push('}');
    outputs.event_count += 1;
    let Some(snap) = ctx.snapshots.rule_set.load() else {
        return;
    };
    if snap.value.index.stats().event_rules == 0 {
        return;
    }
    let encode = |dst: &mut String| {
        encode(dst);
        write!(dst, ",\"actor\":{},\"src_endpoint\":{},\"dst_endpoint\":{},\"observables\":{},\"unmapped\":{}}}",
            r.actor_json, r.src_endpoint_json, r.dst_endpoint_json, r.observables_json, r.unmapped_json).unwrap();
    };
    let slot = if r.source_type == Some("log") { 5 } else { 3 };
    let mut scratch = std::mem::take(&mut outputs.rule_records[slot]);
    let matched = scratch.load(encode)
        && snap.value.index.visit_matches(
            serviceradar_rule_index::Signal::Event,
            &RecordView::from_event(scratch.value.root()),
            &mut scratch.indexes,
            |rule, rev, fields, group, violated, recovery| {
                emit(
                    outputs,
                    ctx.candidate_inline_max_bytes(),
                    rule,
                    rev,
                    fields,
                    violated,
                    recovery,
                    "event",
                    group,
                    id,
                    r.time_us,
                    scratch.value.root(),
                );
            },
        );
    if !matched {
        if let Ok(event) = serde_json::from_str(&scratch.json) {
            emit_event_candidates(ctx, id, r.time_us, &event, outputs);
        }
    }
    outputs.rule_records[slot] = scratch;
}
