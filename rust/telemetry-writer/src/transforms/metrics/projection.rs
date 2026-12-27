use super::{BatchHeader, MetricFailure, TagSet, write_merged_tags_json};
use std::fmt::Write;

#[allow(clippy::too_many_arguments)]
pub(super) fn metadata<'a>(
    meta: &mut TagSet<'a>,
    dst: &mut String,
    header: &BatchHeader<'a>,
    kind: u64,
    temporality: u64,
    monotonic: bool,
    width: Option<i32>,
    raw: &'a str,
    raw_type: u64,
    start: u64,
    reset: &'a str,
) -> Result<(), MetricFailure> {
    for (key, value) in [
        ("schema", "serviceradar.metric.v1"),
        (
            "kind",
            match kind {
                1 => "gauge",
                2 => "sum",
                3 => "histogram",
                _ => "",
            },
        ),
        (
            "temporality",
            match temporality {
                1 => "delta",
                2 => "cumulative",
                _ => "",
            },
        ),
        ("ingress_id", header.ingress_id),
        ("raw_value", raw),
        (
            "raw_value_type",
            match raw_type {
                1 => "double",
                2 => "int64",
                3 => "uint64",
                4 => "bool",
                5 => "string",
                _ => "",
            },
        ),
        ("reset_anchor", reset),
    ] {
        if !meta.add_default(key, value) {
            return Err(MetricFailure::TagLimit);
        }
    }
    write_merged_tags_json(meta.as_slice(), dst);
    dst.pop();
    let missing = |key| !meta.as_slice().iter().any(|(k, _)| *k == key);
    if missing("is_monotonic") {
        write!(dst, r#","is_monotonic":{monotonic}"#).unwrap();
    }
    for (key, value) in [
        ("counter_width", width.unwrap_or_default() as u64),
        ("ingress_timestamp_unix_nano", header.ingress_ns),
        ("start_time_unix_nano", start),
    ] {
        if value > 0 && missing(key) {
            write!(dst, r#","{key}":{value}"#).unwrap();
        }
    }
    dst.push('}');
    Ok(())
}
