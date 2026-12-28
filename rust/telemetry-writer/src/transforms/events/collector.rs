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

/// The OCSF table requires the original structured fields in raw_data and
/// nested JSON columns. Write that projection once into reusable storage;
/// the rule index can borrow all its field ranges from the same buffer.
pub(crate) fn project<'a>(payload: &[u8], dst: &'a mut String) -> Option<&'a str> {
    if payload.first() != Some(&0x0a) {
        return None;
    }
    dst.clear();
    let count = wire::write_kv_fields_json(payload, 1, None, None, dst).ok()?;
    (count != 0).then_some(dst.as_str())
}

pub(crate) fn invalid() -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "invalid_telemetry_fields".into(),
        detail: "expected an OTLP KeyValueList".into(),
    }
}
