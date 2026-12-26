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

//! Gate W1: Criterion transform floor benchmarks (records/core-second and ns/record).
//!
//! Budget floors (single core, release build):
//! - `logs_otlp_normalized`:  <= 5 µs/record  (>= 200,000 records/core-s)
//! - `snmp_traps_zstd_otlp`:  <= 5 µs/record  (>= 200,000 records/core-s)
//! - `metrics_batch_100pts`:  <= 1 µs/point   (>= 1,000,000 points/core-s)
//! - `otel_traces_proto`:     <= 5 µs/span    (>= 200,000 spans/core-s)
//! - `flows_netflow_proto`:   <= 2 µs/flow    (>= 500,000 flows/core-s)
//! - `events_ocsf_json`:      <= 5 µs/event   (>= 200,000 events/core-s)
//!
//! All fixtures are strictly synthetic (RFC 5737 IPs, RFC 7042 MACs,
//! `example.com` / `host01.example.invalid`, synthetic UUIDs).

mod payloads;

use std::hint::black_box;

use criterion::{Criterion, Throughput, criterion_group, criterion_main};
use serviceradar_telemetry_writer::arena::{ScratchArena, TableRowSink};
use serviceradar_telemetry_writer::tables::DatasetId;
use serviceradar_telemetry_writer::transforms::{
    MessageView, TransformContext, TransformOutputs, dispatch_dataset,
};
use snapshot_client::SnapshotRegistry;

use payloads::{
    SYNTHETIC_TS_MICROS, build_flow_message_payload, build_metric_batch_payload,
    build_ocsf_event_json, build_otel_trace_payload, build_otlp_logs_payload, build_snapshots,
    prealloc_sinks,
};

/// Documented Gate W1 latency ceilings per element (nanoseconds).
#[allow(dead_code)]
const BUDGET_NS_PER_ELEMENT: &[(&str, u64)] = &[
    ("logs_otlp_normalized", 5_000),
    ("snmp_traps_zstd_otlp", 5_000),
    ("metrics_batch_100pts", 1_000),
    ("otel_traces_proto", 5_000),
    ("flows_netflow_proto", 2_000),
    ("events_ocsf_json", 5_000),
];

#[allow(clippy::too_many_arguments)]
fn bench_case(
    c: &mut Criterion,
    name: &str,
    elements: u64,
    dataset: DatasetId,
    subject: &str,
    stream: &str,
    log_schema: Option<&str>,
    payload: &[u8],
    snapshots: &SnapshotRegistry,
) {
    let mut group = c.benchmark_group("transform_floor");
    group.throughput(Throughput::Elements(elements));

    let mut arena = ScratchArena::with_defaults();
    let mut sinks = prealloc_sinks();
    let mut outputs = TransformOutputs::with_capacity(256);
    let msg = MessageView {
        subject,
        payload,
        nats_msg_id: Some("00000000-0000-4000-8000-000000000001"),
        stream,
        stream_seq: 1,
        ingest_identity: "agent-example-01",
        ingest_agent_id: "agent-example-01",
        ingest_partition: "default",
        log_schema,
        leaf_source: None,
        late_admission_grant: None,
        edge_transport_provenance: None,
        received_at_us: SYNTHETIC_TS_MICROS,
    };
    let ctx = TransformContext {
        snapshots,
        starrocks_enabled: true,
        msg_idx: 1,
    };

    // Guard against vacuous benchmarks: prove warmup produces exact expected rows.
    let warm = dispatch_dataset(dataset, &msg, &ctx, &mut arena, &mut sinks, &mut outputs)
        .expect("warmup transform must succeed");
    assert_eq!(
        warm,
        serviceradar_telemetry_writer::transforms::TransformOutcome::Stored,
        "bench '{name}' must store rows"
    );
    let produced: usize = sinks.iter().map(TableRowSink::row_count).sum();
    assert_eq!(
        produced as u64, elements,
        "bench '{name}' produced {produced} rows instead of {elements}"
    );
    for sink in &mut sinks {
        if !sink.is_empty() {
            sink.clear_reuse();
        }
    }
    outputs.clear();
    arena.reset_scratch();

    group.bench_function(name, |b| {
        b.iter(|| {
            let outcome = dispatch_dataset(
                black_box(dataset),
                black_box(&msg),
                &ctx,
                &mut arena,
                &mut sinks,
                &mut outputs,
            )
            .unwrap();
            black_box(outcome);
            for sink in &mut sinks {
                if !sink.is_empty() {
                    sink.clear_reuse();
                }
            }
            outputs.clear();
            arena.reset_scratch();
        });
    });

    group.finish();
}

fn transform_floor_benches(c: &mut Criterion) {
    let snapshots = build_snapshots();

    let logs_payload = build_otlp_logs_payload(
        "syslog.example.com",
        "accepted connection from 192.0.2.10",
        "192.0.2.10",
    );
    let trap_raw = build_otlp_logs_payload(
        "snmptrapd.example.com",
        "linkDown interface eth0 on host01.example.invalid",
        "198.51.100.20",
    );
    let trap_zstd = zstd::encode_all(trap_raw.as_slice(), 3).expect("zstd compress trap");
    let metrics_payload = build_metric_batch_payload(100);
    let traces_payload = build_otel_trace_payload();
    let flows_payload = build_flow_message_payload();
    let events_payload = build_ocsf_event_json();

    bench_case(
        c,
        "logs_otlp_normalized",
        1,
        DatasetId::Logs,
        "logs.normalized.syslog",
        "LOGS",
        Some("otlp-normalized-v1"),
        &logs_payload,
        &snapshots,
    );
    bench_case(
        c,
        "snmp_traps_zstd_otlp",
        1,
        DatasetId::SnmpTraps,
        "traps.snmp.v1.default.b001",
        "SNMP_TRAPS",
        Some("otlp-normalized-v1"),
        &trap_zstd,
        &snapshots,
    );
    bench_case(
        c,
        "metrics_batch_100pts",
        100,
        DatasetId::Metrics,
        "metrics.sysmon",
        "METRICS",
        None,
        &metrics_payload,
        &snapshots,
    );
    bench_case(
        c,
        "otel_traces_proto",
        1,
        DatasetId::OtelTraces,
        "otel.traces.raw",
        "OTEL_TRACES",
        None,
        &traces_payload,
        &snapshots,
    );
    bench_case(
        c,
        "flows_netflow_proto",
        1,
        DatasetId::Flows,
        "flows.raw.netflow",
        "FLOWS",
        None,
        &flows_payload,
        &snapshots,
    );
    bench_case(
        c,
        "events_ocsf_json",
        1,
        DatasetId::PowerDns,
        "pdns.ocsf",
        "EVENTS",
        None,
        &events_payload,
        &snapshots,
    );
}

criterion_group!(benches, transform_floor_benches);
criterion_main!(benches);
