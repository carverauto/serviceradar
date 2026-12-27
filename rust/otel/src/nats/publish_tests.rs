use crate::opentelemetry::proto::collector::logs::v1::ExportLogsServiceRequest;
use crate::opentelemetry::proto::common::v1::{AnyValue, KeyValue, any_value};
use crate::opentelemetry::proto::logs::v1::{LogRecord, ResourceLogs, ScopeLogs};

use super::*;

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
fn build_headers_stamps_ingest_identity() {
    let headers = build_headers("logs", Some("tenant-a"), &[]);
    assert_eq!(
        headers.get(INGEST_IDENTITY_HEADER).map(|v| v.as_str()),
        Some("tenant-a")
    );
    assert_eq!(headers.get("Sr-Otlp-Signal").unwrap().as_str(), "logs");
    assert_eq!(headers.get("Content-Type").unwrap().as_str(), "application/x-protobuf");
    assert!(headers.get(SR_DEVICE_ID_HEADER).is_none());
}

#[test]
fn build_headers_stamps_device_id() {
    let ids = vec!["dev-abc".to_owned()];
    let headers = build_headers("logs", None, &ids);
    assert_eq!(
        headers.get(SR_DEVICE_ID_HEADER).map(|v| v.as_str()),
        Some("dev-abc")
    );
    assert!(headers.get(INGEST_IDENTITY_HEADER).is_none());
}

#[test]
fn build_headers_stamps_both_when_present() {
    let ids = vec!["dev-xyz".to_owned()];
    let headers = build_headers("logs", Some("tenant-b"), &ids);
    assert_eq!(
        headers.get(INGEST_IDENTITY_HEADER).map(|v| v.as_str()),
        Some("tenant-b")
    );
    assert_eq!(
        headers.get(SR_DEVICE_ID_HEADER).map(|v| v.as_str()),
        Some("dev-xyz")
    );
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
            .enumerate().map(|(index, chunk)| {
                let mut headers = build_headers("logs", Some("tenant-a"), &log_chunk_device_ids(chunk));
                ensure_msg_id_header(&mut headers, "logs", "otel.logs", &chunk.encode_to_vec(), index);
                headers
                    .get(super::super::msg_id::NATS_MSG_ID_HEADER)
                    .map(|v| v.as_str().to_owned())
                    .expect("msg id")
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
                                value: Some(any_value::Value::StringValue(
                                    "dev-abc".to_owned(),
                                )),
                            }),
                        }],
                        ..Default::default()
                    },
                    LogRecord {
                        attributes: vec![KeyValue {
                            key: DEVICE_ID_ATTRIBUTE.to_owned(),
                            value: Some(AnyValue {
                                value: Some(any_value::Value::StringValue(
                                    "dev-abc".to_owned(),
                                )),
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
