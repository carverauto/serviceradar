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

use std::hint::black_box;
use std::time::{Duration, Instant};

use prost::Message;
use serviceradar_telemetry_proto::{Candidate, StateFamily, StateInput};
use serviceradar_telemetry_writer::{sealed, worker::PendingPublishQueue};

#[test]
fn each_store_commit_releases_exactly_its_source_without_allocating() {
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let candidates: Vec<_> = (0..4096u32)
        .map(|id| {
            let candidate = Candidate {
                candidate_id: id.to_be_bytes().repeat(4),
                rule_id: "example".into(),
                group_key: format!("host{id:04}.example.com"),
                truncated_to_reference: true,
                ..Default::default()
            };
            let bytes = candidate.encode_to_vec();
            let header = hex::encode(&candidate.candidate_id);
            (candidate, bytes, header)
        })
        .collect();
    let mut cycle = || {
        let now = Instant::now();
        for (id, (candidate, _, _)) in candidates.iter().enumerate() {
            queue.enqueue_candidate(id as u32, candidate, true, now);
            assert!(black_box(&mut queue).pop_due(now).is_none());
        }
        for (id, (_, bytes, header)) in candidates.iter().enumerate().rev() {
            assert!(!queue.has_due(now));
            queue.release_deferred_publications(id as u32);
            let item = queue.pop_due(now).expect("committed candidate");
            assert_eq!(item.msg_idx, id as u32);
            assert_eq!(item.subject, "alerts.candidates.v1.b000.v0000");
            assert_eq!(&item.msg_id, header);
            assert_eq!(&item.encoded, bytes);
            queue.complete(item);
        }
        assert!(queue.is_empty());
    };
    cycle();
    sealed(cycle);
}

#[test]
fn inline_candidates_and_ordered_state_reuse_slots_after_ack() {
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let candidate = Candidate {
        candidate_id: vec![0xab; 16],
        rule_id: "example".into(),
        group_key: "example.com".into(),
        ..Default::default()
    };
    let input = StateInput {
        family: StateFamily::ServiceCatalog as i32,
        idempotency_key: "example-service".into(),
        block: 7,
        ..Default::default()
    };
    let bytes = input.encode_to_vec();
    let mut cycle = || {
        let now = Instant::now();
        queue.enqueue_candidate(1, &candidate, false, now);
        let item = queue.pop_due(now).unwrap();
        assert_eq!(item.msg_id, "abababababababababababababababab");
        queue.complete(item);
        for id in 2..5 {
            queue.enqueue_state(id, &input, false, now);
        }
        for id in 2..5 {
            let item = queue.pop_due(now).unwrap();
            assert_eq!(item.msg_idx, id);
            assert_eq!(item.subject, "state.v1.service_catalog.b007");
            assert_eq!(item.msg_id, "example-service");
            assert_eq!(item.encoded, bytes);
            assert!(!queue.has_due(now));
            queue.complete(item);
        }
        assert!(queue.is_empty());
    };
    cycle();
    sealed(cycle);
}


#[test]
fn matching_metric_batch_reuses_buffers_through_queue_handoff() {
    use super::{MessageView, ScratchArena, SinkFormat, TransformContext, TransformOutcome,
        TransformOutputs, SYNTHETIC_TS_MICROS, build_metric_batch_payload, build_synthetic_snapshots,
        dispatch_dataset, prealloc_sinks, DatasetId};

    let payload = build_metric_batch_payload(300, 0);
    let msg = MessageView {
        subject: "metrics.sysmon",
        payload: &payload,
        nats_msg_id: Some("00000000-0000-4000-8000-000000000003"),
        stream: "METRICS",
        stream_seq: 3,
        ingest_identity: "agent-example-01",
        ingest_agent_id: "agent-example-01",
        ingest_partition: "default",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None, ruleset_id: None,
        received_at_us: SYNTHETIC_TS_MICROS,
    };
    let ctx = TransformContext {
        snapshots: &build_synthetic_snapshots(),
        starrocks_enabled: true,
        msg_idx: 1,
    };
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let mut outputs = TransformOutputs::with_capacity(256);
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = prealloc_sinks(SinkFormat::StarRocksCsv);
    let mut cycle = || {
        let result = dispatch_dataset(DatasetId::Metrics, &msg, &ctx, &mut arena,
            &mut sinks, &mut outputs).unwrap();
        assert_eq!(result, TransformOutcome::Stored);
        assert_eq!(outputs.candidates.len(), 300);
        let now = Instant::now();
        queue.stage_outputs(1, true, &mut outputs);
        queue.fill(&mut outputs, now);
        assert!(outputs.is_empty());
        let mut matches = 0;
        while let Some(item) = queue.pop_due(now) {
            if item.subject.starts_with("alerts.candidates.") {
                matches += 1;
            }
            queue.complete(item);
        }
        assert_eq!(matches, 300);
        assert!(queue.is_empty());
        for sink in &mut sinks {
            sink.clear_reuse();
        }
        arena.reset_scratch();
    };
    for _ in 0..4 {
        cycle();
    }
    sealed(|| {
        for _ in 0..4 {
            cycle();
        }
    });
}

#[test]
fn mtr_broadcast_handoff_reuses_summary_slots() {
    use super::{DatasetId, MessageView, ScratchArena, SinkFormat, TableCoalescer, TableId,
        TransformContext, TransformOutcome, TransformOutputs, SYNTHETIC_TS_MICROS,
        build_synthetic_snapshots, dispatch_dataset, handoff_sinks_to_coalescers, prealloc_sinks};

    let msg = MessageView {
        subject: "mtr.results.icmp",
        payload: br#"{
            "payload":{"target":"example.com","trace":{"target_ip":"192.0.2.1",
                "timestamp":"2025-05-01T12:00:00Z","target_reached":true,"hops":[]}},
            "broadcast":{"command_id":"example-command","target":"example.com","agent_id":"example-agent"},
            "status":{"agent_id":"example-agent","partition":"default"}
        }"#,
        nats_msg_id: None,
        stream: "MTR",
        stream_seq: 1,
        ingest_identity: "example-agent",
        ingest_agent_id: "example-agent",
        ingest_partition: "default",
        log_schema: None,
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None,
        ruleset_id: None,
        received_at_us: SYNTHETIC_TS_MICROS,
    };
    let snapshots = build_synthetic_snapshots();
    let mut arena = ScratchArena::with_defaults();
    let mut outputs = TransformOutputs::default();
    for format in [SinkFormat::StarRocksCsv, SinkFormat::CnpgBinaryCopy] {
        let ctx = TransformContext {
            snapshots: &snapshots,
            starrocks_enabled: format == SinkFormat::StarRocksCsv,
            msg_idx: 1,
        };
        let mut sinks = prealloc_sinks(format);
        let mut tables: Vec<_> = TableId::ALL.iter()
            .map(|&t| TableCoalescer::with_capacity(t, format, 16384, 16)).collect();
        for idx in 0..16 {
            let outcome = dispatch_dataset(DatasetId::Mtr, &msg, &ctx, &mut arena,
                &mut sinks, &mut outputs).unwrap();
            assert_eq!(outcome, TransformOutcome::Stored);
            assert!(outputs.state_inputs.iter().any(|input| matches!(&input.payload,
                Some(serviceradar_telemetry_proto::state_input::Payload::MtrPathObservation(_)))));
            sealed(|| handoff_sinks_to_coalescers(DatasetId::Mtr, idx, &mut sinks,
                &mut tables, &mut outputs, Instant::now()));
            outputs.clear();
            arena.reset_scratch();
        }
        let batch = tables[TableId::MtrTraces.index()].take_batch().unwrap();
        let json = batch.summary.to_json(16, None, None);
        let summary: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(summary["commands"].as_array().unwrap().len(), 16);
        assert_eq!(summary["commands"][15]["command_id"], "example-command");
    }
}

#[test]
fn large_inline_log_reuses_projection_and_encoded_buffers_after_ack() {
    use super::{MessageView, ScratchArena, SinkFormat, TransformContext, TransformOutcome,
        TransformOutputs, SYNTHETIC_TS_MICROS, build_otlp_logs_payload, payloads::snapshots_with_settings,
        dispatch_dataset, prealloc_sinks, DatasetId};

    let body = format!("accepted connection {}", "x".repeat(8192));
    let payload = build_otlp_logs_payload("sýslog.example.com", &body, "192.0.2.1");
    let msg = MessageView {
        subject: "logs.normalized.syslog",
        payload: &payload,
        nats_msg_id: Some("00000000-0000-4000-8000-000000000003"),
        stream: "LOGS",
        stream_seq: 3,
        ingest_identity: "agent-example-01",
        ingest_agent_id: "agent-example-01",
        ingest_partition: "default",
        log_schema: Some("otlp-normalized-v1"),
        content_type: None,
        otlp_signal: None,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        reply_to: None, ruleset_id: None,
        received_at_us: SYNTHETIC_TS_MICROS,
    };
    let ctx = TransformContext {
        snapshots: &snapshots_with_settings(br#"{"candidate_inline_max_bytes":32768}"#),
        starrocks_enabled: true,
        msg_idx: 1,
    };
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let mut outputs = TransformOutputs::with_capacity(256);
    let mut arena = ScratchArena::with_defaults();
    let mut sinks = prealloc_sinks(SinkFormat::StarRocksCsv);
    let mut cycle = || {
        let result = dispatch_dataset(DatasetId::Logs, &msg, &ctx, &mut arena,
            &mut sinks, &mut outputs).unwrap();
        assert_eq!(result, TransformOutcome::Stored);
        assert_eq!(outputs.candidates.len(), 1);
        assert!(outputs.candidates[0].inline_payload_json.contains(body.as_str()));
        let now = Instant::now();
        queue.enqueue_candidate(1, &outputs.candidates[0], false, now);
        outputs.clear();
        let item = queue.pop_due(now).expect("inline candidate");
        assert!(item.subject.starts_with("alerts.candidates."));
        assert!(item.encoded.len() > 8192);
        queue.complete(item);
        assert!(queue.is_empty());
        for sink in &mut sinks {
            sink.clear_reuse();
        }
        arena.reset_scratch();
    };
    for _ in 0..4 {
        cycle();
    }
    sealed(|| {
        for _ in 0..4 {
            cycle();
        }
    });
}
