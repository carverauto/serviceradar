// Licensed under the Apache License, Version 2.0

//! The edge verdict is already re-keyed by Core. Project its OTLP field
//! list once for the state owner and read routing fields from the same bytes.
use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::events::{collector, severity_name};
use crate::transforms::logs::nul::replace_json_nul_cow;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};
use chrono::DateTime;
use serde_json::Value;
use serviceradar_rule_index::Node;
use serviceradar_telemetry_proto::{
    AnalyticsPredictionInput, StateFamily, StateInput, state_input,
};
use std::fmt::Write;

pub fn transform_analytics_signals(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let edge = msg
        .subject
        .starts_with("signals.analytics.predictions.edge.")
        || matches!(crate::worker::routing::partition(msg.subject),
            Some(("signals.analytics.predictions", tail)) if tail.starts_with("edge."));
    if !edge {
        return super::bmp_analytics::transform_analytics_signals(msg, ctx, arena, sinks, outputs);
    }

    let Some(projected) = collector::project(msg.payload, &mut arena.collector_fields) else {
        return Ok(collector::invalid());
    };
    let json = replace_json_nul_cow(projected);
    if !arena.event_record.decode(&json) || arena.event_record.duplicate_root_keys {
        return Ok(collector::invalid());
    }

    let root = arena.event_record.root();
    let nested = |obj: &str, key: &str| root.get(obj).and_then(|n| n.get(key));
    let Some(series) = nested("anomaly", "series_key")
        .or_else(|| nested("source_identity", "series_key"))
        .and_then(Node::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_series_key".into(),
            detail: msg.subject.to_owned(),
        });
    };
    let observed_at_ns = nested("anomaly", "observed_at_unix_nano")
        .and_then(Node::scalar)
        .and_then(parse_value_timestamp_nanos)
        .or_else(|| {
            [
                "timestamp",
                "time",
                "observed_at",
                "event_time",
                "transition_at",
            ]
            .iter()
            .find_map(|key| {
                root.get(key)?
                    .scalar()
                    .and_then(parse_value_timestamp_nanos)
            })
        })
        .unwrap_or_else(|| msg.received_at_us.saturating_mul(1_000));
    let severity = root
        .get("severity")
        .and_then(Node::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            let id = root.get("severity_id")?.scalar()?.as_i64()?;
            Some(severity_name(i32::try_from(id).ok()?))
        })
        .unwrap_or("info");
    let transition = root
        .get("state")
        .or_else(|| root.get("transition_kind"))
        .or_else(|| nested("anomaly", "state"))
        .or_else(|| root.get("event_type"))
        .and_then(Node::as_str)
        .unwrap_or("unknown");
    let event = root
        .get("event_identity")
        .and_then(Node::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(series);
    let mut input = TransformOutputs::observation(
        &mut outputs.prediction_pool,
        msg,
        series,
        StateFamily::AnalyticsPrediction,
        || state_input::Payload::AnalyticsPredictionInput(AnalyticsPredictionInput::default()),
    );
    input.idempotency_key.clear();
    write!(
        input.idempotency_key,
        "pred:{event}:{}:{}",
        msg.stream, msg.stream_seq
    )
    .unwrap();
    let Some(state_input::Payload::AnalyticsPredictionInput(prediction)) = input.payload.as_mut()
    else {
        unreachable!("only prediction inputs enter this pool");
    };
    series.clone_into(&mut prediction.series_key);
    transition.clone_into(&mut prediction.transition_kind);
    severity.clone_into(&mut prediction.severity);
    prediction.observed_at_ns = observed_at_ns;
    json.as_ref().clone_into(&mut prediction.payload_json);
    outputs.state_inputs.push(input);
    Ok(TransformOutcome::Stored)
}

fn parse_value_timestamp_nanos(v: &Value) -> Option<i64> {
    match v {
        Value::String(s) => parse_timestamp_nanos(s),
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                epoch_i64_to_nanos(i)
            } else if let Some(u) = n.as_u64() {
                i64::try_from(u).ok().and_then(epoch_i64_to_nanos)
            } else {
                n.as_f64().and_then(|f| epoch_i64_to_nanos(f as i64))
            }
        }
        _ => None,
    }
}

fn parse_timestamp_nanos(raw: &str) -> Option<i64> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    if let Ok(dt) = DateTime::parse_from_rfc3339(s) {
        return dt.timestamp_nanos_opt();
    }
    if let Ok(naive) = chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%d %H:%M:%S%.f") {
        return naive.and_utc().timestamp_nanos_opt();
    }
    if let Ok(naive) = chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S%.f") {
        return naive.and_utc().timestamp_nanos_opt();
    }
    s.parse::<i64>().ok().and_then(epoch_i64_to_nanos)
}

#[inline]
fn epoch_i64_to_nanos(value: i64) -> Option<i64> {
    if value <= 0 {
        return None;
    }
    let abs = value.unsigned_abs();
    if abs >= 1_000_000_000_000_000_000 {
        Some(value)
    } else if abs >= 1_000_000_000_000_000 {
        value.checked_mul(1_000)
    } else if abs >= 1_000_000_000_000 {
        value.checked_mul(1_000_000)
    } else {
        value.checked_mul(1_000_000_000)
    }
}

// The pool stores at most 256 inputs. Cap their retained string buffers at
// 16 MiB in total, even after a burst of unusually large verdicts.
pub(in crate::transforms) fn reusable_prediction(
    input: &StateInput,
    prediction: &AnalyticsPredictionInput,
) -> bool {
    input.idempotency_key.capacity()
        + input.source_stream.capacity()
        + input.source_subject.capacity()
        + prediction.series_key.capacity()
        + prediction.transition_kind.capacity()
        + prediction.severity.capacity()
        + prediction.payload_json.capacity()
        <= crate::transforms::MAX_POOL_BYTES / 256
}
