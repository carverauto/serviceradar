// Licensed under the Apache License, Version 2.0

//! Edge add-ons and plugins share OTLP envelopes. Identify the codec by
//! subject, including the writer's block-partitioned stream forms.

use crate::tables::DatasetId;
use crate::transforms::{TransformOutcome, logs::wire};
use crate::worker::routing::partition;

pub(crate) fn binary_event(dataset: DatasetId, subject: &str) -> bool {
    dataset == DatasetId::PowerDns
        || subject == "events.ocsf.collector.v1"
        || matches!(partition(subject), Some(("events", "ocsf.collector.v1")))
}

pub(crate) fn binary_log(subject: &str) -> bool {
    matches!(subject, "logs.otel.addon" | "logs.otel.plugin")
        || matches!(
            partition(subject),
            Some(("logs", "otel.addon" | "otel.plugin"))
        )
}

/// Produce the storage projection without inspecting individual fields.
pub(crate) fn project<'a>(payload: &[u8], dst: &'a mut String) -> Option<&'a str> {
    project_with(payload, dst, |_, _, _, _| {})
}

/// Visit typed fields during the same pass that validates and projects the envelope.
/// Ranges refer to the projection. Scalar slices borrow the original wire buffer.
pub(crate) fn project_with<'wire, 'dst>(
    payload: &'wire [u8],
    dst: &'dst mut String,
    visit: impl FnMut(
        Option<&'wire str>,
        &'wire str,
        Option<wire::AnyValueField<'wire>>,
        std::ops::Range<usize>,
    ),
) -> Option<&'dst str> {
    if payload.first() != Some(&0x0a) {
        return None;
    }
    dst.clear();
    let count = wire::project_collector_fields(payload, dst, visit).ok()?;
    (count != 0).then_some(dst.as_str())
}

pub(crate) fn invalid() -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "invalid_telemetry_fields".into(),
        detail: "expected an OTLP KeyValueList".into(),
    }
}
