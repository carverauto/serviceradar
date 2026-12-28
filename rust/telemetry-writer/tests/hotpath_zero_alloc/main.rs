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
//! Longshore-grade zero-allocation hot-path verification gate.
//!
//! Installs [`AllocGuard`] as the `#[global_allocator]` so any heap `alloc`,
//! `realloc`, or `free` performed on the test thread inside
//! [`alloc_guard::sealed`] aborts the process immediately.
//!
//! All fixtures are strictly synthetic (RFC 5737 IPs, RFC 7042 MACs,
//! `example.com` / `host01.example.com`, synthetic UUIDs).
mod deliveries;
mod payloads;
mod publications;
use std::hint::black_box;
use std::time::Instant;
use bytes::BytesMut;
use serviceradar_telemetry_writer::alloc_guard::{AllocGuard, sealed};
use serviceradar_telemetry_writer::arena::{
    CSV_NULL_LITERAL, ScratchArena, SinkFormat, TableRowSink, write_bool, write_csv_field,
    write_datetime_micros, write_f64, write_i64, write_json_escaped_str, write_u64,
    write_uuid_lower,
};
use serviceradar_telemetry_writer::coalescer::{
    DEFAULT_COALESCER_BYTES, TableCoalescer, handoff_sinks_to_coalescers,
};
use serviceradar_telemetry_writer::tables::{DatasetId, TableId};
use serviceradar_telemetry_writer::transforms::ids::{
    deterministic_uuid_v7, length_prefixed_key_id, otel_span_id_hex, otel_trace_id_hex,
    otlp_attributes_hash_v2, timestamp_ms_from_micros,
};
use serviceradar_telemetry_writer::transforms::{
    LeafSourceInfo, MessageView, TransformContext, TransformOutcome, TransformOutputs,
    dispatch_dataset,
};
use payloads::{
    SYNTHETIC_SPAN_ID, SYNTHETIC_TRACE_ID, SYNTHETIC_TS_MICROS, SYNTHETIC_UUID,
    build_flow_batch_payload, build_flow_message_payload, build_metric_batch_payload,
    build_otel_trace_payload, build_otlp_logs_payload, build_synthetic_snapshots, prealloc_sinks,
};
#[global_allocator]
static ALLOC: AllocGuard = AllocGuard;
const HOTPATH_ITERATIONS: usize = 1_000;
// ---------------------------------------------------------------------------
// Zero-allocation tests
// ---------------------------------------------------------------------------
#[test]
fn arena_formatters_and_ids_zero_alloc_1000_iters() {
    let mut arena = ScratchArena::with_defaults();
    let mut buf = BytesMut::with_capacity(4096);
    let mut csv_sink = TableRowSink::new(TableId::Logs, SinkFormat::StarRocksCsv, 64 * 1024, 128);
    let mut pg_sink = TableRowSink::new(TableId::Logs, SinkFormat::CnpgBinaryCopy, 64 * 1024, 128);
    let trap_raw = build_otlp_logs_payload(
        "snmptrapd.example.com",
        "linkDown interface eth0 on host01.example.com",
        "192.0.2.10",
    );
    let trap_zstd = zstd::encode_all(trap_raw.as_slice(), 3).expect("zstd compress fixture");
    // Warm-up pass initializes any lazy state and sizes scratch buffers.
    let decomp_len = arena.decompress_zstd(&trap_zstd).unwrap().len();
    assert!(decomp_len > 0);
    arena.reset_scratch();
    csv_sink.clear_reuse();
    pg_sink.clear_reuse();
    let mut uuid_out = [0u8; 36];
    let mut v4_out = [0u8; 36];
    let mut key_out = [0u8; 64];
    let mut attr_hash_out = [0u8; 32];
    let mut trace_hex = [0u8; 32];
    let mut span_hex = [0u8; 16];
    let mut digest_hex = [0u8; 64];
    let rows_written = sealed(|| {
        let mut total_rows = 0usize;
        for i in 0..HOTPATH_ITERATIONS {
            let decompressed = arena.decompress_zstd(&trap_zstd).unwrap();
            black_box(decompressed.len());
            buf.clear();
            write_datetime_micros(&mut buf, SYNTHETIC_TS_MICROS + i as i64);
            write_uuid_lower(&mut buf, &SYNTHETIC_UUID);
            write_i64(&mut buf, -42);
            write_u64(&mut buf, i as u64);
            write_f64(&mut buf, 1.25, CSV_NULL_LITERAL);
            write_bool(&mut buf, (i & 1) == 0);
            write_csv_field(&mut buf, Some("host01.example.com")).unwrap();
            write_json_escaped_str(&mut buf, "login failed password=example-not-a-secret");
            black_box(buf.len());
            let ts_ms = timestamp_ms_from_micros(SYNTHETIC_TS_MICROS + i as i64);
            deterministic_uuid_v7(
                ts_ms,
                b"log:msg:00000000-0000-4000-8000-000000000001:0",
                &mut uuid_out,
            );
            deterministic_uuid_v7(
                ts_ms,
                b"evt:00000000-0000-4000-8000-000000000001",
                &mut v4_out,
            );
            length_prefixed_key_id(
                &[
                    Some(b"GET /api/v1/health"),
                    Some(b"edge-api.example.com"),
                    None,
                ],
                &mut key_out,
            );
            otlp_attributes_hash_v2(
                b"{\"env\":\"lab\"}",
                "inst-01",
                "otlp-normalized-v1",
                &mut attr_hash_out,
            );
            let t_ok = otel_trace_id_hex(&SYNTHETIC_TRACE_ID, &mut trace_hex);
            let s_ok = otel_span_id_hex(&SYNTHETIC_SPAN_ID, &mut span_hex);
            black_box((t_ok, s_ok, &uuid_out, &v4_out, &key_out, &attr_hash_out));
            // StarRocks CSV row sink (all 24 Logs columns)
            csv_sink.clear_reuse();
            csv_sink.begin_row(i as u32);
            csv_sink.push_uuid(&SYNTHETIC_UUID);
            csv_sink.push_timestamp_micros(SYNTHETIC_TS_MICROS);
            csv_sink.push_str("host01.example.com");
            csv_sink.push_str("INFO");
            csv_sink.push_i32(9);
            csv_sink.push_str("login failed password=example-not-a-secret");
            for _ in 6..TableId::Logs.starrocks_columns().len() {
                csv_sink.push_null();
            }
            csv_sink.end_row().unwrap();
            csv_sink.digest_hex(&mut digest_hex);
            total_rows += csv_sink.row_count();
            // CNPG PGCOPY binary row sink (all 24 Logs columns)
            pg_sink.clear_reuse();
            pg_sink.begin_row(i as u32);
            pg_sink.push_uuid(&SYNTHETIC_UUID);
            pg_sink.push_timestamp_micros(SYNTHETIC_TS_MICROS);
            pg_sink.push_str("host01.example.com");
            pg_sink.push_str("INFO");
            pg_sink.push_i32(9);
            pg_sink.push_json_raw("{\"source_ip\":\"192.0.2.10\"}");
            for _ in 6..TableId::Logs.starrocks_columns().len() {
                pg_sink.push_null();
            }
            pg_sink.end_row().unwrap();
            total_rows += pg_sink.row_count();
            arena.reset_scratch();
        }
        total_rows
    });
    assert_eq!(rows_written, HOTPATH_ITERATIONS * 2);
}
#[test]
fn hotpath_datasets_zero_alloc_1000_iters() {
    let snapshots = build_synthetic_snapshots();
    let mut arena = ScratchArena::with_defaults();
    let mut csv_sinks = prealloc_sinks(SinkFormat::StarRocksCsv);
    let mut pg_sinks = prealloc_sinks(SinkFormat::CnpgBinaryCopy);
    let mut outputs = TransformOutputs::with_capacity(256);
    let long_id = "example".repeat(48);
    let logs_payload = build_otlp_logs_payload(
        "SÝSLOG.example.com",
        "accepted connection Kelvin from 192.0.2.10 \"example\"\npath\\name",
        "192.0.2.10",
    );
    let trap_raw = build_otlp_logs_payload(
        "snmptrapd.example.com",
        &"accepted connection from 198.51.100.20 \"example\"\n".repeat(40),
        "198.51.100.20",
    );
    let trap_zstd = zstd::encode_all(trap_raw.as_slice(), 3).expect("zstd compress trap");
    let metric_batches: Vec<_> = (0..HOTPATH_ITERATIONS + 2)
        .map(|i| build_metric_batch_payload(100, i as u64 * 100_000_000))
        .collect();
    let metrics_payload = &metric_batches[0];
    let traces: Vec<_> = (0..=HOTPATH_ITERATIONS as u64).map(build_otel_trace_payload).collect();
    let flows: Vec<_> = (0..=HOTPATH_ITERATIONS as u64).map(build_flow_message_payload).collect();
    let binary = [
        (
            DatasetId::Logs,
            MessageView {
                subject: "logs.normalized.syslog",
                payload: &logs_payload,
                nats_msg_id: Some("00000000-0000-4000-8000-000000000001"),
                stream: "LOGS",
                stream_seq: 1,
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
            },
        ),
        (
            DatasetId::SnmpTraps,
            MessageView {
                subject: "traps.snmp.v1.default.b001",
                payload: &trap_zstd,
                nats_msg_id: Some("00000000-0000-4000-8000-000000000002"),
                stream: "SNMP_TRAPS",
                stream_seq: 2,
                ingest_identity: "agent-example-01",
                ingest_agent_id: "agent-example-01",
                ingest_partition: "default",
                log_schema: Some("otlp-normalized-v1"),
                content_type: None,
                otlp_signal: None,
                leaf_source: Some(LeafSourceInfo {
                    stream: "events",
                    sequence: Some(2),
                    domain: None,
                    raw: "events 2",
                }),
                late_admission_grant: None,
                edge_transport_provenance: None,
                reply_to: None, ruleset_id: None,
                received_at_us: SYNTHETIC_TS_MICROS,
            },
        ),
        (
            DatasetId::Metrics,
            MessageView {
                subject: "metrics.sysmon",
                payload: metrics_payload,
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
            },
        ),
        (
            DatasetId::OtelTraces,
            MessageView {
                subject: "otel.traces.raw",
                payload: &traces[0],
                nats_msg_id: Some("00000000-0000-4000-8000-000000000004"),
                stream: "OTEL_TRACES",
                stream_seq: 4,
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
            },
        ),
        (
            DatasetId::Flows,
            MessageView {
                subject: "flows.raw.netflow",
                payload: &flows[0],
                nats_msg_id: Some("00000000-0000-4000-8000-000000000005"),
                stream: "FLOWS",
                stream_seq: 5,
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
            },
        ),
    ];
    let events = ["alpha", "bravo", "delta", "gamma"].map(payloads::event_payload);
    let event = MessageView {
        subject: "events.ocsf.example",
        payload: &events[0],
        ..binary[0].1
    };
    let inventory = MessageView {
        subject: "events.analytics.inventory.lifecycle", payload: payloads::INVENTORY_EVENT, ..event
    };
    let availability = MessageView {
        subject: "availability.transitions.example",
        payload: br#"{"device_uid":"sr:example","from_state":"unknown","to_state":"available","changed_at":"2026-01-01T00:00:00Z"}"#,
        ..event
    };
    let messages = [binary.as_slice(), &[
        (DatasetId::Events, event), (DatasetId::Events, inventory),
        (DatasetId::AvailabilityTransitions, availability),
    ]].concat();
    let sr_ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: true,
        msg_idx: 1,
    };
    let pg_ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: false,
        msg_idx: 1,
    };
    let check_matches = |dataset, subject: &str, outputs: &TransformOutputs| {
        match dataset {
            DatasetId::Logs | DatasetId::Events => {
                if dataset == DatasetId::Logs {
                    let payload = &outputs.candidates[0].inline_payload_json;
                    assert!(payload.contains(r#""subject":"logs.normalized.syslog""#));
                    assert!(!payload.contains("origin") && !payload.contains("forged"));
                    assert!(outputs.state_inputs.iter().any(|v| matches!(&v.payload,
                        Some(serviceradar_telemetry_proto::state_input::Payload::PromotionAlertRequest(req)) if req.severity_id == 1)));
                } else if subject == inventory.subject {
                    let candidate = &outputs.candidates[0];
                    assert_eq!(candidate.rule_id, "019b1000-0000-7000-8000-000000000018");
                    assert_eq!(candidate.group_key, "device=sr:dev-1|package.identity_key=pkg-a|cve_id=CVE-2026-0001");
                } else {
                    assert_eq!(outputs.candidates[0].group_key, "port=443|active=true");
                    assert_eq!(outputs.candidates[0].group_values_json, r#"{"port":"443","active":"true"}"#);
                }
                assert_eq!(outputs.candidates.len(), 1);
                assert!(!outputs.candidates[0].inline_payload_json.is_empty());
            }
            DatasetId::SnmpTraps => {
                assert_eq!(outputs.deferred_candidates.len(), 1);
                let reference = &outputs.deferred_candidates[0];
                assert!(reference.truncated_to_reference && reference.inline_payload_json.is_empty());
                assert!(!reference.stored_record_ref.is_empty() && reference.rule_read_fields_json.contains(r#""attributes.region":"example""#));
            }
            DatasetId::Metrics => {
                use serviceradar_telemetry_proto::state_input::Payload;
                assert!(matches!(outputs.state_inputs.as_slice(), [a, b]
                    if matches!(&a.payload, Some(Payload::DeviceSnmpFact(_)))
                    && matches!(&b.payload, Some(Payload::InterfaceHostObservation(_)))));
                assert_eq!(outputs.candidates.len(), 100);
                assert_eq!(outputs.candidates[0].group_key,
                    "metric_name=system.cpu.utilization|device_id=00000000-0000-4000-8000-000000000001");
                assert!(outputs.candidates.iter().all(|c| c.metric_violation_increment == 1));
            }
            DatasetId::OtelTraces | DatasetId::Flows => {
                assert_eq!((outputs.pending_seen_keys.len(), outputs.state_inputs.len()), (2, if dataset == DatasetId::Flows { 3 } else { 2 }));
                assert!(outputs.candidates.is_empty());
            }
            _ => assert!(outputs.candidates.is_empty()),
        }
    };
    let mut csv_coalescers: Vec<TableCoalescer> = TableId::ALL
        .iter().map(|&t| TableCoalescer::with_capacity(
            t, SinkFormat::StarRocksCsv, DEFAULT_COALESCER_BYTES * 4, 256,
        )).collect();
    let mut pg_coalescers: Vec<TableCoalescer> = TableId::ALL
        .iter().map(|&t| TableCoalescer::with_capacity(
            t, SinkFormat::CnpgBinaryCopy, DEFAULT_COALESCER_BYTES * 4, 256,
        )).collect();
    let now = Instant::now();
    for (idx, (dataset, msg)) in messages.iter().enumerate() {
        let sr_out = dispatch_dataset(
            *dataset, msg, &sr_ctx, &mut arena, &mut csv_sinks, &mut outputs,
        )
        .expect("warm-up csv dispatch");
        assert_eq!(sr_out, TransformOutcome::Stored, "csv {dataset:?}");
        let sr_tables =
            handoff_sinks_to_coalescers(*dataset, idx as u32, &mut csv_sinks, &mut csv_coalescers, &mut outputs, now);
        assert!(sr_tables > 0, "csv handoff {dataset:?}");
        if *dataset != DatasetId::Flows {
            let payload = match dataset {
                DatasetId::Metrics => &metric_batches[1][..],
                DatasetId::Events if msg.subject == event.subject => &events[1],
                _ => msg.payload,
            };
            let pg_out = dispatch_dataset(
                *dataset, &MessageView { payload, ..*msg }, &pg_ctx,
                &mut arena, &mut pg_sinks, &mut outputs,
            )
            .expect("warm-up pgcopy dispatch");
            assert_eq!(pg_out, TransformOutcome::Stored, "pgcopy {dataset:?}");
            let pg_tables =
                handoff_sinks_to_coalescers(*dataset, idx as u32, &mut pg_sinks, &mut pg_coalescers, &mut outputs, now);
            assert!(pg_tables > 0, "pgcopy handoff {dataset:?}");
        }
    }
    for c in csv_coalescers.iter_mut().chain(pg_coalescers.iter_mut()) {
        c.clear_reuse();
    }
    let mut seen = serviceradar_telemetry_writer::transforms::PendingSeenKeys::default();
    seen.stage(0, 1, &mut outputs.pending_seen_keys);
    seen.ack(0);
    outputs.clear();
    arena.reset_scratch();
    let (csv_rows, pg_rows, csv_logs, csv_metrics, csv_traces, csv_flows) = sealed(|| {
        let mut csv_total = 0usize;
        let mut pg_total = 0usize;
        let mut logs_total = 0usize;
        let mut metrics_total = 0usize;
        let mut traces_total = 0usize;
        let mut flows_total = 0usize;
        for iter in 0..HOTPATH_ITERATIONS {
            for (idx, (dataset, msg)) in messages.iter().enumerate() {
                let msg_idx = (iter * messages.len() + idx) as u32;
                let msg = &MessageView {
                    payload: match dataset {
                        DatasetId::Events if msg.subject == event.subject => &events[iter % events.len()],
                        DatasetId::Metrics => &metric_batches[iter + 2],
                        DatasetId::OtelTraces => &traces[iter + 1],
                        DatasetId::Flows => &flows[iter + 1],
                        _ => msg.payload,
                    },
                    stream_seq: u64::from(msg_idx) + 1,
                    received_at_us: SYNTHETIC_TS_MICROS + i64::from(msg_idx),
                    nats_msg_id: (*dataset == DatasetId::Logs).then_some(long_id.as_str()),
                    ..*msg
                };
                let outcome = dispatch_dataset(
                    *dataset, msg, &sr_ctx, &mut arena, &mut csv_sinks, &mut outputs,
                ).unwrap();
                check_matches(*dataset, msg.subject, &outputs);
                black_box(&outcome);
                let sr_n =
                    handoff_sinks_to_coalescers(*dataset, msg_idx, &mut csv_sinks, &mut csv_coalescers, &mut outputs, now);
                if *dataset == DatasetId::Flows {
                    seen.stage(msg_idx, 2, &mut outputs.pending_seen_keys);
                    seen.ack(msg_idx);
                    seen.ack(msg_idx);
                }
                outputs.clear();
                black_box(sr_n);
                if *dataset != DatasetId::Flows {
                    let pg_outcome = dispatch_dataset(
                        *dataset,
                        msg,
                        &pg_ctx,
                        &mut arena,
                        &mut pg_sinks,
                        &mut outputs,
                    )
                    .unwrap();
                    check_matches(*dataset, msg.subject, &outputs);
                    black_box(&pg_outcome);
                    let pg_n = handoff_sinks_to_coalescers(
                        *dataset,
                        msg_idx,
                        &mut pg_sinks,
                        &mut pg_coalescers, &mut outputs,
                        now,
                    );
                    seen.stage(msg_idx, outputs.state_inputs.len() as u32, &mut outputs.pending_seen_keys);
                    for _ in &outputs.state_inputs { seen.ack(msg_idx); }
                    outputs.clear();
                    black_box(pg_n);
                }
            }
            for c in &mut csv_coalescers {
                let count = c.row_count();
                csv_total += count;
                match c.table() {
                    TableId::Logs => logs_total += count,
                    TableId::TimeseriesMetrics => metrics_total += count,
                    TableId::OtelTraces => traces_total += count,
                    TableId::OcsfNetworkActivity => flows_total += count,
                    _ => {}
                }
                c.clear_reuse();
            }
            for c in &mut pg_coalescers {
                pg_total += c.row_count();
                c.clear_reuse();
            }
            outputs.clear();
            arena.reset_scratch();
        }
        (csv_total, pg_total, logs_total, metrics_total, traces_total, flows_total)
    });
    assert_eq!(csv_logs, 2 * HOTPATH_ITERATIONS, "logs + snmp traps rows");
    assert_eq!(csv_metrics, 102 * HOTPATH_ITERATIONS, "timeseries_metrics rows");
    assert_eq!(csv_traces, HOTPATH_ITERATIONS, "otel_traces rows");
    assert_eq!(csv_flows, HOTPATH_ITERATIONS, "ocsf_network_activity rows");
    assert_eq!(csv_rows, 110 * HOTPATH_ITERATIONS, "total CSV rows");
    assert_eq!(pg_rows, 109 * HOTPATH_ITERATIONS, "total PGCOPY rows");
}

#[test]
fn batched_enriched_flows_zero_alloc_1000_iters() {
    const FLOWS_PER_BATCH: usize = 4;
    let snapshots = build_synthetic_snapshots();
    let mut arena = ScratchArena::with_defaults();
    let mut csv_sinks = prealloc_sinks(SinkFormat::StarRocksCsv);
    let mut outputs = TransformOutputs::with_capacity(256);
    let mut csv_coalescers: Vec<TableCoalescer> = TableId::ALL
        .iter()
        .map(|&t| {
            TableCoalescer::with_capacity(
                t,
                SinkFormat::StarRocksCsv,
                DEFAULT_COALESCER_BYTES * 4,
                256,
            )
        })
        .collect();
    let batches: Vec<Vec<u8>> = (0..=HOTPATH_ITERATIONS)
        .map(|iter| {
            let frames: Vec<Vec<u8>> = (0..FLOWS_PER_BATCH)
                .map(|j| build_flow_message_payload((iter * FLOWS_PER_BATCH + j) as u64))
                .collect();
            build_flow_batch_payload(&frames)
        })
        .collect();
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    fn mk_msg(payload: &[u8], seq: u64) -> MessageView<'_> {
        MessageView {
            subject: "flows.raw.netflow",
            payload,
            nats_msg_id: None,
            stream: "FLOWS",
            stream_seq: seq,
            ingest_identity: "agent-example-01",
            ingest_agent_id: "agent-example-01",
            ingest_partition: "default",
            log_schema: None,
            content_type: Some(
                serviceradar_telemetry_writer::transforms::flows::FLOW_BATCH_CONTENT_TYPE,
            ),
            otlp_signal: None,
            leaf_source: None,
            late_admission_grant: None,
            edge_transport_provenance: None,
            reply_to: None,
            ruleset_id: None,
            received_at_us: SYNTHETIC_TS_MICROS + seq as i64,
        }
    }

    // Warm-up pass populates snapshot caches, pools, and sink/coalescer buffers.
    let now = Instant::now();
    let out = dispatch_dataset(
        DatasetId::Flows,
        &mk_msg(&batches[0], 1),
        &ctx,
        &mut arena,
        &mut csv_sinks,
        &mut outputs,
    )
    .expect("warm-up batch dispatch");
    assert_eq!(out, TransformOutcome::Stored);
    let flow_sink = csv_sinks
        .iter()
        .find(|s| s.table() == TableId::OcsfNetworkActivity)
        .unwrap();
    let csv_text = std::str::from_utf8(flow_sink.bytes()).unwrap();
    assert!(csv_text.contains("example-transit"));
    assert!(csv_text.contains(r#"["lab","synthetic"]"#));
    let mut seen = serviceradar_telemetry_writer::transforms::PendingSeenKeys::default();
    let warmup_keys = outputs.pending_seen_keys.len() as u32;
    let tables = handoff_sinks_to_coalescers(
        DatasetId::Flows,
        0,
        &mut csv_sinks,
        &mut csv_coalescers,
        &mut outputs,
        now,
    );
    assert!(tables > 0);
    seen.stage(0, warmup_keys, &mut outputs.pending_seen_keys);
    for _ in 0..warmup_keys {
        seen.ack(0);
    }
    for c in &mut csv_coalescers {
        c.clear_reuse();
    }
    outputs.clear();
    arena.reset_scratch();

    let total_rows = sealed(|| {
        let mut flows_total = 0usize;
        for iter in 0..HOTPATH_ITERATIONS {
            let msg_idx = iter as u32;
            let msg = mk_msg(&batches[iter + 1], (iter + 2) as u64);
            let outcome = dispatch_dataset(
                DatasetId::Flows,
                &msg,
                &ctx,
                &mut arena,
                &mut csv_sinks,
                &mut outputs,
            )
            .unwrap();
            assert_eq!(outcome, TransformOutcome::Stored);
            let key_count = outputs.pending_seen_keys.len() as u32;
            handoff_sinks_to_coalescers(
                DatasetId::Flows,
                msg_idx,
                &mut csv_sinks,
                &mut csv_coalescers,
                &mut outputs,
                now,
            );
            seen.stage(msg_idx, key_count, &mut outputs.pending_seen_keys);
            for _ in 0..key_count {
                seen.ack(msg_idx);
            }
            for c in &mut csv_coalescers {
                if c.table() == TableId::OcsfNetworkActivity {
                    flows_total += c.row_count();
                }
                c.clear_reuse();
            }
            outputs.clear();
            arena.reset_scratch();
        }
        flows_total
    });
    assert_eq!(total_rows, FLOWS_PER_BATCH * HOTPATH_ITERATIONS);
}
