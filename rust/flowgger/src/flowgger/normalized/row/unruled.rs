//! Move decoded strings directly into OTLP when there is no Zen work.
//! Keep the decoder's transport provenance separate from sender-supplied fields.

use super::any_value::Value as Field;
use super::*;
use crate::flowgger::record::{Record, SDValue};

fn clean(text: String) -> String {
    if text.as_bytes().contains(&0) {
        without_nul(&text)
    } else {
        text
    }
}

fn entry(key: &str, value: Field) -> KeyValue {
    KeyValue {
        key: key.to_owned(),
        value: Some(AnyValue { value: Some(value) }),
    }
}

pub(in crate::flowgger::normalized) fn unruled(
    record: Record,
    partition: &str,
    received: u64,
) -> ResourceLogs {
    let mut attributes = Vec::with_capacity(7);
    let mut format = None;
    let mut fallback = false;
    for field in record.sd.into_iter().flatten().flat_map(|sd| sd.pairs) {
        match (field.0.as_str(), field.1) {
            ("_syslog_format", SDValue::String(value)) => format = Some(value),
            ("_syslog_parse_fallback", SDValue::Bool(value)) => fallback = value,
            _ => {}
        }
    }
    let sender = if (-1.0e10..1.0e10).contains(&record.ts) {
        (record.ts * 1e6).round() as i128 * 1000
    } else {
        i128::from(received)
    };
    let time_unix_nano =
        checked_sender_time(sender, format.as_deref(), received).unwrap_or_else(|original| {
            if let Some(value) = original {
                attributes.push(entry("_syslog_original_timestamp", Field::String(value)));
            }
            attributes.push(entry("_syslog_timestamp_fallback", Field::Bool(true)));
            received
        });
    if let Some(addr) = record.remote_addr {
        if let Some(ip) = address(&addr) {
            attributes.push(entry(
                "serviceradar.column.source_ip",
                Field::String(ip.to_owned()),
            ));
        }
        attributes.push(entry(
            "_remote_addr",
            Field::String(clean(format!("{partition}:{addr}"))),
        ));
    }
    if let Some(format) = format {
        attributes.push(entry("_syslog_format", Field::String(clean(format))));
    }
    if fallback {
        attributes.push(entry("_syslog_parse_fallback", Field::Bool(true)));
    }
    let service = record.appname.unwrap_or_else(|| {
        if record.hostname.is_empty() {
            "unknown".into()
        } else {
            record.hostname
        }
    });
    attributes.push(entry(
        "serviceradar.column.service_name",
        Field::String(clean(service)),
    ));
    // Match the rule mapper's deterministic ordering, including in golden fixtures.
    attributes.sort_unstable_by(|a, b| a.key.cmp(&b.key));
    let (text, number) = record
        .severity
        .map_or(("", 0), |n| level_name(Some(i64::from(n)), None));
    let log = LogRecord {
        time_unix_nano,
        observed_time_unix_nano: received,
        severity_number: number as i32,
        severity_text: text.to_owned(),
        body: Some(AnyValue {
            value: Some(Field::String(clean(
                record.msg.unwrap_or_else(|| "-".into()),
            ))),
        }),
        attributes,
        ..Default::default()
    };
    ResourceLogs {
        resource: None,
        scope_logs: vec![ScopeLogs {
            scope: None,
            log_records: vec![log],
        }],
    }
}
