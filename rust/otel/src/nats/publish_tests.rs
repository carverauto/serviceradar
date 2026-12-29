use crate::nats::chunker::{MAX_PROTO_PUBLISH_BYTES, split_logs_request};
use crate::nats::msg_id::{MSG_ID_BUF_LEN, format_chunk_msg_id};
use crate::nats::publish::log_chunk_device_ids;
use crate::opentelemetry::proto::collector::logs::v1::ExportLogsServiceRequest;
use crate::opentelemetry::proto::common::v1::{AnyValue, KeyValue, any_value};
use crate::opentelemetry::proto::logs::v1::{LogRecord, ResourceLogs, ScopeLogs};
use crate::output::DEVICE_ID_ATTRIBUTE;
use prost::Message;

fn msg_id_str(
    signal: &str,
    subject: &str,
    identity: Option<&str>,
    payload: &[u8],
    index: usize,
) -> String {
    let mut buf = [0u8; MSG_ID_BUF_LEN];
    let bytes = format_chunk_msg_id(signal, subject, identity, payload, index, &mut buf);
    std::str::from_utf8(bytes).expect("ascii msg id").to_owned()
}

fn make_log_request_with_device(device_id: &str) -> ExportLogsServiceRequest {
    ExportLogsServiceRequest {
        resource_logs: vec![ResourceLogs {
            scope_logs: vec![ScopeLogs {
                log_records: vec![LogRecord {
                    attributes: vec![KeyValue {
                        key: DEVICE_ID_ATTRIBUTE.to_owned(),
                        value: Some(AnyValue {
                            value: Some(any_value::Value::StringValue(device_id.to_owned())),
                        }),
                    }],
                    ..Default::default()
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
    }
}

#[test]
fn same_chunk_gets_the_same_id_on_every_attempt() {
    let first = msg_id_str("logs", "otel.logs", Some("tenant-a"), b"chunk-1", 0);
    let retry = msg_id_str("logs", "otel.logs", Some("tenant-a"), b"chunk-1", 0);
    assert_eq!(first, retry);
    assert!(first.starts_with("otel-logs-"));
    assert_eq!(first.len(), "otel-logs-".len() + 32);
}

#[test]
fn distinct_chunks_get_distinct_ids() {
    let base = msg_id_str("logs", "otel.logs", None, b"chunk-1", 0);
    assert_ne!(base, msg_id_str("logs", "otel.logs", None, b"chunk-2", 0));
    assert_ne!(base, msg_id_str("logs", "otel.other", None, b"chunk-1", 0));
    assert_ne!(
        base,
        msg_id_str("logs", "otel.logs", Some("t"), b"chunk-1", 0)
    );
    assert_ne!(base, msg_id_str("traces", "otel.logs", None, b"chunk-1", 0));
}

#[test]
fn derived_and_raw_metrics_use_distinct_tokens() {
    let derived = msg_id_str("derived_metrics", "otel.metrics", None, b"x", 0);
    let raw = msg_id_str("raw_metrics", "otel.metrics", None, b"x", 0);
    assert_ne!(derived, raw);
}

#[test]
fn resplit_chunks_of_a_retried_export_keep_their_msg_ids() {
    let mut request = make_log_request_with_device(&"x".repeat(MAX_PROTO_PUBLISH_BYTES / 2 + 1));
    let records = &mut request.resource_logs[0].scope_logs[0].log_records;
    records.push(records[0].clone());
    let ids_for_attempt = || {
        let (chunks, _) = split_logs_request(&request, MAX_PROTO_PUBLISH_BYTES);
        assert_eq!(chunks.len(), 2);
        assert_eq!(chunks[0].encode_to_vec(), chunks[1].encode_to_vec());
        chunks
            .iter()
            .enumerate()
            .map(|(index, chunk)| {
                msg_id_str(
                    "logs",
                    "otel.logs",
                    Some("tenant-a"),
                    &chunk.encode_to_vec(),
                    index,
                )
            })
            .collect::<Vec<_>>()
    };
    let first = ids_for_attempt();
    assert_eq!(first.len(), 2);
    assert_ne!(first[0], first[1]);
    assert_eq!(first, ids_for_attempt());
}

#[test]
fn log_chunk_device_ids_extracts_from_record_attribute() {
    let chunk = make_log_request_with_device("dev-abc");
    assert_eq!(log_chunk_device_ids(&chunk), vec!["dev-abc"]);
}

#[test]
fn log_chunk_device_ids_deduplicates_across_records() {
    let chunk = ExportLogsServiceRequest {
        resource_logs: vec![ResourceLogs {
            scope_logs: vec![ScopeLogs {
                log_records: vec![
                    LogRecord {
                        attributes: vec![KeyValue {
                            key: DEVICE_ID_ATTRIBUTE.to_owned(),
                            value: Some(AnyValue {
                                value: Some(any_value::Value::StringValue("dev-abc".to_owned())),
                            }),
                        }],
                        ..Default::default()
                    },
                    LogRecord {
                        attributes: vec![KeyValue {
                            key: DEVICE_ID_ATTRIBUTE.to_owned(),
                            value: Some(AnyValue {
                                value: Some(any_value::Value::StringValue("dev-abc".to_owned())),
                            }),
                        }],
                        ..Default::default()
                    },
                ],
                ..Default::default()
            }],
            ..Default::default()
        }],
    };
    assert_eq!(log_chunk_device_ids(&chunk), vec!["dev-abc"]);
}

#[test]
fn log_chunk_device_ids_empty_when_no_attribute() {
    let chunk = ExportLogsServiceRequest {
        resource_logs: vec![ResourceLogs {
            scope_logs: vec![ScopeLogs {
                log_records: vec![LogRecord {
                    attributes: vec![KeyValue {
                        key: "some.other.attr".to_owned(),
                        value: Some(AnyValue {
                            value: Some(any_value::Value::StringValue("val".to_owned())),
                        }),
                    }],
                    ..Default::default()
                }],
                ..Default::default()
            }],
            ..Default::default()
        }],
    };
    assert!(log_chunk_device_ids(&chunk).is_empty());
}
