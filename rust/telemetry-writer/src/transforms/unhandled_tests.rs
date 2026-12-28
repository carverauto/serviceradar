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

//! Tests for structured logging on `EdgeRecordQuarantine` and `Default` datasets.

use std::fmt;
use std::sync::{Arc, Mutex};

use snapshot_client::SnapshotRegistry;
use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::{Event, Level, Metadata, Subscriber};

use crate::arena::ScratchArena;
use crate::tables::DatasetId;
use crate::transforms::{
    MessageView, TransformContext, TransformOutcome, TransformOutputs, dispatch_dataset,
};

#[derive(Clone, Debug)]
struct CapturedEvent {
    level: Level,
    message: String,
    fields: Vec<(String, String)>,
}

#[derive(Default)]
struct CaptureVisitor {
    message: String,
    fields: Vec<(String, String)>,
}

impl Visit for CaptureVisitor {
    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        let val = format!("{value:?}");
        if field.name() == "message" {
            self.message = val;
        } else {
            self.fields.push((field.name().to_owned(), val));
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "message" {
            self.message = value.to_owned();
        } else {
            self.fields
                .push((field.name().to_owned(), value.to_owned()));
        }
    }

    fn record_u64(&mut self, field: &Field, value: u64) {
        self.fields
            .push((field.name().to_owned(), value.to_string()));
    }
}

struct CaptureSubscriber(Arc<Mutex<Vec<CapturedEvent>>>);

impl Subscriber for CaptureSubscriber {
    fn enabled(&self, _: &Metadata<'_>) -> bool {
        true
    }
    fn new_span(&self, _: &Attributes<'_>) -> Id {
        Id::from_u64(1)
    }
    fn record(&self, _: &Id, _: &Record<'_>) {}
    fn record_follows_from(&self, _: &Id, _: &Id) {}
    fn event(&self, event: &Event<'_>) {
        let mut visitor = CaptureVisitor::default();
        event.record(&mut visitor);
        self.0.lock().unwrap().push(CapturedEvent {
            level: *event.metadata().level(),
            message: visitor.message,
            fields: visitor.fields,
        });
    }
    fn enter(&self, _: &Id) {}
    fn exit(&self, _: &Id) {}
}

fn field_val<'a>(event: &'a CapturedEvent, name: &str) -> Option<&'a str> {
    event
        .fields
        .iter()
        .find(|(k, _)| k == name)
        .map(|(_, v)| v.as_str())
}

fn push_len_delim(out: &mut Vec<u8>, field_num: u8, bytes: &[u8]) {
    out.push((field_num << 3) | 2);
    out.push(bytes.len() as u8);
    out.extend_from_slice(bytes);
}

fn push_varint(out: &mut Vec<u8>, field_num: u8, value: u64) {
    out.push(field_num << 3);
    out.push(value as u8);
}

fn build_test_edge_record() -> Vec<u8> {
    let mut rec = Vec::new();
    let event_id: [u8; 16] = [
        0x01, 0x9b, 0x10, 0x00, 0x00, 0x00, 0x70, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x01,
    ];
    push_len_delim(&mut rec, 1, &event_id);

    let mut contract = Vec::new();
    push_len_delim(&mut contract, 1, b"serviceradar.sweep.observation");
    push_varint(&mut contract, 2, 1);
    push_len_delim(&mut rec, 7, &contract);

    let mut producer = Vec::new();
    push_len_delim(&mut producer, 2, b"agent-quarantine-01");
    push_len_delim(&mut rec, 8, &producer);

    let mut capability = Vec::new();
    push_len_delim(&mut capability, 3, &[0xde, 0xad, 0xbe, 0xef]);
    push_len_delim(&mut rec, 12, &capability);

    rec
}

fn base_msg<'a>(stream: &'a str, subject: &'a str, seq: u64, payload: &'a [u8]) -> MessageView<'a> {
    MessageView {
        subject,
        payload,
        nats_msg_id: None,
        stream,
        stream_seq: seq,
        ingest_identity: "",
        ingest_agent_id: "",
        ingest_partition: "",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: 1_750_000_000_000_000,
    }
}

#[test]
fn quarantine_and_default_datasets_emit_structured_logs() {
    let reg = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &reg,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut arena = ScratchArena::with_defaults();
    let mut out = TransformOutputs::default();
    let events = Arc::new(Mutex::new(Vec::new()));
    let subscriber = CaptureSubscriber(Arc::clone(&events));

    let edge_bytes = build_test_edge_record();
    let json_quarantine = br#"{"event_id":"evt-q-1","origin_principal_id":"agent-q-2","production_issuer_key_id":"cafebabe","reason":"revoked_issuer"}"#;

    tracing::subscriber::with_default(subscriber, || {
        // 1. Protobuf EdgeRecordV1 quarantine record.
        let res = dispatch_dataset(
            DatasetId::EdgeRecordQuarantine,
            &base_msg(
                "EDGE_QUARANTINE",
                "telemetry.edge-record-quarantine.v1",
                42,
                &edge_bytes,
            ),
            &ctx,
            &mut arena,
            &mut [],
            &mut out,
        )
        .unwrap();
        assert_eq!(res, TransformOutcome::AckUnstored);

        // 2. JSON quarantine payload.
        let res = dispatch_dataset(
            DatasetId::EdgeRecordQuarantine,
            &base_msg(
                "EDGE_QUARANTINE",
                "telemetry.edge-record-quarantine.v1",
                43,
                json_quarantine,
            ),
            &ctx,
            &mut arena,
            &mut [],
            &mut out,
        )
        .unwrap();
        assert_eq!(res, TransformOutcome::AckUnstored);

        // 3. Unexpected Default subject -> WARN.
        let res = dispatch_dataset(
            DatasetId::Default,
            &base_msg("EVENTS", "unexpected.test.topic", 99, b"hello"),
            &ctx,
            &mut arena,
            &mut [],
            &mut out,
        )
        .unwrap();
        assert_eq!(res, TransformOutcome::AckUnstored);

        // 4. Expected ignored Default subject -> DEBUG (not WARN).
        let res = dispatch_dataset(
            DatasetId::Default,
            &base_msg("LOGS", "logs.otel", 100, b"ignored"),
            &ctx,
            &mut arena,
            &mut [],
            &mut out,
        )
        .unwrap();
        assert_eq!(res, TransformOutcome::AckUnstored);
    });

    let captured = events.lock().unwrap();
    assert_eq!(captured.len(), 4);

    assert_eq!(captured[0].level, Level::WARN);
    assert_eq!(
        captured[0].message,
        "edge record held in security quarantine"
    );
    assert_eq!(field_val(&captured[0], "stream"), Some("EDGE_QUARANTINE"));
    assert_eq!(
        field_val(&captured[0], "subject"),
        Some("telemetry.edge-record-quarantine.v1")
    );
    assert_eq!(field_val(&captured[0], "sequence"), Some("42"));
    assert_eq!(
        field_val(&captured[0], "payload_bytes"),
        Some(edge_bytes.len().to_string()).as_deref()
    );
    assert_eq!(
        field_val(&captured[0], "event_id"),
        Some("019b1000-0000-7000-8000-000000000001")
    );
    assert_eq!(
        field_val(&captured[0], "origin_principal_id"),
        Some("agent-quarantine-01")
    );
    assert_eq!(
        field_val(&captured[0], "production_issuer_key_id"),
        Some("deadbeef")
    );
    assert!(field_val(&captured[0], "record_sha256").is_some_and(|s| s.len() == 64));

    assert_eq!(captured[1].level, Level::WARN);
    assert_eq!(
        captured[1].message,
        "edge record held in security quarantine"
    );
    assert_eq!(field_val(&captured[1], "event_id"), Some("evt-q-1"));
    assert_eq!(
        field_val(&captured[1], "origin_principal_id"),
        Some("agent-q-2")
    );
    assert_eq!(
        field_val(&captured[1], "production_issuer_key_id"),
        Some("cafebabe")
    );
    assert_eq!(field_val(&captured[1], "reason"), Some("revoked_issuer"));

    assert_eq!(captured[2].level, Level::WARN);
    assert_eq!(
        captured[2].message,
        "default transform received unexpected unhandled message"
    );
    assert_eq!(field_val(&captured[2], "stream"), Some("EVENTS"));
    assert_eq!(
        field_val(&captured[2], "subject"),
        Some("unexpected.test.topic")
    );
    assert_eq!(field_val(&captured[2], "sequence"), Some("99"));
    assert_eq!(field_val(&captured[2], "payload_bytes"), Some("5"));

    assert_eq!(captured[3].level, Level::DEBUG);
    assert_eq!(
        captured[3].message,
        "default transform skipped expected ignored subject"
    );
    assert_eq!(field_val(&captured[3], "subject"), Some("logs.otel"));
}
