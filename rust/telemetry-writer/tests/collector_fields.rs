// Licensed under the Apache License, Version 2.0

//! Real SDK frames and an OTLP golden shared with the Core projector tests.
use addon_sdk::ocsf_event_record;
use hegel::{TestCase, generators as gs};
use serde_json::{Value, json};
use serviceradar_telemetry_proto::state_input::Payload;
use serviceradar_telemetry_writer::alloc_guard::{AllocGuard, sealed};
use serviceradar_telemetry_writer::arena::{ScratchArena, SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::tables::{DatasetId, TableId};
use serviceradar_telemetry_writer::transforms::{
    MessageView, TransformContext, TransformOutcome, TransformOutputs, dispatch_dataset,
};
use snapshot_client::SnapshotRegistry;

#[global_allocator]
static ALLOC: AllocGuard = AllocGuard;

fn dns(unmapped: Value) -> Value {
    json!({
        "id":"019bc18c-0a00-7000-8000-000000000010", "time": "2026-01-15T12:00:00.123456Z",
        "class_uid":4003, "category_uid":4, "activity_id":1, "type_uid":400301, "severity_id":1,
        "message":"query host.example.org", "unmapped":unmapped,
        "metadata":{"service_radar":{"agent_id":"synthetic-agent"}}
    })
}

fn frame(value: &Value) -> Vec<u8> {
    ocsf_event_record("synthetic", 1, 2, value.as_object().unwrap().clone()).payload
}

fn log() -> Vec<u8> {
    // ServiceRadar.Ingestion.TelemetryForwardingTest pins the same synthetic bytes.
    hex::decode(concat!(
        "0a5c0a1b0a190a0c736572766963652e6e616d6512090a076578616d706c65",
        "123d0a00123909c0d4436cba3f491810091a04494e464f2a0f0a0d73796e74",
        "6865746963206c6f67320c0a06636163686564120210005900021d80ba3f4918"
    ))
    .unwrap()
}

struct Projector {
    snapshots: SnapshotRegistry,
    scratch: ScratchArena,
    sinks: Vec<TableRowSink>,
    outputs: TransformOutputs,
    warehouse: bool,
}

impl Projector {
    fn new(format: SinkFormat) -> Self {
        Self {
            snapshots: SnapshotRegistry::new(),
            scratch: ScratchArena::with_defaults(),
            sinks: TableId::ALL
                .iter()
                .map(|&id| TableRowSink::new(id, format, 4096, 8))
                .collect(),
            outputs: TransformOutputs::with_capacity(8),
            warehouse: !matches!(format, SinkFormat::CnpgBinaryCopy),
        }
    }

    fn project(&mut self, dataset: DatasetId, subject: &str, payload: &[u8]) -> TransformOutcome {
        self.scratch.reset_scratch();
        self.sinks.iter_mut().for_each(TableRowSink::clear_reuse);
        self.outputs.clear();
        let msg = MessageView {
            subject,
            payload,
            nats_msg_id: None,
            stream: if dataset == DatasetId::Logs {
                "LOGS"
            } else {
                "EVENTS"
            },
            stream_seq: 7,
            ingest_identity: "agent:synthetic",
            ingest_agent_id: "synthetic-agent",
            ingest_partition: "default",
            log_schema: None,
            content_type: None,
            otlp_signal: None,
            leaf_source: None,
            late_admission_grant: None,
            edge_transport_provenance: None,
            reply_to: None,
            ruleset_id: None,
            received_at_us: 1_750_000_000_000_000,
        };
        let ctx = TransformContext {
            snapshots: &self.snapshots,
            starrocks_enabled: self.warehouse,
            msg_idx: 0,
        };
        dispatch_dataset(
            dataset,
            &msg,
            &ctx,
            &mut self.scratch,
            &mut self.sinks,
            &mut self.outputs,
        )
        .unwrap()
    }

    fn row(&self, table: TableId) -> Value {
        let sink = &self.sinks[table.index()];
        assert_eq!(sink.row_count(), 1);
        serde_json::from_slice(sink.bytes()).unwrap()
    }
}

#[hegel::test]
fn sdk_to_ocsf_row_preserves_nested_values(tc: TestCase) {
    let counter = tc.draw(gs::integers::<i64>());
    let list = tc.draw(gs::vecs(gs::integers::<u32>()).max_size(24));
    let value = dns(
        json!({"counter":counter, "path":list, "values":[false, -1.25, null, {}, [], "a\"b\n"]}),
    );
    let bytes = frame(&value);
    let mut p = Projector::new(SinkFormat::StarRocksNdJson);
    for (dataset, subject) in [
        (DatasetId::Events, "events.ocsf.collector.v1"),
        (DatasetId::Events, "events.v1.b001.ocsf.collector.v1"),
        (DatasetId::PowerDns, "pdns.ocsf.v1.b031.example"),
    ] {
        assert_eq!(
            p.project(dataset, subject, &bytes),
            TransformOutcome::Stored
        );
        let row = p.row(TableId::Events);
        let restored: Value = serde_json::from_str(row["raw_data"].as_str().unwrap()).unwrap();
        assert_eq!(restored, value);
        assert_eq!(row["class_uid"], 4003);
    }
}

#[test]
fn otlp_export_keeps_body_service_and_attributes() {
    let mut p = Projector::new(SinkFormat::StarRocksNdJson);
    for subject in ["logs.otel.addon", "logs.v1.b000.otel.plugin"] {
        assert_eq!(
            p.project(DatasetId::Logs, subject, &log()),
            TransformOutcome::Stored
        );
        let row = p.row(TableId::Logs);
        assert_eq!(row["body"], "synthetic log");
        assert_eq!(row["service_name"], "example");
        assert_eq!(row["severity_number"], 9);
        assert_eq!(row["attributes"]["cached"], false);
    }
}

#[test]
fn edge_verdict_produces_one_typed_prediction() {
    let event = json!({"event_identity":"example","anomaly":{"series_key":"synthetic:cpu","state":"active"},
        "time":"2026-01-15T12:00:00.123456Z","severity":"warning"});
    let mut p = Projector::new(SinkFormat::CnpgBinaryCopy);
    for subject in [
        "signals.analytics.predictions.edge.example",
        "signals.analytics.predictions.v1.b017.edge.example",
    ] {
        assert_eq!(
            p.project(DatasetId::AnalyticsSignals, subject, &frame(&event)),
            TransformOutcome::Stored
        );
        let [input] = p.outputs.state_inputs.as_slice() else {
            panic!("expected one state input")
        };
        let Some(Payload::AnalyticsPredictionInput(pred)) = &input.payload else {
            panic!("wrong payload")
        };
        assert_eq!(pred.series_key, "synthetic:cpu");
        assert_eq!(pred.transition_kind, "active");
        assert_eq!(pred.severity, "warning");
        assert_eq!(input.idempotency_key, "pred:example:EVENTS:7");
        assert_eq!(
            input.block,
            u32::from(serviceradar_telemetry_proto::block_for_key("synthetic:cpu"))
        );
        assert_eq!(pred.observed_at_ns, 1_768_478_400_123_456_000);
        assert_eq!(
            serde_json::from_str::<Value>(&pred.payload_json).unwrap(),
            event
        );
        let payload = frame(&event);
        p.outputs.clear();
        assert!(sealed(|| (0..1_000).all(|_| {
            p.project(DatasetId::AnalyticsSignals, subject, &payload) == TransformOutcome::Stored
                && p.outputs.state_inputs.len() == 1
        })));
    }
}

#[test]
fn collector_subjects_reject_text_and_broken_frames_without_writing() {
    let mut p = Projector::new(SinkFormat::CnpgBinaryCopy);
    let event = serde_json::to_vec(&dns(json!({}))).unwrap();
    for (dataset, subject) in [
        (DatasetId::Events, "events.ocsf.collector.v1"),
        (DatasetId::Events, "events.v1.b101.ocsf.collector.v1"),
        (DatasetId::PowerDns, "pdns.ocsf"),
        (DatasetId::PowerDns, "pdns.ocsf.v1.b000.example"),
        (DatasetId::Logs, "logs.otel.addon"),
        (DatasetId::Logs, "logs.v1.b127.otel.plugin"),
        (
            DatasetId::AnalyticsSignals,
            "signals.analytics.predictions.edge.example",
        ),
        (
            DatasetId::AnalyticsSignals,
            "signals.analytics.predictions.v1.b009.edge.example",
        ),
    ] {
        for invalid in [
            &event[..],
            b"\n{\"body\":\"synthetic\"}",
            b"\x0a\x12\x01",
            b"",
        ] {
            let outcome = p.project(dataset, subject, invalid);
            assert!(
                matches!(outcome, TransformOutcome::DeadLetter { .. }),
                "{subject}: {outcome:?}"
            );
            assert!(p.sinks.iter().all(|s| s.row_count() == 0));
            assert!(p.outputs.state_inputs.is_empty());
        }
    }
}

#[test]
fn steady_state_event_and_log_transforms_do_not_allocate() {
    let event = frame(&dns(json!({"cached":false,"labels":["ok",null,5]})));
    let otlp = log();
    for format in [SinkFormat::StarRocksCsv, SinkFormat::CnpgBinaryCopy] {
        let mut p = Projector::new(format);
        for (dataset, subject, bytes, table) in [
            (DatasetId::PowerDns, "pdns.ocsf", &event, TableId::Events),
            (
                DatasetId::Events,
                "events.ocsf.collector.v1",
                &event,
                TableId::Events,
            ),
            (DatasetId::Logs, "logs.otel.plugin", &otlp, TableId::Logs),
        ] {
            assert_eq!(p.project(dataset, subject, bytes), TransformOutcome::Stored);
            assert_eq!(p.sinks[table.index()].row_count(), 1);
            // Warm the return side of the state-input pool as well as the writer.
            p.outputs.clear();
            let all_ok = sealed(|| {
                (0..1_000).all(|_| {
                    p.project(dataset, subject, bytes) == TransformOutcome::Stored
                        && p.sinks[table.index()].row_count() == 1
                })
            });
            assert!(all_ok);
        }
    }
}
